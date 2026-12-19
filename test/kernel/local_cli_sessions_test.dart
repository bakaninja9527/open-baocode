import 'dart:async';

import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/local_cli_sessions.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client implements ClaudeCodeTransport {
  final done = Completer<void>();
  int calls = 0;

  @override
  Stream<Map<String, Object?>> get messages => const Stream.empty();
  @override
  Future<void> get exited => done.future;
  @override
  void write(Map<String, Object?> message) {}
  @override
  void close() {
    calls++;
    if (!done.isCompleted) done.complete();
  }
}

void main() {
  test(
    'quit closes only live clients, waits for startup and refuses more',
    () async {
      final group = LocalCliSessions();
      final a = _Client(), b = _Client(), c = _Client();
      await group.start(() async => a);
      a.close();
      await group.start(() async => b);
      final opening = Completer<ClaudeCodeTransport>();
      final start = expectLater(
        group.start(() => opening.future),
        throwsStateError,
      );
      var complete = false;
      final quit = group.stopAll()..then((_) => complete = true);
      await b.exited;
      expect(complete, isFalse);
      expect(group.stopAll(), same(quit));
      var launched = false;
      await expectLater(
        group.start(() async {
          launched = true;
          return _Client();
        }),
        throwsStateError,
      );
      expect(launched, isFalse);
      opening.complete(c);
      await Future.wait([quit, start]);
      expect(a.calls, 1);
      expect(b.calls, 1);
      expect(c.calls, 1);
    },
  );

  test('quit rechecks retired clients after newer ones have drained', () async {
    final group = LocalCliSessions();
    var firstReappeared = false;
    var checks = 0;
    group.retire(
      Future.value(),
      recheck: () async {
        checks++;
        expect(firstReappeared, isTrue);
        firstReappeared = false;
      },
    );
    final next = await group.start(() async => _Client());
    final draining = Completer<void>();
    group.retire(draining.future);
    final stopping = group.stopAll();
    await next.exited;
    expect(checks, 0);
    firstReappeared = true;
    draining.complete();
    await stopping;
    await group.flush();
    expect(firstReappeared, isFalse);
    expect(checks, 1);
  });

  test(
    'a recheck expires once during normal use and does not close a peer',
    () async {
      final group = LocalCliSessions(recheckAfter: Duration.zero);
      final peer = _Client();
      await group.start(() async => peer);
      var checks = 0;
      final verified = Completer<void>();
      group.retire(
        Future.value(),
        recheck: () async {
          checks++;
          verified.complete();
        },
      );
      await verified.future;
      expect(peer.calls, 0);
      await group.stopAll();
      expect(checks, 1);
      expect(peer.calls, 1);
    },
  );

  test(
    'late cleanup can overlap a fresh window and still drains before quit',
    () async {
      final group = LocalCliSessions();
      final first = Completer<void>(), second = Completer<void>();
      group.retire(first.future);
      await expectLater(
        group.start(() async => throw StateError('bad CLI')),
        throwsStateError,
      );
      final active = _Client();
      expect(await group.start(() async => active), same(active));
      var stopped = false;
      final quit = group.stopAll()..then((_) => stopped = true);
      await active.exited;
      group.retire(second.future);
      first.complete();
      await Future<void>.delayed(Duration.zero);
      expect(stopped, isFalse);
      second.complete();
      await quit;
      expect(stopped, isTrue);
    },
  );
}
