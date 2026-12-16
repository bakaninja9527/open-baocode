part of 'model_proxy.dart';

abstract interface class _Continuation {
  bool get bound;
  bool matches(ModelChannel channel);
}

/// The default Claude Code path uses Messages. Accept unsigned DeepSeek
/// blocks only when the same window actually received them from the API.
/// Digests live with ChannelSession across CLI restarts, never in a global
/// cache or an upstream header. Older unverified blocks stay opt-in.
final class _ChatContinuations implements _Continuation {
  _ChatContinuations(
    this.scope,
    this.ref,
    String? actor,
    Map<String, Object?> request,
  ) : actor = actor ?? '' {
    if (scope.reasoning.receipts.isEmpty) return;
    final group = scope.catalog().members[ref]?.group ?? scope.group;
    for (final message in _messages(request)) {
      final blocks = message['content'];
      if (message['role'] != 'assistant' || blocks is! List) continue;
      for (final part in blocks.whereType<Map>()) {
        if (part['type'] != 'thinking' || part['thinking'] is! String) continue;
        final id = _hash(part['thinking'] as String);
        final known = scope.reasoning.receipts[id];
        if (known != null) {
          // The same short block can occur independently in a parent and
          // its workers. It proves nothing about a different actor or model.
          previous[id] = known
              .where((r) => r.actor == this.actor && r.group == group)
              .toSet();
        }
      }
    }
  }
  final ChannelScope scope;
  final String ref;
  final String actor;
  final previous = <String, Set<ReasoningReceipt>>{};
  static Iterable<Map> _messages(Map<String, Object?> body) {
    final values = body['messages'];
    return values is List ? values.whereType<Map>() : const <Map>[];
  }

  static String _hash(String value) =>
      sha256.convert(utf8.encode(value)).toString();
  static bool _deep(ModelChannel c) =>
      c.protocol == ProviderProtocol.openaiChat && OmpGrant.isDeepSeek(c);
  @override
  bool get bound => previous.isNotEmpty;
  bool allows(String text) => previous.containsKey(_hash(text));

  static String _route(ModelChannel c) =>
      _hash(jsonEncode([c.ref, c.provider.launchFingerprint]));
  @override
  bool matches(ModelChannel channel) {
    if (!bound) return true;
    if (!_deep(channel)) return false;
    final candidates = scope.candidates(ref);
    if (previous.values.any((entries) => entries.isEmpty)) return false;
    for (final receipt in previous.values.expand((entries) => entries)) {
      if (receipt.actor != actor || receipt.group != channel.group) {
        return false;
      }
      final earlier = scope.catalog().members[receipt.channel];
      if (earlier == null ||
          !_deep(earlier) ||
          _route(earlier) != receipt.route ||
          scope.reasoning.version(earlier.provider.id) != receipt.version) {
        return false;
      }
      if (receipt.channel == channel.ref) continue;
      if (earlier.provider.id == channel.provider.id ||
          !receipt.trusted ||
          !channel.trusted ||
          !earlier.trusted ||
          earlier.group != channel.group ||
          !candidates.any((item) => item.ref == channel.ref)) {
        return false;
      }
    }
    return true;
  }

  _ChatObservation? start(ModelChannel c) {
    if (!_deep(c)) return null;
    return _ChatObservation(scope, (
      actor: actor,
      channel: c.ref,
      group: c.group,
      route: _route(c),
      version: scope.reasoning.version(c.provider.id),
      trusted: c.trusted,
    ));
  }
}

final class _ChatObservation {
  _ChatObservation(this.scope, this.receipt);
  final ChannelScope scope;
  final ReasoningReceipt receipt;
  final StringBuffer _parts = StringBuffer();
  bool _oversized = false;
  void delta(String line) {
    if (!line.startsWith('data:') || !line.contains('"reasoning_content"')) {
      return;
    }
    final value = JsonValue.parse(line.substring(5).trim())
        .get('choices.0.delta.reasoning_content')
        .value;
    if (value is! String || _oversized) return;
    if (_parts.length + value.length > 1024 * 1024) {
      _oversized = true;
      _parts.clear();
    } else {
      _parts.write(value);
    }
  }

  void complete([String? whole]) {
    if (_oversized || scope.closed) return;
    final value = whole == null
        ? _parts.toString()
        : JsonValue.parse(whole)
              .get('choices.0.message.reasoning_content')
              .string;
    if (value.trim().isEmpty) return;
    final digest = _ChatContinuations._hash(value);
    final cache = scope.reasoning.receipts;
    if (cache.length >= 512 && !cache.containsKey(digest)) {
      cache.remove(cache.keys.first);
    }
    final receipts = cache[digest];
    if (receipts == null) {
      cache[digest] = {receipt};
    } else if (receipts.isNotEmpty && !receipts.contains(receipt)) {
      if (receipts.length >= 128) {
        // Unknown provenance is not a grant for the next worker.
        receipts.clear();
      } else {
        receipts.add(receipt);
      }
    }
  }
}
