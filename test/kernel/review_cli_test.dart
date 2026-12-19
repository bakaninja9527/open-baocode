@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/review/change_review.dart';
import 'package:baocode/chat/review/review_store_io.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/remote/remote_claude.dart' show startClaude;
import 'package:baocode/workspace/delegation_log.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'agent_fixture.dart';
import 'response_events.dart';

const _codex = 'gpt-6.3-astra';
const _claude = 'claude-sonnet-4-5';
const _need = '请把 timeout.txt 的超时从 60 调成 90，保留其余修改。';
const _ask = '请让 Claude Code 独立审查一下刚才的修改，只给意见。';
const _read = 'mcp__baocode__session_changes';

const _expectedDiff =
    '--- a/timeout.txt\n+++ b/timeout.txt\n@@ -1 +1 @@\n-60\n+90\n';

// The random turn ID can contain "-30" or "-45". Check the actual tool
// result sent back to Claude, including every line of its diff.
String _reviewDiff(List messages) {
  final results = [
    for (final message in messages)
      if (message case {'role': 'user', 'content': final List content})
        for (final block in content)
          if (block case {
            'type': 'tool_result',
            'tool_use_id': 'toolu_review',
            'content': final result,
          })
            result,
  ];
  final raw = switch (results.single) {
    final String text => text,
    [{'type': 'text', 'text': final String text}] => text,
    _ => throw const FormatException('Expected one textual review result.'),
  };
  final value = jsonDecode(raw) as Map;
  expect(value['path'], 'timeout.txt');
  expect(value['segment'], 0);
  expect(value['view'], 'diff');
  expect(value.containsKey('next'), isFalse);
  return value['text'] as String;
}

Future<void> _fetch(HttpResponse out, String model, String id) async {
  out.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
  for (final data in [
    '{"type":"message_start","message":{"id":"msg_review","type":"message","role":"assistant","model":"$model","content":[],"usage":{"input_tokens":10,"output_tokens":0}}}',
    '{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_review","name":"$_read","input":{}}}',
    jsonEncode({
      'type': 'content_block_delta',
      'index': 0,
      'delta': {
        'type': 'input_json_delta',
        'partial_json': jsonEncode({
          'snapshot': id,
          'segment': 0,
          'view': 'diff',
        }),
      },
    }),
    '{"type":"content_block_stop","index":0}',
    '{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":1}}',
    '{"type":"message_stop"}',
  ]) {
    out.write('event: ${jsonDecode(data)['type']}\ndata: $data\n\n');
  }
  await out.close();
}

void main() {
  test('a turn id cannot supply or invalidate a diff line', () {
    List messages(String patch) => [
      {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_review',
            'content': jsonEncode({
              'segment': 0,
              'path': 'timeout.txt',
              'view': 'diff',
              'turns': ['e3860eb9-b6e6-4514-b6a0-3bb1c64c7edb'],
              'text': patch,
            }),
          },
        ],
      },
    ];
    expect(_reviewDiff(messages(_expectedDiff)), _expectedDiff);
    for (final different in ['-30\n+90', '-45\n+90', '-60\n+100']) {
      final patch = _expectedDiff.replaceFirst('-60\n+90', different);
      expect(_reviewDiff(messages(patch)), isNot(_expectedDiff));
    }
  });

  final exe = Platform.environment['OPEN_BAOCODE_CLAUDE_SMOKE'];
  final codex = Platform.environment['OPEN_BAOCODE_CODEX_SMOKE'];
  test(
    'Codex hands Claude Code a frozen dirty edit, read-only and exactly once',
    () async {
      final (:cwd, :server, :fixtures) = await openAgentFixture(
        executable: exe,
        codex: codex,
      );
      String git(List<String> args) {
        final r = Process.runSync(
          'git',
          ['-c', 'core.autocrlf=false', ...args],
          workingDirectory: cwd.path,
          environment: {
            'GIT_CONFIG_NOSYSTEM': '1',
            'GIT_CONFIG_GLOBAL': p.join(cwd.parent.path, 'empty'),
          },
        );
        expect(r.exitCode, 0, reason: '${r.stderr}');
        return r.stdout as String;
      }

      final file = File(p.join(cwd.path, 'timeout.txt'));
      git(['init', '-q']);
      file.writeAsStringSync('30\n');
      git(['add', 'timeout.txt']);
      git([
        '-c',
        'user.name=fixture',
        '-c',
        'user.email=test@example.invalid',
        'commit',
        '-qm',
        'base',
      ]);
      file.writeAsStringSync('45\n');
      git(['add', 'timeout.txt']);
      file.writeAsStringSync('60\n');

      final providers = ModelProviders.current = ModelProviders.memory(
        providers: [
          for (final id in ['native', 'private', 'public'])
            ModelProvider(
              id: id,
              name: id,
              protocol: id == 'native'
                  ? ProviderProtocol.openaiResponses
                  : ProviderProtocol.anthropic,
              auth: ProviderAuth.apiKey,
              baseUrl: 'http://127.0.0.1:${server.port}/$id',
              models: [ProviderModel(id: id == 'native' ? _codex : _claude)],
            ),
        ],
      );
      await providers.setAutoRules(false);
      await providers.setGroupAutomatically(true);
      for (final provider in providers.providers) {
        await providers.setKey(provider.id, 'fixture-${provider.id}');
        await providers.setChannelRule(
          'provider:${provider.id}',
          ChannelRule(
            priority: provider.id == 'public' ? 0 : 100,
            trust: provider.id == 'public'
                ? null
                : ChannelRule.fingerprint(provider),
          ),
        );
      }
      await providers.setGlobalRule('Claude', fixtures.keys.elementAt(1).path);
      await providers.setProjectRestricted(cwd.path, true);

      final previous = SessionToolsSetting.current;
      SessionToolsSetting.current = () => true;
      final kernels = <ClaudeCodeKernel>[];
      final launches = <ClaudeLaunch>[];
      late KernelDescriptor descriptor;
      descriptor = KernelDescriptor(
        id: 'claude-code',
        label: 'Claude Code',
        description: '',
        icon: Icons.terminal,
        create: (context) {
          final k = ClaudeCodeKernel(
            descriptor,
            context,
            start: (l) {
              launches.add(l);
              return startClaude(l);
            },
          );
          kernels.add(k);
          return k;
        },
      );
      final preferences = MemoryPreferenceStore();
      final workspace = Workspace(
        kernels: [descriptor],
        projects: [Project('Sample', cwd.path)],
        preferences: preferences,
        openReview: (root, {session}) async {
          final store = BlobReviewStore.open(p.join(cwd.parent.path, 'frozen'));
          return ChangeReview(store, root: root, autoKeep: () => true)
            ..session = session;
        },
      );
      SessionTools.register(workspace);
      addTearDown(() async {
        SessionTools.unregister();
        SessionToolsSetting.current = previous;
        workspace.dispose();
        await Future.wait([for (final k in kernels) k.stopped]);
      });

      var patched = false,
          delegated = false,
          approved = false,
          requested = false;
      final hits = <String>[];
      final reviewBodies = <Map>[];
      final received = <String>[];
      final parent = workspace.newWindowAgent(cwd.path);
      final session = parent.session;
      final options = session.models!;
      options.onSelected(
        options.options.firstWhere((o) => o.id == '@native/$_codex'),
      );
      workspace.rename(parent, 'PRIVATE_PARENT_TITLE');

      server.listen((req) async {
        final id = req.uri.pathSegments.first;
        final body = await utf8.decodeStream(req);
        final parsed = jsonDecode(body) as Map;
        final out = req.response;
        hits.add(id);
        expect(id, isNot('public'));
        if (req.uri.path.endsWith('/count_tokens')) {
          out.headers.contentType = ContentType.json;
          out.write('{"input_tokens":11}');
          await out.close();
          return;
        }
        if (id == 'native') {
          expect(parsed['model'], _codex);
          final edit = body.contains(_need) && !patched;
          if (edit) patched = true;
          final hand = body.contains(_ask) && !delegated;
          if (hand) delegated = true;
          final report = body.contains('REVIEW_FINDING');
          if (report) received.add(body);
          out.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          final events = responseEvents(
            callId: edit ? 'patch' : 'hand',
            text: report
                ? 'VERIFIED_REPORT'
                : delegated
                ? 'SENT_FOR_REVIEW'
                : patched
                ? 'PATCH_COMPLETE'
                : 'FIRST_ANSWER',
            toolName: edit
                ? 'exec_command'
                : hand
                ? 'session_new'
                : null,
            arguments: edit
                ? const {
                    'cmd': "apply_patch <<'PATCH'\n*** Begin Patch\n*** Update File: timeout.txt\n@@\n-60\n+90\n*** End Patch\nPATCH",
                  }
                : const {
                    'title': 'Review',
                    'engine': 'claude',
                    'text': '独立检查改动和兼容性',
                    'handoff': {
                      'type': 'review',
                      'scope': 'last_edit_turn',
                      'readOnly': true,
                    },
                  },
          );
          out.write('${events.join("\n")}\n');
          await out.close();
          return;
        }
        expect(id, 'private');
        expect(approved, isTrue);
        expect(parsed['model'], _claude);
        expect(req.headers.value('x-api-key'), 'fixture-private');
        if (!body.contains(_need)) {
          await answerMessages(out, _claude, 'NO_REVIEW_CONTEXT');
          return;
        }
        reviewBodies.add(parsed);
        if (!requested) {
          final id = RegExp(r'snapshot: "([^"]+)"')
              .firstMatch((parsed['messages'] as List).toString())
              ?.group(1);
          expect(id, isNotNull);
          requested = true;
          // A later local edit must never enter the frozen evidence.
          file.writeAsStringSync('100\n');
          await _fetch(out, _claude, id!);
        } else {
          await answerMessages(out, _claude, 'REVIEW_FINDING');
        }
      });

      String diagnostics() {
        final result = <String>[hits.join(',')];
        for (final t in workspace.threads) {
          if (!t.isOpen) continue;
          final s = t.session;
          result.add('${t.title} ${t.status} ${s.lastTurnReply}');
          for (var i = 0; i < s.itemCount; i++) {
            if (s.itemAt(i) case NoticeItem(:final text)) result.add(text);
            if (s.itemAt(i) case ToolCallItem(:final tool, :final output)) {
              result.add(
                '$tool ${output?.substring(0, output.length.clamp(0, 320))}',
              );
            }
          }
        }
        return result.join('\n');
      }

      Future<void> until(bool Function() check) async {
        for (var i = 0; i < 600 && !check(); i++) {
          if (session.pendingInteraction case ApprovalRequest(
            :final toolName,
            :final preview,
          )) {
            if (toolName == 'session_review') {
              expect(approved, isFalse);
              expect(preview, isA<ReviewSelection>());
              final selection = preview as ReviewSelection;
              expect(selection.selected, {'timeout.txt'});
              expect(selection.request, contains(_need));
              expect(selection.request, contains('独立检查改动和兼容性'));
              approved = true;
            } else {
              expect(
                toolName,
                anyOf(equals('Edit'), equals('Bash'), endsWith('session_new')),
              );
            }
            session.answer(const ApprovalAnswer(ApprovalDecision.allowOnce));
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(check(), isTrue, reason: diagnostics());
      }

      session.send(const ComposerMessage(text: 'UNRELATED_PRIVATE_CHAT'));
      await until(
        () => !session.isStreaming && session.lastTurnReply == 'FIRST_ANSWER',
      );
      session.send(const ComposerMessage(text: _need));
      await until(
        () => !session.isStreaming && session.lastTurnReply == 'PATCH_COMPLETE',
      );
      expect(file.readAsStringSync(), '90\n', reason: diagnostics());
      final snap = await session.freezeChanges();
      expect(snap.files.single.diff, contains('-60\n+90'));
      // Exercise denials at the real SDK entry point before the native
      // turn. No worker or receipt may be created while permission is stale.
      Future<void> reject(
        String reason, {
        Map<String, Object?> spec = const {},
        Map<String, Object?> options = const {},
        ClaudeSdkAsk? ask,
        Future<void>? cancelled,
      }) async {
        final before = workspace.threads.length;
        final response = await ClaudeSdkTools.handle(
          {
            'jsonrpc': '2.0',
            'id': 'check',
            'method': 'tools/call',
            'params': {
              'name': 'session_new',
              'arguments': {
                'text': 'Only inspect the last edit.',
                'engine': 'claude',
                'handoff': {'type': 'review', ...spec},
                ...options,
              },
            },
          },
          ClaudeSdkCall(
            cwd: cwd.path,
            sessionId: parent.id,
            restricted: true,
            ask: ask,
            cancelled: cancelled,
          ),
        );
        final result = response['result'] as Map;
        expect(result['isError'], isTrue, reason: '$result');
        expect((result['content'] as List).single['text'], contains(reason));
        expect(workspace.threads, hasLength(before));
        expect(workspace.delegations.records, isEmpty);
        expect(launches.where((l) => l.frozenReview), isEmpty);
      }

      await reject('read-only', spec: {'readOnly': false});
      await reject('native Claude Code', options: {'engine': 'omp'});
      await reject(
        'No compatible Claude',
        options: {'model': '@native/$_codex'},
      );
      await reject('without a new worktree', options: {'worktree': 'discard'});
      await reject(
        'relative',
        spec: {
          'files': ['../other.txt'],
        },
      );
      await reject(
        'No reviewable',
        spec: {
          'files': ['untouched.txt'],
        },
      );
      await reject('Choose last_edit_turn', spec: {'scope': 'random'});
      await reject('not approved', ask: (_) async => ApprovalDecision.deny);
      final cancellation = Completer<void>();
      await reject(
        'cancelled',
        cancelled: cancellation.future,
        ask: (_) async {
          cancellation.complete();
          return ApprovalDecision.allowOnce;
        },
      );
      const changed = 'changed. No file was sent';
      await reject(
        changed,
        ask: (_) async {
          await providers.setChannelRule(
            'provider:private',
            const ChannelRule(),
          );
          return ApprovalDecision.allowOnce;
        },
      );
      await providers.setChannelRule(
        'provider:private',
        ChannelRule(
          priority: 100,
          trust: ChannelRule.fingerprint(providers.provider('private')!),
        ),
      );
      await reject(
        changed,
        ask: (_) async {
          await providers.setGlobalRule('Claude', fixtures.keys.first.path);
          return ApprovalDecision.allowOnce;
        },
      );
      await providers.setGlobalRule('Claude', fixtures.keys.elementAt(1).path);
      await reject(
        changed,
        ask: (_) async {
          await providers.setKey('private', 'replacement-fixture');
          return ApprovalDecision.allowOnce;
        },
      );
      await providers.setKey('private', 'fixture-private');
      expect(hits, isNot(contains('private')));
      session.send(const ComposerMessage(text: _ask));
      await until(
        () =>
            !session.isStreaming && session.lastTurnReply == 'VERIFIED_REPORT',
      );
      expect(approved && requested, isTrue, reason: diagnostics());
      expect(received, hasLength(1));
      expect(
        received.single,
        contains('Stale since this version: timeout.txt'),
      );
      expect(received.single, isNot(contains('no full diff read')));
      expect(launches.where((l) => l.frozenReview), hasLength(1));
      final worker = workspace.threads.singleWhere(
        (t) => workspace.delegationOf(t)?.review == true,
      );
      expect(worker.session.routing!.effectiveEngine, ModelEngine.claude);
      expect(worker.session.channels!.actualChannel, '@private/$_claude');
      expect(reviewBodies, hasLength(2));
      expect(_reviewDiff(reviewBodies.last['messages'] as List), _expectedDiff);
      for (final b in reviewBodies) {
        final text = jsonEncode(b);
        expect('ONLY_CLAUDE_FILE'.allMatches(text).length, 1);
        expect('PROJECT_CLAUDE_FILE'.allMatches(text).length, 1);
        expect(text.contains('UNRELATED_PRIVATE_CHAT'), isFalse);
        expect(text.contains('PRIVATE_PARENT_TITLE'), isFalse);
        expect(text.contains('ONLY_CODEX_FILE'), isFalse);
        expect([for (final t in b['tools'] as List) t['name']], [_read]);
      }
      expect(file.readAsStringSync(), '100\n');
      expect(git(['show', 'HEAD:timeout.txt']), '30\n');
      expect(git(['show', ':timeout.txt']), '45\n');
      expect(
        workspace.delegations.records.single.state,
        DeliveryState.accepted,
      );
      final saved = jsonEncode(preferences.preferences['delegations']);
      expect(saved, isNot(contains('REVIEW_FINDING')));
      expect(saved, isNot(contains('timeout.txt')));
      for (final e in fixtures.entries) {
        expect(e.key.readAsStringSync() == e.value, isTrue);
      }
    },
    skip: exe == null || codex == null
        ? 'Set OPEN_BAOCODE_CLAUDE_SMOKE and OPEN_BAOCODE_CODEX_SMOKE.'
        : false,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
