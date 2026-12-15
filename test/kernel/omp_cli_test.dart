@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show newUuid;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/kernel/local_cli_sessions.dart';
import 'package:baocode/kernel/omp/native_omp.dart';
import 'package:baocode/kernel/omp/omp_history.dart';
import 'package:baocode/kernel/omp/omp_session.dart';
import 'package:baocode/kernel/omp/omp_locator.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/remote/remote_claude.dart' show startClaude;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show shown;
import 'agent_fixture.dart';

const _model = 'deepseek-v4.1-flash';
const _other = 'claude-sonnet-4-5';

class _Window {
  _Window(this.name, String cwd, String ref) {
    kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      KernelContext(
        cwd: cwd,
        settings: {
          'model': ref,
          SelectsChannels.privateKey: 'true',
          SelectsEngine.engineKey: 'omp',
        },
        workspace: () =>
            KernelWorkspace(folders: const [], instructions: 'PROJECT_$name'),
      ),
      start: (launch) async {
        launches.add(launch);
        final client = await startClaude(launch);
        if (client is OmpSession && client.server is OmpProcess) {
          profiles.add((client.server as OmpProcess).runtimeDirectory);
          if (client.history case final history?) histories.add(history);
        }
        return client;
      },
    );
    kernel.events.listen((event) {
      transcript.apply(event);
      if (event case InteractionRequested(:final request)) {
        if (request is ApprovalRequest) {
          approvals++;
          scheduleMicrotask(
            () => kernel.answer(
              request.id,
              ApprovalAnswer(
                approve ? ApprovalDecision.allowOnce : ApprovalDecision.deny,
              ),
            ),
          );
        }
      }
    });
  }
  final String name;
  late final ClaudeCodeKernel kernel;
  final launches = <ClaudeLaunch>[];
  final profiles = <Directory>[];
  final histories = <OmpHistory>[];
  final transcript = Transcript();
  bool approve = false;
  int approvals = 0;

  Future<void> send(String text, {bool success = true}) async {
    final end = kernel.events.firstWhere((e) => e is TurnEnded);
    kernel.send(KernelTurn(id: newUuid(), text: text));
    await end.timeout(
      const Duration(seconds: 62),
      onTimeout: () {
        throw StateError(
          '$name did not finish: ${kernel.health.status} ${shown(transcript).take(5)}',
        );
      },
    );
    await Future<void>.delayed(Duration.zero);
    for (var i = 0; i < 200 && !kernel.canSelectEngine; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    expect(kernel.canSelectEngine, isTrue, reason: '$name still busy');
    if (success) {
      expect(
        shown(transcript),
        contains('text: OK_$text'),
        reason: '$name ${kernel.health.status}',
      );
    }
  }
}

Future<void> _write(HttpResponse out, String model, String path) async {
  out.headers.contentType = ContentType('text', 'event-stream');
  void send(String kind, Map<String, Object?> fields) {
    out.write(
      'event: $kind\ndata: ${jsonEncode({'type': kind, ...fields})}\n\n',
    );
  }

  send('message_start', {
    'message': {
      'id': 'msg_write',
      'type': 'message',
      'role': 'assistant',
      'model': model,
      'content': [],
      'usage': {'input_tokens': 18, 'output_tokens': 0},
    },
  });
  send('content_block_start', {
    'index': 0,
    'content_block': {
      'type': 'tool_use',
      'id': 'toolu_write',
      'name': 'write',
      'input': {},
    },
  });
  send('content_block_delta', {
    'index': 0,
    'delta': {
      'type': 'input_json_delta',
      'partial_json': jsonEncode({'path': path, 'content': 'approved fixture'}),
    },
  });
  send('content_block_stop', {'index': 0});
  send('message_delta', {
    'delta': {'stop_reason': 'tool_use', 'stop_sequence': null},
    'usage': {'output_tokens': 8},
  });
  send('message_stop', {});
  await out.close();
}

void main() {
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

  test(
    'real OMP isolates two API channels, approval, cancellation, history and restart',
    () async {
      final (:server, :cwd, :fixtures) = await openAgentFixture();
      final previous = DataDirectory.current;
      final finder = ModelProviders.findOmp;
      DataDirectory.current = DataDirectory(
        p.join(cwd.parent.path, 'app data'),
      );
      ModelProviders.findOmp = (_) => exe;
      final store = ModelProviders.current = ModelProviders.memory(
        providers: [
          for (final id in ['first', 'preset', 'right', 'public'])
            ModelProvider(
              id: id,
              name: id,
              auth: ProviderAuth.apiKey,
              baseUrl: 'http://127.0.0.1:${server.port}/$id',
              models: [ProviderModel(id: id == 'right' ? _other : _model)],
            ),
        ],
      );
      await store.setAutoRules(false);
      await store.setGroupAutomatically(true);
      await store.setGlobalRule('OMP', fixtures.keys.first.path);
      for (final item in store.providers) {
        await store.setKey(item.id, 'fixture-${item.id}');
        await store.setChannelRule(
          'provider:${item.id}',
          ChannelRule(
            priority: item.id == 'public'
                ? 0
                : item.id == 'preset'
                ? 150
                : 50,
            preset: item.id == 'preset',
            trust: item.id == 'public' ? null : ChannelRule.fingerprint(item),
          ),
        );
      }
      await store.setModelChoice(
        store.planFor('@right/$_other').key,
        rules: fixtures.keys.elementAt(1).path,
      );
      final a = _Window('LEFT', cwd.path, '@first/$_model');
      final b = _Window('RIGHT', cwd.path, '@right/$_other');
      final hold = Completer<void>(), stalled = Completer<void>();
      final seen = <String>[];
      // Describe only the owning test window and the stage of cleanup.
      // Do not put profile paths, contents or arbitrary file names in CI.
      List<String> remainingHomes() => [
        for (final window in [a, b])
          for (final (index, dir) in window.profiles.indexed)
            if (dir.existsSync())
              '${window.name}/$index '
                  'config=${File(p.join(dir.path, 'agent', 'models.yml')).existsSync()} '
                  'claim=${File(p.join(dir.path, 'daemon', 'launch.claim')).existsSync()} '
                  'store=${File(p.join(dir.path, 'daemon', 'daemon.db')).existsSync()}',
      ];
      addTearDown(() async {
        if (!hold.isCompleted) hold.complete();
        a.kernel.dispose();
        b.kernel.dispose();
        try {
          await Future.wait([a.kernel.stopped, b.kernel.stopped]);
          await LocalCliSessions.desktop.flush();
          // A late detached worker must not recreate an already deleted profile.
          await Future<void>.delayed(const Duration(milliseconds: 800));
          final all = [...a.profiles, ...b.profiles];
          expect(
            all.map((d) => d.path).toSet(),
            hasLength(a.launches.length + b.launches.length),
          );
          expect(
            remainingHomes(),
            isEmpty,
            reason: 'after the late-write window',
          );
        } finally {
          ModelProviders.findOmp = finder;
          DataDirectory.current = previous;
        }
      });
      final writes = <String>{};
      server.listen((req) async {
        final body = await utf8.decodeStream(req);
        final id = req.uri.pathSegments.first;
        final payload = jsonDecode(body) as Map;
        final model = payload['model'] as String;
        final right = id == 'right';
        expect(id, isNot('public'));
        expect(req.headers.value('x-api-key'), 'fixture-$id');
        expect(model, right ? _other : _model);
        expect('BOTH_PROJECT_RULE'.allMatches(body).length, 1);
        expect(
          'PROJECT_${right ? 'RIGHT' : 'LEFT'}'.allMatches(body).length,
          1,
        );
        expect(body, isNot(contains(right ? 'LEFT' : 'RIGHT')));
        final local = right ? 'ONLY_CLAUDE_FILE' : 'ONLY_DEEP_FILE';
        expect(local.allMatches(body).length, id == 'preset' ? 0 : 1);
        expect(
          body,
          isNot(contains(right ? 'ONLY_DEEP_FILE' : 'ONLY_CLAUDE_FILE')),
        );
        expect(body, isNot(contains('OPEN_BAO_LOCAL_CHANNEL')));
        final task = RegExp(r'TASK_(?:LEFT|RIGHT)_[A-Z]+')
            .allMatches(body)
            .last[0]!;
        if (task == 'TASK_LEFT_RESUME') {
          expect(
            body,
            isNot(contains('This conversation began with another model')),
          );
          final turns = (jsonDecode(body)['messages'] as List).where(
            (m) => m['role'] == 'user',
          );
          expect(
            turns.where((m) => m.toString().contains('TASK_LEFT_FIRST')),
            hasLength(1),
          );
        }
        seen.add('$id $task');
        if (id == 'first' && task == 'TASK_LEFT_FIRST') {
          req.response.statusCode = 429;
          req.response.write('limited');
          await req.response.close();
          return;
        }
        if (task.endsWith('CANCEL')) {
          if (!stalled.isCompleted) stalled.complete();
          await hold.future;
          await req.response.close();
          return;
        }
        if ((task.endsWith('ALLOW') || task.endsWith('DENY')) &&
            writes.add(task)) {
          return _write(req.response, model, '$task.txt');
        }
        await answerMessages(req.response, model, 'OK_$task');
      });
      await Future.wait([
        a.send('TASK_LEFT_FIRST'),
        b.send('TASK_RIGHT_FIRST'),
      ]);
      expect(a.kernel.sessionId, isNot(b.kernel.sessionId));
      expect(a.kernel.channels.actualChannel, '@preset/$_model');
      expect(a.launches.single.env, isNull);
      expect(a.launches.single.ompExecutable, exe);
      expect(seen.where((e) => e.startsWith('first')), hasLength(1));
      expect(a.histories.single.id, isNot(b.histories.single.id));
      final first = a.histories.single;
      a.kernel.restart();
      await a.send('TASK_LEFT_RESUME');
      expect(a.histories.last.resumed, isTrue);
      expect(a.histories.last.id, first.id);
      expect(b.profiles.single.existsSync(), isTrue);
      final nativeLog = File(a.histories.last.resumeFile!).readAsStringSync();
      for (final marker in [
        'ONLY_DEEP_FILE',
        'ONLY_CLAUDE_FILE',
        'BOTH_PROJECT_RULE',
        'fixture-first',
        'fixture-preset',
        'TASK_RIGHT_FIRST',
      ]) {
        expect(nativeLog, isNot(contains(marker)));
      }
      await b.send('TASK_RIGHT_DENY');
      expect(b.approvals, 1);
      expect(
        File(p.join(cwd.path, 'TASK_RIGHT_DENY.txt')).existsSync(),
        isFalse,
      );
      b.approve = true;
      await b.send('TASK_RIGHT_ALLOW');
      expect(b.approvals, 2);
      expect(
        File(p.join(cwd.path, 'TASK_RIGHT_ALLOW.txt')).readAsStringSync(),
        'approved fixture',
      );
      final cancel = a.send('TASK_LEFT_CANCEL', success: false);
      await stalled.future.timeout(const Duration(seconds: 10));
      a.kernel.cancel();
      await b.send('TASK_RIGHT_CONTINUE');
      await cancel;
      hold.complete();
      a.kernel.restart();
      await a.send('TASK_LEFT_AGAIN');
      expect(b.launches, hasLength(1));
      expect(b.profiles.single.existsSync(), isTrue);
      expect(a.launches, hasLength(greaterThan(2)));
      // The interrupted request cannot be mistaken for a committed checkpoint.
      expect(a.histories.last.resumed, isFalse);
      await LocalCliSessions.desktop.stopAll();
      expect(
        remainingHomes(),
        isEmpty,
        reason: 'immediately after desktop quit',
      );
      for (final entry in fixtures.entries) {
        expect(entry.key.readAsStringSync(), entry.value);
      }
    },
    skip: exe == null
        ? 'Set OPEN_BAOCODE_OMP_SMOKE to an OMP executable.'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
