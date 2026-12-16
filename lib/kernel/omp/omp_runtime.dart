import 'dart:convert';
import 'dart:io';

import 'package:bao_shared/conversation.dart' show newUuid;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import '../../models/launch_environment.dart';
import '../../models/model_runtime_io.dart' show openOmpGrant;
import '../../models/omp_policy.dart';
import '../claude_code/claude_code_transport.dart';
import 'omp_history.dart';

/// Standalone binaries and other versions keep the portable RPC transport.
/// Resolve the selected CLI directly. No package manager runs at launch.
class OmpInstallation {
  const OmpInstallation(this.bun, this.root);
  final String bun;
  final String root;
  static const supported = '19.6.1';

  static OmpInstallation? find(String executable, Map<String, String> env) {
    if (!p.isAbsolute(executable) ||
        p.extension(executable).toLowerCase() == '.exe') {
      return null;
    }
    final dir = p.dirname(executable);
    try {
      final canonical = File(executable).resolveSymbolicLinksSync();
      final bins = {
        dir,
        if ((env['USERPROFILE'] ?? env['HOME']) case final String home)
          p.join(home, '.bun', 'bin'),
        if (Platform.isMacOS) ...['/opt/homebrew/bin', '/usr/local/bin'],
        for (final entry in (env['PATH'] ?? env['Path'] ?? '').split(
          Platform.isWindows ? ';' : ':',
        ))
          if (p.isAbsolute(entry)) entry,
      };
      final bun = bins
          .map((bin) => p.join(bin, Platform.isWindows ? 'bun.exe' : 'bun'))
          .where(
            (path) =>
                p.isAbsolute(path) &&
                File(path).existsSync() &&
                (Platform.isWindows ||
                    (FileStat.statSync(path).mode & 0x49) != 0),
          )
          .firstOrNull;
      if (bun == null) return null;
      final resolved = p.dirname(p.dirname(canonical));
      final targets = {
        if (p.basename(resolved) == 'pi-coding-agent' &&
            p.basename(p.dirname(resolved)) == '@oh-my-pi')
          resolved,
        if (p.basename(executable).toLowerCase() == 'omp.cmd' ||
            (p.basename(executable) == 'omp' && p.basename(dir) == 'bin'))
          for (final modules in [
            if (p.basename(dir) == '.bin') p.dirname(dir),
            p.join(dir, 'node_modules'),
            if (p.basename(dir) == 'bin')
              p.join(p.dirname(dir), 'node_modules'),
          ])
            p.join(modules, '@oh-my-pi', 'pi-coding-agent'),
      };
      for (final root in targets) {
        final manifest = File(p.join(root, 'package.json'));
        if (!manifest.existsSync() ||
            manifest.lengthSync() > 512 * 1024 ||
            !File(p.join(root, 'src', 'sdk.ts')).existsSync() ||
            !File(p.join(root, 'src', 'modes', 'rpc', 'rpc-mode.ts'))
                .existsSync()) {
          continue;
        }
        if (jsonDecode(manifest.readAsStringSync()) case {
          'name': '@oh-my-pi/pi-coding-agent',
          'version': supported,
          'bin': {'omp': 'dist/cli.js'},
        }) {
          return OmpInstallation(
            bun,
            Directory(root).resolveSymbolicLinksSync(),
          );
        }
      }
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
    return null;
  }
}

typedef OmpRoleConnection = ({OmpGrant grant, ProxyEndpoint endpoint});

/// Local keys go through the child's stdin once. No tokens in models.yml,
/// inherited environments, command lines, native logs or extension settings.
class OmpRuntime {
  OmpRuntime._(this.sdk, this.profile, this.roles, this.restricted);
  final OmpInstallation sdk;
  final OmpProfile profile;
  final List<OmpRoleConnection> roles;
  final bool restricted;
  final String gate = 'desktop-${newUuid()}';
  ProxyEndpoint get primary => roles.first.endpoint;
  OmpGrant? grant(String id) =>
      roles.where((r) => r.grant.wireId == id).firstOrNull?.grant;
  bool permitted(OmpGrant grant) =>
      grant.scope.candidates(grant.scope.origin).isNotEmpty;

  static Future<OmpRuntime?> open(
    ClaudeLaunch launch,
    Map<String, String> env,
  ) async {
    final profile = launch.ompProfile?.call() ?? const OmpProfile();
    if (profile.compatibility) return null;
    final sdk = OmpInstallation.find(launch.ompExecutable!, env);
    if (sdk == null) return null;
    final scope = launch.channelScope!;
    final restricted = scope.restricted();
    final fingerprint = profile.fingerprint;
    final grants = await OmpGrant.issue(
      parent: scope,
      model: launch.omp!.modelId,
      window: launch.autocompact ?? 200000,
      profile: profile,
      delegated: launch.delegation != null,
      current: () =>
          launch.ompProfile == null ||
          launch.ompProfile!().fingerprint == fingerprint,
    );
    final connection = newUuid();
    return OmpRuntime._(sdk, profile, [
      for (final grant in grants)
        (grant: grant, endpoint: await openOmpGrant(connection, grant)),
    ], restricted);
  }

  Future<String> installBridge(Directory home) async {
    final root = await Directory(p.join(home.path, 'desktop')).create();
    await Future.wait([
      for (final name in ['provider.mjs', 'bridge.mjs'])
        rootBundle
            .loadString('assets/omp/$name')
            .then((text) => File(p.join(root.path, name)).writeAsString(text)),
    ]);
    return p.join(root.path, 'bridge.mjs');
  }

  Map<String, Object?> init(ClaudeLaunch launch, OmpHistory? history) => {
    'type': 'open_bao_init',
    'gate': gate,
    'root': sdk.root,
    'cwd': launch.cwd,
    'url': primary.baseUrl,
    'restricted': restricted,
    'effort': ?launch.omp!.effort,
    'terminal': profile.terminal && !restricted,
    if (history != null)
      'history': {
        'dir': history.directory.path,
        'id': history.id,
        'file': ?history.resumeFile,
      },
    'grants': [
      for (final item in roles)
        {
          'role': item.grant.role.name,
          'id': item.grant.wireId,
          'window': item.grant.window,
          'token': item.endpoint.token,
        },
    ],
  };

  String redact(String text) {
    for (final r in roles) {
      text = text.replaceAll(r.endpoint.token, '[local connection]');
    }
    return text.replaceAll(gate, '[desktop]');
  }
}
