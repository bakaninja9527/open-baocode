/// The source of an operation, captured when it starts. Native IDs are
/// diagnostic, only [turn] addresses a user message in this conversation.
class ChangeOrigin {
  const ChangeOrigin(
    this.turn, {
    this.engine,
    this.thread,
    this.nativeTurn,
    this.agent,
    this.tool,
    this.task,
    this.started,
  });

  final String turn;
  final String? engine;
  final String? thread;
  final String? nativeTurn;
  final String? agent;
  final String? tool;
  final String? task;
  final int? started;

  Map<String, Object?> toJson() => {
    'turn': turn,
    'engine': ?engine,
    'thread': ?thread,
    'nativeTurn': ?nativeTurn,
    'agent': ?agent,
    'tool': ?tool,
    'task': ?task,
    'started': ?started,
  };

  factory ChangeOrigin.fromJson(Map json) => ChangeOrigin(
    json['turn'] as String,
    engine: json['engine'] as String?,
    thread: json['thread'] as String?,
    nativeTurn: json['nativeTurn'] as String?,
    agent: json['agent'] as String?,
    tool: json['tool'] as String?,
    task: json['task'] as String?,
    started: json['started'] as int?,
  );

  ChangeOrigin withTask(String? id) => ChangeOrigin(
    turn,
    engine: engine,
    thread: thread,
    nativeTurn: nativeTurn,
    agent: agent,
    tool: tool,
    task: id ?? task,
    started: started,
  );
}

/// Optional richer companion to EditWatch. These callbacks are not replayed
/// when a transcript opens. The transport must bind the original turn first.
abstract interface class JournalWatch {
  Future<void> edit(
    ChangeOrigin source,
    String path, {
    required bool before,
    bool failed = false,
  });
  Future<void> beforeCommand(ChangeOrigin source, String command);
  void command(ChangeOrigin source, String command, String status);
  void nativeChanges(ChangeOrigin source, Map<String, Object?> event);
}

/// One instance per kernel. The transport IDs and task links are local to
/// that instance, so equal tool IDs in two windows never share a turn.
class ChangeTracker {
  ChangeTracker({
    required this.turn,
    required this.engine,
    required this.watch,
  });
  final String? Function() turn;
  final String Function() engine;
  final JournalWatch? Function() watch;
  final _sources = <String, ChangeOrigin>{};
  final _tasks = <String, String>{};
  final _shell = <String, String>{};
  final _done = <String>{};

  ChangeOrigin? source(
    String? id, {
    String? parent,
    String? task,
    String? thread,
    String? nativeTurn,
  }) {
    final known = _sources[id];
    if (known != null && thread == null && nativeTurn == null && task == null) {
      return known;
    }
    final owner = _sources[parent];
    final user = known?.turn ?? owner?.turn ?? turn();
    if (user == null) return null;
    final value = ChangeOrigin(
      user,
      engine: known?.engine ?? owner?.engine ?? engine(),
      agent: parent ?? known?.agent,
      tool: id,
      task: task ?? known?.task ?? owner?.task,
      started: known?.started ?? DateTime.now().microsecondsSinceEpoch,
      thread: thread ?? known?.thread,
      nativeTurn: nativeTurn ?? known?.nativeTurn,
    );
    if (id != null) {
      _sources[id] = value;
      if (_sources.length > 4000) {
        // Do not recycle a still-running shell's user turn when a long
        // session emits thousands of unrelated tool calls.
        final old = _sources.keys.firstWhere(
          (key) => !_shell.containsKey(key) && !_tasks.containsValue(key),
          orElse: () => _sources.keys.first,
        );
        _sources.remove(old);
        _shell.remove(old);
        _done.remove(old);
        _tasks.removeWhere((_, tool) => tool == old);
      }
    }
    return value;
  }

  ChangeOrigin? lookup(String id) => _sources[id];

  void _status(String id, String status, {String? task}) {
    if (_done.contains(id)) return;
    final owner = _sources[id];
    final command = _shell[id];
    if (owner == null || command == null) return;
    watch()?.command(owner.withTask(task), command, status);
    if (status != 'running' && status != 'background') {
      _shell.remove(id);
      _done.add(id);
    }
  }

  void _background(String task, String tool) {
    if (_tasks[task] == tool && _sources[tool]?.task == task) return;
    _tasks[task] = tool;
    source(tool, task: task);
    _status(tool, 'background', task: task);
  }

  void receive(Map<String, Object?> message) {
    final sink = watch();
    if (sink == null) return;
    final parent = message['parent_tool_use_id'] as String?;
    if (message['type'] == 'system') {
      if (message['subtype'] == 'open_bao_changes') {
        final id = message['tool_use_id'] as String?;
        // A late notification from an evicted or closed OMP task cannot
        // claim whichever user turn happens to be active now.
        if (message['kind'] == 'omp_journal' && _sources[id]?.engine != 'omp') {
          return;
        }
        final owner = source(
          id,
          parent: parent,
          thread: message['threadId'] as String?,
          nativeTurn: message['turnId'] as String?,
        );
        if (owner != null) sink.nativeChanges(owner, message);
        return;
      }
      if (message case {
        'task_id': final String task,
        'subtype': final String event,
      }) {
        final tool = message['tool_use_id'] as String? ?? _tasks[task];
        if (tool == null) return;
        if (event == 'task_started') {
          source(tool, parent: parent);
          if (message['is_backgrounded'] == true) {
            _background(task, tool);
          } else {
            _tasks[task] = tool;
            source(tool, parent: parent, task: task);
          }
        } else if (event == 'task_notification') {
          _status(tool, switch (message['status']) {
            'completed' || 'succeeded' => 'succeeded',
            'killed' || 'cancelled' || 'stopped' => 'cancelled',
            'failed' => 'failed',
            _ => 'unknown',
          }, task: task);
          _tasks.remove(task);
        }
      }
      return;
    }
    if (message case {
      'type': 'assistant' || 'user',
      'message': {'content': final List blocks},
    }) {
      for (final raw in blocks.whereType<Map>()) {
        if (raw case {'type': 'tool_use', 'id': final String id}) {
          final owner = source(id, parent: parent);
          if (owner == null) continue;
          if (raw case {
            'name': 'Bash' || 'PowerShell' || 'Shell',
            'input': {'command': final String command},
          }) {
            _shell[id] = command.length <= 320 ? command : '';
            _status(id, 'running');
          }
        } else if (raw case {
          'type': 'tool_result',
          'tool_use_id': final String id,
        }) {
          if (!_shell.containsKey(id)) continue;
          final value = message['tool_use_result'];
          final background = value is Map ? value['backgroundTaskId'] : null;
          if (background is String) {
            _background(background, id);
          } else {
            _status(id, raw['is_error'] == true ? 'failed' : 'succeeded');
          }
        }
      }
    }
  }

  void closeTurn(String turn, {required bool interrupted}) {
    for (final tool in _shell.keys.toList()) {
      if (_sources[tool]?.turn == turn && !_tasks.containsValue(tool)) {
        _status(tool, interrupted ? 'cancelled' : 'unknown');
      }
    }
  }

  void reset() {
    for (final id in _shell.keys.toList()) {
      _status(id, 'unknown');
    }
    _sources.clear();
    _shell.clear();
    _tasks.clear();
    _done.clear();
  }
}
