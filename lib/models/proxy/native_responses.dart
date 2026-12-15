part of 'model_proxy.dart';

/// Codex speaks Responses directly. Preserve its items and SSE events so
/// app-server, including its compactor and tool loop, owns the conversation.
extension NativeResponses on ModelProxy {
  Future<NativeCodexEndpoint> openCodexEndpoint(
    NativeCodexTarget target,
    String session,
  ) async {
    final proxy = await endpoint(target.providerId);
    final local = ModelProxy._newToken();
    _native[local] = (target: target, session: session);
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
    final (:target, :session) = lease;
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
    final found = _provider(target.providerId);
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
        );
        if (stream == null) return;
        lines = stream;
      } else {
        final url = UpstreamUrls.conversation(provider);
        if (url == null) {
          return await ModelProxy._fail(response, 400, 'Invalid Responses endpoint');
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
        req.add((await ModelProxy._encodeJson(body)).$2);
        ModelProxy._dropWithClient(response, req);
        final upstream = await req.close();
        meter?.answered();
        if (upstream.statusCode >= 400) {
          final detail = await utf8.decodeStream(upstream);
          final message = upstreamErrorMessage(upstream.statusCode, detail);
          meter?.fail(message);
          _onError?.call(provider.id, message);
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
      }
      rethrow;
    } finally {
      if (meter != null) {
        final call = meter.finish(response.statusCode);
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
