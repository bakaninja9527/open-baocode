import 'dart:convert';
import 'dart:io';

import 'package:bao_shared/conversation.dart';
import 'package:bao_shared/encoding.dart';
import 'package:bao_shared/system.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('shared 会话 '));
  tearDown(() => dir.delete(recursive: true));

  test(
    'old jsonl history stays on its active branch and resumes incrementally',
    () async {
      final path = p.join(dir.path, 'old.jsonl');
      final file = File(path);
      final history = [
        for (final (id, parent, role, text) in [
          ('a', null, 'user', '最初的需求'),
          ('b', 'a', 'assistant', 'discarded branch'),
          ('c', 'a', 'assistant', '保留的修改'),
        ])
          jsonEncode({
            'uuid': id,
            'parentUuid': parent,
            'type': role,
            'sessionId': 'old',
            'isSidechain': false,
            'message': {'role': role, 'content': text},
          }),
      ].join('\r\n');
      await file.writeAsString('$history\r\n');
      final old = await SessionStore.resumeAsync(
        sessionId: 'old',
        cwd: dir.path,
        file: path,
      );
      expect(old.leaf, 'c');
      expect(old.chain.map((m) => m['uuid']), ['a', 'c']);
      expect(handoffReminder(old.chain, syncedUuid: 'c'), isNull);
      final unseen = handoffReminder(old.chain, syncedUuid: 'a')!;
      expect(unseen, contains('保留的修改'));
      expect(unseen, isNot(contains('discarded branch')));
      expect(unseen, isNot(contains('最初的需求')));
      expect(await file.readAsString(), '$history\r\n');
      final next = old.append({
        'type': 'user',
        'message': {'role': 'user', 'content': '继续'},
      });
      final restored = SessionStore.resume(
        sessionId: 'old',
        cwd: dir.path,
        file: path,
      );
      expect(restored.leaf, next['uuid']);
      expect(restored.chain.last['parentUuid'], 'c');
      expect(handoffReminder(restored.chain, syncedUuid: 'c'), contains('继续'));
    },
  );

  test('Windows legacy Chinese encodings preserve CRLF and a missing final newline', () {
    const samples = {
      'gbk': '简体中文\r\n第二行',
      'gb18030': '中文😀\r\n扩展',
      'cp950': '檔案\r\n繁體中文',
    };
    for (final entry in samples.entries) {
      final raw = TextEncodings.encode(entry.value, entry.key);
      expect(TextEncodings.decode(raw, entry.key), entry.value);
      expect(
        TextEncodings.encode(TextEncodings.decode(raw, entry.key), entry.key),
        raw,
      );
    }
    expect(TextEncodings.encode('中文', 'gbk'), [0xd6, 0xd0, 0xce, 0xc4]);
    expect(TextEncodings.encode('中文', 'big5'), [0xa4, 0xa4, 0xa4, 0xe5]);
    expect(windowsDrivePath('/cygdrive/d/工作 目錄'), 'D:/工作 目錄');
    expect(windowsDrivePath('/home/user'), '/home/user');
  });

  test(
    'headless index without rg does not cross roots or return Git internals',
    () async {
      final file = File(p.join(dir.path, '项目 1.dart'));
      await file.writeAsString('void main() {}');
      await Directory(p.join(dir.path, '.git')).create();
      await File(p.join(dir.path, '.git', 'config')).writeAsString('local');
      final index = FileIndex(const {});
      expect(await index.list(dir.path, ignored: true), [file.path]);
    },
  );
}
