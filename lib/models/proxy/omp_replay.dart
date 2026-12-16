part of 'model_proxy.dart';

/// Native continuation credentials are opaque to this app. Keep only a
/// per-session fingerprint of the issuing route. Signed blocks must return
/// to that account. Plain DeepSeek history may cross two explicitly trusted
/// DeepSeek Chat routes in the same logical group, never a generic relay.
final class _ReplayGuard implements _Continuation {
  _ReplayGuard(
    this.grant,
    String? actor,
    Map<String, Object?> body, {
    required bool compacting,
  }) : slot = _digest([grant.role.name, actor]),
       kind = _protectedInput(grant.protocol, body),
       summary = compacting {
    if (!bound) return;
    if (kind == _Protection.opaque) {
      // A prior envelope on this agent is insufficient. Validate each
      // signature, redaction and encrypted item actually present now.
      for (final block in _opaqueParts(body)) {
        _require(block);
      }
    }
    if (_isDeepChat) {
      // Multiple trusted providers can have contributed different turns.
      // An unrecognized block must never borrow the latest turn's issuer.
      for (final message in _maps(body['messages'])) {
        if (message['role'] != 'assistant') continue;
        if (_plainChatState(message) case final text?) _require(_block(text));
      }
    }
    if (_required.isEmpty && saved != null) _required.add(saved!);
  }

  void _require(String key) {
    final stamps = grant.origins[key];
    if (stamps == null || stamps.isEmpty) {
      _missing = true;
    } else {
      _required.addAll(stamps);
    }
  }

  final OmpGrant grant;
  final String slot;
  final _Protection kind;
  final bool summary;
  static const blocked =
      'Cannot send this model continuation to a different channel or account. Restore the original route or start a new conversation.';
  static String _digest(List<Object?> data) =>
      sha256.convert(utf8.encode(jsonEncode(data))).toString();

  String? get saved => grant.origins[slot]?.firstOrNull;
  final _required = <String>{};
  final _versions = <String, int>{};
  bool _missing = false;
  bool get _isDeepChat =>
      grant.deepSeek && grant.protocol == ProviderProtocol.openaiChat;
  String _block(String text) => _digest([grant.nativeSession, slot, text]);
  void track(ModelChannel channel) {
    final id = channel.provider.id;
    _versions.putIfAbsent(id, () => grant.scope.reasoning.version(id));
  }

  @override
  bool get bound => kind != _Protection.none || (summary && saved != null);

  String _source(ModelChannel c) => _digest([
    grant.nativeSession,
    slot,
    c.ref,
    c.protocol.id,
    c.provider.launchFingerprint,
    if (_isDeepChat) c.trusted,
  ]);

  String receipt(ModelChannel c, String? key) {
    final source = _source(c);
    final account = Hmac(
      sha256,
      utf8.encode(key ?? ''),
    ).convert(utf8.encode(source));
    return '$source$account';
  }

  // The destination must be authorized by this role. Issuers from earlier
  // turns may be outside a new manual pin, but must still be present and
  // trusted. A pin does not authorize sending anything to those issuers.
  Map<String, ModelChannel>? _issuers(ModelChannel channel) {
    if (_missing || (bound && _required.isEmpty)) return null;
    final own = _source(channel);
    final result = <String, ModelChannel>{};
    final portable =
        kind == _Protection.text &&
        !summary &&
        _isDeepChat &&
        channel.trusted &&
        OmpGrant.isDeepSeek(channel);
    for (final stamp in _required) {
      if (stamp.startsWith(own)) {
        result[stamp] = channel;
        continue;
      }
      if (!portable) return null;
      final previous = grant.scope
          .catalog()
          .inGroup(channel.group, restricted: true)
          .where(
            (c) =>
                c.protocol == grant.protocol &&
                OmpGrant.isDeepSeek(c) &&
                c.provider.id != channel.provider.id &&
                stamp.startsWith(_source(c)),
          )
          .firstOrNull;
      if (previous == null) return null;
      result[stamp] = previous;
    }
    return result;
  }

  @override
  bool matches(ModelChannel channel) =>
      _versions.entries.every(
        (e) => grant.scope.reasoning.version(e.key) == e.value,
      ) &&
      (!bound || _issuers(channel) != null);

  Future<bool> authorized(
    ModelChannel channel,
    String candidate,
    Future<String?> Function(String) key,
  ) async {
    final sources = _issuers(channel);
    if (sources == null) return false;
    for (final entry in sources.entries) {
      final issuer = entry.value;
      track(issuer);
      final actual = issuer.ref == channel.ref
          ? candidate
          : receipt(issuer, await key(issuer.provider.id));
      if (actual != entry.key) return false;
    }
    return matches(channel);
  }

  final _text = StringBuffer();
  bool _tooLong = false;
  static String? _plainChatState(Map m) {
    for (final key in ['reasoning_content', 'reasoning', 'reasoning_text']) {
      final text = m[key];
      if (text is String && text.isNotEmpty) return text;
    }
    return null;
  }

  void _save(String key, List<String> values) {
    final cache = grant.origins;
    cache.remove(key);
    if (cache.length >= 512) cache.remove(cache.keys.first);
    cache[key] = values;
  }

  void complete(String candidate) {
    if (!_isDeepChat ||
        _tooLong ||
        _text.isEmpty ||
        summary ||
        grant.scope.closed) {
      return;
    }
    _remember(_block(_text.toString()), candidate);
  }

  void _remember(String key, String candidate) {
    final previous = grant.origins[key];
    if (previous == null) {
      _save(key, [candidate]);
    } else if (previous.isNotEmpty && !previous.contains(candidate)) {
      // Identical output can occur on more than one route. Retain all
      // issuers or fail closed when provenance cannot be bounded.
      _save(key, previous.length < 16 ? [...previous, candidate] : []);
    }
  }

  final _signatures = <int, StringBuffer>{};
  int _signatureUnits = 0;
  String _seal(String value) =>
      _digest([grant.nativeSession, slot, 'sealed', value]);

  Iterable<String> _seals(Map part) sync* {
    for (final key in const [
      'signature',
      'thoughtSignature',
      'thought_signature',
      'encrypted_content',
    ]) {
      final value = part[key];
      if (value is String && value.isNotEmpty) yield _seal(value);
    }
    if (part['type'] == 'redacted_thinking' && part['data'] is String) {
      yield _seal(part['data'] as String);
    }
  }

  Iterable<String> _opaqueParts(Map body) sync* {
    switch (grant.protocol) {
      case ProviderProtocol.anthropic:
        for (final msg in _maps(body['messages'])) {
          if (msg['role'] != 'assistant') continue;
          for (final part in _maps(msg['content'])) {
            yield* _seals(part);
          }
        }
      case ProviderProtocol.openaiResponses:
        for (final item in _maps(body['input'])) {
          yield* _seals(item);
        }
      case ProviderProtocol.gemini:
        for (final msg in _maps(body['contents'])) {
          for (final part in _maps(msg['parts'])) {
            yield* _seals(part);
          }
        }
      case ProviderProtocol.openaiChat:
        for (final msg in _maps(body['messages'])) {
          if (msg['role'] == 'assistant') yield* _chatSeals(msg);
        }
      default:
        return;
    }
  }

  Iterable<String> _chatSeals(Map message) sync* {
    for (final call in _maps(message['tool_calls'])) {
      final extra = call['extra_content'];
      if (extra is Map && extra['google'] is Map) {
        yield* _seals(extra['google'] as Map);
      }
    }
    for (final block in _maps(message['thinking_blocks'])) {
      yield* _seals(block);
    }
  }

  // Only structured provider data creates a receipt. Scan a frame once,
  // even on long streams, and never retain the original in the checkpoint.
  bool _record(Map event, String candidate) {
    var witnessed = false;
    void remember(Iterable<String> seals) {
      for (final seal in seals) {
        _remember(seal, candidate);
      }
    }

    switch (grant.protocol) {
      case ProviderProtocol.anthropic:
        final block = event['content_block'];
        if (block is Map) remember(_seals(block));
        final delta = event['delta'];
        final index = event['index'];
        witnessed =
            (block is Map &&
                const {
                  'thinking',
                  'redacted_thinking',
                }.contains(block['type'])) ||
            (delta is Map &&
                const {
                  'thinking_delta',
                  'signature_delta',
                }.contains(delta['type']));
        if (index is! int) return witnessed;
        if (event['type'] == 'content_block_stop') {
          final buffer = _signatures.remove(index);
          if (buffer != null &&
              buffer.isNotEmpty &&
              _signatureUnits <= 1024 * 1024) {
            _remember(_seal(buffer.toString()), candidate);
          }
        } else if (delta is Map &&
            delta['type'] == 'signature_delta' &&
            delta['signature'] is String &&
            index >= 0 &&
            index < 4096) {
          final signature = _signatures.putIfAbsent(index, StringBuffer.new);
          final value = delta['signature'] as String;
          _signatureUnits += value.length;
          if (_signatureUnits <= 1024 * 1024) {
            signature.write(value);
          }
        }
      case ProviderProtocol.gemini:
        for (final choice in _maps(event['candidates'])) {
          final content = choice['content'];
          if (content is Map) {
            for (final part in _maps(content['parts'])) {
              witnessed |= _geminiState(part);
              remember(_seals(part));
            }
          }
        }
      case ProviderProtocol.openaiResponses:
        final item = event['item'];
        if (item is Map) {
          witnessed |= _responseState(item);
          remember(_seals(item));
        }
        final response = event['response'];
        if (response is Map) {
          for (final item in _maps(response['output'])) {
            witnessed |= _responseState(item);
            remember(_seals(item));
          }
        }
      case ProviderProtocol.openaiChat:
        for (final choice in _maps(event['choices'])) {
          final part = choice['delta'] ?? choice['message'];
          if (part is Map) {
            witnessed |= _chatState(part);
            remember(_chatSeals(part));
          }
        }
      default:
        return false;
    }
    return witnessed;
  }

  void observe(String line, String candidate) {
    // Persist no model data, tool input, account identifier, or rule here.
    // Some SDKs split the signature from the reasoning block itself.
    if (!line.contains('thinking') &&
        !line.contains('content_block_stop') &&
        !line.contains('extra_content') &&
        !line.contains('signature') &&
        !line.contains('reasoning') &&
        !line.contains('thought') &&
        !line.contains('encrypted_content') &&
        !line.contains('compaction')) {
      return;
    }
    final event = JsonValue.parse(line.substring(5).trim()).value;
    if (event is! Map ||
        summary ||
        grant.scope.closed ||
        !_record(event, candidate)) {
      return;
    }
    if (saved != candidate) _save(slot, [candidate]);
    if (_isDeepChat && !_tooLong) {
      final first = _maps(event['choices']).firstOrNull;
      final value = first?['delta'] ?? first?['message'];
      final chunk = value is Map ? _plainChatState(value) : null;
      if (chunk != null) {
        if (_text.length + chunk.length > 1024 * 1024) {
          _tooLong = true;
          _text.clear();
        } else {
          _text.write(chunk);
        }
      }
    }
  }

  static Iterable<Map> _maps(Object? list) =>
      list is List ? list.whereType<Map>() : const <Map>[];
  static bool _chatState(Map m) =>
      _maps(m['tool_calls']).any((t) => t.containsKey('extra_content')) ||
      const [
        'reasoning_content',
        'reasoning',
        'reasoning_text',
        'reasoning_details',
        'thinking_blocks',
      ].any((k) => m[k] != null && m[k] != '');
  static bool _geminiState(Map part) =>
      part.containsKey('thoughtSignature') ||
      part.containsKey('thought_signature') ||
      part['thought'] == true;
  static bool _responseState(Map item) =>
      const {
        'reasoning',
        'compaction',
        'item_reference',
      }.contains(item['type']) ||
      item.containsKey('encrypted_content');

  static _Protection _protectedInput(
    ProviderProtocol protocol,
    Map<String, Object?> body,
  ) {
    final messages = _maps(body['messages'])
        .where((m) => m['role'] == 'assistant');
    switch (protocol) {
      case ProviderProtocol.openaiChat:
        if (messages.any(
          (m) =>
              m['reasoning_details'] != null ||
              m['thinking_blocks'] != null ||
              _maps(m['tool_calls']).any((t) => t.containsKey('extra_content')),
        )) {
          return _Protection.opaque;
        }
        return messages.any(_chatState) ? _Protection.text : _Protection.none;
      case ProviderProtocol.openaiResponses:
        return _maps(body['input']).any(_responseState)
            ? _Protection.opaque
            : _Protection.none;
      case ProviderProtocol.gemini:
        return _maps(body['contents'])
                .any((row) => _maps(row['parts']).any(_geminiState))
            ? _Protection.opaque
            : _Protection.none;
      case ProviderProtocol.anthropic:
        return messages.any(
              (m) => _maps(m['content']).any(
                (b) =>
                    const {
                      'thinking',
                      'redacted_thinking',
                    }.contains(b['type']) ||
                    b.containsKey('signature'),
              ),
            )
            ? _Protection.opaque
            : _Protection.none;
      default:
        return _Protection.opaque;
    }
  }
}

enum _Protection { none, text, opaque }
