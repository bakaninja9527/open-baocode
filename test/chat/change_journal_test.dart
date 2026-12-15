@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/review/change_review.dart';
import 'package:baocode/chat/review/review_store_io.dart';
import 'package:baocode/kernel/change_origin.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;
  late String root;
  late BlobReviewStore store;
  late ChangeReview review;
  File file(String path) => File(p.join(root, path));
  ChangeReview open(String session, {bool auto = false}) {
    final instance = ChangeReview(
      store,
      root: root,
      realRoot: Directory(root).resolveSymbolicLinksSync(),
      autoKeep: () => auto,
    )..session = session;
    addTearDown(instance.dispose);
    return instance;
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('Open Bao 审查 ');
    addTearDown(() => dir.deleteSync(recursive: true));
    root = (Directory(p.join(dir.path, '项目 A'))..createSync()).path;
    store = BlobReviewStore.open(p.join(dir.path, 'checkpoints'));
    review = open('session');
  });

  Future<void> edit(
    String turn,
    String? text, {
    String path = 'a.txt',
    ChangeReview? owner,
  }) async {
    final r = owner ?? review;
    await r.before(path, turn: turn);
    if (text == null) {
      file(path).deleteSync();
    } else {
      file(path).writeAsStringSync(text);
    }
    await r.after(path, turn: turn);
  }

  test('HEAD, staged, unstaged, own two writes and frozen later changes are distinct', () async {
    String git(List<String> args) {
      final result = Process.runSync(
        'git',
        args,
        workingDirectory: root,
        environment: {
          'GIT_CONFIG_NOSYSTEM': '1',
          'GIT_CONFIG_GLOBAL': p.join(dir.path, 'none'),
        },
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return result.stdout as String;
    }

    git(['init', '-q']);
    file('a.txt').writeAsStringSync('30\n');
    git(['add', 'a.txt']);
    git([
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.invalid',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-qm',
      'fixture',
    ]);
    file('a.txt').writeAsStringSync('45\n');
    git(['add', 'a.txt']);
    file('a.txt').writeAsStringSync('60\n');
    await edit('u1', '75\n');
    await edit('u1', '90\n');
    await review.keepAll();
    final snap = await review.freeze(['u1', 'chat', 'review']);
    expect(snap.turns, ['u1']);
    expect(snap.files.single.sources, hasLength(2));
    expect(
      snap.files.single.diff,
      '--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-60\n+90\n',
    );
    expect(await snap.stale(), isEmpty);
    expect(git(['show', 'HEAD:a.txt']), '30\n');
    expect(git(['show', ':a.txt']), '45\n');
    expect(file('a.txt').readAsStringSync(), '90\n');
    // Only the explicitly selected whole-worktree scope starts at HEAD.
    file('new.txt').writeAsStringSync('unstaged');
    file('.env').writeAsStringSync('private data');
    final index = file(p.join('.git', 'index')).readAsBytesSync();
    final tree = await review.freezeUncommitted();
    expect(tree.warnings, contains('unattributed'));
    expect(
      tree.files.map((f) => f.path),
      unorderedEquals(['a.txt', 'new.txt']),
      reason: jsonEncode(tree.summary()),
    );
    final tracked = tree.files.firstWhere((f) => f.path == 'a.txt');
    expect(tracked.diff, contains('-30\n+90'));
    final one = tree.only({'new.txt'});
    expect(one.files.single.path, 'new.txt');
    expect(one.read(0, 'after')['text'], 'unstaged');
    expect(() => one.read(1, 'after'), throwsA(anything));
    expect(jsonEncode(one.summary()), isNot(contains('a.txt')));
    final scoped = await review.freezeUncommitted(paths: {'a.txt'});
    expect(scoped.files.single.diff, tracked.diff);
    expect(file(p.join('.git', 'index')).readAsBytesSync(), index);
    expect((await review.freeze(['u1'])).files.single.before, '60\n');
    await review.forgetTurns({'u1'});
    file('a.txt').writeAsStringSync('100\n');
    expect(await snap.stale(), ['a.txt']);
    expect(await one.stale(), isEmpty);
    expect(snap.read(0, 'after')['text'], '90\n');
    expect(snap.read(0, 'before')['text'], '60\n');
  });

  test(
    'auto keep, net zero, empty and absent sides survive reopening',
    () async {
      final auto = open('auto', auto: true);
      file('a.txt').writeAsStringSync('user untracked');
      await edit('a', 'test', owner: auto);
      await edit('a', 'user untracked', owner: auto);
      await edit('b', '', path: 'b', owner: auto);
      await edit('c', null, path: 'b', owner: auto);
      expect(auto.changes, isEmpty);
      final r = await ChangeReview.resume(
        store,
        'auto',
        root: root,
        autoKeep: () => true,
      );
      addTearDown(r.dispose);
      final reverted = await r.freeze(['a']);
      expect(reverted.files, isEmpty);
      expect(reverted.warnings, contains('noNetChange'));
      final add = (await r.freeze(['b'])).files.single;
      expect(add.absentBefore, isTrue);
      expect(add.after, '');
      expect(add.kind, 'create');
      final del = (await r.freeze(['c'])).files.single;
      expect(del.before, '');
      expect(del.absentAfter, isTrue);
      expect(del.kind, 'delete');
      expect((await r.freeze(['b', 'c'], latest: false)).files, isEmpty);
    },
  );

  test('deletion and recreation, CRLF and nonterminated lines', () async {
    file('a.txt').writeAsStringSync('hello\r\nold');
    await edit('u', null);
    await edit('u', 'hello\r\nnew');
    final f = (await review.freeze(['u'])).files.single;
    expect(f.kind, 'recreate');
    expect(
      f.diff,
      contains(' hello\r\n-old\n\\ No newline at end of file\n+new\n'),
    );
  });

  test(
    'gaps are separate and stale results cannot overwrite old snapshots',
    () async {
      file('a.txt').writeAsStringSync('before');
      await edit('u1', 'ours');
      file('a.txt').writeAsStringSync('other');
      await edit('u2', 'second');
      final both = await review.freeze(['u1', 'u2'], latest: false);
      expect(both.files, hasLength(2));
      expect(both.files.first.after, 'ours');
      expect(both.files.last.before, 'other');
      expect(both.files.last.gap, isTrue);
      file('a.txt').writeAsStringSync('third');
      await review.after('a.txt', turn: 'u3');
      final missing = (await review.freeze(['u3'])).files.single;
      expect(missing.missing, isTrue);
      expect(missing.absentBefore, isFalse);
      expect(missing.diff, isNull);
      expect((await review.freeze(['u2'])).files.single.after, 'second');
    },
  );

  test('other window and two concurrent hooks are conflicts', () async {
    final second = open('other');
    file('a.txt').writeAsStringSync('original');
    const a = ChangeOrigin('one', tool: 't', agent: 'worker', task: 'async');
    const b = ChangeOrigin('two', tool: 't');
    await Future.wait([
      review.before('a.txt', origin: a),
      second.before('a.txt', origin: b),
    ]);
    file('a.txt').writeAsStringSync('agent B');
    await second.after('a.txt', origin: b);
    await review.look(turn: 'one');
    file('a.txt').writeAsStringSync('agent A');
    await review.after('a.txt', origin: a);
    final f = (await review.freeze(['one', 'new'])).files.single;
    expect(f.conflict, isTrue);
    expect(f.sources.single.task, 'async');
    expect(f.after, 'agent A');
    final old = await second.freeze(['two']);
    expect(old.files.single.conflict, isTrue);
    expect(await old.stale(), ['a.txt']);
  });

  test(
    'a background script and a second window both flag overlapping versions',
    () async {
      final other = open('other');
      file('a.txt').writeAsStringSync('original');
      const script = ChangeOrigin('u1', tool: 'shell', agent: 'A');
      await review.beforeCommand(script, 'python format.py a.txt');
      review.command(script, 'python format.py a.txt', 'background');
      await edit('u2', 'writer B', owner: other);
      file('a.txt').writeAsStringSync('manual correction');
      file('a.txt').writeAsStringSync('formatter A');
      review.command(script.withTask('bg1'), '', 'succeeded');
      final a = (await review.freeze(['u1'])).files.single;
      final b = (await other.freeze(['u2'])).files.single;
      expect(a.conflict, isTrue);
      expect(b.conflict, isTrue);
      expect(a.sources.single.task, 'bg1');
      expect(a.sources.single.agent, 'A');
      expect(a.before, 'original');
      expect(b.after, 'writer B');
      expect(a.after, 'formatter A');
      // The other agent's old content cannot become this one's next baseline.
      await edit('u3', 'verified B', owner: other);
      final later = (await other.freeze(['u3'])).files.single;
      expect(later.before, 'formatter A');
      expect(later.gap, isTrue);
      expect(later.conflict, isFalse);
    },
  );

  test('overlapping shells are uncertain, completed and abandoned ones release paths', () async {
    final other = open('other');
    file('a.txt').writeAsStringSync('original');
    const a = ChangeOrigin('one', tool: 't');
    const b = ChangeOrigin('two', tool: 't');
    await review.beforeCommand(a, 'build.py a.txt');
    await other.beforeCommand(b, 'format a.txt');
    file('a.txt').writeAsStringSync('other');
    other.command(b, '', 'failed');
    final second = (await other.freeze(['two'])).files.single;
    file('a.txt').writeAsStringSync('ours');
    review.command(a, '', 'succeeded');
    final first = (await review.freeze(['one'])).files.single;
    expect(first.conflict, isTrue);
    expect(second.conflict, isTrue);
    expect(second.flags, contains('incomplete'));
    await edit('three', 'next');
    expect((await review.freeze(['three'])).files.single.conflict, isFalse);
    await other.beforeCommand(
      const ChangeOrigin('four', tool: 'run'),
      'format a.txt',
    );
    other.abandon('connection closed');
    await edit('five', 'last');
    expect((await review.freeze(['five'])).files.single.conflict, isFalse);
  });

  test('a file filter cannot silently substitute an older turn for the latest edit', () async {
    await edit('old', 'older request', path: 'a.txt');
    await edit('recent', 'latest request', path: 'b.txt');
    final selected = await review.freeze(
      ['old', 'recent', 'question'],
      paths: {'a.txt'},
    );
    expect(selected.turns, ['recent']);
    expect(selected.files, isEmpty);
    expect(selected.warnings, contains('noEvidence'));
    expect(selected.warnings, isNot(contains('noNetChange')));
    final explicit = await review.freeze(
      ['old'],
      latest: false,
      paths: {'a.txt'},
    );
    expect(explicit.files.single.after, 'older request');
    final multi = await review.freeze(
      ['old', 'recent'],
      latest: false,
      paths: {'a.txt'},
    );
    expect(multi.files.single.after, 'older request');
    expect(multi.turns, ['old']);
  });

  test(
    'an explicit read of the Git tree cannot mark a live writer as conflicting',
    () async {
      final git = Process.runSync('git', [
        'init',
        '-q',
      ], workingDirectory: root);
      expect(git.exitCode, 0);
      file('a.txt').writeAsStringSync('user text');
      const cmd = ChangeOrigin('one', tool: 'run');
      await review.beforeCommand(cmd, 'format a.txt');
      final diff = await open('view-only').freezeUncommitted();
      expect(diff.files.single.after, 'user text');
      expect(diff.files.single.conflict, isFalse);
      file('a.txt').writeAsStringSync('formatted');
      review.command(cmd, '', 'succeeded');
      final after = await review.freeze(['one']);
      expect(after.files.single.conflict, isFalse);
      expect(after.files.single.before, 'user text');
      expect(after.files.single.after, 'formatted');
    },
  );

  test('cumulative Codex evidence replaces, an empty update does not erase verified file events', () async {
    const src = ChangeOrigin(
      'u',
      thread: 'thread',
      nativeTurn: 'n',
      tool: 'call',
      engine: 'codex',
    );
    const diff =
        'diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-60\n+90\n';
    file('a.txt').writeAsStringSync('90\n');
    review
      ..nativeChanges(src, {
        'kind': 'cumulative',
        'diff': diff.replaceAll('90', '75'),
      })
      ..nativeChanges(src, {'kind': 'cumulative', 'diff': diff});
    expect(await review.journal.nativeDiff('thread', 'n'), diff);
    review.nativeChanges(src, {
      'kind': 'file',
      'changes': [
        {
          'path': 'a.txt',
          'kind': {'type': 'update'},
          'diff': diff,
        },
      ],
    });
    review.nativeChanges(src, {'kind': 'cumulative', 'diff': ''});
    review.report(
      const FileChange(path: 'a.txt', added: 1, removed: 1),
      origin: src,
    );
    await review.look(turn: 'u');
    expect(await review.journal.nativeDiff('thread', 'n'), '');
    final snap = await review.freeze(['u']);
    expect(snap.warnings, contains('nativeEmpty'));
    expect(snap.files.single.before, '60\n');
    expect(snap.files.single.after, '90\n');
    expect(snap.files.single.sources, hasLength(1));
    final r = await ChangeReview.resume(store, 'session', root: root);
    addTearDown(r.dispose);
    expect(await r.journal.nativeDiff('thread', 'n'), '');
    expect((await r.freeze(['u'])).files.single.before, '60\n');
  });

  test('native-only patches validate actual current text and do not cross thread IDs', () async {
    const src = ChangeOrigin(
      'u',
      thread: 't',
      nativeTurn: 'n',
      engine: 'codex',
    );
    const diff =
        'diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new\n';
    file('a').writeAsStringSync('different\n');
    review.nativeChanges(src, {'kind': 'cumulative', 'diff': diff});
    await review.look(turn: 'u');
    expect((await review.freeze(['u'])).files.single.missing, isTrue);
    expect(await review.journal.nativeDiff('other', 'n'), isNull);
    expect(await review.journal.nativeDiff('t', 'n'), diff);
    file('a').writeAsStringSync('new\n');
    review.nativeChanges(
      const ChangeOrigin('y', thread: 'other', nativeTurn: 'n'),
      {'kind': 'cumulative', 'diff': diff},
    );
    await review.look(turn: 'y');
    expect((await review.freeze(['y'])).files.single.before, 'old\n');
  });

  test('ACP multiple full and partial blocks include ambiguity', () async {
    file('a').writeAsStringSync('a2');
    file('b').writeAsStringSync('prefix NEW suffix');
    file('c').writeAsStringSync('NEW NEW');
    review.nativeChanges(
      const ChangeOrigin('u', engine: 'agy', tool: 'acp-1'),
      {
        'kind': 'blocks',
        'changes': [
          {'path': 'a', 'oldText': 'a0', 'newText': 'a1'},
          {'path': 'a', 'oldText': 'a1', 'newText': 'a2'},
          for (final path in ['b', 'c'])
            {'path': path, 'oldText': 'BEFORE', 'newText': 'NEW'},
        ],
      },
    );
    final files = (await review.freeze(['u'])).files;
    expect(files.map((f) => f.path), ['a', 'b', 'c']);
    expect(files.first.before, 'a0');
    expect(files[1].before, 'prefix BEFORE suffix');
    expect(files[1].flags, contains('fragment'));
    expect(files[2].missing, isTrue);
    expect(files[2].conflict, isTrue);
  });

  test('script and interrupted evidence is conservative, no sensitive or external file is offered', () async {
    review
      ..command(
        const ChangeOrigin('u', tool: '1'),
        'flutter test test/unit.dart',
        'succeeded',
      )
      ..command(
        const ChangeOrigin('u', tool: '2'),
        'echo PRIVATE_MARKER > file',
        'failed',
      );
    await edit('u', 'PRIVATE_MARKER', path: '.env.production');
    await edit('u', 'PRIVATE_MARKER', path: '../outside');
    await edit('u', 'visible');
    await review.look(turn: 'u', interrupted: true);
    final snap = await review.freeze(['u']);
    expect(snap.commands.first.command, 'flutter test test/unit.dart');
    expect(snap.commands.last.command, isNull);
    expect(snap.files.single.path, 'a.txt');
    expect(snap.warnings, containsAll(['shell', 'interrupted', 'excluded']));
    expect(jsonEncode(snap.summary()), isNot(contains('PRIVATE_MARKER')));
    expect(await store.load('session'), isNot(contains('PRIVATE_MARKER')));
  });

  test(
    'Codex moves preserve names and capture staleness on either side',
    () async {
      file('new.txt').writeAsStringSync('new\n');
      review.nativeChanges(
        const ChangeOrigin('u', engine: 'codex', tool: 'id'),
        {
          'kind': 'file',
          'changes': [
            {
              'path': 'old.txt',
              'kind': {'type': 'update', 'move_path': 'new.txt'},
              'diff': '@@ -1 +1 @@\n-old\n+new\n',
            },
          ],
        },
      );
      final snapshot = await review.freeze(['u']);
      expect(snapshot.files.single.kind, 'rename');
      expect(snapshot.files.single.movedFrom, 'old.txt');
      expect(snapshot.files.single.diff, contains('rename to new.txt'));
      file('old.txt').writeAsStringSync('new user file');
      expect(await snapshot.stale(), ['old.txt']);
    },
  );

  test(
    'reading an expired blob remains unknown and leaves rewind online',
    () async {
      file('a.txt').writeAsStringSync('previous');
      await edit('u', 'current');
      final oid = review.journal.records.first.before!.oid;
      final entries = Directory(store.checkpoints)
          .listSync(recursive: true)
          .whereType<File>();
      entries
          .singleWhere((e) => e.path.endsWith(oid.substring(2)))
          .deleteSync();
      final snapshot = await review.freeze(['u']);
      expect(snapshot.files.single.missing, isTrue);
      expect(snapshot.files.single.absentBefore, isFalse);
      expect(snapshot.files.single.diff, isNull);
      expect(review.failure, isNull);
    },
  );

  test('formatter, pure script and background completion follow the initiating tool', () async {
    file('a.txt').writeAsStringSync('start');
    await edit('u1', 'after edit');
    const fmt = ChangeOrigin('u1', tool: 'fmt');
    await review.beforeCommand(fmt, 'format a.txt');
    file('a.txt').writeAsStringSync('formatted');
    review.command(fmt, 'format a.txt', 'succeeded');
    final first = await review.freeze(['u1']);
    final one = await review.freeze(['u1'], paths: {'a.txt'});
    expect(first.files.single.before, 'start');
    expect(first.files.single.after, 'formatted');
    expect(first.files.single.sources.last.tool, 'fmt');
    const bg = ChangeOrigin('u1', tool: 'bash', agent: 'agent');
    await review.beforeCommand(bg, 'python generate.py > output.txt');
    review.command(bg, 'python generate.py > output.txt', 'background');
    await review.look(turn: 'u1');
    await edit('u2', 'unrelated', path: 'b.txt');
    file('output.txt').writeAsStringSync('late');
    review.command(bg.withTask('task-a'), '', 'succeeded');
    final second = await review.freeze(['u1', 'u2']);
    expect(second.files.single.path, 'b.txt');
    final old = await review.freeze(['u1']);
    expect(old.files.last.path, 'output.txt');
    expect(old.files.last.kind, 'create');
    expect(old.files.last.sources.single.task, 'task-a');
    expect(old.commands.last.finished, isNotNull);
    expect(await first.stale(), contains('output.txt'));
    expect(await one.stale(), isNot(contains('output.txt')));
  });

  test('path exclusions, directory links, binary and rotated credentials never leave the review', () async {
    expect(
      [
        '.env',
        '../a',
        'out/a',
        '.aws/config',
        'a.pem',
        '.ssh/config',
        'auth.json',
      ].where(journalPathAllowed),
      isEmpty,
    );
    await review.before('binary', turn: 'u');
    file('binary').writeAsBytesSync([1, 2, 0, 255]);
    await review.after('binary', turn: 'u');
    if (!Platform.isWindows) {
      final outside = Directory(p.join(dir.path, 'outside'))..createSync();
      Link(p.join(root, 'leader')).createSync(outside.path);
      await edit('u', 'fixture-only', path: 'leader/hidden.txt');
    }
    final frozen = await review.freeze(['u']);
    expect(frozen.files.single.path, 'binary');
    expect(frozen.files.single.missing, isTrue);
    expect(frozen.files.single.diff, isNull);
  });

  test('Unicode chunks reassemble without a split surrogate', () async {
    const body = '🧑‍💻🤖中文';
    await edit('u', body);
    final frozen = await review.freeze(['u']);
    var offset = 0;
    var text = '';
    while (true) {
      final part = frozen.read(0, 'after', offset: offset, limit: 2);
      text += utf8.decode(utf8.encode(part['text'] as String));
      if (part['next'] == null) break;
      offset = part['next'] as int;
    }
    expect(text, body);
    expect(() => frozen.read(1, 'after'), throwsA(anything));
    expect(() => frozen.read(0, 'after', offset: -1), throwsA(anything));
  });
}
