import 'dart:convert';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/control_channel.dart';
import 'package:baocode/kernel/codex/codex_session.dart';
import 'package:baocode/models/launch_environment.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_codex_server.dart';

void main() {
  late FakeCodexServer server;
  late CodexSession session;
  late ControlChannel control;
  late SessionStore store;
  late List<RpcMessage> events;
  late bool revoked;

  Future<void> initialize({Duration? stall, String mode = 'default'}) async {
    server = FakeCodexServer();
    store = SessionStore(sessionId: 's', cwd: '/project');
    events = [];
    revoked = false;
    const NativeCodexTarget target = (
      providerId: 'chatgpt',
      modelId: 'gpt-6.3-astra',
      effort: 'max',
      fast: true,
    );
    session = CodexSession(
      launch: ClaudeLaunch(
        cwd: '/project',
        codex: target,
        model: 'gpt-6.3-astra(max;fast)',
        instructions: 'MARKER_ONLY_FOR_THIS_MODEL',
        permissionMode: mode,
        autocompact: 200000,
      ),
      store: store,
      server: server,
      endpoint: (
        baseUrl: 'http://127.0.0.1:1/p/chatgpt/v1',
        token: 'scope-marker',
        close: () => revoked = true,
      ),
      stallAfter: stall ?? const Duration(minutes: 30),
    );
    control = ControlChannel(session.write);
    session.messages.listen((event) {
      if (!control.receive(event)) events.add(event);
    });
    addTearDown(() async {
      session.close();
      await session.exited;
      expect(revoked, isTrue);
    });
    await control.request('initialize');
  }

  Future<void> send(String id) async {
    session.write({
      'type': 'user',
      'uuid': id,
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'Test $id'},
        ],
      },
    });
    await pumpEventQueue();
  }

  Iterable<RpcMessage> results() => events.where((m) => m['type'] == 'result');

  test('only matching cumulative patches are forwarded, including empty replacements', () async {
    await initialize();
    await send('u');
    server
      ..send('turn/diff/updated', {'threadId': 'other', 'diff': 'wrong-thread'})
      ..send('turn/diff/updated', {'turnId': 'other', 'diff': 'wrong-turn'})
      ..send('turn/diff/updated', {'diff': 'first'})
      ..send('turn/diff/updated', {'diff': ''})
      ..complete()
      ..send('turn/diff/updated', {'diff': 'late'});
    await pumpEventQueue();
    final patches = events.where((e) => e['kind'] == 'cumulative').toList();
    expect(patches.map((e) => e['diff']), ['first', '']);
    expect(patches.first['threadId'], 't');
    expect(patches.first['turnId'], server.turn);
    expect(jsonEncode(store.chain), isNot(contains('open_bao_changes')));
  });

  test('initialize precedes thread, project and bounded prior conversation pass through once', () async {
    await initialize();
    store.append({
      'type': 'user',
      'message': {'role': 'user', 'content': 'Prior question'},
    });
    await send('first');
    expect(server.sent.map((m) => m['method']), [
      'initialize',
      'initialized',
      'thread/start',
      'turn/start',
    ]);
    final start = server.sent[2]['params'] as Map;
    expect(start['cwd'], '/project');
    expect(start['ephemeral'], isTrue);
    expect(
      start['developerInstructions'],
      contains('MARKER_ONLY_FOR_THIS_MODEL'),
    );
    final first = server.starts.single;
    expect(first['effort'], 'max');
    expect(first['serviceTier'], 'priority');
    expect(first['approvalPolicy'], 'untrusted');
    expect(jsonEncode(first['input']), contains('Prior question'));
    server
      ..text('part one')
      ..send('thread/tokenUsage/updated', {
        'tokenUsage': {
          'total': {'totalTokens': 1234567},
          'last': {
            'inputTokens': 300,
            'cachedInputTokens': 72,
            'outputTokens': 21,
            'reasoningOutputTokens': 15,
          },
          'modelContextWindow': 200000,
        },
      })
      ..complete();
    await pumpEventQueue();
    expect((results().single['usage'] as Map)['input_tokens'], 228);
    expect((await control.request('get_context_usage'))['totalTokens'], 321);
    expect(
      jsonEncode(store.chain),
      isNot(contains('MARKER_ONLY_FOR_THIS_MODEL')),
    );
    expect(jsonEncode(store.chain), isNot(contains('scope-marker')));
    expect(store.chain.where((e) => e['type'] == 'assistant'), hasLength(1));
    expect(store.chain.last['kernelId'], 'codex-app-server');
    await send('second');
    expect(server.starts, hasLength(2));
    expect(
      jsonEncode(server.starts.last['input']),
      isNot(contains('Prior question')),
    );
    server
      ..text('part two')
      ..complete();
    await pumpEventQueue();
    expect(results(), hasLength(2));
  });

  test(
    'failed native turn parks the queue, never automatically replays',
    () async {
      await initialize();
      await send('q1');
      await send('q2');
      await send('q3');
      expect(server.starts, hasLength(1));
      server.complete(status: 'failed', error: 'No quota (scope-marker)');
      await pumpEventQueue();
      final result = results().single;
      expect(result['retry_interrupted'], isTrue);
      expect(result['result'], contains('No quota'));
      expect(result['result'], isNot(contains('scope-marker')));
      expect(
        events
            .where((e) => e['state'] == 'cancelled')
            .map((e) => e['command_uuid']),
        ['q2', 'q3'],
      );
      expect(server.starts, hasLength(1));
      await send('manual');
      expect(server.starts, hasLength(2));
      expect(jsonEncode(server.starts.last), contains('Test manual'));
    },
  );

  test('authorization is per request and unknown grants are refused', () async {
    await initialize();
    await send('a');
    server.send('item/commandExecution/requestApproval', {
      'itemId': 'cmd',
      'command': 'echo hi',
      'cwd': '/project',
    }, id: 88);
    await pumpEventQueue();
    final asked = events.lastWhere((e) => e['type'] == 'control_request');
    expect((asked['request'] as Map)['tool_name'], 'Bash');
    expect(server.replies, isEmpty);
    control.respond(asked['request_id'] as String, {'behavior': 'allow'});
    await pumpEventQueue();
    expect(server.replies.single, {
      'id': 88,
      'result': {'decision': 'accept'},
    });
    server.send('item/fileChange/requestApproval', {'itemId': 'edit'}, id: 89);
    await pumpEventQueue();
    control.respond(events.last['request_id'] as String, {'behavior': 'deny'});
    await pumpEventQueue();
    expect(server.replies.last['result'], {'decision': 'decline'});
    server.send('item/permissions/requestApproval', {
      'itemId': 'grant',
    }, id: 90);
    server.send('item/tool/call', {
      'callId': 'call',
      'tool': 'unlisted',
      'arguments': {},
    }, id: 91);
    server.send('unsupported/read', {}, id: 92);
    await pumpEventQueue();
    expect((server.replies[2]['result'] as Map)['permissions'], isEmpty);
    expect((server.replies[3]['result'] as Map)['success'], isFalse);
    expect(server.replies[4], contains('error'));
  });

  test(
    'plan stays read-only, interruption targets the current turn once',
    () async {
      await initialize(mode: 'plan');
      await send('a');
      expect(server.starts.single['sandboxPolicy'], {'type': 'readOnly'});
      server.send('item/commandExecution/requestApproval', {
        'itemId': 'c',
      }, id: 7);
      await pumpEventQueue();
      expect(server.replies.single['result'], {'decision': 'decline'});
      await control.request('interrupt');
      await pumpEventQueue();
      expect(
        server.sent.where((e) => e['method'] == 'turn/interrupt'),
        hasLength(1),
      );
      expect(results().single['is_error'], isFalse);
      expect(results().single['retry_interrupted'], isNull);
      await control.request('set_permission_mode', {'mode': 'default'});
      await send('b');
      expect(
        (server.starts.last['sandboxPolicy'] as Map)['type'],
        'workspaceWrite',
      );
      server.send('turn/completed', {
        'turnId': 'turn-1',
        'turn': {'id': 'turn-1', 'status': 'failed'},
      });
      server
        ..text('ok')
        ..complete();
      await pumpEventQueue();
      expect(results().last['subtype'], 'success');
    },
  );

  test('a cancelled queue entry is withdrawn exactly once', () async {
    await initialize();
    await send('a');
    await send('b');
    for (final expected in [true, false]) {
      expect(
        (await control.request('cancel_async_message', {
          'message_uuid': 'b',
        }))['cancelled'],
        expected,
      );
    }
    server.complete();
    await pumpEventQueue();
    expect(events.where((e) => e['state'] == 'cancelled'), hasLength(1));
    expect(server.starts, hasLength(1));
  });

  test('a mismatched provider aborts before sending any user input', () async {
    await initialize();
    server.acceptModel = false;
    await send('blocked');
    expect(server.starts, isEmpty);
    expect(results().single['is_error'], isTrue);
  });

  test(
    'failed process and stalled turn notify once and revoke the endpoint',
    () async {
      await initialize(stall: const Duration(milliseconds: 40));
      await send('slow');
      await session.exited.timeout(const Duration(seconds: 3));
      await pumpEventQueue();
      expect(results().single['retry_interrupted'], isTrue);
      expect(events.where((e) => e['type'] == ClaudeExit.type), hasLength(1));
      expect(revoked, isTrue);
    },
  );
}
