import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart'
    show AgentPaths, SessionStore, newUuid;
import 'package:path/path.dart' as p;

import '../../models/model_runtime_io.dart' show openCodexEndpoint;
import '../../platform/child_process_registry.dart';
import '../../platform/data_dir.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_environment.dart';
import 'codex_session.dart';
import 'codex_transport.dart';

Future<ClaudeCodeTransport> startNativeCodex(ClaudeLaunch launch) async {
  final executable = launch.codexExecutable;
  if (executable == null) {
    throw const ClaudeUnavailable(
      'Codex CLI is unavailable. Set its executable in Settings → Engines or select another engine.',
    );
  }
  if (!Directory(launch.cwd).existsSync()) throw ClaudeFolderGone(launch.cwd);
  final base = await ClaudeEnvironment.of();
  final paths = AgentPaths.from({
    ...base,
    ...ClaudeEnvironment.stateDirectory(base),
  });
  final id = launch.resume ?? newUuid();
  final file =
      (launch.resume != null ? paths.findSession(id) : null) ??
      paths.sessionFile(launch.cwd, id);
  final store = launch.resume != null && File(file).existsSync()
      ? await SessionStore.resumeAsync(
          sessionId: id,
          cwd: launch.cwd,
          file: file,
          persist: launch.persist,
        )
      : SessionStore(
          sessionId: id,
          cwd: launch.cwd,
          file: launch.persist ? file : null,
        );
  final endpoint = await openCodexEndpoint(
    launch.codex!,
    id,
    scope: launch.channelScope,
  );
  try {
    final process = await CodexProcess.start(
      executable: executable,
      cwd: launch.cwd,
      home: p.join(DataDirectory.current.path, 'codex'),
      environment: base,
      registry: _registry,
    );
    return CodexSession(
      launch: launch,
      server: process,
      store: store,
      endpoint: endpoint,
    );
  } on Object {
    endpoint.close();
    rethrow;
  }
}

final _registry = ChildProcessRegistry(
  file: File(DataDirectory.current.processRegistryFile('codex')),
  recognizes: (command) =>
      command.contains('codex') && command.contains('app-server'),
);

/// One stdio process per active conversation. Never reuse the user's
/// Codex daemon, its login, or its global instructions. Project instructions
/// are still discovered by Codex in the actual working directory.
class CodexProcess implements CodexTransport {
  CodexProcess._(this._process, this._registry, this._home) {
    unawaited(_registry?.add(_process.pid));
    _process.stdin.done.catchError((Object _) {});
    _process.stderr.drain<void>().catchError((Object _) {});
    _process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_line, onError: _out.addError, onDone: _done);
  }

  static Future<CodexProcess> start({
    required String executable,
    required String cwd,
    required String home,
    required Map<String, String> environment,
    ChildProcessRegistry? registry,
  }) async {
    if (!p.isAbsolute(executable)) {
      throw const ClaudeUnavailable('Choose an absolute Codex CLI path.');
    }
    // app-server persists SQLite state and caches even for ephemeral
    // threads. A process owns exactly one directory, never another
    // window's runtime or the user's Codex home.
    final root = await Directory(home).create(recursive: true);
    final runtime = await root.createTemp('thread-');
    final env = {...environment};
    env.removeWhere(
      (name, _) => const {
        'OPENAI_API_KEY',
        'OPENAI_BASE_URL',
        'CODEX_API_KEY',
        'CODEX_HOME',
        'CODEX_SQLITE_HOME',
        'CODEX_LOG_DIR',
        'CODEX_THREAD_ID',
        'CODEX_INTERNAL_ORIGINATOR_OVERRIDE',
        'ANTHROPIC_API_KEY',
        'ANTHROPIC_AUTH_TOKEN',
        'ANTHROPIC_BASE_URL',
      }.contains(name.toUpperCase()),
    );
    final bypass = [?env['NO_PROXY'], '127.0.0.1', 'localhost'].join(',');
    env.addAll({
      'CODEX_HOME': runtime.path,
      'NO_PROXY': bypass,
      'no_proxy': bypass,
    });
    try {
      final process = await Process.start(
        executable,
        const [
          'app-server',
          '--listen',
          'stdio://',
          '-c',
          'check_for_update_on_startup=false',
          '-c',
          'analytics.enabled=false',
        ],
        workingDirectory: cwd,
        environment: env,
        includeParentEnvironment: false,
        // npm installs codex.cmd. The only arguments are fixed CLI flags;
        // user text, model names and local routing stay on stdio.
        runInShell:
            Platform.isWindows && executable.toLowerCase().endsWith('.cmd'),
      );
      return CodexProcess._(process, registry, runtime);
    } on Object {
      await _removeHome(runtime);
      rethrow;
    }
  }

  static Future<void> _removeHome(Directory runtime) async {
    try {
      await runtime.delete(recursive: true);
    } on FileSystemException {
      // A platform helper can briefly retain a file lock as it exits.
    }
  }

  final Process _process;
  final Directory _home;
  final ChildProcessRegistry? _registry;
  final _out = StreamController<Map<String, Object?>>();
  bool _closing = false;
  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  void _line(String line) {
    if (_closing) return;
    try {
      final value = jsonDecode(line);
      if (value is Map<String, Object?>) _out.add(value);
    } on FormatException {
      // Never surface raw process output, which may contain personal data.
      _out.addError(const FormatException('Invalid Codex app-server JSON'));
    }
  }

  void _done() {
    if (!_closing) close();
    unawaited(
      _process.exitCode.then((_) async {
        await _removeHome(_home);
        await _registry?.remove(_process.pid);
        await _out.close();
      }),
    );
  }

  @override
  void write(Map<String, Object?> message) {
    if (_closing) throw StateError('Codex app-server stopped');
    _process.stdin.add(utf8.encode('${jsonEncode(message)}\n'));
  }

  @override
  void close() {
    if (_closing) return;
    _closing = true;
    unawaited(_process.stdin.close().catchError((Object _) {}));
    unawaited(
      _process.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () async {
          _process.kill();
          return _process.exitCode.timeout(
            const Duration(seconds: 2),
            onTimeout: () {
              _process.kill(ProcessSignal.sigkill);
              return -1;
            },
          );
        },
      ),
    );
  }
}
