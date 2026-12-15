import 'dart:async';

import 'package:baocode/kernel/codex/codex_transport.dart';

typedef RpcMessage = Map<String, Object?>;

/// The app-server boundary only. All session handling stays in the app.
class FakeCodexServer implements CodexTransport {
  final _stream = StreamController<RpcMessage>();
  final sent = <RpcMessage>[];
  final starts = <RpcMessage>[];
  final replies = <RpcMessage>[];
  String get turn => 'turn-${starts.length}';
  bool closed = false;
  void Function(FakeCodexServer server)? onTurn;
  void Function(FakeCodexServer server)? onReply;
  bool acceptModel = true;

  @override
  Stream<RpcMessage> get messages => _stream.stream;

  @override
  void write(RpcMessage message) {
    sent.add(message);
    final id = message['id'];
    void reply(RpcMessage result) => _stream.add({'id': id, 'result': result});
    switch (message['method']) {
      case 'initialize':
        reply({'userAgent': 'fake'});
      case 'initialized':
        break;
      case 'thread/start':
        final params = message['params'] as Map;
        reply({
          'thread': {'id': 't'},
          'modelProvider': acceptModel ? 'open_baocode' : 'other',
          'model': params['model'],
        });
      case 'turn/start':
        starts.add(message['params'] as RpcMessage);
        reply({
          'turn': {'id': turn},
        });
        send('turn/started', {
          'turn': {'id': turn},
        });
        onTurn?.call(this);
      case 'turn/interrupt':
        reply({});
        complete(status: 'interrupted');
      case 'thread/compact/start':
        reply({});
        send('thread/compacted', {});
        complete();
      case null:
        replies.add(message);
        onReply?.call(this);
      default:
        reply({});
    }
  }

  void send(String method, RpcMessage params, {Object? id}) => _stream.add({
    'method': method,
    'id': ?id,
    'params': {'threadId': 't', 'turnId': turn, ...params},
  });

  void text(String value) {
    send('item/agentMessage/delta', {'itemId': 'm', 'delta': value});
    send('item/completed', {
      'item': {'id': 'm', 'type': 'agentMessage', 'text': value},
    });
  }

  void complete({String status = 'completed', String? error}) =>
      send('turn/completed', {
        'turn': {
          'id': turn,
          'status': status,
          if (error != null) 'error': {'message': error},
        },
      });

  @override
  void close() {
    if (closed) return;
    closed = true;
    unawaited(_stream.close());
  }
}
