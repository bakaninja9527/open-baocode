import 'dart:async';
import 'dart:convert';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:baocode/kernel/codex/codex_session.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/model_runtime.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';

import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/delegation_log.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel/fake_codex_server.dart';

void main() {
  FakeCodexServer? native;
  final launches = <ClaudeLaunch>[];
  final processes = <_OwnSession>[];
  late KernelDescriptor kernel;
  kernel = KernelDescriptor(
    id: 'claude-code',
    label: 'Claude Code',
    icon: Icons.auto_awesome_rounded,
    description: '',
    create: (context) => ClaudeCodeKernel(
      kernel,
      context,
      providerEnvironment: (provider, model) async => {
        'ANTHROPIC_BASE_URL': 'http://127.0.0.1:1',
      },
      start: (launch) async {
        launches.add(launch);
        if (launch.codex != null && native != null) {
          return CodexSession(
            launch: launch,
            server: native!,
            store: SessionStore(
              sessionId: launch.resume ?? 'native-test',
              cwd: launch.cwd,
            ),
            endpoint: (
              baseUrl: 'http://127.0.0.1:1',
              token: 'test-local',
              close: () {},
            ),
          );
        }
        final id = launch.resume ?? 'session-${launches.length}';
        final process = _OwnSession(
          await MockClaudeCodeTransport.start(launch),
          id,
        );
        processes.add(process);
        return process;
      },
    ),
  );
  late Workspace workspace;
  late String app;
  var on = true;

  setUp(() {
    native = null;
    launches.clear();
    processes.clear();
    on = true;
    SessionToolsSetting.current = () => on;
    // As Git spells it (macOS's temp folder is a link).
    app = Directory.systemTemp
        .createTempSync('session-tools')
        .resolveSymbolicLinksSync();
    workspace = Workspace(kernels: [kernel], projects: [Project('app', app)]);
    SessionTools.register(workspace);
  });

  tearDown(() {
    SessionTools.unregister();
    SessionToolsSetting.current = () => false;
    workspace.dispose();
    Directory(app).deleteSync(recursive: true);
  });

  Future<List<String>> offered(String cwd, {String? from}) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/list',
    }, ClaudeSdkCall(cwd: cwd, sessionId: from));
    return [
      for (final tool
          in ((answer['result'] as Map)['tools'] as List).cast<Map>())
        tool['name'] as String,
    ];
  }

  Future<String> call(
    String tool,
    Map<String, Object?> arguments, {
    String? from,
  }) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'tools/call',
      'params': {'name': tool, 'arguments': arguments},
    }, ClaudeSdkCall(cwd: app, sessionId: from));
    final result = answer['result'] as Map;
    return ((result['content'] as List).single as Map)['text'] as String;
  }

  /// [thread] started (its session known) and its turn stopped: the
  /// mock's own runs long.
  Future<void> settle(AgentThread thread) async {
    for (var i = 0; i < 500 && thread.session.sessionId == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    thread.session.stop();
    for (var i = 0; i < 500 && thread.session.isStreaming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test(
    'only with the setting on, and not to the app\'s own agents (#934)',
    () async {
      expect(await offered(app), containsAll(SessionTools.names));
      workspace.appFolderRoot = p.join(app, 'bots');
      expect(
        await offered(p.join(app, 'bots', 'mia')),
        isNot(contains('session_list')),
      );
      on = false;
      expect(await offered(app), isNot(contains('session_list')));
      // On unless turned off.
      expect(SessionToolsSetting.enabled(null), isTrue);
      expect(SessionToolsSetting.enabled(SessionToolsSetting.off), isFalse);
    },
  );

  test('an agent lists and reads the others, not itself; hands one work '
      'once, said so', () async {
    final lead = workspace.startAgent(workspace.projectAt(app));
    lead.session.send(const ComposerMessage(text: 'coordinate'));
    await settle(lead);
    final tests = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(tests, 'Tests');
    tests.session.send(const ComposerMessage(text: 'run the tests'));
    await settle(tests);
    final leadId = lead.id!;
    final testsId = SessionTools.idOf(tests);

    final listed = await call('session_list', {}, from: leadId);
    expect(listed, contains('$testsId | app | Tests | idle'));
    expect(listed, isNot(contains(SessionTools.idOf(lead))));

    final started = launches.length;
    final read = await call('session_read', {'session': testsId}, from: leadId);
    expect(read, startsWith('"Tests" in app'));
    expect(read, contains('User: run the tests'));
    // Read, not woken.
    expect(launches, hasLength(started));

    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'and lint',
      }, from: leadId),
      startsWith('Sent: it is on it'),
    );
    await settle(tests);
    final sent = [
      for (var i = 0; i < tests.session.itemCount; i++)
        if (tests.session.itemAt(i) case UserMessageItem(:final text)) text,
    ];
    expect(sent, contains('and lint'));
    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'and lint',
      }, from: leadId),
      startsWith('Not delivered: the same message'),
    );
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(lead),
        'text': 'x',
      }, from: leadId),
      endsWith('That is this conversation.'),
    );

    expect(
      await call('session_wait', {
        'session': testsId,
        'seconds': 10,
      }, from: leadId),
      startsWith('$testsId ("Tests") is done.'),
    );

    // At work: queued behind its turn, not cutting it short.
    tests.session.send(const ComposerMessage(text: 'and the docs'));
    for (var i = 0; i < 500 && !tests.session.isStreaming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'then the changelog',
      }, from: leadId),
      startsWith('Queued'),
    );
    expect(tests.session.isStreaming, isTrue);
    expect(
      [for (final (_, message) in tests.session.queued) message.text],
      ['then the changelog'],
    );
    tests.session.stop();
  });

  /// [test] true, in time.
  Future<void> until(bool Function() test, {int seconds = 15}) async {
    for (var i = 0; i < seconds * 50 && !test(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(test(), isTrue);
  }

  /// The messages another agent sent [thread], by who sent them.
  List<(String, String)> fromAgents(AgentThread thread) => [
    for (var i = 0; i < thread.session.itemCount; i++)
      if (thread.session.itemAt(i) case UserMessageItem(
        :final text,
        fromAgent: final from?,
      ))
        (from, text),
  ];

  /// A lead agent, started and stopped: its approvals [permission].
  Future<AgentThread> lead({String permission = 'dontAsk'}) async {
    final lead = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(lead, 'Lead');
    final permissions = lead.session.permissions!;
    permissions.onSelected(
      permissions.options.firstWhere((option) => option.id == permission),
    );
    lead.session.send(const ComposerMessage(text: 'coordinate'));
    await settle(lead);
    return lead;
  }

  AgentThread started(String answer) {
    final id = RegExp(r'Started: (\S+) in').firstMatch(answer)![1];
    return SessionTools.threadOf(workspace, id!)!;
  }

  Future<FakeCodexServer> withNative() async {
    final previous = ModelProviders.current;
    final find = ModelProviders.findCodex;
    final providers = ModelProviders.memory(
      providers: const [
        ModelProvider(
          id: 'relay',
          name: 'Relay',
          protocol: ProviderProtocol.openaiResponses,
          baseUrl: 'https://relay.invalid',
          models: [
            ProviderModel(id: 'gpt-6.3-astra'),
            ProviderModel(
              id: 'claude-opus',
              protocol: ProviderProtocol.anthropic,
            ),
          ],
        ),
      ],
    );
    await providers.setAutoRules(false);
    final gpt = File(p.join(app, 'gpt.md'))..writeAsStringSync('GPT_ONLY');
    final claude = File(p.join(app, 'claude.md'))
      ..writeAsStringSync('CLAUDE_ONLY');
    await providers.setGlobalRule('GPT', gpt.path);
    await providers.setGlobalRule('Claude', claude.path);
    ModelProviders.current = providers;
    ModelProviders.findCodex = (_) => '/fake/codex';
    addTearDown(() {
      ModelProviders.current = previous;
      ModelProviders.findCodex = find;
    });
    return native = FakeCodexServer();
  }

  test(
    'session tools isolate lists, messages, tasks and late reports',
    () async {
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() async {
        await stopModelProxy();
        HttpOverrides.global = overrides;
      });
      final server = await withNative();
      final providers = ModelProviders.current;
      await providers.setChannelRule(
        'provider:relay',
        ChannelRule(
          trust: ChannelRule.fingerprint(providers.provider('relay')!),
        ),
      );
      final shared = await lead();
      final boss = await lead();
      boss.session.channels!.setRestricted(true);
      expect(workspace.isRestricted(boss), isTrue);
      expect(workspace.isRestricted(shared), isFalse);
      expect(
        await call('session_list', {}, from: shared.id),
        isNot(contains(boss.id)),
      );
      expect(
        await call('session_list', {}, from: boss.id),
        isNot(contains(shared.id)),
      );
      for (final tool in [
        'session_read',
        'session_wait',
        'session_send',
        'session_changes',
      ]) {
        final answer = await call(tool, {
          'session': shared.id,
          if (tool == 'session_send') 'text': 'private-code',
        }, from: boss.id);
        expect(answer, contains('restricted and shared'));
      }
      expect(fromAgents(shared), isEmpty);
      server.onTurn = (s) {
        s.text('private-result');
      };
      final answer = await call('session_new', {
        'model': '@relay/gpt-6.3-astra',
        'engine': 'codex',
        'text': 'private-code',
      }, from: boss.id);
      expect(answer, startsWith('Started:'));
      final child = started(answer);
      expect(child.session.channels!.restricted, isTrue);
      await until(() => server.starts.isNotEmpty);
      expect(launches.last.channelScope!.restricted(), isTrue);
      expect(
        await call('session_read', {'session': child.id}, from: shared.id),
        contains('restricted and shared'),
      );
      boss.session.channels!.setRestricted(false);
      server.complete();
      await until(() => !child.session.isStreaming);
      await pumpEventQueue();
      expect(fromAgents(boss), isEmpty);
      expect(fromAgents(shared), isEmpty);
    },
  );

  test('delegated and main logical models share file overrides, preset skips only that attempt', () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() async {
      await stopModelProxy();
      HttpOverrides.global = overrides;
    });
    final server = await withNative();
    final providers = ModelProviders.current;
    const ref = '@relay/gpt-6.3-astra';
    const backup = '@other/gpt-6.3-astra-20261201';
    await providers.save(
      const ModelProvider(
        id: 'other',
        name: 'Other',
        protocol: ProviderProtocol.openaiResponses,
        baseUrl: 'https://other.invalid',
        models: [ProviderModel(id: 'gpt-6.3-astra-20261201')],
      ),
    );
    await providers.setGroupAutomatically(true);
    await providers.setChannelRule(
      'provider:other',
      const ChannelRule(preset: true),
    );
    final file = File(p.join(app, 'custom.md'))
      ..writeAsStringSync('CHILD_CUSTOM');
    final plan = providers.planFor(ref);
    await providers.setModelChoice(plan.key, rules: file.path);
    final boss = await lead(permission: 'default');
    server.onTurn = (s) {
      s.text('review sent');
      s.complete();
    };
    final answer = await call('session_new', {
      'text': 'review the changes',
      'model': ref,
    }, from: boss.id);
    expect(answer, startsWith('Started:'));
    final child = started(answer);
    await until(() => fromAgents(boss).isNotEmpty);
    final launch = launches.firstWhere((l) => l.codex != null);
    expect(child.session.routing!.effectiveEngine, ModelEngine.codex);
    expect(launch.instructions ?? '', isNot(contains('CHILD_CUSTOM')));
    final scope = launch.channelScope!;
    final channels = scope.candidates(ref, responsesOnly: true);
    expect(channels.map((c) => c.ref), [ref, backup]);
    String instructions(int i) =>
        scope.body(
              {'instructions': 'PROJECT'},
              channels[i],
              responses: true,
            )['instructions']!
            as String;
    expect(
      instructions(0),
      allOf(
        contains('CHILD_CUSTOM'),
        contains('PROJECT'),
        isNot(contains('GPT_ONLY')),
      ),
    );
    expect(instructions(1), 'PROJECT');
    expect(instructions(0), contains('CHILD_CUSTOM'));
    expect(providers.planFor(backup).profile, file.path);
    expect(boss.session.routing!.effectiveEngine, ModelEngine.claude);
    child.session.channels!.setChannel(backup);
    final refused = await call('session_send', {
      'session': child.id,
      'model': '@relay/claude-opus',
      'text': 'switch the channel',
    }, from: boss.id);
    expect(refused, contains('pinned'));
    expect(child.session.channels!.pinnedChannel, backup);
  });

  for (final fail in [false, true]) {
    test(
      'Claude coordinator receives native Codex child report (failure=$fail)',
      () async {
        final server = await withNative();
        final boss = await lead(permission: 'default');
        server.onTurn = (s) {
          if (fail) {
            s.complete(status: 'failed', error: 'worker disconnected');
          } else {
            s.text('Codex child completed');
            s.complete();
          }
        };
        final answer = await call('session_new', {
          'text': 'check the result',
          'title': 'Native child',
          'model': '@relay/gpt-6.3-astra',
          'engine': 'codex',
          'rules': 'auto',
        }, from: boss.id);
        expect(answer, startsWith('Started:'));
        final child = started(answer);
        await until(() => fromAgents(boss).isNotEmpty);
        expect(child.session.routing!.effectiveEngine, ModelEngine.codex);
        expect(server.starts, hasLength(1));
        expect(
          launches.firstWhere((l) => l.codex != null).instructions,
          contains('GPT_ONLY'),
        );
        expect(
          launches.firstWhere((l) => l.codex != null).instructions,
          isNot(contains('CLAUDE_ONLY')),
        );
        final report = fromAgents(boss).single;
        expect(
          report.$2,
          contains(fail ? 'worker disconnected' : 'Codex child completed'),
        );
        if (fail) expect(child.session.queued.single.$2.retryOnly, isTrue);
      },
    );
  }

  for (final useRole in [true, false]) {
    test(
      'Codex coordinator delegates through dynamic tools to Claude and gets the reply (role=$useRole)',
      () async {
        final server = await withNative();
        if (useRole) {
          final providers = ModelProviders.current;
          await providers.save(
            providers
                .provider('relay')!
                .copyWith(roles: const ProviderRoles(subagent: 'claude-opus')),
          );
          await providers.setEngine('@relay/claude-opus', ModelEngine.claude);
        }
        server.onTurn = (s) {
          if (s.starts.length == 1) {
            s.send('item/tool/call', {
              'tool': 'session_new',
              'callId': 'child-request',
              'arguments': {
                'text': 'review (quick)',
                if (!useRole) 'model': '@relay/claude-opus',
                if (!useRole) 'engine': 'claude',
                'title': 'Claude child',
              },
            }, id: 57);
          } else {
            s.text('Received');
            s.complete();
          }
        };
        server.onReply = (s) {
          s.text('Waiting');
          s.complete();
        };
        final boss = workspace.startAgent(workspace.projectAt(app));
        workspace.rename(boss, 'Codex lead');
        final models = boss.session.models!;
        models.onSelected(
          models.options.firstWhere((m) => m.id == '@relay/gpt-6.3-astra'),
        );
        boss.session.send(const ComposerMessage(text: 'delegate'));
        await until(() => server.replies.isNotEmpty, seconds: 4);
        expect(jsonEncode(server.replies.single), contains('Started:'));
        await until(() => server.starts.length == 2, seconds: 4);
        expect(jsonEncode(server.starts.last), contains('All looked at.'));
        expect(fromAgents(boss).single.$2, _quickReply);
        final worker = launches.firstWhere((l) => l.claudeCli);
        expect(worker.instructions, contains('CLAUDE_ONLY'));
        expect(worker.instructions, isNot(contains('GPT_ONLY')));
        expect(boss.session.routing!.effectiveEngine, ModelEngine.codex);
      },
    );
  }

  test(
    'invalid child routes and unapproved rule files never start work',
    () async {
      final server = await withNative();
      final boss = await lead();
      final count = launches.length;
      for (final options in [
        {'engine': 'codex', 'model': '@relay/claude-opus'},
        {'engine': 'agy', 'model': '@relay/gpt-6.3-astra'},
        {'rules': '/tmp/private'},
        {'rules': 'GPT', 'model': '@relay/claude-opus'},
      ]) {
        expect(
          await call('session_new', {'text': 'no', ...options}, from: boss.id),
          isNot(startsWith('Started:')),
        );
      }
      expect(server.starts, isEmpty);
      expect(launches, hasLength(count));
    },
  );

  test(
    'session_send reports a pending instruction after the worker exits',
    () async {
      final parent = await lead();
      final child = workspace.startAgent(workspace.projectAt(app));
      workspace.rename(child, 'Worker');
      child.session.send(const ComposerMessage(text: 'active'));
      await until(
        () => child.session.sessionId != null && child.session.isStreaming,
      );
      final id = SessionTools.idOf(child);
      final process = processes.last;
      // Retain the next message in the mock CLI without acknowledging a start.
      process.holdNext = true;
      final result = await call('session_send', {
        'session': id,
        'text': 'pending instruction',
      }, from: parent.id);
      expect(result, startsWith('Queued'));
      await until(() => child.session.queued.length == 1);
      process._emit(ClaudeExit.message(1, 'connection closed'));
      await until(() => !child.session.isStreaming);
      expect(child.session.queued.single.$2.retryOnly, isTrue);
      final read = await call('session_read', {'session': id}, from: parent.id);
      expect(
        read,
        contains(
          'Not delivered or interrupted (manual retry): pending instruction',
        ),
      );
      final standing = await call('session_wait', {
        'session': id,
        'seconds': 10,
      }, from: parent.id).timeout(const Duration(seconds: 3));
      expect(standing, contains('Manual retry required'));
      expect(standing, isNot(contains('still working')));
    },
  );

  test('a conversation started reports back by itself, its reply whole, '
      'as its card: once', () async {
    final boss = await lead();
    final answer = await call('session_new', {
      'text': 'look at the tests (quick)',
      'title': 'Tests',
    }, from: boss.id);
    expect(answer, startsWith('Started: '));
    final tests = started(answer);
    expect(tests.title, 'Tests');
    // As the lead's, its approvals; as its card, the message.
    expect(tests.session.selected(KernelChoiceKind.permission), 'dontAsk');
    await until(() => fromAgents(tests).isNotEmpty);
    expect(fromAgents(tests).single, ('Lead', 'look at the tests (quick)'));
    expect(
      await call('session_list', {'mine': true}, from: boss.id),
      allOf(contains('| Tests |'), endsWith('| yours')),
    );

    // Done: told the lead, with all it said.
    await until(() => fromAgents(boss).isNotEmpty);
    final (from, report) = fromAgents(boss).single;
    expect(from, 'Tests');
    // As the user reads it: what it said, whole.
    expect(report, _quickReply);
    // Each card names the conversation it came from; the lead's steps and
    // cards, the one it handed work to.
    UserMessageItem card(AgentThread thread) => [
      for (var i = 0; i < thread.session.itemCount; i++)
        if (thread.session.itemAt(i) case final UserMessageItem item
            when item.fromAgent != null)
          item,
    ].first;
    expect(card(tests).fromSession, boss.id);
    expect(card(boss).fromSession, tests.id);
    expect(SessionTools.handedFrom(boss.session, workspace), [tests]);
    await settle(boss);

    // Waited on: said by the wait, not told again.
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(tests),
        'text': 'and the docs (quick)',
      }, from: boss.id),
      startsWith('Sent'),
    );
    final waited = await call('session_wait', {
      'sessions': [SessionTools.idOf(tests)],
      'seconds': 10,
    }, from: boss.id);
    expect(
      waited,
      '${SessionTools.idOf(tests)} ("Tests") is done.\nIts reply:\n\n'
      '$_quickReply',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), hasLength(1));

    expect(
      await call('session_changes', {
        'session': SessionTools.idOf(tests),
      }, from: boss.id),
      'It edited no files.',
    );
  });

  test('one waiting on the user says what for; not written to then; '
      'stopped by the lead, not reported', () async {
    final boss = await lead(permission: 'default');
    final tests = started(
      await call('session_new', {
        'text': 'fix the input (ask)',
        'title': 'Input',
      }, from: boss.id),
    );
    // It asks the user: told the lead.
    await until(() => fromAgents(boss).isNotEmpty);
    final (_, report) = fromAgents(boss).single;
    expect(report, 'Which one?\n- This\n- That');
    await settle(boss);
    // Answering it is the user's.
    expect(tests.session.pendingInteraction, isNotNull);
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(tests),
        'text': 'pick the first',
      }, from: boss.id),
      startsWith('Not delivered: it waits on the user. It asks them'),
    );
    final read = await call('session_read', {
      'session': SessionTools.idOf(tests),
      'full': true,
    }, from: boss.id);
    expect(read, contains('Only the user can answer it.'));
    expect(read, contains('From "Lead": fix the input (ask)'));
    expect(
      await call('session_read', {
        'session': SessionTools.idOf(tests),
        'skip': 1,
      }, from: boss.id),
      endsWith('From "Lead": fix the input (ask)'),
    );

    expect(
      await call('session_stop', {
        'session': SessionTools.idOf(tests),
      }, from: boss.id),
      'Stopped.',
    );
    await until(() => !tests.session.isStreaming);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), hasLength(1));
  });

  test('a model picked by its id, another refused with those there are; '
      'a worktree on a branch of its own', () async {
    final boss = await lead();
    expect(
      await call('session_new', {'text': 'x', 'model': 'gpt-0'}, from: boss.id),
      allOf(contains('No model "gpt-0"'), contains('sonnet')),
    );
    final quick = started(
      await call('session_new', {
        'text': 'a look (quick)',
        'model': 'sonnet',
      }, from: boss.id),
    );
    expect(quick.session.selected(KernelChoiceKind.model), 'sonnet');
    // Those there are, as the user picks them; it says which it is on.
    expect(
      await call('session_models', const {}, from: boss.id),
      allOf(contains('sonnet | Sonnet 5'), contains('haiku | Haiku 4.5')),
    );
    expect(
      await call('session_list', const {}, from: boss.id),
      contains('Sonnet 5 (sonnet)'),
    );
    // Moved to another with what it is sent.
    await until(() => fromAgents(boss).isNotEmpty);
    await settle(quick);
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(quick),
        'text': 'another look (quick)',
        'model': 'haiku',
      }, from: boss.id),
      startsWith('Sent'),
    );
    expect(quick.session.selected(KernelChoiceKind.model), 'haiku');

    Future<void> git(List<String> arguments) async {
      final result = await Process.run('git', arguments, workingDirectory: app);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    await git(['init', '-q']);
    await git([
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      'commit',
      '-q',
      '--allow-empty',
      '-m',
      'first',
    ]);
    final worktree = '$app-fix-login';
    addTearDown(() {
      if (Directory(worktree).existsSync()) {
        Directory(worktree).deleteSync(recursive: true);
      }
    });
    final answer = await call('session_new', {
      'text': 'fix the login (quick)',
      'worktree': 'fix/login',
    }, from: boss.id);
    expect(
      answer,
      contains('It works in $worktree, on the new branch fix/login.'),
    );
    expect(Directory(worktree).existsSync(), isTrue);
    final fixing = started(answer);
    await until(() => fromAgents(fixing).isNotEmpty);
    expect(
      fromAgents(fixing).single.$2,
      startsWith('Work in $worktree (branch fix/login'),
    );
  });

  test('turned off, an agent at work can no longer act on the others, '
      'and those it handed work report nothing', () async {
    final boss = await lead();
    final tests = started(
      await call('session_new', {'text': 'fix the input'}, from: boss.id),
    );
    await until(() => tests.session.isStreaming);
    on = false;
    expect(
      await call('session_list', const {}, from: boss.id),
      'No tool session_list.',
    );
    // Its turn over: not told.
    await settle(tests);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), isEmpty);
  });

  test('session_rename updates another conversation without waking or interrupting it', () async {
    final boss = await lead();
    final worker = started(
      await call('session_new', {
        'title': 'Initial Name',
        'text': 'long running task',
      }, from: boss.id),
    );
    await until(
      () => worker.session.sessionId != null && worker.session.isStreaming,
    );
    final workerId = SessionTools.idOf(worker);
    final launchesBefore = launches.length;

    // Rename while running: does not stop or queue a message.
    final renamed = await call('session_rename', {
      'session': workerId,
      'title': '  Auth Refactor  ',
    }, from: boss.id);
    expect(
      renamed,
      'Renamed $workerId from "Initial Name" to "Auth Refactor".',
    );
    expect(worker.title, 'Auth Refactor');
    expect(worker.session.isStreaming, isTrue);
    expect(worker.session.queued, isEmpty);
    expect(launches, hasLength(launchesBefore));

    // Reflected in session_list right away.
    final listed = await call('session_list', const {}, from: boss.id);
    expect(listed, contains('$workerId | app | Auth Refactor | running'));

    // Same name again is a clean no-op.
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': 'Auth Refactor',
      }, from: boss.id),
      'Already named "Auth Refactor".',
    );

    // Idle conversation can be renamed without waking it.
    await settle(worker);
    final afterSettle = launches.length;
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': 'Auth Refactor Done',
      }, from: boss.id),
      'Renamed $workerId from "Auth Refactor" to "Auth Refactor Done".',
    );
    expect(worker.title, 'Auth Refactor Done');
    expect(launches, hasLength(afterSettle));

    // Empty title and self-rename are rejected.
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': '   ',
      }, from: boss.id),
      contains('title is empty'),
    );
    expect(
      await call('session_rename', {
        'session': SessionTools.idOf(boss),
        'title': 'Nope',
      }, from: boss.id),
      contains('That is this conversation.'),
    );
  });

  test('on reopen recover an unsent, verified report only once without restarting the worker', () async {
    final boss = await lead();
    final child = workspace.newWindowAgent(app);
    child.session.send(const ComposerMessage(text: 'worker (quick)'));
    await until(
      () =>
          child.session.lastTurnReply == _quickReply &&
          !child.session.isStreaming,
    );
    final workerId = child.id!;
    final launchesBefore = launches.length;
    Assignment receipt(String id, String message) => Assignment(
      id: id,
      parent: boss.id!,
      child: workerId,
      delivery: ChatSession.newTurnId(),
      restricted: false,
      review: true,
    )..finish(message, error: false);
    SessionTools.unregister();
    workspace.delegations.restore([
      receipt('ready', _quickReply).toJson(),
      receipt('changed', 'another answer').toJson(),
      (receipt(
        'uncertain',
        _quickReply,
      )..state = DeliveryState.dispatching).toJson(),
      (receipt(
        'interrupted',
        _quickReply,
      )..state = DeliveryState.running).toJson(),
    ]);
    SessionTools.register(workspace);
    await until(() => fromAgents(boss).isNotEmpty);
    expect(fromAgents(boss).single.$2, contains(_quickReply));
    expect(fromAgents(boss).single.$2, contains('expired'));
    expect(launches.length, launchesBefore);
    await settle(boss);
    await pumpEventQueue();
    final records = {
      for (final r in workspace.delegations.records) r.id: r.state,
    };
    expect(records, {
      'ready': DeliveryState.accepted,
      'changed': DeliveryState.uncertain,
      'uncertain': DeliveryState.uncertain,
      'interrupted': DeliveryState.interrupted,
    });
    SessionTools.unregister();
    SessionTools.register(workspace);
    await pumpEventQueue();
    expect(fromAgents(boss), hasLength(1));
    expect(child.id, workerId);
    expect(child.session.lastTurnReply, _quickReply);
  });

  test(
    'concurrent cross-session assignments are bounded before any await',
    () async {
      final boss = await lead();
      final results = await Future.wait([
        for (var i = 0; i < 5; i++)
          call('session_new', {
            'title': 'Child $i',
            'text': 'Check $i',
          }, from: boss.id),
      ]);
      expect(results.where((r) => r.startsWith('Started:')), hasLength(4));
      expect(results.where((r) => r.contains('Four delegated')), hasLength(1));
      final workers = workspace.asidesOf(boss);
      expect(workers, hasLength(4));
      await until(
        () => workers.every((w) => w.id != null && w.session.isStreaming),
      );
      expect(workers.map((w) => w.id).toSet(), hasLength(4));
      for (final worker in workers) {
        expect(workspace.delegationOf(worker), isNotNull);
        expect(
          await call('session_stop', {'session': worker.id}, from: boss.id),
          startsWith('Stopped'),
        );
      }
      expect(
        workspace.delegations.records.every(
          (a) => a.state == DeliveryState.revoked,
        ),
        isTrue,
      );
    },
  );

  test('a pre-existing conversation regains delegation only after its assigned turn', () async {
    final boss = await lead(), other = await lead();
    expect(await offered(app, from: other.id), contains('session_new'));
    expect(
      await call('session_send', {
        'session': other.id,
        'text': 'follow up',
      }, from: boss.id),
      startsWith('Sent'),
    );
    expect(await offered(app, from: other.id), isNot(contains('session_new')));
    expect(
      await call('session_new', {'text': 'nested'}, from: other.id),
      'No tool session_new.',
    );
    await until(() => other.session.isStreaming);
    await settle(other);
    await until(
      () => workspace.delegations.records.first.state != DeliveryState.running,
    );
    expect(await offered(app, from: other.id), contains('session_new'));
  });

  test('session_new nests child under caller (same or cross-project, one level '
      'deep) and persists once its id arrives', () async {
    final otherRoot = Directory.systemTemp
        .createTempSync('session-tools-other')
        .resolveSymbolicLinksSync();
    addTearDown(() => Directory(otherRoot).deleteSync(recursive: true));
    final otherDir = p.join(otherRoot, 'other');
    Directory(otherDir).createSync();
    await workspace.openFolder(otherDir);
    final other = workspace.projectAt(otherDir);

    final boss = await lead();
    final childAnswer = await call('session_new', {
      'text': 'child task (quick)',
      'title': 'Child',
    }, from: boss.id);
    final child = started(childAnswer);
    // Nested immediately, even before its session id is assigned.
    expect(workspace.parentOf(child), same(boss));
    expect(workspace.asidesOf(boss), contains(same(child)));
    expect(workspace.asidesAt(boss), isEmpty);

    await until(() => child.id != null);
    expect(workspace.parentOf(child), same(boss));
    expect(workspace.asidesByParent[boss], contains(same(child)));

    // Cross-project child also nests under the same parent.
    final crossAnswer = await call('session_new', {
      'text': 'cross project task (quick)',
      'project': 'other',
      'title': 'Cross',
    }, from: boss.id);
    final cross = started(crossAnswer);
    expect(cross.project, other);
    expect(workspace.parentOf(cross), same(boss));

    // No flattened grandchildren: capabilities are checked both before and
    // after the CLI has received the list. Detaching does not grant them.
    final tools = await offered(app, from: child.id);
    for (final name in const [
      'session_new',
      'session_send',
      'session_stop',
      'session_rename',
      'session_read',
      'session_wait',
      'session_list',
      'session_models',
    ]) {
      expect(tools, isNot(contains(name)));
      expect(
        await call(name, {'session': cross.id, 'text': 'no'}, from: child.id),
        'No tool $name.',
      );
      await expectLater(
        ClaudeSdkTools.called('mcp__baocode__$name')!.run({
          'session': cross.id,
          'text': 'no',
        }, ClaudeSdkCall(cwd: app, sessionId: child.id)),
        throwsStateError,
      );
    }
    expect(tools, contains('session_changes'));
    for (final input in [
      {'session': boss.id},
      {'session': cross.id, 'scope': 'history'},
      {'scope': 'uncommitted'},
    ]) {
      expect(
        await call('session_changes', input, from: child.id),
        contains('Only changes from the assigned conversation'),
      );
    }
    expect(workspace.asidesOf(boss), [same(child), same(cross)]);

    // Detaching promotes it back to a top-level conversation.
    workspace.detach(cross);
    expect(workspace.parentOf(cross), isNull);
    expect(workspace.asidesOf(boss), [same(child)]);
  });
}

/// The mock's, each launch under a session id of its own. A message with
/// "(quick)" in it is answered at once, [_quickReply]; one with "(ask)",
/// with a question for the user at once: not the mock's long run.
class _OwnSession implements ClaudeCodeTransport {
  _OwnSession(this._inner, this._id) {
    _inner.messages.listen(_out.add, onDone: _out.close);
  }

  final ClaudeCodeTransport _inner;
  final String _id;
  final _out = StreamController<Map<String, Object?>>.broadcast();

  /// A quick turn under way.
  bool _running = false;
  bool holdNext = false;
  int _count = 0;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream.map(
    (message) => message.containsKey('session_id')
        ? {...message, 'session_id': _id}
        : message,
  );

  void _emit(Map<String, Object?> message) {
    if (!_out.isClosed) _out.add({...message, 'session_id': _id});
  }

  @override
  void write(Map<String, Object?> message) {
    if (holdNext && message['type'] == 'user') {
      holdNext = false;
      return;
    }
    final text = switch (message) {
      {'type': 'user', 'message': {'content': final List<Object?> content}} =>
        content.whereType<Map<Object?, Object?>>().map((b) => b['text']).join(),
      _ => '',
    };
    if (text.contains('(quick)') || text.contains('(ask)')) {
      final uuid = message['uuid'] as String;
      _running = true;
      _emit({'type': 'system', 'subtype': 'init', 'model': 'claude-opus-5-5'});
      _emit({...message, 'isReplay': true});
      _emit({
        'type': 'command_lifecycle',
        'command_uuid': uuid,
        'state': 'started',
      });
      if (text.contains('(ask)')) {
        final id = 'toolu_q${++_count}';
        final input = {
          'questions': [
            {
              'question': 'Which one?',
              'header': 'Pick',
              'options': [
                {'label': 'This', 'description': ''},
                {'label': 'That', 'description': ''},
              ],
              'multiSelect': false,
            },
          ],
        };
        _emit({
          'type': 'assistant',
          'message': {
            'id': 'msg_q$_count',
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'id': id,
                'name': 'AskUserQuestion',
                'input': input,
              },
            ],
          },
          'parent_tool_use_id': null,
        });
        _emit({
          'type': 'control_request',
          'request_id': 'perm_q$_count',
          'request': {
            'subtype': 'can_use_tool',
            'tool_name': 'AskUserQuestion',
            'input': input,
            'tool_use_id': id,
            'requires_user_interaction': true,
          },
        });
        return;
      }
      Timer(const Duration(milliseconds: 100), () {
        if (!_running) return;
        _running = false;
        _emit({
          'type': 'assistant',
          'message': {
            'id': 'msg_q${++_count}',
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': _quickReply},
            ],
          },
          'parent_tool_use_id': null,
        });
        _result();
      });
      return;
    }
    if (message
        case {
          'type': 'control_request',
          'request_id': final String id,
          'request': {'subtype': 'interrupt'},
        }
        when _running) {
      _running = false;
      _emit({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': id, 'response': {}},
      });
      _result(error: true);
      return;
    }
    _inner.write(message);
  }

  void _result({bool error = false}) => _emit({
    'type': 'result',
    'subtype': error ? 'error_during_execution' : 'success',
    'is_error': false,
    'total_cost_usd': 0.01,
    'usage': {'input_tokens': 10, 'output_tokens': 10},
  });

  @override
  void close() => _inner.close();

  @override
  Future<void> get exited => _inner.exited;
}

const _quickReply = 'All looked at.\n\nThe tests pass, and the docs are fine.';
