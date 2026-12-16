import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/claude_code/claude_path_setting.dart';
import 'package:baocode/kernel/claude_code/claude_settings_file.dart';
import 'package:baocode/kernel/claude_code/process_transport_io.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/model_runtime.dart';
import 'package:baocode/network/network_proxy_io.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Isolated home, project, settings, process registry and mock HTTP server.
/// All model requests go to loopback with fixture keys.
Future<({Directory cwd, HttpServer server, Map<File, String> fixtures})>
openAgentFixture({
  String? executable,
  String? codex,
  bool testBin = false,
}) async {
  final lookup = ModelProviders.findCodex;
  if (codex != null) ModelProviders.findCodex = (_) => codex;
  addTearDown(() => ModelProviders.findCodex = lookup);
  final previous = HttpOverrides.current;
  HttpOverrides.global = null;
  final old = ModelProviders.current;
  final core = ClaudeCore.current;
  final path = ClaudePathSetting.current;
  final registry = ProcessTransport.registry;
  final previousParent = ClaudeSettingsFile.parent;
  final root = Directory.systemTemp.createTempSync('open-parallel-');
  final home = root.resolveSymbolicLinksSync();
  final cwd = Directory(p.join(home, 'project'))..createSync();
  final config = Directory(p.join(home, '.claude'))..createSync();
  final parent = Directory(p.join(home, 'temporary'))..createSync();
  ClaudeSettingsFile.parent = parent;
  final fixtures = <File, String>{
    if (codex == null)
      File(p.join(home, 'DeepSeek.md')): 'ONLY_DEEP_FILE'
    else
      File(p.join(home, 'GPT.md')): 'ONLY_CODEX_FILE',
    File(p.join(config.path, 'CLAUDE.md')): 'ONLY_CLAUDE_FILE',
    File(p.join(cwd.path, 'CLAUDE.md')): codex == null
        ? 'BOTH_PROJECT_RULE'
        : 'PROJECT_CLAUDE_FILE',
    if (codex != null)
      File(p.join(cwd.path, 'AGENTS.md')): 'PROJECT_CODEX_FILE',
    File(p.join(config.path, 'settings.json')): jsonEncode({
      'env': {
        'ANTHROPIC_MODEL': 'unwanted-model',
        'ANTHROPIC_BASE_URL': 'http://127.0.0.1:1',
      },
    }),
  };
  for (final entry in fixtures.entries) {
    entry.key.writeAsStringSync(entry.value);
  }
  final settings = ValueNotifier(0);
  NetworkProxy.instance.follow(
    settings,
    (key) => key == ProxyMode.settingKey ? ProxyMode.off.value : null,
  );
  ClaudeEnvironment.use({
    'HOME': home,
    if (Platform.isWindows) ...{
      'USERPROFILE': home,
      for (final name in [
        'SYSTEMROOT',
        'WINDIR',
        'COMSPEC',
        'PATHEXT',
        'SystemDrive',
      ])
        name: ?Platform.environment[name],
    },
    'PATH': [
      if (testBin) p.join(home, 'fixture-bin'),
      Platform.environment['PATH'] ?? '/usr/bin:/bin',
    ].join(Platform.isWindows ? ';' : ':'),
    'CLAUDE_CONFIG_DIR': config.path,
    ClaudeEnvironment.dataPathVariable: config.path,
    'TMPDIR': parent.path,
    'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
    'CLAUDE_CODE_DISABLE_AUTO_MEMORY': '1',
    'DISABLE_AUTOUPDATER': '1',
    'DISABLE_TELEMETRY': '1',
    'HTTP_PROXY': 'http://127.0.0.1:1',
    'HTTPS_PROXY': 'http://127.0.0.1:1',
    'NO_PROXY': 'localhost,127.0.0.1',
  });
  ClaudeCore.current = () =>
      executable != null ? ClaudeCore.cli : ClaudeCore.builtin;
  if (executable != null) ClaudePathSetting.current = () => executable;
  ProcessTransport.registry = ClaudeProcessRegistry(
    file: File(p.join(home, 'registry.json')),
    lookup: (_) async => null,
    signal: (_) => false,
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  if (codex != null) Directory(p.join(cwd.path, '.git')).createSync();
  addTearDown(() async {
    await ProcessTransport.stopAll();
    await stopModelProxy();
    await server.close(force: true);
    HttpOverrides.global = previous;
    if (!identical(ModelProviders.current, old)) {
      ModelProviders.current.dispose();
    }
    ModelProviders.current = old;
    ClaudeCore.current = core;
    ClaudePathSetting.current = path;
    ClaudeEnvironment.use(null);
    ProcessTransport.registry = registry;
    ClaudeSettingsFile.parent = previousParent;
    settings.dispose();
    await root.delete(recursive: true);
  });

  return (cwd: cwd, server: server, fixtures: fixtures);
}

Future<void> answerMessages(
  HttpResponse out,
  String model,
  String text, {
  int inputTokens = 10,
}) async {
  out.headers.contentType = ContentType('text', 'event-stream');
  for (final data in [
    '{"type":"message_start","message":{"id":"msg_$text","type":"message","role":"assistant","model":"$model","content":[],"usage":{"input_tokens":$inputTokens,"output_tokens":0}}}',
    '{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
    '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"$text"}}',
    '{"type":"content_block_stop","index":0}',
    '{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}',
    '{"type":"message_stop"}',
  ]) {
    out.write('event: ${jsonDecode(data)['type']}\ndata: $data\n\n');
  }
  await out.close();
}
