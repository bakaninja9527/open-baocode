part of 'omp_session.dart';

class _OmpChild {
  _OmpChild(this.id, this.name, this.parent, this.role, this.prompt);
  final String id;
  final String name;
  final OmpRole role;
  final _OmpChild? parent;
  final String? prompt;
  final String task = 'omp-${newUuid()}';
  final String card = 'toolu_omp_${newUuid()}';
  bool ended = false;
  int uses = 0;
  int tokens = 0;
  String last = '';
  String? activity;
  bool get readOnly => role == OmpRole.review || name == 'scout';
  bool matches(OmpFrame actor, OmpRole requested) =>
      requested == role &&
      actor['id'] == id &&
      actor['name'] == name &&
      actor['depth'] == (parent == null ? 1 : 2) &&
      actor['parentId'] == (parent?.id ?? 'Main') &&
      parent?.ended != true;
}

extension _OmpAgents on OmpSession {
  void _beginAgent(OmpFrame data) {
    final id = data['id'];
    final name = data['agent'];
    final from = data['parentToolCallId'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 320 ||
        name is! String ||
        from is! String ||
        _agents[id]?.ended == false ||
        _stopping) {
      return;
    }
    // A batched Task owns several children. Resolve by both owner and
    // native call id (models may reuse call ids at two different depths).
    final possible = _agents.values
        .where(
          (c) =>
              !c.ended &&
              c.parent == null &&
              id.startsWith('${c.id}.') &&
              _spawns.containsKey((c.id, from)),
        )
        .toList();
    if (possible.length > 1) return;
    final parent = possible.firstOrNull;
    final request = _spawns[(parent?.id, from)];
    if (request == null) return;
    final index = data['index'];
    final batch = request['tasks'];
    final args =
        batch is List && index is int && index >= 0 && index < batch.length
        ? batch[index]
        : request;
    final prompt = args is Map ? args['task'] : null;
    final role =
        parent?.role ??
        (const {'reviewer', 'security-reviewer'}.contains(name)
            ? OmpRole.review
            : OmpRole.task);
    final channel = runtime!.roles
        .where((r) => r.grant.role == role)
        .firstOrNull;
    if (channel == null) return;
    final child = _agents[id] = _OmpChild(
      id,
      name,
      parent,
      role,
      prompt is String ? prompt : null,
    );
    _assistant('msg_omp_${newUuid()}', {
      'type': 'tool_use',
      'id': child.card,
      'name': 'Agent',
      'input': {
        'description': id,
        'subagent_type': name,
        'prompt': ?child.prompt,
        'model': channel.grant.scope.origin,
        'run_in_background': data['detached'] == true,
      },
    }, parent: parent?.card);
    _system('task_started', {
      'task_id': child.task,
      'tool_use_id': child.card,
      'task_type': 'local_agent',
      'is_backgrounded': data['detached'] == true,
      'description': id,
      'stoppable': true,
    });
  }

  void _progress(_OmpChild child, String text) {
    if (text.isEmpty || text == child.activity) return;
    child.activity = text;
    _system('task_progress', {
      'task_id': child.task,
      'tool_use_id': child.card,
      'description': text.length > 240 ? '${text.substring(0, 240)}…' : text,
      'usage': {'tool_uses': child.uses, 'total_tokens': child.tokens},
    });
  }

  void _workerEvent(String type, OmpFrame data) {
    if (type == 'subagent_lifecycle' && data['status'] == 'started') {
      _beginAgent(data);
      return;
    }
    final progress = data['progress'];
    final child =
        _agents[data['id'] ?? (progress is Map ? progress['id'] : null)];
    if (child == null || child.ended) return;
    if (type == 'subagent_lifecycle') {
      final status = data['status'];
      if (status == 'completed' ||
          status == 'failed' ||
          status == 'error' ||
          status == 'cancelled' ||
          status == 'aborted') {
        if (child.last.isEmpty && data['error'] != null) {
          child.last = _safe(data['error']!);
        }
        _endAgent(
          child,
          status == 'completed'
              ? 'completed'
              : status == 'failed' || status == 'error'
              ? 'failed'
              : 'stopped',
        );
      }
      return;
    }
    if (type == 'subagent_progress') {
      if (progress is Map) {
        final info =
            progress['lastTool'] ??
            progress['description'] ??
            data['assignment'];
        if (info is String) _progress(child, info);
      }
      return;
    }
    final event = data['event'];
    if (event is! OmpFrame) return;
    switch (event['type']) {
      case 'tool_execution_start' || 'tool_execution_end':
        if (event['type'] == 'tool_execution_start') {
          child.uses++;
          _progress(child, event['toolName'] as String? ?? '');
        }
        _item(event, child);
      case 'message_end':
        final message = event['message'];
        if (message is! Map || message['role'] != 'assistant') return;
        final usage = message['usage'];
        if (usage is Map && usage['totalTokens'] is int) {
          child.tokens += usage['totalTokens'] as int;
        }
        final content = message['content'];
        final text = content is String
            ? content
            : content is List
            ? content
                  .whereType<Map>()
                  .where((b) => b['type'] == 'text')
                  .map((b) => b['text'])
                  .whereType<String>()
                  .join('')
            : '';
        if (text.isEmpty) return;
        child.last = text;
        final model = runtime!.roles
            .where((r) => r.grant.role == child.role)
            .firstOrNull
            ?.grant
            .scope
            .origin;
        _assistant(
          'msg_omp_${newUuid()}',
          {'type': 'text', 'text': text},
          parent: child.card,
          model: model,
        );
      case 'auto_compaction_start':
        _progress(child, 'Compacting…');
    }
  }

  void _endAgent(_OmpChild child, String status) {
    if (child.ended) return;
    child.ended = true;
    _toolResult(
      child.card,
      child.last,
      status != 'completed',
      child.parent?.card,
    );
    _system('task_notification', {
      'task_id': child.task,
      'tool_use_id': child.card,
      'status': status,
      'summary': child.last.length > 240
          ? '${child.last.substring(0, 240)}…'
          : child.last,
      'usage': {'tool_uses': child.uses, 'total_tokens': child.tokens},
    });
  }

  Future<OmpFrame> _workerControl(OmpFrame request) async {
    if (request['subtype'] == 'stop_task' && runtime != null) {
      final job = _jobs.values
          .where((j) => j.task == request['task_id'] && j.announced)
          .firstOrNull;
      if (job != null) {
        server.write({
          'type': 'open_bao_cancel_job',
          'handle': job.handle,
          'gate': runtime!.gate,
        });
        return const {};
      }
    }
    final worker = _agents.values
        .where((c) => c.task == request['task_id'])
        .firstOrNull;
    if (runtime == null ||
        worker == null ||
        _stopping ||
        _turn == null ||
        (worker.ended && request['subtype'] != 'task_messages')) {
      throw StateError('This task is no longer running.');
    }
    final fields = {'subagentId': worker.id};
    switch (request['subtype']) {
      case 'stop_task':
        return _rpc('cancel_subagent', fields);
      case 'steer_task':
        final message = request['message'];
        if (_readOnly ||
            message is! String ||
            message.trim().isEmpty ||
            message.length > 64000) {
          throw StateError('Cannot steer this task.');
        }
        return _rpc('steer_subagent', {...fields, 'message': message.trim()});
      case 'task_messages':
        final data = await _rpc('get_subagent_messages', fields);
        return {'messages': data['messages'] ?? const []};
      default:
        throw StateError('Unknown task operation.');
    }
  }
}
