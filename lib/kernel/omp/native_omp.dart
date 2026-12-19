import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_shared/conversation.dart' show newUuid;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../chat/review/review_store.dart' show journalLocalPath;
import '../../models/global_rules.dart';
import '../../models/launch_environment.dart' show ProxyEndpoint;
import '../../models/model_runtime_io.dart' show openOmpEndpoint;
import '../../platform/child_process_registry.dart';
import '../../platform/data_dir.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_environment.dart';
import '../conversation_store.dart';
import '../local_cli_sessions.dart';
import 'omp_history.dart';
import 'omp_session.dart';
import 'omp_locator.dart';
import 'omp_retirement.dart';
import 'omp_runtime.dart';

final _registry = ChildProcessRegistry(
  file: File(DataDirectory.current.processRegistryFile('omp')),
  recognizes: (cmd) =>
      cmd.contains('--mode rpc') &&
      (cmd.contains('--no-session') || cmd.contains('--session-id')) &&
      (cmd.contains('omp') || cmd.contains('pi-coding-agent')),
);

Future<ClaudeCodeTransport> startNativeOmp(ClaudeLaunch launch) async {
  final executable = launch.ompExecutable;
  final target = launch.omp;
  final scope = launch.channelScope;
  if (executable == null ||
      target == null ||
      scope == null ||
      !scope.mainOnly) {
    throw const ClaudeUnavailable(
      'Choose Oh My Pi and an eligible API channel in Settings.',
    );
  }
  if (!Directory(launch.cwd).existsSync()) throw ClaudeFolderGone(launch.cwd);
  final base = await ClaudeEnvironment.of();
  OmpHistory? history;
  try {
    final store = await openConversationStore(launch, base);
    scope.projectInstructions = await _projectInstructions(launch);
    final runtime = await OmpRuntime.open(launch, base);
    if (launch.persist && store.file != null) {
      history = await OmpHistory.acquire(
        sessionId: store.sessionId,
        cwd: launch.cwd,
        leaf: store.leaf,
        delegation: launch.delegation?.id,
        restricted: scope.restricted(),
        model: scope.group ?? scope.origin,
        roles: runtime?.historyRoles ?? const [],
      );
    }
    runtime?.attachHistory(history);
    final endpoint =
        runtime?.primary ?? await openOmpEndpoint(target.providerId, scope);
    final wire = await OmpProcess.start(
      launch: launch,
      environment: base,
      endpoint: endpoint,
      runtime: runtime,
      sessionId: store.sessionId,
      registry: _registry,
      history: history,
    );
    return OmpSession(
      launch: launch,
      server: wire,
      runtime: runtime,
      store: store,
      history: history,
      endpoint: endpoint,
    );
  } on Object {
    history?.release();
    scope.close();
    rethrow;
  }
}

Future<String> _projectInstructions(ClaudeLaunch launch) async {
  final layers = <String>[launch.systemPrompt];
  final roots = {
    launch.cwd,
    if (launch.folderInstructions) ...launch.directories,
  };
  for (final root in roots) {
    // Project files remain separate from the engine's optional global file.
    // Do not walk up into other projects or the user's home.
    for (final relative in [
      'AGENTS.md',
      p.join('.omp', 'AGENTS.md'),
      p.join('.omp', 'RULES.md'),
      'CLAUDE.md',
    ]) {
      final path = p.join(root, relative);
      if (!await journalLocalPath(root, path) || !await File(path).exists()) {
        continue;
      }
      final text = (await GlobalRules.load(path)).text.trim();
      if (text.isNotEmpty && !layers.contains(text)) layers.add(text);
    }
  }
  return layers.where((s) => s.trim().isNotEmpty).join('\n\n');
}

/// A private, ephemeral OMP profile and one RPC process per conversation.
/// Only a revocable, model-bound loopback capability reaches the agent.
/// No provider login, key, .env, profile or global rule file is copied.
class OmpProcess implements OmpWire {
  OmpProcess._(
    this._process,
    this._home,
    this._registry,
    this._history,
    this._retirement,
  ) {
    _exit = _observeExit(_registry?.add(_process.pid));
    _process.stdin.done.catchError((Object _) {});
    _process.stderr.drain<void>().catchError((Object _) {});
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _line,
          onDone: _ended,
          onError: (Object _) {
            if (!_closed) {
              _out.addError(const FormatException('Invalid OMP RPC output.'));
            }
          },
        );
  }

  final Process _process;
  late final Future<void> _exit;
  final OmpHistory? _history;
  final OmpRetirement? _retirement;
  final Directory _home;
  @visibleForTesting
  Directory get runtimeDirectory => _home;
  final ChildProcessRegistry? _registry;
  final _out = StreamController<Map<String, Object?>>();
  bool _closed = false;
  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  static Future<OmpProcess> start({
    required ClaudeLaunch launch,
    required Map<String, String> environment,
    required ProxyEndpoint endpoint,
    ChildProcessRegistry? registry,
    OmpRuntime? runtime,
    String? sessionId,
    OmpHistory? history,
  }) async {
    final exe = launch.ompExecutable!;
    final target = launch.omp!;
    final base = Uri.tryParse(endpoint.baseUrl);
    if (!p.isAbsolute(exe) ||
        base == null ||
        base.scheme != 'http' ||
        base.host != '127.0.0.1' ||
        endpoint.token.isEmpty ||
        !RegExp(r'^[\w][\w./:-]{0,255}$').hasMatch(target.modelId)) {
      throw const ClaudeUnavailable(
        'Invalid OMP executable, model or local endpoint.',
      );
    }
    final home = await Directory.systemTemp.createTemp('open-bao-omp-');
    try {
      final bundle = OmpBundle.fromEntry(exe);
      final sdk = runtime?.sdk ?? OmpInstallation.find(exe, environment);
      if (bundle != null && sdk == null) {
        throw const ClaudeUnavailable('Bundled Oh My Pi is incomplete.');
      }
      final agent = await Directory(p.join(home.path, 'agent')).create();
      final env = isolatedEnvironment(environment, home.path, agent.path, exe);
      // Compatibility mode can use the same installed npm binary. Both
      // paths can launch a daemon that outlives the controlling RPC process.
      final retirement = await OmpRetirement.prepare(home, sdk);
      if (runtime != null) {
        final script = await runtime.installBridge(home);
        final process = await Process.start(
          runtime.sdk.bun,
          [
            '--no-install',
            '--no-env-file',
            script,
            '--mode',
            'rpc',
            if (history == null)
              '--no-session'
            else ...[
              '--session-id',
              history.id,
            ],
          ],
          workingDirectory: home.path,
          environment: env,
          includeParentEnvironment: false,
        );
        final transport = OmpProcess._(
          process,
          home,
          registry,
          history,
          retirement,
        );
        try {
          transport.write({
            ...runtime.init(launch, history),
            'session': ?sessionId,
          });
          return transport;
        } on Object {
          transport.close();
          rethrow;
        }
      }
      // Strictly local credentials are referenced by name, never CLI flags.
      env['OPEN_BAO_LOCAL_CHANNEL'] = endpoint.token;
      final thinking = ompThinking(target.effort);
      final window = (launch.autocompact ?? 200000).clamp(4096, 1000000);
      await File(p.join(agent.path, 'models.yml')).writeAsString(
        jsonEncode({
          'providers': {
            OmpSession.provider: {
              'baseUrl': endpoint.baseUrl,
              'api': 'anthropic-messages',
              'apiKey': 'OPEN_BAO_LOCAL_CHANNEL',
              'models': [
                {
                  'id': target.modelId,
                  'name': target.modelId,
                  'input': ['text', 'image'],
                  'contextWindow': window,
                  'maxTokens': (window ~/ 4).clamp(1024, 32768),
                },
              ],
            },
          },
        }),
      );
      final (command, prefix) = bundle == null
          ? _program(exe, environment)
          : (bundle.bun, ['--no-install', '--no-env-file', bundle.entry]);
      final process = await Process.start(
        command,
        [
          ...prefix,
          '--cwd',
          launch.cwd,
          '--mode',
          'rpc',
          '--model',
          '${OmpSession.provider}/${target.modelId}',
          if (history != null) ...[
            '--session-dir',
            history.directory.path,
            '--session-id',
            history.id,
          ] else
            '--no-session',
          '--offline',
          '--no-context-files',
          '--no-rules',
          '--no-extensions',
          '--no-skills',
          '--no-title',
          '--no-lsp',
          '--no-pty',
          '--no-tools',
          '--tools',
          launch.channelScope?.restricted() == true
              ? 'read,write,edit,glob,grep'
              : 'read,write,edit,bash,glob,grep',
          '--approval-mode',
          'always-ask',
          if (thinking != null) ...['--thinking', thinking],
        ],
        workingDirectory: home.path,
        environment: env,
        includeParentEnvironment: false,
      );
      return OmpProcess._(process, home, registry, history, retirement);
    } on Object {
      await _remove(home);
      rethrow;
    }
  }

  static Map<String, String> isolatedEnvironment(
    Map<String, String> parent,
    String home,
    String agent,
    String executable,
  ) {
    final bundle = OmpBundle.fromEntry(executable);
    final path = {
      p.dirname(bundle?.bun ?? executable),
      if (bundle == null && Platform.isMacOS) ...[
        '/opt/homebrew/bin',
        '/usr/local/bin',
      ],
      if (bundle == null && Platform.isWindows && parent['USERPROFILE'] != null)
        p.join(parent['USERPROFILE']!, '.bun', 'bin'),
      for (final dir in (parent['PATH'] ?? parent['Path'] ?? '').split(
        Platform.isWindows ? ';' : ':',
      ))
        if (p.isAbsolute(dir)) dir,
    };
    return {
      for (final e in parent.entries)
        if (const {
          'SYSTEMROOT',
          'WINDIR',
          'COMSPEC',
          'PATHEXT',
          'LANG',
          'LC_ALL',
          'SHELL',
          'TERM',
          'TZ',
          'SYSTEMDRIVE',
          'PROCESSOR_ARCHITECTURE',
          'PROGRAMFILES',
          'PROGRAMFILES(X86)',
        }.contains(e.key.toUpperCase()))
          e.key: e.value,
      'PATH': path.join(Platform.isWindows ? ';' : ':'),
      for (final name in [
        'HOME',
        'USERPROFILE',
        'APPDATA',
        'LOCALAPPDATA',
        'XDG_CONFIG_HOME',
        'XDG_DATA_HOME',
        'XDG_CACHE_HOME',
        'TEMP',
        'TMP',
        'TMPDIR',
      ])
        name: home,
      'PI_CODING_AGENT_DIR': agent,
      'PI_CONFIG_DIR': '.open-bao-${newUuid()}',
      'NO_PROXY': 'localhost,127.0.0.1',
      'no_proxy': 'localhost,127.0.0.1',
      'DO_NOT_TRACK': '1',
      'OMP_SKIP_VERSION_CHECK': '1',
      // This RPC client is the sole owner of its private OMP runtime.
      'OMP_DAEMON_DIR': p.join(home, 'daemon'),
      'OMP_DAEMON_IDLE_GRACE_MS': '350',
      'BUN_CONFIG_NO_LOAD_ENV': '1',
      if (bundle != null) 'BUN_INSTALL_CACHE_DIR': p.join(home, 'bun-cache'),
    };
  }

  static (String, List<String>) _program(String exe, Map<String, String> env) {
    if (!Platform.isWindows || !exe.toLowerCase().endsWith('.cmd')) {
      return (exe, []);
    }
    final dir = p.dirname(exe);
    for (final bin in [
      dir,
      if (env['USERPROFILE'] != null)
        p.join(env['USERPROFILE']!, '.bun', 'bin'),
      ...(env['PATH'] ?? env['Path'] ?? '').split(';'),
    ]) {
      final bun = p.join(bin, 'bun.exe');
      if (!p.isAbsolute(bun) || !File(bun).existsSync()) continue;
      for (final modules in [p.join(dir, 'node_modules'), p.dirname(dir)]) {
        final script = p.join(
          modules,
          '@oh-my-pi',
          'pi-coding-agent',
          'dist',
          'cli.js',
        );
        if (File(script).existsSync()) return (bun, [script]);
      }
    }
    throw const ClaudeUnavailable(
      'Select omp.exe, or install Bun for the npm OMP package.',
    );
  }

  // Unlike the RPC client, the optional daemon may still be *starting*
  // when the conversation ends. A cold worker can recreate a profile that
  // was already deleted. Wait only for this session's runtime directory.
  static Future<void> _retire(Directory home, OmpRetirement? owner) async {
    await waitForHelper(home, owner: owner);
    await _remove(home);
  }

  @visibleForTesting
  static Future<void> waitForHelper(
    Directory home, {
    OmpRetirement? owner,
  }) async {
    final dir = Directory(p.join(home.path, 'daemon'));
    final elapsed = Stopwatch()..start();
    final quiet = Stopwatch()..start();
    DateTime? modified;
    var requested = false;
    Future<bool> marker(String name) async =>
        await FileSystemEntity.type(
          p.join(dir.path, name),
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound;
    // OMP 19 writes a launch claim before detaching, then opens its store.
    // Hints only. Never read the database or signal a PID from a file.
    // Windows uses named pipes. An unchanged directory and no .sock files
    // cannot prove that the daemon has stopped or released its handles.
    // A cold OMP daemon can take its entire 10s connection window.
    while (elapsed.elapsed < const Duration(seconds: 10)) {
      try {
        if (await FileSystemEntity.type(dir.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          // Older releases may ignore OMP_DAEMON_DIR.
          if (elapsed.elapsed >= const Duration(seconds: 2)) return;
        } else {
          final changed = (await dir.stat()).modified;
          if (changed != modified) {
            modified = changed;
            quiet.reset();
          }
          final opened = await marker('daemon.db');
          if (!requested &&
              opened &&
              owner != null &&
              elapsed.elapsed >= const Duration(milliseconds: 450)) {
            requested = true;
            await owner.shutdown();
            quiet.reset();
          }
          final starting =
              await marker('launch.claim') &&
              !opened &&
              !await marker('start-failure.json');
          // Start the quiet interval *after* the helper boots. Allow for
          // its idle grace as well as delayed log writes and Windows locks.
          if (starting ||
              await marker('daemon.sock') ||
              await marker('touch.sock')) {
            quiet.reset();
          }
          if (quiet.elapsed >= const Duration(milliseconds: 1200)) return;
        }
      } on FileSystemException {
        // A directory or a lock may disappear during this check.
        quiet.reset();
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  static Future<void> _remove(Directory home) async {
    final timer = Stopwatch()..start();
    final limit = Duration(milliseconds: Platform.isWindows ? 9500 : 1100);
    while (true) {
      try {
        if (await home.exists()) await home.delete(recursive: true);
        return;
      } on FileSystemException {
        // On Windows a successful shutdown acknowledgement precedes the
        // release of the process cwd and SQLite file handles.
        if (timer.elapsed >= limit) return;
        await Future<void>.delayed(const Duration(milliseconds: 160));
      }
    }
  }

  void _line(String line) {
    if (_closed || line.trim().isEmpty) return;
    try {
      if (line.length > 8 * 1024 * 1024) throw const FormatException();
      final message = jsonDecode(line);
      if (message is! Map<String, Object?>) throw const FormatException();
      _out.add(message);
    } on FormatException {
      _out.addError(const FormatException('Unexpected OMP RPC frame.'));
    }
  }

  @override
  void write(Map<String, Object?> message) {
    if (_closed) throw StateError('OMP stopped.');
    final data = utf8.encode('${jsonEncode(message)}\n');
    if (data.length > 1024 * 1024) {
      throw const FormatException('Message exceeds the OMP frame limit.');
    }
    _process.stdin.add(data);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_process.stdin.close().catchError((Object _) {}));
    unawaited(_reap());
  }

  Future<void> _reap() async {
    try {
      await _process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      _process.kill();
      try {
        await _process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        _process.kill(ProcessSignal.sigkill);
      }
    }
  }

  // Schedule cleanup on process exit even if another process inherited
  // a pipe. Do not retain the RPC transport or its credentials for a recheck.
  Future<void> _observeExit(Future<void>? registered) async {
    await _process.exitCode;
    _history?.release();
    _retireHome(_home, _retirement);
    // The process may exit before its asynchronous lookup has finished.
    await registered;
    await _registry?.remove(_process.pid);
  }

  static void _retireHome(Directory home, OmpRetirement? owner) {
    LocalCliSessions.desktop.retire(
      _retire(home, owner),
      recheck: () async {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (await FileSystemEntity.type(home.path, followLinks: false) ==
            FileSystemEntityType.directory) {
          await _remove(home);
        }
      },
    );
  }

  Future<void> _ended() async {
    close();
    await _exit;
    await _out.close();
  }
}
