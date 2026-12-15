import 'dart:async';

import 'claude_code/claude_code_transport.dart';

/// Only local clients created by this desktop are members. Closing a window
/// still closes just its own transport. Application quit also waits for
/// clients whose launches are in flight and for deferred profile cleanup.
final class LocalCliSessions {
  LocalCliSessions({this.recheckAfter = const Duration(seconds: 45)});

  static final desktop = LocalCliSessions();
  final Duration recheckAfter;

  final _starting = <Completer<void>>{};
  final _live = Set<ClaudeCodeTransport>.identity();
  final _cleanup = <Future<void>>{};
  final _rechecks = <Timer, Future<void> Function()>{};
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
  /// A detached worker can finish booting after its original profile has
  /// been reclaimed. Recheck only that launch, once, on expiry or at quit.
  void retire(Future<void> cleanup, {Future<void> Function()? recheck}) {
    if (recheck != null) {
      late final Timer timer;
      timer = Timer(recheckAfter, () {
        final check = _rechecks.remove(timer);
        if (check != null) retire(Future.sync(check));
      });
      _rechecks[timer] = recheck;
    }
    _cleanup.add(cleanup);
    unawaited(
      cleanup.then<void>(
        (_) => _cleanup.remove(cleanup),
        onError: (Object _) => _cleanup.remove(cleanup),
      ),
    );
  }

  Future<void> flush() async {
    while (_cleanup.isNotEmpty || _rechecks.isNotEmpty) {
      if (_cleanup.isNotEmpty) {
        await Future.wait(_cleanup.toList());
        continue;
      }
      final checks = _rechecks.entries.toList();
      _rechecks.clear();
      for (final entry in checks) {
        entry.key.cancel();
        retire(Future.sync(entry.value));
      }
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
    await flush().timeout(const Duration(seconds: 13), onTimeout: () {});
  }
}
