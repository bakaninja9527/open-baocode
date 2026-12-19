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
    final choice = ModelProxy._slot?.attempt?.background == false
        ? replay.grant.scope.ompSelection
        : null;
    if (protocol == ProviderProtocol.openaiResponses) {
      body['store'] = false;
      if (!_responsesControls(
        body,
        protocol,
        model,
        choice?.effort,
        choice?.fast ?? false,
      )) {
        throw const _ChannelFailure(400, 'Unsupported persistent mode');
      }
    } else if (protocol == ProviderProtocol.anthropic) {
      _deepSeekControls(body, model, choice?.effort, messages: true);
    } else if (protocol == ProviderProtocol.openaiChat) {
      _deepSeekControls(
        body,
        model,
        choice?.effort ?? body['reasoning_effort']?.toString(),
      );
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
            {
              ...body,
              'model': requestedModel(
                channel.provider,
                channel.model,
                effort: choice?.effort,
                fast: choice?.fast ?? false,
              ),
              'stream': true,
            },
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
