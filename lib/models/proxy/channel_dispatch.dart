part of 'model_proxy.dart';

class _ChannelFailure implements Exception {
  const _ChannelFailure(this.status, this.message, {this.retryable = false});
  final bool retryable;
  final int status;
  final String message;
  @override
  String toString() => message;
}

bool _temporary(int status, String reason) {
  if (status == 408 ||
      status == 429 ||
      status == 402 ||
      (status >= 500 && status <= 599)) {
    return true;
  }
  if (status != 400 && status != 403 && status != 409) return false;
  return RegExp(
    r'insufficient[ _-](?:quota|balance|credits?)|credit[ _-]balance[ _-](?:is[ _-])?too[ _-]low|quota[ _-](?:exceeded|exhausted)|out of (?:quota|credits?)|resource[ _-]exhausted|rate[ _-]limit[ _-](?:exceeded|error)|usage_limit_reached|余额不足|额度(?:已)?用尽',
    caseSensitive: false,
  ).hasMatch(reason);
}

class _ChannelAttempt {
  _ChannelAttempt(
    this.scope,
    this.ref,
    this.channel,
    this.native,
    this.background,
    this.continuation,
  );
  final ChannelScope scope;
  final String ref;
  final ModelChannel channel;
  final bool native;
  final bool background;
  final _Continuation? continuation;
  bool committed = false;
  int? failedStatus;
  Duration? retryAfter;
  Stream<List<int>>? pending;

  bool get valid =>
      (continuation?.matches(channel) ?? true) &&
      scope
          .candidates(ref, responsesOnly: native)
          .any(
            (other) =>
                other.ref == channel.ref &&
                other.preset == channel.preset &&
                other.provider.launchFingerprint ==
                    channel.provider.launchFingerprint,
          );

  void accept() {
    if (committed) return;
    committed = true;
    if (!background && scope.isMain(ref) && !scope.closed) {
      scope.onSelected?.call(channel);
    }
  }

  Never fail(int status, String reason, {bool retryable = false}) {
    failedStatus = status;
    throw _ChannelFailure(status, reason, retryable: retryable);
  }

  // Some Chat endpoints send the assistant role and an empty content
  // field before reporting quota exhaustion. An unfamiliar field, tool
  // call, usage record or even a single reasoning token is a commitment.
  static bool _emptyChatOpening(Object? choices) =>
      choices is List &&
      choices.isNotEmpty &&
      choices.every((choice) {
        if (choice is! Map ||
            choice['finish_reason'] != null ||
            choice.keys.any(
              (key) => !const {
                'index',
                'delta',
                'finish_reason',
                'logprobs',
              }.contains(key),
            ) ||
            choice['logprobs'] != null) {
          return false;
        }
        final delta = choice['delta'];
        return delta is Map &&
            delta.entries.every(
              (item) => switch (item.key) {
                'role' => item.value == 'assistant',
                'content' ||
                'reasoning_content' => item.value == '' || item.value == null,
                _ => false,
              },
            );
      });

  /// Wait for a real response before committing downstream headers. A gateway
  /// can answer 200, send keep-alives and then fail before any model output.
  /// Never replay an attempt after output, a tool call or a non-control event.
  Future<void> prepare(HttpClientResponse answer) async {
    if (answer.statusCode >= 300 && answer.statusCode < 400) {
      await answer.listen(null).cancel();
      fail(403, 'Redirect refused for a configured model endpoint.');
    }
    if (answer.statusCode >= 400) {
      final retry = answer.headers.value('retry-after')?.trim();
      if (retry != null) {
        var seconds = int.tryParse(retry);
        if (seconds == null) {
          try {
            seconds = HttpDate.parse(retry)
                .difference(DateTime.now())
                .inSeconds;
          } on HttpException {
            // Invalid Retry-After. Use the default cooldown.
          }
        }
        if (seconds != null) {
          retryAfter = Duration(seconds: seconds.clamp(1, 300));
        }
      }
      return;
    }

    final stream = answer.headers.contentType?.mimeType == 'text/event-stream';
    final input = StreamIterator(ModelProxy._whileClient(answer));
    final chunks = <List<int>>[];
    final watch = Stopwatch()..start();
    var size = 0;
    var partial = '';
    var sse = stream;

    // A few relays wrap quota errors in HTTP 200, omit Content-Type, or
    // split one SSE line (even a UTF-8 code point) across TCP packets.
    bool ready(String text) {
      if (text.isEmpty) return false;
      Object? data;
      try {
        data = jsonDecode(text);
      } on FormatException {
        return true;
      }
      if (data is! Map) return true;
      final type = data['type'];
      if (type == 'ping' ||
          type == 'response.created' ||
          type == 'response.in_progress' ||
          type == 'message_start') {
        return false;
      }
      if (channel.protocol == ProviderProtocol.openaiChat &&
          data['error'] == null &&
          data['usage'] == null &&
          _emptyChatOpening(data['choices'])) {
        return false;
      }
      if (type == 'error' ||
          type == 'response.failed' ||
          data['error'] is Map) {
        if (_temporary(400, text) || text.contains('rate_limit_error')) {
          if (channel.protocol == ProviderProtocol.codex &&
              sse &&
              codexLimitResetOf(data, DateTime.now()) != null) {
            // Let the account scheduler use another account first.
            pending = _replay(input, chunks);
            return true;
          }
          fail(429, 'The channel has reached its usage limit.');
        }
        if (RegExp(
          r'server_error|overloaded_error|temporarily_unavailable|deadline_exceeded',
        ).hasMatch(text)) {
          fail(503, 'The channel is temporarily unavailable.');
        }
      }
      return true;
    }

    String decode(String bytes) =>
        utf8.decode(latin1.encode(bytes), allowMalformed: true);
    try {
      // Bounded preflight only. Once output could have reached a tool,
      // even an interrupted stream belongs to this one attempt.
      while (true) {
        final wait = scope.firstResponseTimeout - watch.elapsed;
        if (wait <= Duration.zero) throw TimeoutException('No upstream output');
        if (!await input.moveNext().timeout(wait)) {
          if (!sse && size > 0 && ready(decode(partial).trim())) break;
          if (sse &&
              partial.startsWith('data:') &&
              ready(decode(partial.substring(5)).trim())) {
            break;
          }
          fail(502, 'The channel closed before sending a response.');
        }
        final chunk = input.current;
        if (chunk.isEmpty) continue;
        chunks.add(chunk);
        size += chunk.length;
        if (size > 65536) break;
        partial += latin1.decode(chunk);
        if (!sse && RegExp(r'^\s*(?:data:|event:|:)').hasMatch(partial)) {
          sse = true;
        }
        if (!sse || !partial.contains('\n')) continue;
        final lines = partial.split('\n');
        partial = lines.removeLast();
        if (lines.any(
          (line) =>
              line.startsWith('data:') &&
              ready(decode(line.substring(5)).trim()),
        )) {
          break;
        }
      }
      if (pending != null) return;
      pending = _replay(input, chunks);
      accept();
    } on Object {
      await input.cancel();
      rethrow;
    }
  }

  static Stream<List<int>> _replay(
    StreamIterator<List<int>> input,
    List<List<int>> chunks,
  ) async* {
    try {
      yield* Stream.fromIterable(chunks);
      while (await input.moveNext()) {
        yield input.current;
      }
    } finally {
      await input.cancel();
    }
  }
}

typedef _ChannelLease = ({
  String provider,
  ChannelScope scope,
  OmpGrant? grant,
});

extension ChannelDispatch on ModelProxy {
  /// Scope the credential to this process, including role overrides. Only the
  /// in-memory proxy knows the policy, so omitting a header cannot remove it.
  Future<ProxyEndpoint> channelEndpoint(String id, ChannelScope scope) async {
    return _lease(id, scope);
  }

  /// Each native role gets a separate capability for the lifetime of this
  /// process. The virtual URL contains neither an upstream nor an account.
  Future<ProxyEndpoint> ompEndpoint(String connection, OmpGrant grant) {
    final scope = grant.scope;
    if (!scope.mainOnly ||
        scope.reviewOnly ||
        scope.candidates(scope.origin).isEmpty ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,80}$').hasMatch(connection)) {
      throw StateError('No authorized channel for this role.');
    }
    return _lease('omp-$connection', scope, grant);
  }

  Future<ProxyEndpoint> _lease(
    String id,
    ChannelScope scope, [
    OmpGrant? grant,
  ]) async {
    final base = await endpoint(id);
    if (scope.closed) throw StateError('This conversation was closed.');
    final key = ModelProxy._newToken();
    _scopes[key] = (provider: id, scope: scope, grant: grant);
    scope.onClose(() => _scopes.remove(key));
    return (baseUrl: base.baseUrl, token: key);
  }

  _ChannelLease? _scopeOf(HttpRequest request) {
    final auth = request.headers.value(HttpHeaders.authorizationHeader);
    final key = auth != null && auth.startsWith('Bearer ')
        ? auth.substring(7).trim()
        : request.headers.value('x-api-key');
    final lease = _scopes[key];
    final path = request.uri.pathSegments;
    if (lease == null ||
        path.length < 2 ||
        lease.provider != path[1] ||
        lease.scope.closed) {
      return null;
    }
    return lease;
  }

  Future<void> _dispatch(
    ChannelScope scope,
    String ref,
    HttpResponse response,
    Future<void> Function(ModelChannel channel) forward, {
    bool native = false,
    bool background = false,
    _Continuation? continuation,
  }) async {
    final slot = ModelProxy._slot!;
    final candidates = scope.candidates(ref, responsesOnly: native);
    final now = DateTime.now();
    final cooldown = _cooldowns[scope] ??= <String, DateTime>{};
    cooldown.removeWhere((key, until) => !now.isBefore(until));
    // A manual selection is allowed to probe a previously limited channel.
    final eligible = [
      for (final c in candidates)
        if ((scope.pin != null || !cooldown.containsKey(c.ref)) &&
            (continuation?.matches(c) ?? true))
          c,
    ];
    var status = 429;
    var message = 'All eligible channels are cooling down. Please retry later.';
    if (candidates.isEmpty) {
      status = 403;
      message = scope.restricted()
          ? 'Restricted mode: no trusted compatible channel. No request was sent.'
          : 'No enabled compatible channel for this selection.';
    }
    for (final channel in eligible) {
      if (slot.left || scope.closed) break;
      final attempt = _ChannelAttempt(
        scope,
        ref,
        channel,
        native,
        background,
        continuation,
      );
      if (!attempt.valid) continue;
      slot.attempt = attempt;
      try {
        await forward(channel);
        if (!background && attempt.committed) cooldown.remove(channel.ref);
        return;
      } on Object catch (error) {
        // A retired session may still have several token-count requests
        // opening sockets. They have no permission to send or retry.
        if (slot.left || (scope.closed && !attempt.committed)) break;
        if (attempt.committed || scope.closed) rethrow;
        if (error is _ChannelFailure) {
          status = error.status;
          message = error.message;
        } else if (error is TimeoutException ||
            error is SocketException ||
            error is HttpException) {
          status = error is TimeoutException ? 408 : 502;
          message = 'The channel did not respond.';
        } else {
          rethrow;
        }
        response.headers.removeAll('x-should-retry');
        if (!(error is _ChannelFailure && error.retryable) &&
            !_temporary(status, message)) {
          break;
        }
        if (!background) {
          cooldown[channel.ref] = DateTime.now().add(
            attempt.retryAfter ?? Duration(seconds: status == 429 ? 30 : 5),
          );
        }
      } finally {
        slot.attempt = null;
        slot.trace = null;
      }
    }
    if (slot.left) {
      await response.close().catchError((_) {});
      return;
    }
    response.headers.set('x-should-retry', 'false');
    if (scope.closed) {
      return ModelProxy._fail(response, 410, 'This session has closed.');
    }
    if (continuation?.bound == true &&
        (message == _ReplayGuard.blocked ||
            candidates.any((c) => !continuation!.matches(c)))) {
      return ModelProxy._fail(response, 409, _ReplayGuard.blocked);
    }
    final detail = scope.restricted() && status != 403
        ? 'Restricted mode: trusted channels unavailable. Please retry later.'
        : message;
    await ModelProxy._fail(response, status, detail);
  }
}

Future<HttpClientResponse> _sendToChannel(
  HttpClientRequest outgoing,
  List<int> bytes,
  HttpResponse downstream,
) async {
  final slot = ModelProxy._slot!;
  final attempt = slot.attempt;
  if (attempt != null) {
    outgoing.followRedirects = false;
    if (slot.left || !attempt.valid) {
      outgoing.abort();
      attempt.fail(403, 'The channel policy changed before sending.');
    }
  }
  outgoing.add(bytes);
  ModelProxy._dropWithClient(downstream, outgoing);
  if (attempt == null) return outgoing.close();
  final answer = await outgoing.close().timeout(
    attempt.scope.firstResponseTimeout,
    onTimeout: () {
      outgoing.abort();
      throw TimeoutException('The channel timed out.');
    },
  );
  await attempt.prepare(answer);
  return answer;
}

/// Bound the error body too. Some relays flush a rate-limit header and
/// never terminate the response, so reading it must remain cancellable.
Future<String> _failureBody(HttpClientResponse answer) async {
  final attempt = ModelProxy._slot?.attempt;
  if (attempt == null) return utf8.decodeStream(answer);
  final bytes = BytesBuilder(copy: false);
  final input = StreamIterator(ModelProxy._whileClient(answer));
  final elapsed = Stopwatch()..start();
  try {
    // A per-chunk timeout alone never expires on a trickling error body.
    while (bytes.length < 65536) {
      final wait = attempt.scope.firstResponseTimeout - elapsed.elapsed;
      if (wait <= Duration.zero) {
        throw TimeoutException('Incomplete error response');
      }
      if (!await input.moveNext().timeout(wait)) break;
      bytes.add(input.current);
    }
  } finally {
    await input.cancel();
  }
  return utf8.decode(bytes.takeBytes(), allowMalformed: true);
}

void _retryableAnswer(int status, Object? body) {
  final attempt = ModelProxy._slot?.attempt;
  if (attempt == null ||
      attempt.committed ||
      status < 400 ||
      !_temporary(status, '$body')) {
    return;
  }
  final message = body is String ? body : jsonEncode(body);
  attempt.fail(status, upstreamErrorMessage(status, message), retryable: true);
}
