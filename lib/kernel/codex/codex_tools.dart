part of 'codex_session.dart';

/// Expose the same session tools and user interaction path as other engines.
/// Discover available tools from the desktop gate at launch and check again
/// at invocation time. Unknown protocol requests never grant permissions.
extension _CodexTools on CodexSession {
  Future<List<_Json>> _sessionTools() async {
    _tools.clear();
    if (!launch.sdkServers.contains(ClaudeSdkTools.server)) return const [];
    final list = await ClaudeSdkTools.handle(
      {'id': 1, 'method': 'tools/list'},
      ClaudeSdkCall(
        cwd: launch.cwd,
        sessionId: store.sessionId,
        delegation: launch.delegation,
      ),
    );
    final result = <_Json>[];
    if (list case {'result': {'tools': final List tools}}) {
      for (final tool in tools) {
        if (tool
            case {
              'name': final String name,
              'description': final String description,
              'inputSchema': final Map schema,
            }
            when name.startsWith('session_') || name == 'desktop_open') {
          _tools.add(name);
          result.add({
            'name': name,
            'description': description,
            'inputSchema': schema,
          });
        }
      }
    }
    return result;
  }

  Future<void> _serverCall(Object id, String method, _Json params) async {
    if (!_serverRequests.add(id)) return;
    try {
      if (_localTurn == null ||
          _stopping ||
          _thread == null ||
          params['threadId'] != _thread ||
          (_turn != null && params['turnId'] != _turn)) {
        throw StateError('This request is outside the active Codex turn.');
      }
      final _Json result;
      switch (method) {
        case 'item/tool/call':
          result = await _callTool(params);
        case 'item/commandExecution/requestApproval':
          final decision = await _ask('Bash', {
            'command': params['command'] ?? '(command not provided)',
            'cwd': params['cwd'] ?? launch.cwd,
            'description':
                params['reason'] ??
                'Codex requests permission to run a command.',
          }, params);
          result = {
            'decision': decision['behavior'] == 'allow' ? 'accept' : 'decline',
          };
        case 'item/fileChange/requestApproval':
          final decision = await _ask('Edit', {
            'file_path': params['grantRoot'] ?? launch.cwd,
            'description':
                params['reason'] ?? 'Codex requests permission to edit files.',
          }, params);
          result = {
            'decision': decision['behavior'] == 'allow' ? 'accept' : 'decline',
          };
        case 'item/permissions/requestApproval':
          // Additional grants cannot be represented by a single tool dialog.
          result = {'permissions': const <String, Object?>{}, 'scope': 'turn'};
        case 'item/tool/requestUserInput':
          final questions = params['questions'] as List? ?? [];
          final decision = await _ask('AskUserQuestion', {
            'questions': [
              for (final q in questions.whereType<Map>())
                {
                  'question': q['question'],
                  'header': q['header'] ?? '',
                  'options': q['options'] ?? [],
                  'multiSelect': false,
                },
            ],
          }, params);
          final answers = (decision['updatedInput'] as Map?)?['answers'];
          result = {
            'answers': {
              if (answers is Map)
                for (final q in questions.whereType<Map>())
                  if (answers[q['question']] case final String answer)
                    '${q['id']}': {
                      'answers': [answer],
                    },
            },
          };
        default:
          if (!_closed) {
            server.write({
              'id': id,
              'error': {'code': -32601, 'message': 'Unsupported request'},
            });
          }
          return;
      }
      if (!_closed) server.write({'id': id, 'result': result});
    } on Object catch (error) {
      if (!_closed) {
        server.write({
          'id': id,
          'error': {'code': -32603, 'message': _safe(error)},
        });
      }
    } finally {
      _serverRequests.remove(id);
      _heartbeats.reset();
    }
  }

  Future<_Json> _ask(String name, _Json input, _Json params) async {
    if (_readOnly && name != 'AskUserQuestion') return {'behavior': 'deny'};
    return _kernel.request('can_use_tool', {
      'tool_name': name,
      'tool_use_id': _calls[params['itemId']] ?? params['itemId'],
      'input': input,
    }, const Duration(days: 1));
  }

  Future<_Json> _callTool(_Json params) async {
    final name = params['tool'];
    final key = params['callId'];
    final arguments = params['arguments'];
    if (name is! String ||
        !_tools.contains(name) ||
        key is! String ||
        arguments is! Map ||
        _calls.containsKey(key) ||
        _completedItems.contains(key) ||
        (_readOnly &&
            !const {
              'session_read',
              'session_list',
              'session_models',
              'session_changes',
              'session_wait',
            }.contains(name))) {
      return {
        'success': false,
        'contentItems': [
          {
            'type': 'inputText',
            'text': 'Tool unavailable for this session or permission mode.',
          },
        ],
      };
    }
    final input = arguments.cast<String, Object?>();
    _beginTool(key, 'mcp__${ClaudeSdkTools.server}__$name', input);
    final result = await _kernel.request('mcp_message', {
      'server_name': ClaudeSdkTools.server,
      'message': {
        'jsonrpc': '2.0',
        'id': 'codex-${++_toolId}',
        'method': 'tools/call',
        'params': {
          'name': name,
          'arguments': input,
          '_meta': {'claudecode/toolUseId': _calls[key]},
        },
      },
    }, const Duration(hours: 1));
    final answer = (result['mcp_response'] as Map?)?['result'];
    final ok = answer is Map && answer['isError'] != true;
    final content = answer is Map ? answer['content'] as List? : null;
    final text = content == null
        ? 'The requested session tool is unavailable.'
        : content
              .whereType<Map>()
              .map((b) => b['text'])
              .whereType<String>()
              .join('\n');
    _endTool(key, text, failed: !ok);
    return {
      'success': ok,
      'contentItems': [
        {'type': 'inputText', 'text': text},
      ],
    };
  }
}
