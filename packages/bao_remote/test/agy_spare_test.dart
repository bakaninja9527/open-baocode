import 'dart:async';
import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:test/test.dart';

class _Process implements AcpProcessTransport {
  _Process({this.hold});
  final String? hold;
  final methods = <String>[];
  final _events = StreamController<Map<String, Object?>>.broadcast();
  final _exit = Completer<AcpExit>();
  final waiting = Completer<void>();
  int? pending;
  @override
  bool get ended => _exit.isCompleted;
  @override
  int get pid => -1;
  @override
  Stream<Map<String, Object?>> get messages => _events.stream;
  @override
  Future<AcpExit> get exited => _exit.future;
  @override
  void write(Map<String, Object?> message) {
    final method = message['method'] as String;
    methods.add(method);
    pending = message['id'] as int;
    if (method == hold) {
      waiting.complete();
    } else {
      reply();
    }
  }

  void reply() => _events.add({'jsonrpc': '2.0', 'id': pending, 'result': {}});
  @override
  void close() {
    if (ended) return;
    _exit.complete(const AcpExit(0));
    if (hold == null || pending == null) unawaited(_events.close());
  }

  Future<void> dispose() async {
    close();
    await _events.close();
  }
}

void main() {
  late AgySpare<_Process> spare;
  late String home;
  setUp(() {
    final scratch = Directory.systemTemp.createTempSync('acp profile ');
    home = scratch.path;
    addTearDown(() => scratch.deleteSync(recursive: true));
    spare = AgySpare();
    addTearDown(spare.drop);
  });

  _Process spawn({String? hold}) {
    final process = _Process(hold: hold);
    addTearDown(process.dispose);
    return process;
  }

  Future<void> warm(_Process process, {String? root}) => spare.warm(
    root ?? home,
    version: () async => 'test',
    launch: (_) async => process,
    timeout: const Duration(seconds: 1),
  );

  for (final held in ['initialize', 'session/list']) {
    test(
      'discard $held from an old account even when its reply races a fresh warmup',
      () async {
        final old = spawn(hold: held);
        final active = warm(old);
        await old.waiting.future;
        final unused = spawn();
        await warm(unused);
        expect(unused.methods, isEmpty);
        spare.drop();
        expect(old.ended, isTrue);
        final current = spawn();
        await warm(current);
        old.reply();
        await active;
        expect(old.methods.last, held);
        expect(current.methods, ['initialize', 'session/list']);
        expect(spare.take(home), same(current));
        expect(spare.take(home), isNull);
        spare.drop();
        expect(
          current.ended,
          isFalse,
          reason: 'An active conversation owns it now.',
        );
      },
    );
  }

  test('do not launch a stale account after a slow version check', () async {
    final version = Completer<String?>();
    var launched = false;
    final warmup = spare.warm(
      home,
      version: () => version.future,
      launch: (_) async {
        launched = true;
        return spawn();
      },
      timeout: const Duration(seconds: 1),
    );
    spare.drop();
    version.complete('test');
    await warmup;
    expect(launched, isFalse);
  });

  test(
    'a process arriving after logout is closed before any ACP calls',
    () async {
      final opening = Completer<void>();
      final which = Completer<_Process>();
      final boot = spare.warm(
        home,
        version: () async => '1',
        launch: (_) {
          opening.complete();
          return which.future;
        },
        timeout: const Duration(seconds: 1),
      );
      await opening.future;
      spare.drop();
      final old = spawn();
      which.complete(old);
      await boot;
      expect(old.ended, isTrue);
      expect(old.methods, isEmpty);
      expect(spare.take(home), isNull);
    },
  );

  test('only the matching CLI home can take a live spare', () async {
    final old = spawn();
    await warm(old);
    expect(spare.take('$home/other'), isNull);
    expect(old.ended, isTrue);
    final stopped = spawn();
    await warm(stopped);
    stopped.close();
    expect(spare.take(home), isNull);
    final idle = spawn();
    await warm(idle);
    spare.drop();
    expect(idle.ended, isTrue);
  });
}
