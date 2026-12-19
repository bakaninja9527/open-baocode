import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/omp/omp_history.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;
  late DataDirectory previous;
  final active = <OmpHistory>[];
  setUp(() {
    previous = DataDirectory.current;
    dir = Directory.systemTemp.createTempSync('omp 独立 session ');
    DataDirectory.current = DataDirectory(p.join(dir.path, 'app'));
  });
  tearDown(() {
    for (final lease in active) {
      lease.release();
    }
    active.clear();
    DataDirectory.current = previous;
    dir.deleteSync(recursive: true);
  });
  Future<OmpHistory> acquire({
    String id = 'A',
    String? leaf,
    String? agent,
    String? cwd,
    bool restricted = false,
    String model = 'M',
    List<String> roles = const [],
  }) async {
    final value = await OmpHistory.acquire(
      sessionId: id,
      cwd: cwd ?? dir.path,
      leaf: leaf,
      delegation: agent,
      restricted: restricted,
      model: model,
      roles: roles,
      wait: const Duration(milliseconds: 20),
    );
    active.add(value);
    return value;
  }

  Map<String, Object?> state(OmpHistory history) => {
    'sessionId': history.id,
    'sessionFile': p.join(history.directory.path, '2026_${history.id}.jsonl'),
    'messageCount': history.resumed ? 2 : 0,
    'queuedMessageCount': 0,
  };
  void settle(OmpHistory value, String leaf) {
    value.confirm(state(value));
    File(state(value)['sessionFile'] as String)
        .writeAsStringSync('{"type":"session","id":"${value.id}"}\n');
    value.checkpoint(leaf);
  }

  test('resume requires the same desktop leaf, role, directory, privacy and logical model', () async {
    final a = await acquire();
    settle(a, 'after');
    a.release();
    final restored = await acquire(leaf: 'after');
    expect(restored.resumed, isTrue);
    expect(restored.resumeFile, state(a)['sessionFile']);
    restored.confirm(state(restored));
    restored.release();
    final elsewhere = Directory(p.join(dir.path, 'other'))..createSync();
    for (final launch in [
      () => acquire(leaf: 'before'),
      () => acquire(leaf: 'interrupted'),
      () => acquire(leaf: 'after', agent: 'worker'),
      () => acquire(leaf: 'after', restricted: true),
      () => acquire(leaf: 'after', cwd: elsewhere.path),
      () => acquire(leaf: 'after', model: 'B'),
      () => acquire(leaf: 'after', id: 'B'),
    ]) {
      final fresh = await launch();
      expect(fresh.id, isNot(a.id));
      expect(fresh.resumed, isFalse);
      fresh.release();
    }
  });
  test('a concurrent writer cannot open a live transcript, and deleting A preserves B', () async {
    final a = await acquire();
    final b = await acquire(id: 'B');
    settle(a, 'l');
    settle(b, 'l');
    expect(a.directory.path, isNot(b.directory.path));
    await expectLater(acquire(), throwsStateError);
    final waiting = acquire(leaf: 'l');
    a.release();
    final next = await waiting;
    expect(next.id, a.id);
    next.release();
    await OmpHistory.forget('A');
    expect(a.directory.existsSync(), isFalse);
    expect(b.directory.existsSync(), isTrue);
  });
  test('wrong or queued native state is refused, and a broken marker never selects a different file', () async {
    final a = await acquire();
    for (final bad in [
      {'sessionId': 'wrong'},
      {'queuedMessageCount': 1},
      {'messageCount': 3},
      {'sessionFile': p.join(dir.path, '${a.id}.jsonl')},
    ]) {
      expect(() => a.confirm({...state(a), ...bad}), throwsStateError);
    }
    settle(a, 'x');
    a.release();
    final marker = File(p.join(a.directory.parent.path, 'checkpoint.json'));
    final data = jsonDecode(marker.readAsStringSync()) as Map;
    expect(data.keys.toSet(), {
      'version',
      'binding',
      'leaf',
      'file',
      'native',
      'size',
    });
    data['file'] = '../../${a.id}.jsonl';
    marker.writeAsStringSync(jsonEncode(data));
    expect((await acquire(leaf: 'x')).resumed, isFalse);
  });
  test(
    'lost or truncated native history falls back to a new explicit id',
    () async {
      final a = await acquire();
      settle(a, 'x');
      a.release();
      File(state(a)['sessionFile'] as String).writeAsStringSync('');
      final next = await acquire(leaf: 'x');
      expect(next.resumed, isFalse);
      expect(next.id, isNot(a.id));
    },
  );

  test('an unfinished native turn cannot come back when the desktop rewinds to the exact same user message', () async {
    final a = await acquire();
    settle(a, 'last');
    a.release();
    final b = await acquire(leaf: 'last');
    expect(b.resumed, isTrue);
    b.confirm(state(b));
    b.beginTurn();
    b.release();
    final c = await acquire(leaf: 'last');
    expect(c.resumed, isFalse);
    expect(c.id, isNot(a.id));
    expect(File(state(b)['sessionFile'] as String).existsSync(), isTrue);
  });
  test('role aliases must still represent the same logical models and truncated native data is never silently resumed', () async {
    const roles = ['sdk', 'task=worker-model'];
    final a = await acquire(roles: roles);
    settle(a, 'old');
    a.release();
    final incompatible = await acquire(
      leaf: 'old',
      roles: ['sdk', 'task=other'],
    );
    expect(incompatible.resumed, isFalse);
    incompatible.release();
    final compatible = await acquire(leaf: 'old', roles: roles);
    expect(compatible.resumed, isTrue);
    final file = File(compatible.resumeFile!);
    compatible.release();
    file.writeAsStringSync('{}\n');
    final partial = await acquire(leaf: 'old', roles: roles);
    expect(partial.resumed, isFalse);
    expect(partial.id, isNot(a.id));
  });

  test('normal native exit metadata is safe, an extra command or incomplete line is not', () async {
    final a = await acquire();
    settle(a, 'leaf');
    a.release();
    final file = File(state(a)['sessionFile'] as String);
    file.writeAsStringSync(
      '{"type":"custom","customType":"session_exit","id":"done"}\n',
      mode: FileMode.append,
    );
    final b = await acquire(leaf: 'leaf');
    expect(b.resumed, isTrue);
    b.release();
    final good = file.readAsStringSync();
    file.writeAsStringSync(
      '{"type":"custom","customType":"session_exit"}',
      mode: FileMode.append,
    );
    final partial = await acquire(leaf: 'leaf');
    expect(partial.resumed, isFalse);
    partial.release();
    file.writeAsStringSync(good);
    file.writeAsStringSync(
      '{"type":"message","id":"unconfirmed"}\n',
      mode: FileMode.append,
    );
    final c = await acquire(leaf: 'leaf');
    expect(c.resumed, isFalse);
    expect(c.id, isNot(a.id));
  });
}
