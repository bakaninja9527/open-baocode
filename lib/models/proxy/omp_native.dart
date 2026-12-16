part of 'model_proxy.dart';

/// A native OMP request is already in the provider's wire format. Keep the
/// raw items, tool IDs, signatures, empty text parts and event boundaries.
/// The proxy owns only the channel, authentication, policy and local rules.
extension OmpNative on ModelProxy {
  Future<void> _nativeOmp(HttpRequest request, _ChannelLease lease) async {
    final grant = lease.grant!;
    final scope = grant.scope;
    final response = request.response;
    final parts = request.uri.pathSegments;
    final kind = grant.protocol;
    final path = switch (kind) {
      ProviderProtocol.anthropic => 'messages',
      ProviderProtocol.openaiChat => 'chat',
      ProviderProtocol.openaiResponses => 'responses',
      ProviderProtocol.gemini => 'generate',
      _ => throw StateError('Not a native API channel.'),
    };
    if (request.method != 'POST' ||
        parts.length != 4 ||
        parts.first != 'p' ||
        parts[2] != 'v1' ||
        parts.last != path ||
        request.uri.hasQuery) {
      return ModelProxy._fail(
        response,
        403,
        'This protocol is not assigned to the Oh My Pi role.',
      );
    }
    final (text, payload) = await ModelProxy._readJson(request);
    if (_scopeOf(request) != lease ||
        payload is! Map<String, Object?> ||
        payload['model'] != grant.wireId ||
        (kind != ProviderProtocol.anthropic &&
            kind != ProviderProtocol.gemini &&
            payload['stream'] != true) ||
        !_validWireBody(kind, payload)) {
      return ModelProxy._fail(
        response,
        403,
        'Invalid Oh My Pi request for this role.',
      );
    }
    final role = request.headers.value(UsageHeaders.requestClass);
    final worker = request.headers.value(UsageHeaders.agentId);
    final background =
        grant.role != OmpRole.main ||
        worker != null ||
        (role != null && UsageClass.parse(role) != UsageClass.main);
    final replay = _ReplayGuard(
      grant,
      worker,
      payload,
      compacting: role == 'compaction',
    );
    return _dispatch(
      scope,
      scope.origin,
      response,
      (channel) async {
        if (_scopeOf(request) != lease ||
            channel.protocol != kind ||
            !OmpGrant.supports(channel)) {
          throw const _ChannelFailure(
            403,
            'This model is no longer available.',
          );
        }
        final original = jsonDecode(text) as Map<String, Object?>;
        final extra = channel.preset || !scope.localExtensions
            ? null
            : await scope.roleTemplate?.call(channel);
        final body = _applyOmpRules(scope, original, channel, extra);
        await _sendOmp(request, channel, body, replay);
      },
      background: background,
      continuation: replay,
    );
  }

  Future<void> _sendOmp(
    HttpRequest request,
    ModelChannel channel,
    Map<String, Object?> body,
    _ReplayGuard replay,
  ) async {
    final response = request.response;
    final session = request.headers.value(UsageHeaders.session);
    final model = channel.model.id;
    final provider = channel.provider.speakingFor(model);
    final protocol = channel.protocol;
    final url = switch (protocol) {
      ProviderProtocol.anthropic => UpstreamUrls.messages(provider),
      ProviderProtocol.gemini => UpstreamUrls.geminiEndpoint(
        provider,
        model: model,
        stream: true,
      ),
      ProviderProtocol.openaiChat ||
      ProviderProtocol.openaiResponses => UpstreamUrls.conversation(provider),
      _ => null,
    };
    if (url == null || protocol != provider.protocol) {
      throw const _ChannelFailure(400, 'Invalid native model endpoint.');
    }
    replay.track(channel);
    final key = await _key(provider.id);
    final receipt = replay.receipt(channel, key);
    if (!await replay.authorized(channel, receipt, _key)) {
      throw const _ChannelFailure(409, _ReplayGuard.blocked);
    }
    if (protocol == ProviderProtocol.openaiResponses) {
      body['store'] = false;
    }
    if (provider.promptCacheKey &&
        session != null &&
        (protocol == ProviderProtocol.openaiChat ||
            protocol == ProviderProtocol.openaiResponses)) {
      body['prompt_cache_key'] = promptCacheKeyOf(session);
    }
    final (_, bytes) = await ModelProxy._encodeJson(body);
    final ledger = _usage?.call();
    final meter = ledger?.enabled == true
        ? _meter(
            provider,
            {...body, 'model': model, 'stream': true},
            request,
            bytes.length,
            false,
          )
        : null;
    if (meter != null) {
      if (protocol == ProviderProtocol.openaiResponses) {
        meter.sentResponses(body);
      }
      ledger!.begin(meter, () => meter.progress);
    }
    try {
      final client = await _upstream();
      final outgoing = await client.postUrl(url);
      upstreamHeaders(provider, key).forEach(outgoing.headers.set);
      if (protocol == ProviderProtocol.anthropic) {
        for (final name in ['anthropic-version', 'anthropic-beta']) {
          final value = request.headers.value(name);
          if (value != null) outgoing.headers.set(name, value);
        }
      }
      customUpstreamHeaders(
        provider,
        session: session,
        model: model,
      ).forEach(outgoing.headers.set);
      outgoing.headers
        ..contentType = ContentType.json
        ..set(HttpHeaders.acceptHeader, 'text/event-stream');
      final answer = await _sendToChannel(outgoing, bytes, response);
      meter?.answered();
      if (answer.statusCode >= 400) {
        final detail = await _failureBody(answer);
        final status = answer.statusCode;
        // Provider errors can contain the offending request or model state.
        // Inspect for retryability locally and never echo that body into tools.
        final message = 'The native model channel returned HTTP $status.';
        _onError?.call(provider.id, message);
        meter?.fail(message);
        throw _ChannelFailure(
          status,
          message,
          retryable: _temporary(status, detail),
        );
      }
      _onError?.call(provider.id, null);
      final events =
          body['stream'] == true || protocol == ProviderProtocol.gemini;
      if (!events) {
        response.headers.contentType = ContentType.json;
        await for (final chunk in ModelProxy._whileClient(answer)) {
          meter?.bytes(chunk);
          response.add(chunk);
        }
      } else {
        ModelProxy._startEvents(response);
        final lines = ModelProxy._whileClient(answer)
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter());
        await for (final line in lines) {
          if (line.startsWith('data:')) {
            replay.observe(line, receipt);
            if (meter != null) _measureOmp(meter, protocol, line);
          }
          response.writeln(line);
        }
        replay.complete(receipt);
      }
      await response.close();
    } on Object catch (error) {
      if (ModelProxy._slot?.left == true) {
        meter?.cancel();
      } else {
        meter?.fail(
          error is _ChannelFailure
              ? error.message
              : 'The native channel was interrupted.',
        );
        if (ModelProxy._slot?.attempt case final attempt?) {
          attempt.failedStatus ??= error is _ChannelFailure
              ? error.status
              : error is TimeoutException
              ? 408
              : 502;
        }
      }
      rethrow;
    } finally {
      if (meter != null) {
        final result = meter.finish(
          ModelProxy._slot?.attempt?.failedStatus ?? response.statusCode,
        );
        if (result != null) ledger!.record(result);
        ledger!.end(meter);
      }
    }
  }

  void _measureOmp(UsageMeter meter, ProviderProtocol kind, String line) {
    meter.events('$line\n\n');
    if (kind == ProviderProtocol.anthropic) return;
    if (kind == ProviderProtocol.openaiResponses) {
      _measureResponse(meter, line);
      return;
    }
    meter.upstreamLine(line);
    if (!line.contains('"usage"') && !line.contains('"usageMetadata"')) return;
    final data = JsonValue.parse(line.substring(5).trim());
    if (kind == ProviderProtocol.openaiChat && data.get('usage').value is Map) {
      final (input, output, read, write) = extractOpenAIUsage(
        data.get('usage'),
      );
      meter.message({
        'model': data.get('model').value,
        'usage': {
          'input_tokens': input,
          'output_tokens': output,
          'cache_read_input_tokens': read,
          'cache_creation_input_tokens': write,
        },
      });
    } else if ((kind, data.get('usageMetadata').value) case (
      ProviderProtocol.gemini,
      final Map usage,
    )) {
      int count(String key) => usage[key] is int ? usage[key] as int : 0;
      final read = count('cachedContentTokenCount');
      meter.message({
        'model': data.get('modelVersion').value,
        'usage': {
          'input_tokens': max(0, count('promptTokenCount') - read),
          'output_tokens':
              count('candidatesTokenCount') + count('thoughtsTokenCount'),
          'cache_read_input_tokens': read,
        },
      });
    }
  }
}

bool _validWireBody(ProviderProtocol protocol, Map<String, Object?> body) {
  if (body.containsKey('previous_response_id') ||
      body.containsKey('conversation') ||
      body.containsKey('cachedContent') ||
      body.containsKey('cached_content') ||
      body['background'] == true) {
    return false;
  }
  return switch (protocol) {
    ProviderProtocol.openaiChat ||
    ProviderProtocol.anthropic => body['messages'] is List,
    ProviderProtocol.openaiResponses =>
      body['input'] is List || body['input'] is String,
    ProviderProtocol.gemini => body['contents'] is List,
    _ => false,
  };
}

Map<String, Object?> _applyOmpRules(
  ChannelScope scope,
  Map<String, Object?> original,
  ModelChannel channel,
  String? role,
) {
  final protocol = channel.protocol;
  if (protocol == ProviderProtocol.anthropic ||
      protocol == ProviderProtocol.openaiResponses) {
    return scope.body(
      original,
      channel,
      responses: protocol == ProviderProtocol.openaiResponses,
      roleInstructions: role,
    );
  }
  final template = scope.instructionsFor(channel, roleInstructions: role);
  if (protocol == ProviderProtocol.openaiChat) {
    original['model'] = channel.model.id;
    if (template.isEmpty) return original;
    final messages = original['messages'] as List;
    final first = messages.firstOrNull;
    if (first is Map && const {'system', 'developer'}.contains(first['role'])) {
      final existing = first['content'];
      if (existing is String) {
        if (!existing.contains(template)) {
          first['content'] = existing.isEmpty
              ? template
              : '$existing\n\n$template';
        }
      } else if (existing is List) {
        if (!existing.any((b) => b is Map && b['text'] == template)) {
          existing.add({'type': 'text', 'text': template});
        }
      } else {
        throw const _ChannelFailure(
          400,
          'Unrecognized Chat Completions instructions.',
        );
      }
    } else {
      messages.insert(0, {'role': 'system', 'content': template});
    }
    return original;
  }
  original.remove('model');
  if (template.isEmpty) return original;
  final field = original.containsKey('system_instruction')
      ? 'system_instruction'
      : 'systemInstruction';
  final system = original[field] ??= <String, Object?>{};
  if (system is! Map) {
    throw const _ChannelFailure(400, 'Unrecognized Gemini instructions.');
  }
  final parts = system['parts'] ??= <Object?>[];
  if (parts is! List) {
    throw const _ChannelFailure(400, 'Unrecognized Gemini parts.');
  }
  if (!parts.any((p) => p is Map && p['text'] == template)) {
    parts.add({'text': template});
  }
  return original;
}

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
    if (_isDeepChat && kind == _Protection.text) {
      // Multiple trusted providers can have contributed different turns.
      // An unrecognized block must never borrow the latest turn's issuer.
      for (final message in _maps(body['messages'])) {
        if (message['role'] != 'assistant' || !_chatState(message)) continue;
        final value = _plainChatState(message);
        final stamps = value == null ? null : grant.origins[_block(value)];
        if (stamps == null || stamps.isEmpty) {
          _missing = true;
        } else {
          _required.addAll(stamps);
        }
      }
    } else if (bound && saved != null) {
      _required.add(saved!);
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
    final key = _block(_text.toString());
    final previous = grant.origins[key];
    if (previous == null) {
      _save(key, [candidate]);
    } else if (previous.isNotEmpty && !previous.contains(candidate)) {
      // Identical output can occur on more than one route. Retain all
      // issuers or fail closed when provenance cannot be bounded.
      _save(key, previous.length < 16 ? [...previous, candidate] : []);
    }
  }

  void observe(String line, String candidate) {
    // Persist no model data, tool input, account identifier, or rule here.
    // Some SDKs split the signature from the reasoning block itself.
    if (!line.contains('thinking') &&
        !line.contains('signature') &&
        !line.contains('reasoning') &&
        !line.contains('thought') &&
        !line.contains('encrypted_content') &&
        !line.contains('compaction')) {
      return;
    }
    final event = JsonValue.parse(line.substring(5).trim()).value;
    if (event is! Map) return;
    final delta = event['delta'];
    final start = event['content_block'];
    final item = event['item'];
    final witnessed = switch (grant.protocol) {
      ProviderProtocol.anthropic =>
        (start is Map &&
                const {
                  'thinking',
                  'redacted_thinking',
                }.contains(start['type'])) ||
            (delta is Map &&
                const {
                  'thinking_delta',
                  'signature_delta',
                }.contains(delta['type'])),
      ProviderProtocol.openaiChat => _maps(event['choices']).any(
        (entry) =>
            [entry['delta'], entry['message']].whereType<Map>().any(_chatState),
      ),
      ProviderProtocol.openaiResponses =>
        (item is Map && _responseState(item)) ||
            _maps(
              event['response'] is Map
                  ? (event['response'] as Map)['output']
                  : null,
            ).any(_responseState),
      ProviderProtocol.gemini => _maps(event['candidates']).any(
        (entry) =>
            entry['content'] is Map &&
            _maps((entry['content'] as Map)['parts']).any(_geminiState),
      ),
      _ => false,
    };
    if (!witnessed) return;
    if (saved != candidate && !summary) _save(slot, [candidate]);
    if (_isDeepChat && !summary && !_tooLong) {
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
  static bool _chatState(Map m) => const [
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
