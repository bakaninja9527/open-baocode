@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/claude_code/claude_path_setting.dart';
import 'package:baocode/kernel/claude_code/claude_settings_file.dart';
import 'package:baocode/kernel/claude_code/dart_core_transport_io.dart';
import 'package:baocode/kernel/claude_code/process_transport_io.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/model_runtime.dart';
import 'package:baocode/network/network_proxy_io.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show shown;

const _a = 'deepseek-v4.1-flash';
const _b = 'claude-sonnet-4-5';
const _backup = 'vendor/deepseek-v4.1-flash-20261201';
const _source = '@deep/$_a';
const _other = '@anthropic/$_b';
const _preset = '@preset/$_backup';

typedef _Hit = ({String id, String body, bool correctKey, String model});

class _Window {
  _Window(this.id, String cwd, String ref, bool cli, {bool restricted = true}) {
    kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      KernelContext(
        cwd: cwd,
        settings: {
          'model': ref,
          if (restricted) SelectsChannels.privateKey: 'true',
        },
        workspace: () =>
            KernelWorkspace(folders: const [], instructions: 'WINDOW_$id'),
      ),
      start: (launch) {
        launches.add(launch);
        return cli
            ? ProcessTransport.start(launch)
            : DartCoreTransport.start(launch);
      },
    );
    kernel.events.listen(transcript.apply);
  }
  final String id;
  late final ClaudeCodeKernel kernel;
  final transcript = Transcript();
  final launches = <ClaudeLaunch>[];
  int turn = 0;

  Future<void> send() async {
    final task = 'TASK_${id}_${++turn}';
    final end = kernel.events.firstWhere((event) => event is TurnEnded);
    kernel.send(
      KernelTurn(
        id: '00000000-1111-4222-8aaa-${(id.codeUnitAt(0) * 100 + turn).toString().padLeft(12, '0')}',
        text: task,
      ),
    );
    await end.timeout(
      const Duration(seconds: 25),
      onTimeout: () => throw StateError(
        '$id timeout: ${kernel.health.status} ${shown(transcript).map((line) => line.substring(0, line.length.clamp(0, 130)))}',
      ),
    );
    for (var i = 0; i < 240 && !kernel.channels.canSelectChannel; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(kernel.channels.canSelectChannel, isTrue, reason: '$id still busy');
    expect(
      shown(transcript),
      contains('text: REPLY_$task'),
      reason: '$id · ${kernel.health.status}',
    );
  }
}

Future<void> _answer(HttpResponse out, String model, String text) async {
  out.headers.contentType = ContentType('text', 'event-stream');
  for (final data in [
    '{"type":"message_start","message":{"id":"msg_$text","type":"message","role":"assistant","model":"$model","content":[],"usage":{"input_tokens":10,"output_tokens":0}}}',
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

/// Use the same entry points as Open in New Window, with two session_new
/// handoffs in flight. Each child chooses its model and reports to its own
/// window, even though all four processes share a project and a CLI home.
Future<void> _checkWindowAgents(
  String cwd,
  bool cli,
  ModelProviders store,
  List<_Hit> observed,
) async {
  final enabled = SessionToolsSetting.current;
  SessionToolsSetting.current = () => true;
  final processes = <ClaudeCodeKernel>[];
  final launches = <ClaudeLaunch>[];
  late final KernelDescriptor descriptor;
  descriptor = KernelDescriptor(
    id: 'claude-code',
    label: 'Claude Code',
    description: '',
    icon: Icons.terminal,
    create: (context) {
      final kernel = ClaudeCodeKernel(
        descriptor,
        context,
        start: (launch) {
          launches.add(launch);
          return cli
              ? ProcessTransport.start(launch)
              : DartCoreTransport.start(launch);
        },
      );
      processes.add(kernel);
      return kernel;
    },
  );
  await store.setProjectRestricted(cwd, true);
  final workspace = Workspace(
    kernels: [descriptor],
    projects: [Project('Sample', cwd)],
  );
  SessionTools.register(workspace);
  try {
    final left = workspace.newWindowAgent(cwd);
    final right = workspace.newWindowAgent(cwd);
    workspace.showAgentWindows([left, right]);
    expect(left, isNot(same(right)));
    final windows = [left, right];
    for (final (i, thread) in windows.indexed) {
      final name = i == 0 ? 'LEFT' : 'RIGHT';
      workspace.rename(thread, name);
      final session = thread.session;
      final ref = i == 0 ? _source : _other;
      expect(session.channels!.restricted, isTrue);
      final choice = session.models!;
      choice.onSelected(choice.options.firstWhere((o) => o.id == ref));
      session.send(ComposerMessage(text: 'PARENT_${name}_CONTEXT'));
    }
    Future<void> waitUntil(bool Function() done, String why) async {
      for (var i = 0; i < 800 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(
        done(),
        isTrue,
        reason: '$why: ${observed.map((e) => e.id).toList()}',
      );
    }

    await waitUntil(
      () => windows.every(
        (t) =>
            t.id != null &&
            t.session.lastTurnReply == 'PARENT_READY' &&
            t.session.channels!.canSelectChannel,
      ),
      'parents',
    );
    Future<AgentThread> delegate(
      AgentThread thread,
      String name,
      String ref,
    ) async {
      final response = await ClaudeSdkTools.handle({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'session_new',
          'arguments': {
            'text': 'CHILD_${name}_WORK',
            'model': ref,
            'title': 'Worker $name',
          },
        },
      }, ClaudeSdkCall(cwd: cwd, sessionId: thread.id, restricted: true));
      final content =
          (((response['result'] as Map)['content'] as List).single
                  as Map)['text']
              as String;
      expect(content, startsWith('Started:'));
      final id = RegExp(r'Started: (\S+) in').firstMatch(content)![1];
      return SessionTools.threadOf(workspace, id!)!;
    }

    final children = await Future.wait([
      delegate(left, 'LEFT', _source),
      delegate(right, 'RIGHT', _other),
    ]);
    expect(children[0], isNot(same(children[1])));
    await waitUntil(
      () => windows.every(
        (t) =>
            t.session.lastTurnReply == 'REPORT_RECEIVED' &&
            t.session.channels!.canSelectChannel,
      ),
      'delivery',
    );
    final all = [...windows, ...children];
    expect(all.map((t) => t.id).toSet(), hasLength(4));
    expect(all.every((t) => t.session.channels!.restricted), isTrue);
    expect(
      all.every(
        (t) =>
            t.session.routing!.effectiveEngine ==
            (cli ? ModelEngine.claude : ModelEngine.builtin),
      ),
      isTrue,
    );
    expect(
      launches.map((l) => l.env!['ANTHROPIC_AUTH_TOKEN']).toSet().length,
      launches.length,
    );
    expect(children.first.session.channels!.actualChannel, _preset);
    expect(children.last.session.channels!.actualChannel, _other);
    expect(left.session.channels!.actualChannel, _source);
    expect(right.session.channels!.actualChannel, _other);
    final reports = <String>{};
    final workers = <String>{};
    for (final hit in observed) {
      expect(hit.correctKey, isTrue);
      expect(hit.id, isNot('public'));
      final right = hit.id == 'anthropic';
      final own = right ? 'RIGHT' : 'LEFT';
      final foreign = right ? 'LEFT' : 'RIGHT';
      expect(hit.body.contains('PARENT_${foreign}_CONTEXT'), isFalse);
      expect(hit.body.contains('CHILD_${foreign}_WORK'), isFalse);
      expect(hit.body.contains('RESULT_FOR_$foreign'), isFalse);
      expect(
        hit.body.contains(right ? 'ONLY_DEEP_FILE' : 'ONLY_CLAUDE_FILE'),
        isFalse,
      );
      if (!hit.body.contains('BOTH_PROJECT_RULE')) continue;
      expect(
        (right ? 'ONLY_CLAUDE_FILE' : 'ONLY_DEEP_FILE')
            .allMatches(hit.body)
            .length,
        hit.id == 'preset' ? 0 : 1,
      );
      if (hit.body.contains('RESULT_FOR_$own')) {
        reports.add(own);
        expect(hit.body.contains('PARENT_${own}_CONTEXT'), isTrue);
      }
      if (hit.body.contains('CHILD_${own}_WORK')) {
        workers.add(own);
        expect(hit.body.contains('PARENT_${own}_CONTEXT'), isFalse);
      }
    }
    expect(workers, {'LEFT', 'RIGHT'});
    expect(reports, {'LEFT', 'RIGHT'});
  } finally {
    SessionTools.unregister();
    SessionToolsSetting.current = enabled;
    workspace.dispose();
    await Future.wait([for (final process in processes) process.stopped]);
  }
}

void main() {
  final executable = Platform.environment['OPEN_BAOCODE_CLAUDE_SMOKE'];
  for (final cli in [false, true]) {
    test(
      'two same-project sessions isolate simultaneous launch, retries, switching and restart (CLI: $cli)',
      () async {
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
          File(p.join(home, 'DeepSeek.md')): 'ONLY_DEEP_FILE',
          File(p.join(config.path, 'CLAUDE.md')): 'ONLY_CLAUDE_FILE',
          File(p.join(cwd.path, 'CLAUDE.md')): 'BOTH_PROJECT_RULE',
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
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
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
        ClaudeCore.current = () => cli ? ClaudeCore.cli : ClaudeCore.builtin;
        if (cli) ClaudePathSetting.current = () => executable;
        ProcessTransport.registry = ClaudeProcessRegistry(
          file: File(p.join(home, 'registry.json')),
          lookup: (_) async => null,
          signal: (_) => false,
        );
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final windows = <_Window>[];
        addTearDown(() async {
          for (final window in windows) {
            window.kernel.dispose();
          }
          await Future.wait([
            for (final window in windows) window.kernel.stopped,
          ]);
          await ProcessTransport.stopAll();
          await stopModelProxy();
          await server.close(force: true);
          HttpOverrides.global = previous;
          ModelProviders.current.dispose();
          ModelProviders.current = old;
          ClaudeCore.current = core;
          ClaudePathSetting.current = path;
          ClaudeEnvironment.use(null);
          ProcessTransport.registry = registry;
          ClaudeSettingsFile.parent = previousParent;
          settings.dispose();
          await root.delete(recursive: true);
        });
        const models = {
          'deep': _a,
          'anthropic': _b,
          'preset': _backup,
          'public': _a,
        };
        final store = ModelProviders.current = ModelProviders.memory(
          providers: [
            for (final entry in models.entries)
              ModelProvider(
                id: entry.key,
                name: entry.key,
                auth: ProviderAuth.apiKey,
                baseUrl: 'http://127.0.0.1:${server.port}/${entry.key}',
                env: {'TEST_ROUTE': entry.key},
                models: [ProviderModel(id: entry.value)],
              ),
          ],
        );
        await store.setAutoRules(false);
        await store.setGroupAutomatically(true);
        for (final provider in store.providers) {
          await store.setKey(provider.id, 'fixture-${provider.id}');
          await store.setChannelRule(
            'provider:${provider.id}',
            ChannelRule(
              priority: provider.id == 'public' ? 0 : 100,
              preset: provider.id == 'preset',
              trust: provider.id == 'public'
                  ? null
                  : ChannelRule.fingerprint(provider),
            ),
          );
        }
        await store.setModelChoice(
          store.planFor(_source).key,
          rules: fixtures.keys.first.path,
        );
        await store.setGlobalRule(
          cli ? 'Claude' : 'builtin',
          fixtures.keys.elementAt(1).path,
        );
        final hits = <_Hit>[];
        final side = <_Hit>[];
        final observed = <_Hit>[];
        final workersReady = Completer<void>();
        final workers = <String>{};
        final both = Completer<void>();
        final pending = <String>{};
        server.listen((req) async {
          final id = req.uri.pathSegments.first;
          final body = await utf8.decodeStream(req);
          final model = (jsonDecode(body) as Map)['model'].toString();
          final key = req.headers.value('x-api-key');
          if (body.contains('_CONTEXT') ||
              body.contains('_WORK') ||
              body.contains('RESULT_FOR_')) {
            observed.add((
              id: id,
              body: body,
              model: model,
              correctKey: key == 'fixture-$id',
            ));
            final who = id == 'anthropic' ? 'RIGHT' : 'LEFT';
            final isWorker = body.contains('CHILD_${who}_WORK');
            if (isWorker && body.contains('BOTH_PROJECT_RULE')) {
              workers.add(who);
              if (workers.length == 2 && !workersReady.isCompleted) {
                workersReady.complete();
              }
              await workersReady.future.timeout(const Duration(seconds: 15));
              if (id == 'deep') {
                req.response.statusCode = 503;
                req.response.write('temporarily unavailable');
                await req.response.close();
                return;
              }
            }
            final result = body.contains('RESULT_FOR_')
                ? 'REPORT_RECEIVED'
                : isWorker
                ? 'RESULT_FOR_$who'
                : 'PARENT_READY';
            await _answer(req.response, model, result);
            return;
          }
          final task = RegExp(r'TASK_[A-Z]_\d+')
              .allMatches(body)
              .lastOrNull
              ?.group(0);
          final primary = task != null && body.contains('WINDOW_');
          if (task != null) {
            (primary ? hits : side).add((
              id: id,
              body: body,
              model: model,
              correctKey: key == 'fixture-$id',
            ));
            if (primary && (task == 'TASK_A_1' || task == 'TASK_B_1')) {
              pending.add(task);
              if (pending.length == 2 && !both.isCompleted) both.complete();
              await both.future.timeout(const Duration(seconds: 15));
            }
          }
          if (primary && task == 'TASK_A_1' && id == 'deep') {
            req.response.statusCode = 429;
            req.response.write('{"error":{"message":"quota exceeded"}}');
            await req.response.close();
            return;
          }
          await _answer(req.response, model, 'REPLY_${task ?? 'other'}');
        });
        final a = _Window('A', cwd.path, _source, cli);
        final b = _Window('B', cwd.path, _other, cli);
        windows.addAll([a, b]);
        await Future.wait([a.send(), b.send()]);
        expect(both.isCompleted, isTrue);
        expect(
          a.kernel.effectiveEngine,
          cli ? ModelEngine.claude : ModelEngine.builtin,
        );
        expect(b.kernel.effectiveEngine, a.kernel.effectiveEngine);
        expect(a.kernel.sessionId, isNotNull);
        expect(a.kernel.sessionId, isNot(b.kernel.sessionId));
        expect(a.kernel.channels.actualChannel, _preset);
        expect(b.kernel.channels.actualChannel, _other);
        final aEnv = a.launches.single.env!;
        final bEnv = b.launches.single.env!;
        expect(
          aEnv['ANTHROPIC_AUTH_TOKEN'] == bEnv['ANTHROPIC_AUTH_TOKEN'],
          isFalse,
        );
        expect(aEnv['TEST_ROUTE'], 'deep');
        expect(bEnv['TEST_ROUTE'], 'anthropic');
        expect(aEnv['ANTHROPIC_MODEL'], _a);
        expect(bEnv['ANTHROPIC_MODEL'], _b);
        expect(hits.where((h) => h.id == 'deep').length, 1);
        expect(hits.where((h) => h.id == 'preset').length, 1);
        final originalB = b.kernel.sessionId;
        a.kernel.channels.setChannel(_source);
        await Future.wait([a.send(), b.send()]);
        expect(a.kernel.channels.actualChannel, _source);
        a.kernel.restart();
        await Future.wait([a.send(), b.send()]);
        a.kernel.model.select(_other);
        await Future.wait([a.send(), b.send()]);
        expect(a.kernel.channels.actualChannel, _other);
        expect(a.kernel.sessionId, isNot(originalB));
        expect(a.kernel.channels.pinnedChannel, isNull);
        a.kernel.model.select(_source);
        await Future.wait([a.send(), b.send()]);
        expect(a.kernel.channels.actualChannel, _source);
        expect(b.launches, hasLength(1));
        expect(b.kernel.sessionId, originalB);
        for (final hit in side) {
          expect(hit.correctKey, isTrue);
          expect(hit.id, isNot('public'));
          expect(
            hit.body.contains('TASK_A_') && hit.body.contains('TASK_B_'),
            isFalse,
          );
          if (hit.body.contains('TASK_B_')) expect(hit.id, 'anthropic');
        }
        for (final hit in hits) {
          expect(hit.model, models[hit.id]);
          expect(
            hit.correctKey,
            isTrue,
            reason: 'wrong channel header: ${hit.id}',
          );
          expect(hit.id, isNot('public'));
          final fromA = hit.body.contains('WINDOW_A');
          if (!fromA) expect(hit.id, 'anthropic');
          final who = fromA ? 'A' : 'B';
          final other = fromA ? 'B' : 'A';
          for (final own in [
            'WINDOW_$who',
            'BOTH_PROJECT_RULE',
            'TASK_${who}_1',
          ]) {
            expect(
              hit.body.contains(own),
              isTrue,
              reason: '${hit.id} missing $own',
            );
          }
          for (final foreign in [
            'WINDOW_$other',
            'TASK_${other}_',
            'REPLY_TASK_${other}_',
          ]) {
            expect(
              hit.body.contains(foreign),
              isFalse,
              reason: '${hit.id} received $foreign',
            );
          }
          for (final key in ['ONLY_DEEP_FILE', 'ONLY_CLAUDE_FILE']) {
            final expected = key == 'ONLY_DEEP_FILE' ? 'deep' : 'anthropic';
            expect(
              key.allMatches(hit.body).length,
              hit.id == expected ? 1 : 0,
              reason: '${hit.id} · $key',
            );
          }
        }
        for (final w in windows) {
          w.kernel.release();
        }
        await Future.wait([for (final w in windows) w.kernel.stopped]);
        await _checkWindowAgents(cwd.path, cli, store, observed);
        expect(workersReady.isCompleted, isTrue);
        for (final entry in fixtures.entries) {
          expect(
            entry.key.readAsStringSync() == entry.value,
            isTrue,
            reason: 'source modified: ${p.basename(entry.key.path)}',
          );
        }
      },
      skip: cli && executable == null
          ? 'Set OPEN_BAOCODE_CLAUDE_SMOKE for the local CLI.'
          : false,
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
