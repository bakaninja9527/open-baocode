part of 'omp_session.dart';

class _OmpCall {
  _OmpCall(this.id, this.name, this.input);
  final String id;
  final String name;
  final OmpFrame input;
  bool approved = false;
  bool get editing => name == 'Edit' || name == 'Write';
  bool get shell => name == 'Bash';
  Future<void>? before;
}

extension _OmpItems on OmpSession {
  void _event(OmpFrame event) => _emit({
    'type': 'stream_event',
    'event': event,
    'parent_tool_use_id': null,
  });
  void _assistant(String id, OmpFrame block) {
    final entry = store.append({
      'type': 'assistant',
      'kernelId': ClaudeTranslator.ompKernelId,
      'message': {
        'id': id,
        'role': 'assistant',
        'type': 'message',
        'model': launch.omp!.modelId,
        'content': [block],
        'stop_reason': null,
        'stop_sequence': null,
      },
    });
    _emit({...entry, 'parent_tool_use_id': null});
  }

  void _delta(String text) {
    if (text.isEmpty) return;
    if (_streamId == null) {
      _streamId = 'msg_omp_${newUuid()}';
      _event({
        'type': 'message_start',
        'message': {
          'id': _streamId,
          'role': 'assistant',
          'model': launch.omp!.modelId,
        },
      });
      _event({
        'type': 'content_block_start',
        'index': 0,
        'content_block': {'type': 'text', 'text': ''},
      });
    }
    _text.write(text);
    _event({
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': text},
    });
  }

  void _endText([String? finalText]) {
    final id = _streamId;
    if (id != null) {
      _event({'type': 'content_block_stop', 'index': 0});
      _event({'type': 'message_stop'});
    }
    final text = finalText != null && finalText.isNotEmpty
        ? finalText
        : _text.toString();
    _text.clear();
    _streamId = null;
    if (text.isNotEmpty) {
      _assistant(id ?? 'msg_omp_${newUuid()}', {'type': 'text', 'text': text});
    }
  }

  void _item(OmpFrame frame) {
    if (frame case {
      'type': 'message_update',
      'assistantMessageEvent': {
        'type': 'text_delta',
        'delta': final String text,
      },
    }) {
      _delta(text);
    } else if (frame case {
      'type': 'message_end',
      'message': final Map message,
    }) {
      if (message['role'] != 'assistant') return;
      final content = message['content'];
      final text = content is String
          ? content
          : content is List
          ? [
              for (final block in content)
                if (block case {'type': 'text', 'text': final String value})
                  value,
            ].join('')
          : '';
      _endText(text);
      if (message['stopReason'] == 'error' || message['errorMessage'] != null) {
        _turnError = _safe(
          message['errorMessage'] ?? 'Oh My Pi model request failed.',
        );
      }
      if (message['usage'] case final Map usage) {
        int units(String field) => switch (usage[field]) {
          final num n => n.toInt(),
          _ => 0,
        };
        _used = units('totalTokens');
        _usage = {
          'input_tokens': units('input'),
          'output_tokens': units('output'),
          'cache_read_input_tokens': units('cacheRead'),
          'cache_creation_input_tokens': units('cacheWrite'),
        };
      }
    } else if (frame case {
      'type': 'tool_execution_start',
      'toolCallId': final String id,
      'toolName': final String raw,
      'args': final OmpFrame args,
    }) {
      if (_calls.containsKey(id) || _seen.contains(id)) return;
      final name = switch (raw) {
        'read' => 'Read',
        'write' => 'Write',
        'edit' => 'Edit',
        'grep' => 'Grep',
        'glob' => 'Glob',
        'bash' => 'Bash',
        _ when _tools.contains(raw) => 'mcp__${ClaudeSdkTools.server}__$raw',
        _ => raw,
      };
      final input = <String, Object?>{
        ...args,
        if (args['path'] is String &&
            const {'Read', 'Edit', 'Write'}.contains(name))
          'file_path': args['path'],
      };
      final call = _calls[id] = _OmpCall('toolu_omp_${newUuid()}', name, input);
      _assistant('msg_omp_${newUuid()}', {
        'type': 'tool_use',
        'id': call.id,
        'name': name,
        'input': input,
      });
    } else if (frame case {
      'type': 'tool_execution_end',
      'toolCallId': final String id,
    }) {
      final result = frame['result'];
      final content = result is Map ? result['content'] : null;
      final text = content is List
          ? [
              for (final block in content)
                if (block case {'type': 'text', 'text': final String text})
                  text,
            ].join('\n')
          : '';
      final failed =
          frame['isError'] == true ||
          (result is Map && result['isError'] == true);
      final details = result is Map ? result['details'] : null;
      _completeTool(id, text, failed, details: details is Map ? details : null);
    }
  }

  Future<void> _hook(_OmpCall call, String event) async {
    final hooks = _hooks[event];
    if (hooks is! List) return;
    for (final rule in hooks.whereType<Map>()) {
      final mask = rule['matcher'];
      if (mask is! String || !mask.split('|').contains(call.name)) continue;
      final callbacks = rule['hookCallbackIds'];
      if (callbacks is! List) continue;
      for (final token in callbacks.whereType<String>()) {
        await _bridge.request('hook_callback', {
          'callback_id': token,
          'tool_use_id': call.id,
          'input': {
            'tool_use_id': call.id,
            'tool_name': call.name,
            'hook_event_name': event,
            'tool_input': call.input,
          },
        }, const Duration(seconds: 12));
      }
    }
  }

  void _completeTool(String key, String text, bool failed, {Map? details}) {
    final call = _calls.remove(key);
    if (call == null || !_seen.add(key)) return;
    if (call.editing && call.approved) {
      // Acknowledged by the host's snapshot queue before the next turn.
      unawaited(
        _hook(
          call,
          failed ? 'PostToolUseFailure' : 'PostToolUse',
        ).catchError((Object _) {}),
      );
    }
    if (details?['changes'] case final List changes when changes.isNotEmpty) {
      _system('open_bao_changes', {
        'kind': 'blocks',
        'tool_use_id': call.id,
        'partial': true,
        'failed': failed,
        'changes': [
          for (final c in changes.whereType<Map>())
            if (c['path'] is String)
              {
                'path': c['path'],
                'oldText': c['oldText'],
                'newText': c['newText'],
              },
        ],
      });
    }
    final entry = store.append({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': call.id,
            'is_error': failed,
            'content': text.length > 64000
                ? '${text.substring(0, 64000)}\n[truncated]'
                : text,
          },
        ],
      },
    });
    _emit({...entry, 'parent_tool_use_id': null});
  }

  void _flush() {
    _endText();
    for (final id in _calls.keys.toList()) {
      _completeTool(id, 'Oh My Pi did not confirm completion.', true);
    }
  }
}
