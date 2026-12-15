import 'dart:async';
import 'dart:convert';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/control_channel.dart';
import 'package:baocode/kernel/omp/omp_session.dart';
import 'package:flutter_test/flutter_test.dart';

const _base = 'http://127.0.0.1:3210/p/a';

class _Wire implements OmpWire {
  final controller = StreamController<OmpFrame>();
  final seen = <OmpFrame>[];
  bool wrong = false;
  String get prompt =>
      seen.lastWhere((e) => e['type'] == 'prompt')['id'] as String;
  @override
  Stream<OmpFrame> get messages => controller.stream;
  @override
  void write(OmpFrame message) {
    seen.add(message);
    final type = message['type'];
    if (type == 'extension_ui_response' || type == 'host_tool_result') return;
    controller.add({
      'type': 'response',
      'id': message['id'],
      'command': type,
      'success': true,
      if (type == 'get_state')
        'data': {
          'isStreaming': false,
          'isSettled': true,
          'model': {
            'id': 'example',
            'api': 'anthropic-messages',
            'provider': 'open-baocode',
            'baseUrl': wrong ? 'http://127.0.0.1:1' : _base,
          },
        },
    });
  }

  @override
  void close() => unawaited(controller.close());
}

void main() {
  late _Wire wire;
  late OmpSession session;
  late ControlChannel bridge;
  late List<OmpFrame> outputs;
  late SessionStore store;
  bool approve = false;

  setUp(() {
    wire = _Wire();
    store = SessionStore(sessionId: 'test', cwd: '/project');
    session = OmpSession(
      launch: const ClaudeLaunch(
        cwd: '/project',
        omp: (providerId: 'a', modelId: 'example', effort: null),
      ),
      store: store,
      server: wire,
      endpoint: (baseUrl: _base, token: 'FAKE_LOCAL_VALUE'),
    );
    bridge = ControlChannel(session.write);
    outputs = [];
    session.messages.listen((frame) {
      if (bridge.receive(frame)) return;
      outputs.add(frame);
      if (frame['type'] == 'control_request') {
        bridge.respond(frame['request_id'] as String, {
          'behavior': approve ? 'allow' : 'deny',
        });
      }
    });
    wire.controller.add({'type': 'ready', 'protocolVersion': 1});
    addTearDown(() async {
      session.close();
      await session.exited;
    });
  });
  Future<void> send(String id) async {
    session.write({
      'type': 'user',
      'uuid': id,
      'message': {'role': 'user', 'content': 'User $id'},
    });
    await pumpEventQueue();
  }

  test(
    'mismatched endpoint fails closed before submitting any context',
    () async {
      wire.wrong = true;
      await send('hidden');
      await expectLater(
        bridge.request('initialize'),
        throwsA(isA<ControlError>()),
      );
      expect(wire.seen.map((e) => e['type']), ['get_state']);
      expect(jsonEncode(wire.seen), isNot(contains('hidden')));
    },
  );

  test(
    'waits for actual settlement, parks the queue on a redacted provider error',
    () async {
      await bridge.request('initialize');
      await send('a');
      await send('b');
      await send('c');
      wire.controller
        ..add({'type': 'agent_end'})
        ..add({
          'type': 'prompt_result',
          'id': wire.prompt,
          'status': 'completed',
          'sessionSettled': false,
        });
      await pumpEventQueue();
      expect(wire.seen.where((e) => e['type'] == 'prompt'), hasLength(1));
      wire.controller.add({'type': 'session_settled'});
      await pumpEventQueue();
      expect(wire.seen.where((e) => e['type'] == 'prompt'), hasLength(2));
      wire.controller.add({
        'type': 'prompt_result',
        'id': wire.prompt,
        'status': 'error',
        'sessionSettled': true,
        'error': 'FAKE_LOCAL_VALUE $_base unavailable',
      });
      await pumpEventQueue();
      expect(wire.seen.where((e) => e['type'] == 'prompt'), hasLength(2));
      expect(
        outputs.where((e) => e['type'] == 'result').last['retry_interrupted'],
        isTrue,
      );
      expect(
        outputs.any(
          (e) => e['command_uuid'] == 'c' && e['state'] == 'cancelled',
        ),
        isTrue,
      );
      expect(jsonEncode(outputs), isNot(contains('FAKE_LOCAL_VALUE')));
      expect(jsonEncode(outputs), isNot(contains(_base)));
      expect(
        wire.seen.where((e) => e['type'] == 'set_auto_retry').single['enabled'],
        false,
      );
    },
  );

  test('does not select persistent grants, accept unknown dialogs or expose arbitrary host tools', () async {
    approve = true;
    await bridge.request('initialize');
    await send('a');
    wire.controller
      ..add({
        'type': 'tool_execution_start',
        'toolCallId': 'edit-a',
        'toolName': 'write',
        'args': {'path': 'a', 'content': 'change'},
      })
      ..add({
        'type': 'extension_ui_request',
        'id': 'dialog',
        'method': 'select',
        'approval': true,
        'title': 'Allow tool: write\nPath: a',
        'options': ['Allow always', 'Approve Once', 'Deny'],
      })
      ..add({
        'type': 'extension_ui_request',
        'id': 'other',
        'method': 'select',
        'title': 'unknown',
        'options': ['Allow'],
      })
      ..add({
        'type': 'host_tool_call',
        'id': 'blocked',
        'toolCallId': 'o',
        'toolName': 'unregistered',
        'arguments': {},
      });
    await pumpEventQueue();
    expect(
      wire.seen.singleWhere((e) => e['id'] == 'dialog')['value'],
      'Approve Once',
    );
    expect(wire.seen.singleWhere((e) => e['id'] == 'other')['cancelled'], true);
    expect(wire.seen.singleWhere((e) => e['id'] == 'blocked')['isError'], true);
  });
}
