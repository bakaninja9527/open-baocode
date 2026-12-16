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
import 'package:baocode/kernel/omp/omp_locator.dart';
import 'package:baocode/kernel/omp/omp_session.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/omp_policy.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/remote/remote_claude.dart' show startClaude;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show shown;
import 'agent_fixture.dart';

const ompFixtureModel = 'deepseek-v4.1-flash';
const ompOtherModel = 'claude-sonnet-4-5';

class OmpWindow {
  OmpWindow(this.name, String cwd, String ref, {bool automatic = false}) {
    kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      KernelContext(
        cwd: cwd,
        settings: {
          'model': ref,
          SelectsChannels.privateKey: 'true',
          if (!automatic) SelectsEngine.engineKey: 'omp',
        },
        workspace: () =>
            KernelWorkspace(folders: const [], instructions: 'PROJECT_$name'),
      ),
      start: (launch) async {
        launches.add(launch);
        final client = await startClaude(launch);
        if (client is OmpSession && client.server is OmpProcess) {
          profiles.add((client.server as OmpProcess).runtimeDirectory);
          sessions.add(client);
          if (client.history case final history?) histories.add(history);
        }
        return client;
      },
    );
    kernel.events.listen((event) {
      transcript.apply(event);
      if (event case TasksReported(:final tasks)) {
        for (final task in tasks) {
          observed[task.id] = task;
        }
      }
      if (event case InteractionRequested(:final request)) {
        if (request is ApprovalRequest) {
          approvals++;
          prompted.add(request.toolName);
          scheduleMicrotask(
            () => kernel.answer(
              request.id,
              ApprovalAnswer(
                approve && !blocked.contains(request.toolName)
                    ? ApprovalDecision.allowOnce
                    : ApprovalDecision.deny,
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
  final sessions = <OmpSession>[];
  final observed = <String, KernelTask>{};
  final prompted = <String>[];
  final blocked = <String>{};
  final histories = <OmpHistory>[];
  final transcript = Transcript();
  bool approve = false;
  int approvals = 0;

  Future<void> send(
    String text, {
    bool success = true,
    Duration timeout = const Duration(seconds: 62),
  }) async {
    final end = kernel.events.firstWhere((e) => e is TurnEnded);
    kernel.send(KernelTurn(id: newUuid(), text: text));
    await end.timeout(
      timeout,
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

Future<void> writeOmpFixture(HttpResponse out, String model, String path) =>
    respondOmpTool(out, model, 'write', {
      'path': path,
      'content': 'approved fixture',
    });

Future<void> respondOmpTool(
  HttpResponse out,
  String model,
  String tool,
  Map<String, Object?> args, {
  String callId = 'toolu_write',
}) async {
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
      'id': callId,
      'name': tool,
      'input': {},
    },
  });
  send('content_block_delta', {
    'index': 0,
    'delta': {'type': 'input_json_delta', 'partial_json': jsonEncode(args)},
  });
  send('content_block_stop', {'index': 0});
  send('message_delta', {
    'delta': {'stop_reason': 'tool_use', 'stop_sequence': null},
    'usage': {'output_tokens': 8},
  });
  send('message_stop', {});
  await out.close();
}

Future<
  ({
    HttpServer server,
    Directory cwd,
    Map<File, String> fixtures,
    OmpWindow a,
    OmpWindow b,
  })
>
openOmpWindows(
  String? exe,
  OmpProfile profile, {
  String? claude,
  bool testBin = false,
  bool automaticLeft = false,
  String leftModel = ompFixtureModel,
  String rightModel = ompOtherModel,
  Map<String, ProviderProtocol> protocols = const {},
}) async {
  final (:server, :cwd, :fixtures) = await openAgentFixture(
    executable: claude,
    testBin: testBin,
  );
  final previous = DataDirectory.current;
  final finder = ModelProviders.findOmp;
  DataDirectory.current = DataDirectory(p.join(cwd.parent.path, 'app data'));
  final installedHost = Platform.environment['OPEN_BAOCODE_INSTALLED_HOST'];
  ModelProviders.findOmp = installedHost == null
      ? (_) => exe
      : (configured) => OmpLocator.forHost(
          host: installedHost,
          configured: configured,
          env: const {},
          packaged: true,
        );
  final store = ModelProviders.current = ModelProviders.memory(
    providers: [
      for (final id in ['first', 'preset', 'right', 'public'])
        ModelProvider(
          id: id,
          name: id,
          auth: ProviderAuth.apiKey,
          protocol: protocols[id] ?? ProviderProtocol.anthropic,
          baseUrl: 'http://127.0.0.1:${server.port}/$id',
          models: [ProviderModel(id: id == 'right' ? rightModel : leftModel)],
        ),
    ],
  );
  await store.setOmpProfile(profile);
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
    store.planFor('@right/$rightModel').key,
    rules: fixtures.keys.elementAt(1).path,
  );
  final a = OmpWindow(
    'LEFT',
    cwd.path,
    '@first/$leftModel',
    automatic: automaticLeft,
  );
  final b = OmpWindow('RIGHT', cwd.path, '@right/$rightModel');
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
        hasLength(
          [...a.launches, ...b.launches].where((l) => l.omp != null).length,
        ),
      );
      expect(remainingHomes(), isEmpty, reason: 'after the late-write window');
    } finally {
      ModelProviders.findOmp = finder;
      DataDirectory.current = previous;
    }
  });

  return (server: server, cwd: cwd, fixtures: fixtures, a: a, b: b);
}

void verifyOmpIsolation(String? exe, {required bool compatibility}) {
  test(
    'real OMP ${compatibility ? "RPC" : "SDK"} isolates two API channels, approval, cancellation, history and restart',
    () async {
      final (:server, :cwd, :fixtures, :a, :b) = await openOmpWindows(
        exe,
        OmpProfile(compatibility: compatibility),
      );
      final hold = Completer<void>(), stalled = Completer<void>();
      final seen = <String>[];
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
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
        expect(model, right ? ompOtherModel : ompFixtureModel);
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
          return writeOmpFixture(req.response, model, '$task.txt');
        }
        await answerMessages(req.response, model, 'OK_$task');
      });
      await Future.wait([
        a.send('TASK_LEFT_FIRST'),
        b.send('TASK_RIGHT_FIRST'),
      ]);
      expect(a.sessions.single.runtime != null, !compatibility);
      expect(b.sessions.single.runtime != null, !compatibility);
      expect(a.kernel.sessionId, isNot(b.kernel.sessionId));
      expect(a.kernel.channels.actualChannel, '@preset/$ompFixtureModel');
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
      if (compatibility) {
        await LocalCliSessions.desktop.stopAll();
        expect(
          [...a.profiles, ...b.profiles].where((d) => d.existsSync()),
          isEmpty,
          reason: 'immediately after desktop quit',
        );
      }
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
