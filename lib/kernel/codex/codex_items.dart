part of 'codex_session.dart';

/// Mirror public app-server items into the existing desktop transcript.
/// Encrypted reasoning and provider internals never enter shared history.
extension _CodexItems on CodexSession {
  void _event(_Json event) => _emit({
    'type': 'stream_event',
    'event': event,
    'parent_tool_use_id': null,
  });

  void _assistant(String id, _Json block) {
    final entry = store.append({
      'type': 'assistant',
      'kernelId': ClaudeTranslator.codexKernelId,
      'message': {
        'id': id,
        'role': 'assistant',
        'type': 'message',
        'model': target.modelId,
        'content': [block],
        'stop_reason': null,
        'stop_sequence': null,
      },
    });
    _emit({...entry, 'parent_tool_use_id': null});
  }

  String _messageId(String id) => 'msg_codex_${_localTurn}_$id';

  void _delta(String id, String delta) {
    if (_completedItems.contains(id) || delta.isEmpty) return;
    final buffer = _texts.putIfAbsent(id, () {
      _event({
        'type': 'message_start',
        'message': {
          'id': _messageId(id),
          'role': 'assistant',
          'model': target.modelId,
        },
      });
      _event({
        'type': 'content_block_start',
        'index': 0,
        'content_block': {'type': 'text', 'text': ''},
      });
      return StringBuffer();
    });
    buffer.write(delta);
    _event({
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': delta},
    });
  }

  void _text(String id, String? finalText) {
    if (!_completedItems.add(id)) return;
    final buffer = _texts.remove(id);
    if (buffer != null) {
      _event({'type': 'content_block_stop', 'index': 0});
      _event({'type': 'message_stop'});
    }
    final value = finalText?.isNotEmpty == true
        ? finalText!
        : buffer?.toString() ?? '';
    if (value.isNotEmpty) {
      _assistant(_messageId(id), {'type': 'text', 'text': value});
    }
  }

  void _beginTool(String key, String name, _Json input) {
    if (_calls.containsKey(key) || _completedItems.contains(key)) return;
    final call = _calls[key] = 'toolu_codex_${newUuid()}';
    _assistant(_messageId(key), {
      'type': 'tool_use',
      'id': call,
      'name': name,
      'input': input,
    });
  }

  void _endTool(String key, String text, {bool failed = false}) {
    final call = _calls.remove(key);
    if (call == null) return;
    _completedItems.add(key);
    final entry = store.append({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': call,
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

  void _item(String method, _Json params) {
    if (method == 'item/agentMessage/delta') {
      if (params case {'itemId': final String id, 'delta': final String text}) {
        _delta(id, text);
      }
      return;
    }
    if (method != 'item/started' && method != 'item/completed') return;
    final done = method == 'item/completed';
    final item = params['item'];
    if (item is! Map || item['id'] is! String) return;
    final id = item['id'] as String;
    final failed = const {
      'failed',
      'declined',
      'cancelled',
    }.contains(item['status']);
    switch (item['type']) {
      case 'agentMessage' || 'plan':
        if (done) _text(id, item['text'] as String?);
      case 'commandExecution':
        _beginTool(id, 'Bash', {
          'command': item['command'] ?? '',
          'cwd': item['cwd'],
        });
        if (done) {
          final exit = item['exitCode'];
          _endTool(
            id,
            '${item['aggregatedOutput'] ?? ''}',
            failed: failed || (exit is int && exit != 0),
          );
        }
      case 'fileChange':
        final changes = item['changes'] as List? ?? [];
        for (final (i, change) in changes.indexed) {
          if (change is! Map) continue;
          final key = '$id-$i';
          _beginTool(key, 'Edit', {
            'file_path': change['path'],
            'diff': change['diff'] ?? '',
          });
          if (done && _calls.containsKey(key)) {
            _system('open_bao_changes', {
              'kind': 'file',
              'tool_use_id': _calls[key],
              'threadId': _thread,
              'turnId': _turn,
              'failed': failed,
              'changes': [change],
            });
            _endTool(
              key,
              '${change['diff'] ?? item['status'] ?? ''}',
              failed: failed,
            );
          }
        }
      case 'mcpToolCall':
        final args = item['arguments'];
        _beginTool(
          id,
          'mcp__${item['server']}__${item['tool']}',
          args is Map ? args.cast<String, Object?>() : {},
        );
        if (done) {
          _endTool(
            id,
            jsonEncode(item['result'] ?? item['error']),
            failed: failed,
          );
        }
      case 'webSearch':
        _beginTool(id, 'WebSearch', {'query': item['query'] ?? ''});
        if (done) _endTool(id, jsonEncode(item['action']), failed: failed);
      case 'contextCompaction':
        if (done) {
          _compacted();
        } else {
          _system('status', {'status': 'compacting'});
        }
    }
  }

  void _flushItems() {
    for (final key in _texts.keys.toList()) {
      _text(key, null);
    }
    for (final key in _calls.keys.toList()) {
      _endTool(key, 'Codex did not confirm completion.', failed: true);
    }
  }

  void _recordUsage(_Json params) {
    final data = params['tokenUsage'];
    if (data is! Map) return;
    final last = data['last'];
    if (last is! Map) return;
    int value(String k) => math.max(0, (last[k] as num?)?.toInt() ?? 0);
    final input = value('inputTokens');
    final output = value('outputTokens');
    final cached = math.min(input, value('cachedInputTokens'));
    _used = input + output;
    if (data['modelContextWindow'] case final int n when n > 0) _window = n;
    _usage = {
      'input_tokens': input - cached,
      'output_tokens': output,
      'cache_read_input_tokens': cached,
      'reasoning_tokens': math.min(output, value('reasoningOutputTokens')),
    };
    _system('context_usage', {'usage': _context});
  }

  void _compacted() {
    // The summary is private to app-server. Do not fabricate a summary or
    // throw away the shared history when only a notification is available.
    if (!_completedItems.add('compact:$_turn')) return;
    final before = _used;
    _used = 0;
    _system('compact_boundary', {
      'compact_metadata': {'trigger': 'auto', 'pre_tokens': before},
    });
    _system('status', {'status': null});
  }
}
