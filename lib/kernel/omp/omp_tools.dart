part of 'omp_session.dart';

extension _OmpTools on OmpSession {
  Future<void> _registerTools() async {
    if (!launch.sdkServers.contains(ClaudeSdkTools.server)) return;
    final result = await ClaudeSdkTools.handle(
      {'id': 1, 'method': 'tools/list'},
      ClaudeSdkCall(
        cwd: launch.cwd,
        sessionId: store.sessionId,
        delegation: launch.delegation,
      ),
    );
    final items = <OmpFrame>[];
    if (result case {'result': {'tools': final List tools}}) {
      for (final t in tools) {
        if (t
            case {
              'name': final String name,
              'description': final String description,
              'inputSchema': final Map schema,
            }
            when name.startsWith('session_')) {
          _tools.add(name);
          items.add({
            'name': name,
            'description': description,
            'parameters': schema,
            'loadMode': 'always',
          });
        }
      }
    }
    if (items.isNotEmpty) {
      final reply = await _rpc('set_host_tools', {'tools': items});
      final names = reply['toolNames'];
      if (names is! List || !_tools.every(names.contains)) {
        throw StateError('Oh My Pi did not accept the desktop session tools.');
      }
    }
  }

  bool _available(String name) =>
      _tools.contains(name) &&
      (!_readOnly ||
          const {
            'session_models',
            'session_read',
            'session_list',
            'session_wait',
            'session_changes',
          }.contains(name));

  Future<void> _hostTool(OmpFrame frame) async {
    final id = frame['id'];
    final tool = frame['toolName'];
    final callId = frame['toolCallId'];
    final args = frame['arguments'];
    if (id is! String || !_hostCalls.add(id)) return;
    final turn = _turn;
    final call = callId is String ? _calls[_key(callId, null)] : null;
    var text = 'This session tool is not available.';
    var failed = true;
    _watch();
    try {
      if (tool is String &&
          _available(tool) &&
          call != null &&
          call.raw == tool &&
          call.parent == null &&
          call.approved &&
          !call.hostConsumed &&
          args is OmpFrame &&
          jsonEquals(call.input, args) &&
          !_stopping &&
          !_readOnly &&
          (runtime == null || runtime!.permitted(runtime!.roles.first.grant))) {
        // One host operation per approved tool call. A new RPC envelope
        // cannot reuse that permission or supply a different destination.
        call.hostConsumed = true;
        final answer = await _bridge.request('mcp_message', {
          'server_name': ClaudeSdkTools.server,
          'message': {
            'jsonrpc': '2.0',
            'id': 'omp-${++_serial}',
            'method': 'tools/call',
            'params': {
              'name': tool,
              'arguments': args,
              '_meta': {'claudecode/toolUseId': call.id},
            },
          },
        }, const Duration(hours: 1));
        if (answer case {'mcp_response': {'result': final Map result}}) {
          final blocks = result['content'];
          if (blocks is List) {
            text = blocks
                .whereType<Map>()
                .map((e) => e['text'])
                .whereType<String>()
                .join('\n');
            failed = result['isError'] == true;
          }
        }
      }
    } on Object {
      text = 'The delegated request was interrupted.';
    } finally {
      if (_hostCalls.remove(id) && !_closed && turn == _turn) {
        try {
          server.write({
            'type': 'host_tool_result',
            'id': id,
            'isError': failed,
            'result': {
              'content': [
                {'type': 'text', 'text': text},
              ],
              'details': const <String, Object?>{},
            },
          });
        } on Object {
          _stop('Oh My Pi could not receive the tool response.');
        }
      }
      _watch();
    }
  }

  /// OMP 19.6 sends approval selects without a tool-call ID. Match a
  /// unique pending operation. Never answer by index (persistent grants
  /// can precede Approve Once), or approve an ambiguous/unknown dialog.
  Future<void> _approve(OmpFrame frame) async {
    final id = frame['id'];
    if (id is! String ||
        !const {
          'select',
          'confirm',
          'input',
          'editor',
          'custom',
        }.contains(frame['method'])) {
      return;
    }
    if (runtime != null &&
        frame['method'] == 'confirm' &&
        frame['title'] == runtime!.gate &&
        frame['message'] is String) {
      return _gate(id, frame['message'] as String);
    }
    final turn = _turn;
    _approvals++;
    _watch();
    String? choice;
    try {
      if (_stopping ||
          _readOnly ||
          frame['approval'] != true ||
          frame['method'] != 'select') {
        return;
      }
      final title = frame['title'];
      final options = frame['options'];
      if (title is! String || options is! List) return;
      final approve = options
          .whereType<String>()
          .where((s) => s == 'Approve' || s == 'Approve Once')
          .toList();
      if (approve.length != 1) return;
      if (runtime != null) {
        choice = _permitNativeDialog(title, approve);
        return;
      }
      final eligible = _calls.values.where((c) {
        final name = c.name.split('__').last.toLowerCase();
        return !c.approved &&
            c.before == null &&
            title.split('\n').first == 'Allow tool: $name';
      }).toList();
      if (eligible.length != 1) return;
      final call = eligible.single;
      // Compatibility RPC has no interactive terminal bridge.
      if ((call.shell && call.input['pty'] == true) ||
          (launch.channelScope?.restricted() == true &&
              (call.shell || _remoteTarget(call.input)))) {
        return;
      }
      if (!call.shell &&
          !call.editing &&
          !const {'Read', 'Glob', 'Grep'}.contains(call.name) &&
          !_available(call.name.split('__').last)) {
        return;
      }
      final response = await _bridge.request('can_use_tool', {
        'tool_name': call.name,
        'tool_use_id': call.id,
        'input': {...call.input, 'approval': title},
      }, const Duration(days: 1));
      if (_closed ||
          _stopping ||
          turn != _turn ||
          response['behavior'] != 'allow' ||
          _readOnly) {
        return;
      }
      if (call.editing || call.shell) {
        await (call.before = _hook(call, 'PreToolUse'));
      }
      if (!_calls.containsValue(call) ||
          turn != _turn ||
          _stopping ||
          _readOnly) {
        return;
      }
      call.approved = true;
      choice = approve.single;
    } on Object {
      choice = null;
    } finally {
      _approvals--;
      if (!_closed && turn == _turn) {
        try {
          server.write({
            'type': 'extension_ui_response',
            'id': id,
            if (choice == null) 'cancelled': true else 'value': choice,
          });
        } on Object {
          _stop('Oh My Pi could not receive the permission decision.');
        }
      }
      _watch();
    }
  }
}
