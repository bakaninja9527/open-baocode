@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/remote/remote_claude.dart' show startClaude;
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

import 'agent_fixture.dart';
import 'response_events.dart';

const _a = 'gpt-6.3-astra';
const _b = 'claude-sonnet-4-5';
const _source = '@native/$_a';
const _other = '@anthropic/$_b';
typedef _Hit = ({String id, String body, bool correctKey, String model});
Future<void> _checkWindowAgents(
  String cwd,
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
          return startClaude(launch);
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
        for (final window in windows) {
          final decision = window.session.pendingInteraction;
          if (decision is ApprovalRequest) {
            expect(decision.toolName, endsWith('session_new'));
            window.session.answer(
              const ApprovalAnswer(ApprovalDecision.allowOnce),
            );
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(
        done(),
        isTrue,
        reason: '$why: ${observed.map((e) => e.id).toList()}',
      );
    }

    await waitUntil(
      () =>
          workspace.threads
              .where((t) => t.title.startsWith('Worker '))
              .length ==
          2,
      'children',
    );
    final children = [
      for (final name in ['LEFT', 'RIGHT'])
        workspace.threads.singleWhere((t) => t.title == 'Worker $name'),
    ];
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

    expect(all.map((t) => t.session.routing!.effectiveEngine), [
      ModelEngine.codex,
      ModelEngine.claude,
      ModelEngine.claude,
      ModelEngine.codex,
    ]);
    expect(all.map((t) => t.session.channels!.actualChannel), [
      _source,
      _other,
      _other,
      _source,
    ]);

    expect(launches.where((l) => l.codex != null).length, 2);
    expect(launches.where((l) => l.claudeCli).length, 2);
    for (final h in observed) {
      expect(h.correctKey, isTrue);
      final isGPT = h.id == 'native';
      expect(h.model, isGPT ? _a : _b);
      expect(h.id, isGPT ? 'native' : 'anthropic');
      expect('ONLY_CODEX_FILE'.allMatches(h.body).length, isGPT ? 1 : 0);
      expect('ONLY_CLAUDE_FILE'.allMatches(h.body).length, isGPT ? 0 : 1);
      expect(
        h.body.contains(isGPT ? 'PROJECT_CODEX_FILE' : 'PROJECT_CLAUDE_FILE'),
        isTrue,
      );
      final own = isGPT ? 'LEFT' : 'RIGHT';
      final other = isGPT ? 'RIGHT' : 'LEFT';
      expect(h.body.contains('PARENT_${other}_CONTEXT'), isFalse);
      expect(h.body.contains('RESULT_FOR_$other'), isFalse);
      if (h.body.contains('CHILD_${other}_WORK')) {
        expect(h.body.contains('PARENT_${own}_CONTEXT'), isFalse);
      }
      if (h.body.contains('CHILD_${own}_WORK')) {
        expect(h.body.contains('PARENT_${own}_CONTEXT'), isTrue);
      }
    }
    expect(observed.where((h) => h.body.contains('RESULT_FOR_LEFT')).length, 1);
    expect(
      observed.where((h) => h.body.contains('RESULT_FOR_RIGHT')).length,
      1,
    );
  } finally {
    SessionTools.unregister();
    SessionToolsSetting.current = enabled;
    workspace.dispose();
    await Future.wait([for (final process in processes) process.stopped]);
  }
}

void main() {
  final executable = Platform.environment['OPEN_BAOCODE_CLAUDE_SMOKE'];
  final codex = Platform.environment['OPEN_BAOCODE_CODEX_SMOKE'];
  test(
    'two private windows delegate across Codex and Claude Code at the same time',
    () async {
      final (:cwd, :server, :fixtures) = await openAgentFixture(
        executable: executable,
        codex: codex,
      );
      const models = {'native': _a, 'anthropic': _b, 'public': _a};
      final store = ModelProviders.current = ModelProviders.memory(
        providers: [
          for (final entry in models.entries)
            ModelProvider(
              id: entry.key,
              name: entry.key,
              protocol: entry.key == 'anthropic'
                  ? ProviderProtocol.anthropic
                  : ProviderProtocol.openaiResponses,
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
      await store.setGlobalRule('Claude', fixtures.keys.elementAt(1).path);

      // Return a real tool call in each protocol. Neither worker can
      // report until both requests reach this server.
      var codexDelegated = false;
      var claudeDelegated = false;
      final observed = <_Hit>[];
      final barrier = Completer<void>();
      final workers = <String>{};
      server.listen((req) async {
        final id = req.uri.pathSegments.first;
        final body = await utf8.decodeStream(req);
        final parsed = jsonDecode(body) as Map;
        final model = parsed['model'].toString();
        final key = req.headers.value('x-api-key');
        final auth = req.headers.value(HttpHeaders.authorizationHeader);
        final isCodex = id == 'native';
        final context =
            body.contains('PARENT_') ||
            body.contains('CHILD_') ||
            body.contains('RESULT_FOR_');
        final project = body.contains(
          isCodex ? 'PROJECT_CODEX_FILE' : 'PROJECT_CLAUDE_FILE',
        );
        expect(id, isNot('public'));
        if (req.uri.path.endsWith('/count_tokens')) {
          // Startup counts for individual tools have no system text.
          if (parsed['tools'] case [final Map _]) {
            expect(body.contains('ONLY_CLAUDE_FILE'), isFalse);
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'input_tokens': 17}));
          await req.response.close();
          return;
        }
        if (context) {
          observed.add((
            id: id,
            body: body,
            model: model,
            correctKey: isCodex
                ? auth == 'Bearer fixture-native'
                : key == 'fixture-anthropic',
          ));
        }
        final child =
            !body.contains('PARENT_') &&
            (body.contains('CHILD_LEFT_WORK') ||
                body.contains('CHILD_RIGHT_WORK'));
        if (project && child) {
          workers.add(id);
          if (workers.length == 2 && !barrier.isCompleted) barrier.complete();
          await barrier.future.timeout(const Duration(seconds: 12));
        }
        final text = body.contains('RESULT_FOR_')
            ? 'REPORT_RECEIVED'
            : child
            ? (isCodex ? 'RESULT_FOR_RIGHT' : 'RESULT_FOR_LEFT')
            : 'PARENT_READY';
        if (isCodex) {
          req.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          final issue = !codexDelegated && body.contains('PARENT_LEFT_CONTEXT');
          codexDelegated = codexDelegated || issue;
          final events = responseEvents(
            text: text,
            toolName: issue ? 'session_new' : null,
            arguments: const {
              'model': _other,
              'text': 'CHILD_LEFT_WORK',
              'title': 'Worker LEFT',
            },
          );
          req.response.write('${events.join("\n")}\n');
          await req.response.close();
        } else if (!claudeDelegated && body.contains('PARENT_RIGHT_CONTEXT')) {
          claudeDelegated = true;
          final out = req.response;
          final arguments = {
            'model': _source,
            'title': 'Worker RIGHT',
            'text': 'CHILD_RIGHT_WORK',
          };
          out.headers.contentType = ContentType('text', 'event-stream');
          for (final data in [
            '{"type":"message_start","message":{"id":"msg_synthetic","type":"message","role":"assistant","model":"$model","content":[],"usage":{"input_tokens":10,"output_tokens":0}}}',
            '{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_right","name":"mcp__baocode__session_new","input":{}}}',
            jsonEncode({
              'type': 'content_block_delta',
              'index': 0,
              'delta': {
                'type': 'input_json_delta',
                'partial_json': jsonEncode(arguments),
              },
            }),
            '{"type":"content_block_stop","index":0}',
            '{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":1}}',
            '{"type":"message_stop"}',
          ]) {
            out.write('event: ${jsonDecode(data)['type']}\ndata: $data\n\n');
          }
          await out.close();
        } else {
          await answerMessages(req.response, model, text);
        }
      });
      await _checkWindowAgents(cwd.path, store, observed);
      expect(barrier.isCompleted, isTrue);
      expect(codexDelegated && claudeDelegated, isTrue);
      for (final entry in fixtures.entries) {
        expect(entry.key.readAsStringSync() == entry.value, isTrue);
      }
    },
    skip: executable == null || codex == null
        ? 'Set both OPEN_BAOCODE_CLAUDE_SMOKE and OPEN_BAOCODE_CODEX_SMOKE.'
        : false,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
