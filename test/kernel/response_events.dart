import 'dart:convert';

/// Minimal streaming Responses exchange accepted by the native app-server.
List<String> responseEvents({
  String text = 'NATIVE_OK',
  String? toolName,
  String callId = '1',
  Map<String, Object?> arguments = const {},
}) {
  final tool = toolName != null;
  final item = tool
      ? {
          'id': 'fc_$callId',
          'type': 'function_call',
          'name': toolName,
          'call_id': 'call_$callId',
          'arguments': jsonEncode(arguments),
          'status': 'completed',
        }
      : {
          'id': 'msg_test',
          'type': 'message',
          'role': 'assistant',
          'status': 'completed',
          'content': [
            {'type': 'output_text', 'text': text},
          ],
        };
  final id = tool ? 'r1' : 'r2';
  return [
    for (final event in [
      {
        'type': 'response.created',
        'response': {'id': id, 'status': 'in_progress'},
      },
      {
        'type': 'response.output_item.added',
        'output_index': 0,
        'item': tool ? {...item, 'arguments': ''} : {...item, 'content': []},
      },
      if (!tool)
        {
          'type': 'response.output_text.delta',
          'item_id': 'msg_test',
          'output_index': 0,
          'content_index': 0,
          'delta': text,
        },
      {'type': 'response.output_item.done', 'output_index': 0, 'item': item},
      {
        'type': 'response.completed',
        'response': {
          'id': id,
          'status': 'completed',
          'service_tier': 'default',
          'output': [item],
          'usage': {
            'input_tokens': 23,
            'output_tokens': 4,
            'total_tokens': 27,
            'input_tokens_details': {'cached_tokens': 10},
          },
        },
      },
    ]) ...['data: ${jsonEncode(event)}', ''],
  ];
}
