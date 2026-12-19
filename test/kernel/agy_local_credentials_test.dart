import 'dart:async';
import 'dart:io';

import 'package:baocode/kernel/antigravity/agy_runtime.dart';
import 'package:baocode/kernel/antigravity/agy_runtime_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  for (final tier in ['Pro', 'Ultra', 'unknown']) {
    test('native ACP capabilities come from the CLI for $tier', () async {
      final dir = Directory.systemTemp.createTempSync('native-ACP-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final managed = p.join(dir.path, 'separate');
      final unrelated = File(
        p.join(
          dir.path,
          '.gemini',
          'antigravity-cli',
          'antigravity-oauth-token',
        ),
      );
      unrelated.parent.createSync(recursive: true);
      unrelated.writeAsStringSync('unrelated-fixture');
      final bin = Directory(p.join(managed, 'bin', 'fixture'))
        ..createSync(recursive: true);
      File(p.join(managed, 'bin', 'current')).writeAsStringSync('fixture');
      File(
        p.join(
          bin.path,
          Platform.isWindows ? 'antigravity.exe' : 'antigravity',
        ),
      ).writeAsStringSync('');
      var display = '$tier@fixture.invalid';
      var queries = 0;
      final pending = Completer<AgyQuota>();
      final started = Completer<void>();
      var defer = false;
      final runtime = LocalAgyRuntime(
        root: managed,
        environment: () async => {'HOME': dir.path, 'USERPROFILE': dir.path},
        runModels:
            ({
              required executable,
              required environment,
              timeout = const Duration(seconds: 30),
            }) async {
              queries++;
              return (
                models: const [AgyModel('gemini-example', 'Gemini')],
                account: display,
              );
            },
        runQuota:
            ({
              required executable,
              required environment,
              timeout = const Duration(seconds: 30),
            }) async {
              if (defer) {
                started.complete();
                return pending.future;
              }
              return AgyQuota(groups: const [], fetchedAt: DateTime.now());
            },
      );
      final first = await runtime.syncCredentials();
      expect(first.account, isNull);
      expect(queries, 0);
      expect((await runtime.models()).single.id, 'gemini-example');
      expect(runtime.signedInAccount, display);
      unrelated.writeAsStringSync('different-fixture');
      final next = await runtime.syncCredentials();
      expect(next.fingerprint, first.fingerprint);
      expect(next.account, display);
      expect(queries, 1);
      expect((await runtime.quota()).isEmpty, isTrue);
      defer = true;
      final rejected = expectLater(
        runtime.quota(refresh: true),
        throwsA(isA<AgyUnavailable>()),
      );
      await started.future;
      display = 'second@fixture.invalid';
      await runtime.models(refresh: true);
      pending.complete(AgyQuota(groups: const [], fetchedAt: DateTime.now()));
      await rejected;
      final switched = await runtime.syncCredentials();
      expect(switched.fingerprint, isNot(first.fingerprint));
      expect(switched.account, display);
      expect(runtime.cachedQuota, isNull);
      expect(
        File(p.join(runtime.home, 'antigravity-cli', 'antigravity-oauth-token'))
            .existsSync(),
        isFalse,
      );
      expect(unrelated.readAsStringSync(), 'different-fixture');
    });
  }
}
