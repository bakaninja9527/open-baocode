import 'dart:async';
import 'dart:io';

import 'package:bao_shared/conversation.dart' show newUuid;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import 'omp_locator.dart';

/// Support the same private-daemon lifecycle as the OMP SDK's isolated
/// runtime. Works with both the SDK bridge and the matching npm CLI in RPC
/// mode. Unknown builds retain passive cleanup only.
final class OmpRetirement {
  OmpRetirement._(this._sdk, this._home, this._marker, this._asset);

  final OmpInstallation _sdk;
  final String _home;
  final String _marker;
  final String _asset;

  static Future<OmpRetirement?> prepare(
    Directory home,
    OmpInstallation? sdk,
  ) async {
    if (sdk == null) return null;
    final client = p.join(sdk.root, 'src', 'daemon', 'client.ts');
    if (!await File(client).exists()) return null;
    final dir = await Directory(p.join(home.path, 'daemon')).create();
    final name = '.desktop-${newUuid()}';
    await File(p.join(dir.path, name)).create(exclusive: true);
    final source = await rootBundle.loadString('assets/omp/retire.mjs');
    return OmpRetirement._(sdk, home.path, name, source);
  }

  Future<bool> shutdown() async {
    final dir = p.join(_home, 'daemon');
    for (final entry in [_home, dir]) {
      if (await FileSystemEntity.type(entry, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
    }
    if (await FileSystemEntity.type(p.join(dir, _marker), followLinks: false) !=
            FileSystemEntityType.file ||
        !await File(p.join(dir, 'daemon.db')).exists()) {
      return false;
    }
    // Use the packaged program text, not a script from a writable project
    // or the old runtime. No proxy tokens or user shell environment.
    try {
      final helper = await Process.start(
        _sdk.bun,
        ['--no-install', '--no-env-file', '--eval', _asset],
        workingDirectory: _home,
        includeParentEnvironment: false,
        environment: {
          for (final e in Platform.environment.entries)
            if (const {
              'SYSTEMROOT',
              'WINDIR',
              'COMSPEC',
              'PATHEXT',
              'SYSTEMDRIVE',
              'PROGRAMFILES',
              'PROGRAMFILES(X86)',
              'LANG',
              'LC_ALL',
            }.contains(e.key.toUpperCase()))
              e.key: e.value,
          'PATH': p.dirname(_sdk.bun),
          for (final key in [
            'HOME',
            'USERPROFILE',
            'TEMP',
            'TMP',
            'TMPDIR',
            'APPDATA',
            'LOCALAPPDATA',
            'XDG_CACHE_HOME',
            'XDG_CONFIG_HOME',
            'XDG_DATA_HOME',
          ])
            key: _home,
          'PI_CODING_AGENT_DIR': p.join(_home, 'agent'),
          'OMP_DAEMON_DIR': dir,
          'OPEN_BAO_SDK_ROOT': _sdk.root,
          'OPEN_BAO_OWNER': _marker,
          'OMP_SKIP_VERSION_CHECK': '1',
          'DO_NOT_TRACK': '1',
        },
      );
      unawaited(helper.stdout.drain<void>());
      unawaited(helper.stderr.drain<void>());
      unawaited(helper.stdin.close().catchError((Object _) {}));
      final exit = await helper.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          // This is our short-lived probe only.
          helper.kill();
          return -1;
        },
      );
      return exit == 0;
    } on ProcessException {
      return false;
    } on FileSystemException {
      return false;
    }
  }
}
