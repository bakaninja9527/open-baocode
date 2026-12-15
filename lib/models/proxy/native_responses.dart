part of 'model_proxy.dart';

/// Codex speaks Responses directly. Preserve its items and SSE events so
/// app-server, including its compactor and tool loop, owns the conversation.
extension NativeResponses on ModelProxy {
  Future<NativeCodexEndpoint> openCodexEndpoint(
    NativeCodexTarget target,
    String session, {
    ChannelScope? scope,
  }) async {
    final proxy = await endpoint(target.providerId);
    final local = ModelProxy._newToken();
    if (scope?.closed == true) {
      throw StateError('This conversation was closed.');
    }
    _native[local] = (target: target, session: session, scope: scope);
    scope?.onClose(() => _native.remove(local));
    return (
      baseUrl: '${proxy.baseUrl}/v1',
      token: local,
      close: () => _native.remove(local),
    );
  }

  Future<void> _nativeResponses(HttpRequest request) async {
    final response = request.response;
    final auth = request.headers.value(HttpHeaders.authorizationHeader);
    final id = auth != null && auth.startsWith('Bearer ')
        ? auth.substring(7)
        : '';
    final lease = _native[id];
    if (lease == null) {
      return ModelProxy._fail(response, 401, 'Inactive Codex connection');
    }
    final (:target, :session, :scope) = lease;
    final path = request.uri.pathSegments;
    if (request.method != 'POST' ||
        path.length != 4 ||
        path[0] != 'p' ||
        path[1] != target.providerId ||
        path[2] != 'v1') {
      return ModelProxy._fail(response, 403, 'Unexpected Codex endpoint');
    }
    final (text, requestBody) = await ModelProxy._readJson(request);
    if (_native[id] != lease ||
        requestBody is! Map<String, Object?> ||
        requestBody['model'] != target.modelId ||
        requestBody['stream'] != true) {
      return ModelProxy._fail(
        response,
        400,
        'Unexpected Codex model or stream',
      );
    }
    if (scope == null) {
      return _nativeAttempt(response, target, session, text, requestBody);
    }
    return _dispatch(
      scope,
      modelRef(target.providerId, target.modelId),
      response,
      (channel) async {
        if (_native[id] != lease) throw const _ClientGone();
        final outgoing = scope.body(
          jsonDecode(text) as Map<String, Object?>,
          channel,
          responses: true,
        );
        if (channel.provider.id != target.providerId) {
          // Encrypted reasoning and server-side response handles are tied
          // to the original service. Never replay them to a different account.
          stripReasoningItems(outgoing);
          outgoing.remove('previous_response_id');
        }
        await _nativeAttempt(
          response,
          (
            providerId: channel.provider.id,
            modelId: channel.model.id,
            effort: target.effort,
            fast: target.fast,
          ),
          session,
          text,
          outgoing,
          channel: channel,
        );
      },
      native: true,
    );
  }

  Future<void> _nativeAttempt(
    HttpResponse response,
    NativeCodexTarget target,
    String session,
    String text,
    Map<String, Object?> requestBody, {
    ModelChannel? channel,
  }) async {
    final found = channel?.provider ?? _provider(target.providerId);
    if (found == null ||
        !found.enabled ||
        found.model(target.modelId)?.enabled != true) {
      return ModelProxy._fail(
        response,
        404,
        'Codex model is no longer enabled',
      );
    }
    final provider = found.speakingFor(target.modelId);
    if (provider.protocol != ProviderProtocol.openaiResponses &&
        provider.protocol != ProviderProtocol.codex) {
      return ModelProxy._fail(
        response,
        400,
        'Codex requires a Responses endpoint',
      );
    }

    // Custom app-server providers may omit the chosen tier or fall back
    // to a built-in effort. The user's explicit model settings still apply.
    final body = requestBody;
    // app-server can generate a different key after a restart. The
    // authenticated conversation id controls cache and account affinity.
    if (provider.protocol == ProviderProtocol.codex ||
        body.containsKey('prompt_cache_key')) {
      body['prompt_cache_key'] = promptCacheKeyOf(session);
    }
    body.remove('service_tier');
    if (target.fast) body['service_tier'] = 'priority';
    if (target.effort case final effort?) {
      if (effort == 'none') {
        body.remove('reasoning');
      } else if (effort == 'persistent') {
        if (provider.protocol != ProviderProtocol.openaiResponses ||
            !isAstraModel(target.modelId)) {
          return ModelProxy._fail(response, 400, 'Unsupported persistent mode');
        }
        applyResponsesEffort(body, target.modelId, effort);
      } else {
        body['reasoning'] = {
          if (body['reasoning'] case final Map previous) ...previous,
          'effort': effort,
        };
      }
    }
    final ledger = _usage?.call();
    final meter = ledger?.enabled == true
        ? (UsageMeter(
            provider: provider.id,
            providerName: provider.name,
            protocol: provider.protocol.name,
            model: target.modelId,
            effort: target.effort,
            session: session,
            stream: true,
            requestBytes: text.length,
            info: const UsageRequestInfo(requestClass: UsageClass.main),
          )..sentResponses(body))
        : null;
    if (meter != null) ledger!.begin(meter, () => meter.progress);
    try {
      final Stream<String> lines;
      if (provider.protocol == ProviderProtocol.codex) {
        final stream = await _openCodex(
          provider,
          body,
          body,
          response,
          target.modelId,
          session,
          session,
          meter,
          native: true,
        );
        if (stream == null) return;
        lines = stream;
      } else {
        final url = UpstreamUrls.conversation(provider);
        if (url == null) {
          return await ModelProxy._fail(
            response,
            400,
            'Invalid Responses endpoint',
          );
        }
        final client = await _upstream();
        final req = await client.postUrl(url);
        upstreamHeaders(
          provider,
          await _key(provider.id),
        ).forEach(req.headers.set);
        customUpstreamHeaders(
          provider,
          session: session,
          model: target.modelId,
        ).forEach(req.headers.set);
        req.headers
          ..contentType = ContentType.json
          ..set(HttpHeaders.acceptHeader, 'text/event-stream');
        final upstream = await _sendToChannel(
          req,
          (await ModelProxy._encodeJson(body)).$2,
          response,
        );
        meter?.answered();
        if (upstream.statusCode >= 400) {
          final detail = await _failureBody(upstream);
          final message = upstreamErrorMessage(upstream.statusCode, detail);
          meter?.fail(message);
          _onError?.call(provider.id, message);
          _retryableAnswer(upstream.statusCode, detail);
          return await ModelProxy._fail(response, upstream.statusCode, message);
        }
        _onError?.call(provider.id, null);
        lines = ModelProxy._whileClient(upstream)
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter());
      }
      ModelProxy._startEvents(response);
      await for (final line in lines) {
        if (meter != null && line.startsWith('data:')) {
          _measureResponse(meter, line);
        }
        response.writeln(line);
      }
      await response.close();
    } on Object catch (error) {
      if (ModelProxy._slot?.left == true) {
        meter?.cancel();
      } else {
        meter?.fail('$error');
        if (ModelProxy._slot?.attempt case final attempt?) {
          attempt.failedStatus ??= error is TimeoutException ? 408 : 502;
        }
      }
      rethrow;
    } finally {
      if (meter != null) {
        final call = meter.finish(
          ModelProxy._slot?.attempt?.failedStatus ?? response.statusCode,
        );
        if (call != null) ledger!.record(call);
        ledger!.end(meter);
      }
    }
  }

  void _measureResponse(UsageMeter meter, String line) {
    meter.upstreamLine(line);
    if (!line.contains('response.completed') &&
        !line.contains('response.incomplete') &&
        !line.contains('response.failed')) {
      return;
    }
    final event = JsonValue.parse(line.substring(5).trim());
    final answer = event.get('response');
    if (event.get('type').string == 'response.failed') {
      meter.fail(answer.get('error.message').string);
    }
    final (input, output, read, write) = extractResponsesUsage(
      answer.get('usage'),
    );
    meter.message({
      if (answer.get('model').isString) 'model': answer.get('model').string,
      'usage': {
        'input_tokens': input,
        'output_tokens': output,
        'cache_read_input_tokens': read,
        'cache_creation_input_tokens': write,
      },
    });
  }
}
