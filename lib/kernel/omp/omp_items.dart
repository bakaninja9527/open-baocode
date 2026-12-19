part of 'omp_session.dart';

class _OmpCall {
  _OmpCall(this.id, this.raw, this.name, this.input, this.parent);
  final String? parent;
  final String raw;
  bool asked = false;
  bool shown = false;
  bool nativeConsent = false;
  bool hostConsumed = false;
  final String id;
  final String name;
  final OmpFrame input;
  bool approved = false;
  bool get editing => name == 'Edit' || name == 'Write';
  bool get shell => name == 'Bash';
  Future<void>? before;
  _OmpJob? job;
  OmpFrame? evidence;
}

extension _OmpItems on OmpSession {
  void _event(OmpFrame event) => _emit({
    'type': 'stream_event',
    'event': event,
    'parent_tool_use_id': null,
  });
  // Worker messages have their own OMP session. Only the top-level
  // Agent card and its result belong in the desktop handoff history.
  void _record(OmpFrame entry, String? parent) {
    final value = parent == null
        ? store.append(entry)
        : <String, Object?>{
            ...entry,
            'uuid': newUuid(),
            'timestamp': DateTime.now().toUtc().toIso8601String(),
          };
    _emit({...value, 'parent_tool_use_id': parent});
  }

  void _assistant(String id, OmpFrame block, {String? parent, String? model}) {
    _record({
      'type': 'assistant',
      'kernelId': ClaudeTranslator.ompKernelId,
      'message': {
        'id': id,
        'role': 'assistant',
        'type': 'message',
        'model': model ?? launch.omp!.modelId,
        'content': [block],
        'stop_reason': null,
        'stop_sequence': null,
      },
    }, parent);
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

  String _key(String nativeId, _OmpChild? agent) =>
      runtime == null ? nativeId : jsonEncode([agent?.card, nativeId]);

  _OmpCall _newCall(String raw, OmpFrame args, _OmpChild? child) {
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
    return _OmpCall('toolu_omp_${newUuid()}', raw, name, {
      ...args,
      if (args['path'] is String &&
          const {'Read', 'Edit', 'Write'}.contains(name))
        'file_path': args['path'],
    }, child?.card);
  }

  void _showCall(_OmpCall call) {
    if (call.shown) return;
    call.shown = true;
    _assistant('msg_omp_${newUuid()}', {
      'type': 'tool_use',
      'id': call.id,
      'name': call.name,
      'input': call.input,
    }, parent: call.parent);
  }

  void _item(OmpFrame frame, [_OmpChild? child]) {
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
        _usageGeneration++;
        _refreshUsage = false;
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
      final key = _key(id, child);
      if (_seen.contains(key)) return;
      final call = _calls[key] ??= _newCall(raw, args, child);
      if (call.raw != raw) return;
      if (runtime != null && raw == 'task') {
        // Native Task batches become one agent card per lifecycle, below.
        call.shown = true;
        return;
      }
      _showCall(call);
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
      _completeTool(
        _key(id, child),
        text,
        failed,
        details: details is Map ? details : null,
      );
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
            'parent_tool_use_id': ?call.parent,
            'tool_input': call.input,
          },
        }, const Duration(seconds: 12));
      }
    }
  }

  void _completeTool(String key, String text, bool failed, {Map? details}) {
    final call = _calls.remove(key);
    if (call == null || !_seen.add(key)) return;
    if (runtime != null && call.raw == 'task') {
      if (!failed) return;
      call.shown = false;
    }
    _showCall(call);
    final job = call.job;
    _toolResult(call.id, text, failed, call.parent, background: job?.task);
    if (job != null) {
      _announceJob(job);
      return;
    }
    if (call.editing && call.approved) {
      // Wait for the desktop's post-write snapshot before correlating the
      // native evidence, even if the model has already returned its answer.
      _pendingSnapshots++;
      unawaited(_postWrite(call, failed, details));
    } else {
      _evidence(call, failed, details);
    }
  }

  Future<void> _postWrite(_OmpCall call, bool failed, Map? details) async {
    final turn = _turn;
    try {
      await _hook(call, failed ? 'PostToolUseFailure' : 'PostToolUse');
    } on Object {
      // A failed hook cannot turn a tool result into a failed model turn.
      if (call.evidence != null) call.evidence!['partial'] = true;
    } finally {
      _pendingSnapshots--;
      if (!_closed && turn == _turn) {
        _evidence(call, failed, details);
        _settle();
      }
    }
  }

  void _evidence(_OmpCall call, bool failed, Map? details) {
    _nativeEvidence(call, call.evidence, failed: failed);
    if (details?['changes'] case final List changes
        when changes.isNotEmpty && call.evidence == null) {
      _system('open_bao_changes', {
        'kind': 'blocks',
        'parent_tool_use_id': ?call.parent,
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
  }

  void _toolResult(
    String callId,
    String text,
    bool failed,
    String? parent, {
    String? background,
  }) {
    _record({
      'type': 'user',
      if (background != null)
        'tool_use_result': {'backgroundTaskId': background},
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': callId,
            'is_error': failed,
            'content': text.length > 64000
                ? '${text.substring(0, 64000)}\n[truncated]'
                : text,
          },
        ],
      },
    }, parent);
  }

  void _flush() {
    _endText();
    for (final id in _calls.keys.toList()) {
      _completeTool(id, 'Oh My Pi did not confirm completion.', true);
    }
  }
}
