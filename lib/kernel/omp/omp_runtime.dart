import 'dart:io';

import 'package:bao_shared/conversation.dart' show newUuid;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import '../../models/launch_environment.dart';
import '../../models/model_runtime_io.dart' show openOmpGrant;
import '../../models/omp_policy.dart';
import '../claude_code/claude_code_transport.dart';
import 'omp_history.dart';
import 'omp_locator.dart';

// OMP uses "off" for the desktop's "none". Provider-only levels
// remain on the scoped request rather than an unsupported CLI flag.
String? ompThinking(String? effort) => switch (effort) {
  'none' || 'off' => 'off',
  'minimal' ||
  'low' ||
  'medium' ||
  'high' ||
  'xhigh' ||
  'max' ||
  'persistent' => effort,
  'ultra' => 'max',
  _ => null,
};

typedef OmpRoleConnection = ({OmpGrant grant, ProxyEndpoint endpoint});

/// Local keys go through the child's stdin once. No tokens in models.yml,
/// inherited environments, command lines, native logs or extension settings.
class OmpRuntime {
  OmpRuntime._(this.sdk, this.profile, this.roles, this.restricted);
  final OmpInstallation sdk;
  final OmpProfile profile;
  final List<OmpRoleConnection> roles;
  final bool restricted;
  // Native Task transcripts can use stable virtual aliases. Do not let
  // a changed role mapping restore one of them under a different model.
  // Physical channels, file paths, credentials and prompt text stay out.
  List<String> get historyRoles => [
    'sdk',
    for (final r in roles)
      if (r.grant.api != 'anthropic-messages')
        '${r.grant.role.name}:${r.grant.api}',
    for (final role in OmpRole.values.skip(1))
      '${role.name}=${profile.choice(role)}',
  ];
  void attachHistory(OmpHistory? history) {
    for (final r in roles) {
      final grant = r.grant;
      grant.nativeSession = history?.id ?? gate;
      grant.origins.addAll(history?.origins[grant.role.name] ?? const {});
      if (history != null) history.origins[grant.role.name] = grant.origins;
    }
  }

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
      for (final name in [
        'provider.mjs',
        'integrations.mjs',
        'changes.mjs',
        'console.mjs',
        'bridge.mjs',
      ])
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
    'effort': ?ompThinking(launch.omp!.effort),
    'terminal': profile.terminal && !restricted && launch.delegation == null,
    'delegated': launch.delegation != null,
    'skills': profile.skills,
    if (!restricted && launch.delegation == null) ...{
      'languageServers': profile.languageServers,
      'extensions': [
        for (final path in profile.extensions)
          {'path': path, 'hash': profile.approvals[path] ?? ''},
      ],
      if (profile.mcp.isNotEmpty)
        'mcp': {
          'path': profile.mcp,
          'hash': profile.approvals[profile.mcp] ?? '',
        },
    },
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
          'api': item.grant.api,
          'deepSeek': item.grant.deepSeek,
          'preserveThinking': item.grant.preserveThinking,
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
