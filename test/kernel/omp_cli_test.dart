@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:baocode/kernel/omp/native_omp.dart';
import 'package:baocode/kernel/omp/omp_locator.dart';

import 'package:baocode/kernel/omp/omp_retirement.dart';

import 'omp_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final exe = Platform.environment['OPEN_BAOCODE_OMP_SMOKE'];
  test('desktop lookup, absolute Windows paths, no inherited credentials or profiles', () {
    String? find(
      bool windows,
      Map<String, String> env,
      String target, {
      String? path,
    }) => OmpLocator.find(
      windows: windows,
      env: env,
      configured: path,
      exists: (candidate) => candidate == target,
    );
    expect(
      find(true, {
        'APPDATA': r'C:\用户\App Data',
        'USERPROFILE': r'C:\用户',
      }, r'C:\用户\App Data\npm\omp.cmd'),
      isNotNull,
    );
    expect(
      find(true, {'PATH': r'..\bad;D:\Tools'}, r'D:\Tools\omp.exe'),
      isNotNull,
    );
    expect(find(false, {'HOME': '/user'}, '/opt/homebrew/bin/omp'), isNotNull);
    expect(find(false, {'HOME': '/user'}, '/user/.bun/bin/omp'), isNotNull);
    expect(find(false, {'HOME': '/user'}, '../omp', path: '../omp'), isNull);
    final env = OmpProcess.isolatedEnvironment(
      {
        'ANTHROPIC_AUTH_TOKEN': 'do-not-pass',
        'ANTHROPIC_BASE_URL': 'do-not-pass',
        'OPENAI_API_KEY': 'do-not-pass',
        'PI_CODING_AGENT_DIR': 'do-not-pass',
        'CLAUDE_CONFIG_DIR': 'do-not-pass',
        'GEMINI_API_KEY': 'do-not-pass',
        'NODE_OPTIONS': 'do-not-pass',
        'OMP_PROFILE': 'do-not-pass',
        'OMP_DAEMON_DIR': 'do-not-pass',
        'OMP_DAEMON_TCP': 'do-not-pass',
        'HOME': 'do-not-pass',
      },
      '/mock',
      '/mock/a',
      '/bin/omp',
    );
    expect(env.values, isNot(contains('do-not-pass')));
    expect(env['PI_CODING_AGENT_DIR'], '/mock/a');
    expect(env['OMP_DAEMON_DIR'], p.join('/mock', 'daemon'));
    expect(env, isNot(contains('OMP_DAEMON_TCP')));
    expect(env['OMP_DAEMON_IDLE_GRACE_MS'], '350');
  });

  test(
    'a cold helper can start after its RPC client has already exited',
    () async {
      final home = await Directory.systemTemp.createTemp('omp-late-');
      addTearDown(() async {
        if (await home.exists()) await home.delete(recursive: true);
      });
      final daemon = await Directory(p.join(home.path, 'daemon')).create();
      await File(p.join(daemon.path, 'launch.claim')).create();
      var retired = false;
      final waiting = OmpProcess.waitForHelper(home)
          .then((_) => retired = true);
      // Simulate an Intel VM still loading the helper after the old delay.
      await Future<void>.delayed(const Duration(milliseconds: 2250));
      expect(retired, isFalse);
      await File(p.join(daemon.path, 'daemon.db')).create();
      final endpoint = await File(p.join(daemon.path, 'daemon.sock')).create();
      await Future<void>.delayed(const Duration(milliseconds: 1450));
      expect(retired, isFalse);
      await endpoint.delete();
      await waiting.timeout(const Duration(seconds: 4));
      expect(retired, isTrue);
    },
  );

  verifyOmpIsolation(exe, compatibility: true);

  test(
    'retire only the daemon of the closed private runtime, while an identical peer remains live',
    () async {
      final sdk = OmpInstallation.find(exe!, Platform.environment)!;
      final homes = <Directory>[];
      final processes = <Process>[];
      final exits = <int>{};
      addTearDown(() async {
        for (final peer in processes) {
          if (!exits.contains(peer.pid)) peer.kill();
          await peer.exitCode.timeout(const Duration(seconds: 5));
        }
        for (final dir in homes) {
          if (await dir.exists()) await dir.delete(recursive: true);
        }
      });
      Future<({OmpRetirement owner, Process peer, Directory home})> boot({
        bool cold = false,
      }) async {
        final home = await Directory.systemTemp.createTemp('open-bao-omp-');
        homes.add(home);
        final agent = await Directory(p.join(home.path, 'agent')).create();
        final owner = (await OmpRetirement.prepare(home, sdk))!;
        final env = OmpProcess.isolatedEnvironment(
          Platform.environment,
          home.path,
          agent.path,
          exe,
        );
        // Outlast desktop shutdown unless the SDK asks this exact helper
        // to close. A global process-name cleanup would also stop its peer.
        env['OMP_DAEMON_IDLE_GRACE_MS'] = '45000';
        // Reproduce the gap between opening the store and listening on
        // IPC. This is a new empty test directory. The daemon itself is
        // the installed OMP SDK and has a much longer idle timeout.
        final db = File(p.join(home.path, 'daemon', 'daemon.db'));
        final entry = p.join(sdk.root, 'src', 'daemon', 'server.ts');
        final delay = cold
            ? 'await Bun.write(${jsonEncode(db.path)}, ""); await Bun.sleep(720);'
            : '';
        final peer = await Process.start(
          sdk.bun,
          [
            '--no-install',
            '--no-env-file',
            '--eval',
            'const {startDaemonFromEnvironment}=await import(${jsonEncode(Uri.file(entry).toString())}); $delay await startDaemonFromEnvironment();',
          ],
          workingDirectory: home.path,
          environment: env,
          includeParentEnvironment: false,
        );
        processes.add(peer);
        unawaited(peer.stdout.drain<void>());
        unawaited(peer.stderr.drain<void>());
        unawaited(peer.stdin.close());
        unawaited(peer.exitCode.then<void>((_) => exits.add(peer.pid)));
        for (
          var i = 0;
          i < 300 && !db.existsSync() && !exits.contains(peer.pid);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(db.existsSync(), isTrue);
        if (!cold) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        return (owner: owner, peer: peer, home: home);
      }

      final b = await boot(), a = await boot(cold: true);
      expect(exits, isEmpty);
      expect(await a.owner.shutdown(), isTrue);
      expect(await a.peer.exitCode.timeout(const Duration(seconds: 10)), 0);
      expect(exits.contains(b.peer.pid), isFalse);
      expect(await a.owner.shutdown(), isFalse);
      expect(exits.contains(b.peer.pid), isFalse);
      expect(await b.owner.shutdown(), isTrue);
      expect(await b.peer.exitCode.timeout(const Duration(seconds: 10)), 0);
    },
    skip: exe == null ? 'Set OPEN_BAOCODE_OMP_SMOKE.' : false,
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
