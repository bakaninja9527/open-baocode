@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/local_cli_sessions.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/omp_policy.dart';
import 'package:baocode/remote/remote_claude.dart' show startClaude;
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

import 'agent_fixture.dart';
import 'omp_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final exe = Platform.environment['OPEN_BAOCODE_OMP_SMOKE'];
  final skip = exe == null
      ? 'Set OPEN_BAOCODE_OMP_SMOKE to a supported OMP install.'
      : false;
  tearDownAll(LocalCliSessions.desktop.stopAll);

  final claude = Platform.environment['OPEN_BAOCODE_CLAUDE_SMOKE'];
  for (final (lead, workerEngine, compatibility) in [
    (ModelEngine.omp, ModelEngine.builtin, false),
    (ModelEngine.omp, ModelEngine.builtin, true),
    (ModelEngine.builtin, ModelEngine.omp, false),
    if (claude != null && !Platform.isWindows) ...[
      (ModelEngine.omp, ModelEngine.claude, false),
      (ModelEngine.claude, ModelEngine.omp, false),
    ],
  ]) {
    test(
      '${lead.name} hands an explicit assignment to ${workerEngine.name} and accepts one scoped report (RPC fallback $compatibility)',
      () async {
        final useCli =
            lead == ModelEngine.claude || workerEngine == ModelEngine.claude;
        final setup = await openOmpWindows(
          exe,
          OmpProfile(compatibility: compatibility),
          claude: useCli ? claude : null,
        );
        final cwd = setup.cwd.path;
        final store = ModelProviders.current;
        await store.setProjectRestricted(cwd, true);
        final enabled = SessionToolsSetting.current;
        SessionToolsSetting.current = () => true;
        final processes = <ClaudeCodeKernel>[];
        final launches = <ClaudeLaunch>[];
        late final KernelDescriptor descriptor;
        descriptor = KernelDescriptor(
          id: 'claude-code',
          label: 'Agent',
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
        final workspace = Workspace(
          kernels: [descriptor],
          projects: [Project('Sample', cwd)],
        );
        SessionTools.register(workspace);
        addTearDown(() async {
          SessionTools.unregister();
          SessionToolsSetting.current = enabled;
          workspace.dispose();
          await Future.wait([for (final process in processes) process.stopped]);
        });

        final main = workspace.newWindowAgent(cwd);
        workspace.showAgentWindows([main]);
        final session = main.session;
        final choice = session.models!;
        final parent = choice.options.firstWhere(
          (o) => o.id.contains(ompFixtureModel),
        );
        final child = choice.options.firstWhere(
          (o) => o.id.contains(ompOtherModel),
        );
        choice.onSelected(parent);
        await store.setModelChoice(
          store.planFor(parent.id).key,
          rules: setup.fixtures.keys.first.path,
        );
        session.routing!.selectEngine(engine: lead);
        session.channels!.setChannel('@first/$ompFixtureModel');
        final approvals = <String>[];
        final hits = <String>[];
        var loaded = false;
        var titleCalls = 0;
        var childCalls = 0;
        var reports = 0;
        var stage = 0;
        setup.server.listen((req) async {
          final wire = await utf8.decodeStream(req);
          final parsed = jsonDecode(wire) as Map;
          final model = '${parsed['model']}';
          final provider = req.uri.pathSegments.first;
          expect(provider, isNot('public'));
          final tools = [
            for (final schema in (parsed['tools'] as List? ?? const []))
              schema['name'] as String,
          ];
          try {
            if (req.uri.path.endsWith('/count_tokens')) {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'input_tokens': 12}));
              return await req.response.close();
            }
            expect(req.headers.value('x-api-key'), 'fixture-$provider');
            if (tools.isEmpty && parsed['max_tokens'] == 60) {
              // The lightweight engine names a conversation in a separate
              // request. It must stay on the same pinned or trusted channel.
              titleCalls++;
              expect(provider, model == ompOtherModel ? 'right' : 'first');
              if (model == ompOtherModel) {
                expect(wire.contains('PRIVATE_PARENT_CONTEXT'), isFalse);
              }
              return await answerMessages(req.response, model, 'LOCAL_TITLE');
            }
            if (model == ompOtherModel && wire.contains('ASSIGNED_WORK')) {
              childCalls++;
              hits.add('child');
              expect(provider, 'right');
              expect(wire.contains('PRIVATE_PARENT_CONTEXT'), isFalse);
              expect(wire.contains(session.sessionId!), isFalse);
              expect(wire, isNot(contains('ONLY_DEEP_FILE')));
              expect(wire, contains('ONLY_CLAUDE_FILE'));
              expect(
                tools.where(
                  (t) =>
                      t.contains('session_') && !t.endsWith('session_changes'),
                ),
                isEmpty,
              );
              return await answerMessages(
                req.response,
                model,
                'ONLY_CHILD_REPORT',
              );
            }
            if (!wire.contains('PRIVATE_PARENT_CONTEXT')) {
              return await answerMessages(req.response, model, 'NO_PARENT');
            }
            expect(provider, 'first');
            expect(model, ompFixtureModel);
            expect(wire, contains('ONLY_DEEP_FILE'));
            expect(wire, isNot(contains('ONLY_CLAUDE_FILE')));
            if (lead == ModelEngine.claude) {
              // Claude can defer host schemas until ToolSearch activates them.
              if (!loaded &&
                  tools.contains('ToolSearch') &&
                  !tools.any((t) => t.endsWith('session_new'))) {
                loaded = true;
                return await respondOmpTool(req.response, model, 'ToolSearch', {
                  'query': 'select:mcp__baocode__session_models,mcp__baocode__session_new',
                }, callId: 'load');
              }
            }
            String host(String name) => tools.singleWhere(
              (t) => t == name || t == '_$name' || t == 'mcp__baocode__$name',
            );
            hits.add('main-$stage');
            if (stage++ == 0) {
              return await respondOmpTool(
                req.response,
                model,
                host('session_models'),
                {},
                callId: 'models',
              );
            }
            if (stage == 2) {
              expect(
                (parsed['messages'] as List).last.toString(),
                contains(ompOtherModel),
              );
              return await respondOmpTool(
                req.response,
                model,
                host('session_new'),
                {
                  'model': child.id,
                  'engine': workerEngine.name,
                  'text': 'ASSIGNED_WORK',
                  'title': 'Dedicated worker',
                },
                callId: 'assign',
              );
            }
            if (wire.contains('ONLY_CHILD_REPORT')) {
              reports++;
              return await answerMessages(
                req.response,
                model,
                'REPORT_ACCEPTED',
              );
            }
            return await answerMessages(
              req.response,
              model,
              'WAITING_FOR_WORKER',
            );
          } on Object {
            await req.response.close();
            rethrow;
          }
        });
        session.send(ComposerMessage(text: 'PRIVATE_PARENT_CONTEXT'));
        for (var i = 0; i < 1300; i++) {
          if (session.lastTurnReply == 'REPORT_ACCEPTED' &&
              session.routing!.canSelectEngine) {
            break;
          }
          if (session.health.status == KernelHealthStatus.failed) break;
          final decision = session.pendingInteraction;
          if (decision is ApprovalRequest) {
            approvals.add(decision.toolName);
            session.answer(const ApprovalAnswer(ApprovalDecision.allowOnce));
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(
          session.lastTurnReply,
          'REPORT_ACCEPTED',
          reason:
              '$hits $approvals ${session.health.status} ${session.health.message} ${session.health.detail} ${parent.id} ${launches.length}',
        );
        expect(
          approvals.where((name) => name.endsWith('session_new')),
          hasLength(lead == ModelEngine.omp ? 1 : 0),
          reason: '$approvals $hits',
        );
        if (lead == ModelEngine.builtin) {
          expect(titleCalls, greaterThanOrEqualTo(1));
        }
        if (useCli) expect(launches.where((l) => l.claudeCli), hasLength(1));
        expect(childCalls, 1);
        expect(reports, 1);
        final worker = workspace.threads.singleWhere(
          (t) => t.title == 'Dedicated worker',
        );
        expect(worker.session.channels!.restricted, isTrue);
        expect(worker.session.routing!.effectiveEngine, workerEngine);
        expect(worker.session.sessionId, isNot(session.sessionId));
        expect(launches.where((l) => l.delegation != null), hasLength(1));
        expect(launches.where((l) => l.omp != null), hasLength(1));
      },
      skip: skip,
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
