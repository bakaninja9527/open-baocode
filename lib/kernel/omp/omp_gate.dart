part of 'omp_session.dart';

extension _OmpGate on OmpSession {
  OmpFrame _decision(String id, bool allow) => {
    'type': 'extension_ui_response',
    'id': id,
    'confirmed': allow,
  };

  // RPC's generic approval dialog does not include an operation id. The SDK
  // gate runs before execution and binds one consent to exactly one child,
  // operation, set of arguments, role and turn (also for native YOLO workers).
  Future<void> _gate(String id, String message) async {
    final turn = _turn;
    _approvals++;
    _watch();
    var allowed = false;
    try {
      final sdk = runtime!;
      if (_stopping || turn == null || message.length > 1024 * 1024) return;
      final event = jsonDecode(message);
      if (event is! OmpFrame) return;
      final actor = event['actor'];
      final input = event['input'];
      final raw = event['toolName'];
      final nativeId = event['toolCallId'];
      final model = event['model'];
      if (actor is! OmpFrame ||
          input is! OmpFrame ||
          raw is! String ||
          nativeId is! String ||
          nativeId.isEmpty ||
          model is! String) {
        return;
      }
      final grant = sdk.grant(model);
      if (grant == null || !sdk.permitted(grant)) return;
      final main =
          actor['kind'] == 'main' &&
          actor['depth'] == 0 &&
          actor['id'] == 'Main';
      if (grant.role == OmpRole.advisor) {
        // OMP's advisor shares the main extension runner, but carries a
        // distinct native identity at depth zero. It gets read access only,
        // one explicit operation at a time. No Task, shell or host tools.
        if (actor['kind'] != 'sub' ||
            actor['id'] != 'advisor' ||
            actor['name'] != 'advisor' ||
            actor['depth'] != 0 ||
            actor['parentId'] != 'Main' ||
            _readOnly ||
            !const {'read', 'grep', 'glob', 'find', 'ast_grep'}.contains(raw) ||
            _remoteTarget(input) ||
            !_seen.add(jsonEncode(['advisor', nativeId]))) {
          return;
        }
        final call = _newCall(raw, input, null);
        final response = await _bridge.request('can_use_tool', {
          'tool_name': call.name,
          'tool_use_id': call.id,
          'input': {...call.input, 'agent': 'Advisor'},
        }, const Duration(minutes: 14));
        allowed =
            response['behavior'] == 'allow' &&
            !_readOnly &&
            sdk.permitted(grant);
        return;
      }
      final child = main ? null : _agents[actor['id']];
      if (main) {
        if (grant.role != OmpRole.main) return;
      } else {
        if (actor['kind'] != 'sub' ||
            child == null ||
            child.ended ||
            !child.matches(actor, grant.role)) {
          return;
        }
      }
      final key = _key(nativeId, child);
      if (_seen.contains(key) || _calls[key]?.asked == true) return;
      final local = main && _available(raw);
      final optional = !sdk.restricted && launch.delegation == null;
      final extra =
          optional &&
          main &&
          switch (event['source']) {
            'extension' =>
              sdk.profile.extensions.isNotEmpty && raw.startsWith('ext_'),
            'mcp' =>
              sdk.profile.mcp.isNotEmpty &&
                  raw.startsWith('mcp__') &&
                  !raw.startsWith('mcp__baocode__'),
            _ => false,
          };
      final languageServer =
          optional && main && sdk.profile.languageServers && raw == 'lsp';
      final internal = const {'todo', 'wait', 'yield'}.contains(raw);
      final reading = const {
        'read',
        'find',
        'glob',
        'grep',
        'ast_grep',
      }.contains(raw);
      final writing = const {'edit', 'write'}.contains(raw);
      final task =
          raw == 'task' && (actor['depth'] == 0 || actor['depth'] == 1);
      if (!local &&
          !extra &&
          !languageServer &&
          !internal &&
          !reading &&
          !writing &&
          !task &&
          !(raw == 'bash' && !sdk.restricted)) {
        return;
      }
      if (child?.readOnly == true && !reading && !internal && !task) return;
      if (raw == 'bash' &&
          input['pty'] == true &&
          (!optional || !main || !sdk.profile.terminal)) {
        return;
      }
      if (sdk.restricted && _remoteTarget(input)) return;
      // Unattended or plan mode cannot approve new operations.
      if (_readOnly && !internal) return;
      final call = _calls[key] ??= _newCall(raw, input, child);
      if (call.raw != raw ||
          call.parent != child?.card ||
          (local && !jsonEquals(call.input, input))) {
        return;
      }
      call.asked = true;
      bool active() =>
          !_closed &&
          !_stopping &&
          _turn == turn &&
          (internal || !_readOnly) &&
          _calls[key] == call &&
          child?.ended != true &&
          sdk.permitted(grant);
      if (!internal) {
        final decision = await _bridge.request('can_use_tool', {
          'tool_name': call.name,
          'tool_use_id': call.id,
          'input': {...call.input, if (child != null) 'agent': child.id},
        }, const Duration(minutes: 14));
        if (!active() || decision['behavior'] != 'allow') return;
      }
      if (call.editing || call.shell) {
        await (call.before = _hook(call, 'PreToolUse'));
      }
      if (!active()) return;
      if (task) _spawns[(child?.id, nativeId)] = input;
      call.approved = true;
      allowed = true;
    } on Object {
      allowed = false;
    } finally {
      _approvals--;
      if (!_closed) {
        try {
          server.write(_decision(id, allowed && turn == _turn && !_stopping));
        } on Object {
          _stop('Oh My Pi could not receive the permission decision.');
        }
      }
      _watch();
    }
  }

  bool _remoteTarget(OmpFrame input) {
    for (final field in [
      'path',
      'file_path',
      'url',
      'root',
      'directory',
      'file',
    ]) {
      final raw = input[field];
      if (raw is! String) continue;
      final value = raw.trimLeft().replaceAll('\\', '/');
      if (field == 'path' && value.startsWith('skill://')) {
        final name = value.substring(8).split('/').first;
        if (_skills.any((s) => s['name'] == 'skill:$name') &&
            !value.contains('..')) {
          continue;
        }
      }
      if (value.startsWith('//') ||
          RegExp(r'^[a-zA-Z][\w+.-]*://').hasMatch(value)) {
        return true;
      }
    }
    return false;
  }

  // Keep native approval enabled as a second guard. Only consume the one-off
  // option after the exact operation already passed the desktop gate. Never
  // accept session-wide grants, unknown dialogs or an unmatched native action.
  String? _permitNativeDialog(String title, List<String> once) {
    final candidates = _calls.values.where(
      (c) =>
          c.parent == null &&
          c.shown &&
          c.approved &&
          !c.nativeConsent &&
          title.split('\n').first == 'Allow tool: ${c.raw}',
    );
    if (candidates.length != 1 || once.length != 1) return null;
    final call = candidates.first;
    if (!runtime!.permitted(runtime!.roles.first.grant)) return null;
    call.nativeConsent = true;
    return once.single;
  }
}
