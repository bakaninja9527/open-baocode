import 'dart:async';

import 'claude_code/claude_code_transport.dart';

/// Only local clients created by this desktop are members. Closing a window
/// still closes just its own transport. Application quit also waits for
/// clients whose launches are in flight and for deferred profile cleanup.
final class LocalCliSessions {
  static final desktop = LocalCliSessions();

  final _starting = <Completer<void>>{};
  final _live = Set<ClaudeCodeTransport>.identity();
  final _cleanup = <Future<void>>{};
  bool _closed = false;
  Future<void>? _stopping;

  Future<ClaudeCodeTransport> start(
    Future<ClaudeCodeTransport> Function() open,
  ) async {
    if (_closed) throw StateError('Desktop is shutting down.');
    final pending = Completer<void>();
    _starting.add(pending);
    try {
      final client = await open();
      if (_closed) {
        client.close();
        await client.exited;
        throw StateError('Desktop is shutting down.');
      }
      _live.add(client);
      unawaited(
        client.exited.then<void>(
          (_) => _live.remove(client),
          onError: (Object _) => _live.remove(client),
        ),
      );
      return client;
    } finally {
      _starting.remove(pending);
      pending.complete();
    }
  }

  /// An old profile can drain without delaying the next conversation.
  void retire(Future<void> cleanup) {
    _cleanup.add(cleanup);
    unawaited(
      cleanup.then<void>(
        (_) => _cleanup.remove(cleanup),
        onError: (Object _) => _cleanup.remove(cleanup),
      ),
    );
  }

  Future<void> flush() async {
    while (_cleanup.isNotEmpty) {
      await Future.wait(_cleanup.toList());
    }
  }

  Future<void> stopAll() {
    if (_closed) return _stopping ?? Future.value();
    _closed = true;
    return _stopping = Future<void>.microtask(_stop).whenComplete(() {
      _stopping = null;
    });
  }

  Future<void> _stop() async {
    final active = _live.toList();
    for (final client in active) {
      client.close();
    }
    // An unresponsive vendor process must not hold the desktop open.
    await Future.wait<void>([
      for (final launch in _starting) launch.future,
      for (final client in active) client.exited,
    ]).timeout(const Duration(seconds: 6), onTimeout: () => []);
    // Cold OMP helpers can still be starting after their RPC parent
    // exits. Retirements overlap and have their own shorter deadlines.
    await flush().timeout(const Duration(seconds: 9), onTimeout: () {});
  }
}
