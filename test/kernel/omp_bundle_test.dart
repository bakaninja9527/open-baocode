@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/omp/native_omp.dart';
import 'package:baocode/kernel/omp/omp_locator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory sandbox;
  late String host;
  late OmpBundle bundle;
  late String global;
  late Map<String, String> env;

  File put(String path, [String data = 'fixture']) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    return file..writeAsStringSync(data);
  }

  void installExecutable(String file) {
    put(file);
    if (!Platform.isWindows) {
      expect(Process.runSync('/bin/chmod', ['+x', file]).exitCode, 0);
    }
  }

  String? choose([String? configured, bool packaged = true]) =>
      OmpLocator.forHost(
        host: host,
        configured: configured,
        env: env,
        packaged: packaged,
      );

  setUp(() {
    sandbox = Directory.systemTemp.createTempSync('含空格 OMP ');
    host = Platform.isMacOS
        ? p.join(
            sandbox.path,
            'Open-BaoCode.app',
            'Contents',
            'MacOS',
            'Open-BaoCode',
          )
        : p.join(sandbox.path, Platform.isWindows ? 'baocode.exe' : 'baocode');
    final bin = p.join(sandbox.path, 'global');
    global = p.join(bin, Platform.isWindows ? 'omp.exe' : 'omp');
    installExecutable(global);
    installExecutable(p.join(bin, Platform.isWindows ? 'bun.exe' : 'bun'));
    env = {'PATH': bin, 'HOME': sandbox.path, 'USERPROFILE': sandbox.path};
    bundle = OmpBundle.forHost(host);
  });

  tearDown(() => sandbox.deleteSync(recursive: true));

  void stage({String? target}) {
    installExecutable(bundle.bun);
    put(bundle.entry);
    put(bundle.native);
    put(
      p.join(bundle.directory, 'runtime.json'),
      jsonEncode({
        'format': 1,
        'target': target ?? OmpBundle.target,
        'omp': OmpInstallation.supported,
        'bun': OmpBundle.bunVersion,
      }),
    );
    put(
      p.join(bundle.sdk, 'package.json'),
      jsonEncode({
        'name': '@oh-my-pi/pi-coding-agent',
        'version': OmpInstallation.supported,
        'bin': {'omp': 'dist/cli.js'},
      }),
    );
    put(p.join(bundle.sdk, 'src', 'sdk.ts'));
    put(p.join(bundle.sdk, 'src', 'modes', 'rpc', 'rpc-mode.ts'));
  }

  test('release resolves only the private SDK and Bun, manual path wins until cleared', () {
    stage();
    expect(
      bundle.directory,
      Platform.isMacOS
          ? p.join(
              sandbox.path,
              'Open-BaoCode.app',
              'Contents',
              'Resources',
              'omp',
            )
          : p.join(sandbox.path, 'omp'),
    );
    expect(choose(), bundle.entry);
    final sdk = OmpInstallation.find(choose()!, env)!;
    expect(sdk.bun, bundle.bun);
    expect(sdk.root, bundle.sdk);
    expect(choose(global), global);
    expect(OmpInstallation.find(global, env), isNull);
    expect(choose(p.join(sandbox.path, 'missing.exe')), isNull);
    expect(choose('   '), bundle.entry);
    final isolated = OmpProcess.isolatedEnvironment(
      env,
      'home',
      'agent',
      bundle.entry,
    );
    expect(
      isolated['PATH']!.split(Platform.isWindows ? ';' : ':').first,
      p.dirname(bundle.bun),
    );
    expect(env['PATH'], p.dirname(global));
    env.clear();
    expect(choose(), bundle.entry);
    expect(OmpInstallation.find(choose()!, env)!.bun, bundle.bun);
  });

  test(
    'incomplete packages do not use a global replacement or mix versions',
    () {
      expect(choose(), isNull);
      expect(choose(null, false), global);
      stage(target: 'wrong-architecture');
      expect(choose(), isNull);
      expect(choose(null, false), isNull);
      stage();
      final metadata = p.join(bundle.directory, 'runtime.json');
      put(metadata, '{bad');
      expect(choose(), isNull);
      for (final file in [
        bundle.bun,
        bundle.native,
        bundle.entry,
        metadata,
        p.join(bundle.sdk, 'src', 'sdk.ts'),
      ]) {
        stage();
        File(file).deleteSync();
        expect(choose(), isNull, reason: file);
        expect(OmpInstallation.find(bundle.entry, env), isNull, reason: file);
        expect(choose(global), global);
      }
      stage();
      put(p.join(bundle.sdk, 'package.json'), '{"version":"wrong"}');
      expect(choose(), isNull);
    },
  );

  final installedHost = Platform.environment['OPEN_BAOCODE_INSTALLED_HOST'];
  test(
    'installed app selects bundled runtime with an empty home and PATH',
    () {
      final actual = OmpLocator.forHost(
        host: installedHost!,
        configured: null,
        env: const {},
        packaged: true,
      );
      expect(actual, isNotNull);
      expect(
        p.equals(actual!, Platform.environment['OPEN_BAOCODE_OMP_SMOKE']!),
        isTrue,
      );
      expect(
        OmpInstallation.find(actual, const {})!.bun,
        OmpBundle.forHost(installedHost).bun,
      );
    },
    skip: installedHost == null
        ? 'Requires installed desktop artifact.'
        : false,
  );
}
