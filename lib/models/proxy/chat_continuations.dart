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
    final source = scope.catalog().members[ref];
    final group = source?.group ?? scope.group;
    for (final message in _messages(request)) {
      final blocks = message['content'];
      if (message['role'] != 'assistant' || blocks is! List) continue;
      for (final part in blocks.whereType<Map>()) {
        final seal = _MessageSignatures.of(part);
        final id = seal != null
            ? _sealed(seal)
            : part['type'] == 'thinking' && part['thinking'] is String
            ? _hash(part['thinking'] as String)
            : null;
        if (id == null) continue;
        final known = scope.reasoning.receipts[id];
        // An imported Messages transcript predating this window has no
        // reliable relay history. Its original endpoint is the upper bound.
        if (seal != null &&
            known == null &&
            source?.protocol == ProviderProtocol.anthropic) {
          _legacyOrigin = true;
        }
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
  bool _legacyOrigin = false;
  static String _sealed(String seal) => 'sealed-${_hash(seal)}';
  static Iterable<Map> _messages(Map<String, Object?> body) {
    final values = body['messages'];
    return values is List ? values.whereType<Map>() : const <Map>[];
  }

  static String _hash(String value) =>
      sha256.convert(utf8.encode(value)).toString();
  static bool _deep(ModelChannel c) =>
      c.protocol == ProviderProtocol.openaiChat && OmpGrant.isDeepSeek(c);
  @override
  bool get bound => _legacyOrigin || previous.isNotEmpty;
  bool allows(String text) => previous.containsKey(_hash(text));

  static String _route(ModelChannel c) =>
      _hash(jsonEncode([c.ref, c.provider.launchFingerprint]));
  @override
  bool matches(ModelChannel channel) {
    if (!bound) return true;
    if (_legacyOrigin && channel.ref != ref) return false;
    final candidates = scope.candidates(ref);
    if (previous.values.any((entries) => entries.isEmpty)) return false;
    for (final receipt in previous.values.expand((entries) => entries)) {
      if (receipt.actor != actor || receipt.group != channel.group) {
        return false;
      }
      final earlier = scope.catalog().members[receipt.channel];
      if (earlier == null ||
          _route(earlier) != receipt.route ||
          scope.reasoning.version(earlier.provider.id) != receipt.version) {
        return false;
      }
      if (receipt.channel == channel.ref) continue;
      if (!_deep(earlier) ||
          !_deep(channel) ||
          earlier.provider.id == channel.provider.id ||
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
    if (!_deep(c) && c.protocol != ProviderProtocol.anthropic) return null;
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
    remember(_ChatContinuations._hash(value));
  }

  void remember(String digest) {
    if (scope.closed) return;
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

/// Read identifiers from the Anthropic envelopes on both the native and
/// translated desktop paths. No inference from adjacent text or tool JSON.
final class _MessageSignatures {
  final _partial = <int, StringBuffer>{};
  int _units = 0;

  static String? of(Map block) {
    final data = switch (block['type']) {
      'thinking' => block['signature'],
      'redacted_thinking' => block['data'],
      _ => null,
    };
    return data is String && data.isNotEmpty ? data : null;
  }

  Iterable<String> read(Map event) sync* {
    final start = event['content_block'];
    if (start is Map && of(start) != null) yield of(start)!;
    final content = event['content'];
    if (event['role'] == 'assistant' && content is List) {
      yield* content.whereType<Map>().map(of).whereType<String>();
    }
    final index = event['index'];
    if (index is! int || index < 0 || index >= 4096) return;
    if (event['type'] == 'content_block_stop') {
      final buffer = _partial.remove(index);
      if (buffer != null && buffer.isNotEmpty && _units <= 1024 * 1024) {
        yield buffer.toString();
      }
      return;
    }
    final delta = event['delta'];
    if (delta is! Map ||
        delta['type'] != 'signature_delta' ||
        delta['signature'] is! String) {
      return;
    }
    final piece = delta['signature'] as String;
    _units += piece.length;
    if (_units <= 1024 * 1024) {
      _partial.putIfAbsent(index, StringBuffer.new).write(piece);
    }
  }
}

/// Observe a copy of individual SSE lines, leaving the actual bytes and
/// flush boundaries on the passthrough connection unchanged.
final class _MessageObservation {
  _MessageObservation(this.target, this.stream);
  final _ChatObservation target;
  final bool stream;
  final _bytes = BytesBuilder();
  final _assembler = _MessageSignatures();
  bool _overflow = false;
  void add(List<int> bytes) {
    var start = 0;
    while (start < bytes.length) {
      final end = stream ? bytes.indexOf(10, start) : -1;
      final next = end < 0 ? bytes.length : end;
      if (_bytes.length + next - start > 2 * 1024 * 1024) _overflow = true;
      if (!_overflow) _bytes.add(bytes.sublist(start, next));
      if (end < 0) return;
      _consume();
      start = end + 1;
    }
  }

  void close() => _consume();

  void _consume() {
    final bytes = _bytes.takeBytes();
    final skip = _overflow;
    _overflow = false;
    if (skip || bytes.isEmpty || target.scope.closed) return;
    final line = utf8.decode(bytes, allowMalformed: true);
    if (stream &&
        (!line.startsWith('data:') ||
            (!line.contains('signature') &&
                !line.contains('redacted_thinking') &&
                !line.contains('content_block_stop')))) {
      return;
    }
    final data = JsonValue.parse(stream ? line.substring(5).trim() : line)
        .value;
    if (data is Map) {
      for (final seal in _assembler.read(data)) {
        target.remember(_ChatContinuations._sealed(seal));
      }
    }
  }
}
