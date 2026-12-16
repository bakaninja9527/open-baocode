import 'dart:async';
import 'dart:convert';

import 'package:bao_shared/conversation.dart'
    show SessionStore, handoffReminder, newUuid;
import 'package:bao_shared/util/json.dart' show jsonEquals;

import '../../models/omp_policy.dart';
import '../../models/launch_environment.dart' show ProxyEndpoint;
import '../agent_console.dart';
import '../claude_code/claude_code_translator.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_sdk_tools.dart';
import '../claude_code/control_channel.dart';

import 'omp_history.dart';
import 'omp_runtime.dart';

part 'omp_items.dart';
part 'omp_context.dart';
part 'omp_gate.dart';
part 'omp_agents.dart';
part 'omp_journal.dart';
part 'omp_tools.dart';
part 'omp_terminal.dart';

typedef OmpFrame = Map<String, Object?>;

abstract interface class OmpWire {
  Stream<OmpFrame> get messages;
  void write(OmpFrame message);
  void close();
}

/// OMP owns the tool loop. One adapter owns one process and one local
/// connection. It never asks OMP to switch credentials or cycle models.
class OmpSession
    implements
        ClaudeCodeTransport,
        LocalPromptTransport,
        SessionProcess,
        HasAgentConsole {
  OmpSession({
    required this.launch,
    required this.store,
    required this.server,
    required this.endpoint,
    this.history,
    this.runtime,
    this.stallAfter = const Duration(minutes: 30),
  }) : _mode = launch.permissionMode ?? 'default' {
    server.messages.listen(
      _receive,
      onDone: _ended,
      onError: (Object _) => _stop('Oh My Pi RPC output could not be read.'),
    );
  }
  static const provider = 'open-baocode';
  final ClaudeLaunch launch;
  final SessionStore store;
  final OmpWire server;
  final ProxyEndpoint endpoint;
  final OmpHistory? history;
  final OmpRuntime? runtime;
  final Duration stallAfter;
  final _out = StreamController<OmpFrame>();
  final _exited = Completer<void>();
  final _ready = Completer<void>();
  final _queue = <String, OmpFrame>{};
  final _requests = <String, Completer<OmpFrame>>{};
  final _tools = <String>{};
  final _skills = <OmpFrame>[];
  String? _warning;
  final _hostCalls = <String>{};
  final _calls = <String, _OmpCall>{};
  final _seen = <String>{};
  final _agents = <String, _OmpChild>{};
  final _jobs = <String, _OmpJob>{};
  (String, String)? _consoleKey;
  AgentConsole? _console;
  @override
  AgentConsole? get activeConsole => _console;
  final _spawns = <(String?, String), OmpFrame>{};
  final _started = Stopwatch();
  final _text = StringBuffer();
  String? _streamId;
  OmpFrame _hooks = const {};
  late final _bridge = ControlChannel(_emit);
  var _serial = 0;
  var _closed = false;
  var _initialized = false;
  var _first = true;
  var _stopping = false;
  var _approvals = 0;
  var _pendingSnapshots = 0;
  var _used = 0;
  String? _nativeId;
  String _nativePrompt = '';
  bool _refreshUsage = false;
  int _usageGeneration = 0;
  int? _window;
  var _failedStart = false;
  bool _settled = false;
  bool _promptDone = false;
  String? _turn;
  String? _request;
  String? _failure;
  String? _turnError;
  String _mode;
  OmpFrame _usage = const {};
  Timer? _timer;
  Timer? _abort;
  bool get _readOnly => _mode == 'plan' || _mode == 'dontAsk';
  @override
  String get promptEngine => runtime == null ? 'Oh My Pi RPC' : 'Oh My Pi SDK';
  @override
  String? get submittedPrompt => [
    if (_nativePrompt.isNotEmpty) _nativePrompt,
    ?launch.channelScope?.projectInstructions,
  ].join('\n\n');
  @override
  Stream<OmpFrame> get messages => _out.stream;
  @override
  Future<void> get exited => _exited.future;
  void _emit(OmpFrame value) {
    if (!_closed) _out.add({...value, 'session_id': store.sessionId});
  }

  void _system(String subtype, OmpFrame data) =>
      _emit({'type': 'system', 'subtype': subtype, ...data});

  String _safe(Object value) {
    final text = (runtime?.redact('$value') ?? '$value')
        .replaceAll(endpoint.token, '[local connection]')
        .replaceAll(endpoint.baseUrl, '[local channel]');
    return text.length > 512 ? '${text.substring(0, 512)}…' : text;
  }

  void _reply(String id, [OmpFrame result = const {}, String? error]) => _emit({
    'type': 'control_response',
    'response': {
      'request_id': id,
      'subtype': error == null ? 'success' : 'error',
      if (error == null) 'response': result else 'error': error,
    },
  });

  @override
  void write(OmpFrame message) {
    if (_closed || _bridge.receive(message)) return;
    if (message case {
      'type': 'control_request',
      'request_id': final String id,
      'request': final OmpFrame request,
    }) {
      unawaited(_control(id, request));
    } else if (message case {
      'type': 'user',
      'uuid': final String id,
      'message': final OmpFrame user,
    }) {
      if (_turn == id || _queue.containsKey(id)) return;
      _queue[id] = user;
      _next();
    }
  }

  Future<OmpFrame> _rpc(
    String type, [
    OmpFrame fields = const {},
    String? key,
  ]) async {
    if (_closed) throw StateError('Oh My Pi stopped.');
    final id = key ?? 'open-${++_serial}';
    final job = _requests[id] = Completer<OmpFrame>();
    try {
      server.write({'id': id, 'type': type, ...fields});
      return await job.future.timeout(
        type == 'compact' ? stallAfter : const Duration(seconds: 28),
      );
    } finally {
      _requests.remove(id);
    }
  }

  Future<void> _initialize() async {
    // First launch on a cold or translated host can take longer than
    // subsequent RPC calls. Stay inside the desktop's 60s initialize limit.
    await _ready.future.timeout(
      const Duration(seconds: 45),
      onTimeout: () => throw TimeoutException('Oh My Pi did not become ready.'),
    );
    if (_failedStart || _closed) {
      throw StateError('Oh My Pi did not start a compatible RPC session.');
    }
    final state = await _rpc('get_state');
    final model = state['model'];
    if (model is! Map ||
        model['id'] != launch.omp!.modelId ||
        model['provider'] != provider ||
        model['baseUrl'] != endpoint.baseUrl ||
        model['api'] !=
            (runtime?.roles.first.grant.api ?? 'anthropic-messages') ||
        state['isStreaming'] != false ||
        state['isSettled'] != true) {
      throw StateError(
        'Oh My Pi did not confirm the requested model, channel or session.',
      );
    }
    history?.confirm(state);
    if (runtime != null) _readNativeContext(state);
    await _rpc('set_auto_retry', {'enabled': false});
    if (runtime != null) {
      final sub = await _rpc('set_subagent_subscription', {'level': 'events'});
      if (sub['level'] != 'events') {
        throw StateError('Oh My Pi did not enable task events.');
      }
    }
    if (runtime?.profile.skills.isNotEmpty == true) {
      final available = await _rpc('get_available_commands');
      if (available['commands'] case final List commands) {
        for (final c in commands.whereType<OmpFrame>()) {
          final name = c['name'];
          if (c['source'] == 'skill' &&
              name is String &&
              name.startsWith('skill:')) {
            _skills.add({'name': name, 'description': c['description'] ?? ''});
          }
        }
      }
    }
    await _registerTools();
    _initialized = true;
  }

  Future<void> _control(String id, OmpFrame request) async {
    try {
      switch (request['subtype']) {
        case 'initialize':
          if (request['hooks'] case final OmpFrame hooks) _hooks = hooks;
          await _initialize();
          _reply(id, {
            'commands': [
              if (runtime != null)
                {'name': 'compact', 'description': 'Oh My Pi', 'builtin': true},
              ..._skills,
            ],
            'models': const [],
            'current_permission_mode': _mode,
          });
          _next();
        case 'get_settings':
          _reply(id, {
            'applied': {'model': launch.model, 'effort': launch.omp?.effort},
          });
        case 'get_context_usage':
          await _syncAfterCompact();
          _reply(id, {
            'totalTokens': _used,
            'maxTokens': _window ?? launch.autocompact ?? 200000,
            'categories': [
              if (_used > 0) {'name': 'Messages', 'tokens': _used},
            ],
          });
        case 'set_permission_mode':
          _mode = request['mode'] as String? ?? 'default';
          _reply(id);
        case 'stop_task' || 'steer_task' || 'task_messages':
          _reply(id, await _workerControl(request));
        case 'interrupt':
          _reply(id);
          _interrupt();
        case 'cancel_async_message':
          final key = request['message_uuid'];
          final removed = _queue.remove(key) != null;
          if (removed) _lifecycle(key as String, 'cancelled');
          _reply(id, {'cancelled': removed});
        case 'rename_session':
          final title = '${request['title'] ?? ''}'.trim();
          if (title.isEmpty) throw StateError('A title is required.');
          store.note({'type': 'custom-title', 'customTitle': title});
          _reply(id);
          _system('session_title_changed', {'title': title});
        case 'set_model':
          if (request['model'] != launch.model) {
            throw StateError('Restart Oh My Pi to change models.');
          }
          _reply(id);
        case 'apply_flag_settings' || 'get_usage' || 'mcp_status':
          _reply(id);
        default:
          _reply(id, const {}, 'Unsupported Oh My Pi control.');
      }
    } on Object catch (error) {
      _reply(id, const {}, _safe(error));
      if (request['subtype'] == 'initialize') close();
    }
  }

  void _lifecycle(String id, String state) =>
      _emit({'type': 'command_lifecycle', 'command_uuid': id, 'state': state});

  void _next() {
    if (_closed || !_initialized || _turn != null || _queue.isEmpty) return;
    final id = _turn = _queue.keys.first;
    final user = _queue.remove(id)!;
    _request = 'prompt-${++_serial}';
    _promptDone = _settled = _stopping = false;
    _turnError = null;
    _usage = const {};
    _seen.clear();
    _started
      ..reset()
      ..start();
    _watch();
    unawaited(
      _send(id, user).catchError((Object error) {
        if (id == _turn && !_closed) _stop(_safe(error));
      }),
    );
  }

  Future<void> _send(String id, OmpFrame user) async {
    final previous = _first && history?.resumed != true
        ? handoffReminder(store.chain)
        : null;
    final raw = user['content'];
    final blocks = raw is List
        ? raw
        : [
            {'type': 'text', 'text': '$raw'},
          ];
    final prompt = <String>[
      ?previous,
      if (_readOnly) 'Read only. Explain the plan without modifying files.',
      for (final block in blocks)
        if (block case {'type': 'text', 'text': final String text}) text,
    ].join('\n\n');
    final images = [
      for (final block in blocks)
        if (block case {
          'type': 'image',
          'source': {
            'type': 'base64',
            'media_type': final String mime,
            'data': final String data,
          },
        })
          {'type': 'image', 'mimeType': mime, 'data': data},
    ];
    if (prompt.isEmpty && images.isEmpty) {
      throw StateError('No supported text or images.');
    }
    history?.beginTurn();
    final entry = store.append({
      'uuid': id,
      'type': 'user',
      'message': {'role': 'user', 'content': blocks},
    });
    if (_warning case final String info) {
      _system('informational', {
        'uuid': newUuid(),
        'level': 'warning',
        'content': info,
      });
      _warning = null;
    }
    _first = false;
    _system('init', {
      'cwd': launch.cwd,
      'model': launch.model,
      'permissionMode': _mode,
      'tools': const <String>[],
    });
    _system('session_state_changed', {'state': 'running'});
    _emit({
      'type': 'user',
      'uuid': id,
      'timestamp': entry['timestamp'],
      'message': entry['message'],
      'isReplay': true,
      'parent_tool_use_id': null,
    });
    _lifecycle(id, 'started');
    // Wrapping a leading slash keeps arbitrary user text out of OMP's
    // local command dispatcher. No agent-generated flags are interpreted.
    final command = prompt.trimLeft().split(RegExp(r'\s+')).first;
    if (runtime != null && command == '/compact' && images.isEmpty) {
      return _manualCompact(
        id,
        prompt.trimLeft().substring(command.length).trim(),
      );
    }
    final skill = _skills.any((s) => command == '/${s['name']}');
    await _rpc('prompt', {
      'message': !skill && prompt.trimLeft().startsWith('/')
          ? 'User request:\n$prompt'
          : prompt,
      if (images.isNotEmpty) 'images': images,
    }, _request);
  }

  void _receive(OmpFrame frame) {
    if (_closed) return;
    try {
      final id = frame['id'];
      if (frame['type'] == 'ready') {
        if (_ready.isCompleted) return;
        _failedStart = frame['protocolVersion'] != 1;
        _ready.complete();
        return;
      }
      if (frame['type'] == 'response') {
        final waiting = _requests.remove(id);
        if (waiting == null) return;
        if (frame['success'] != true) {
          waiting.completeError(
            StateError(
              _safe(frame['error'] ?? 'Oh My Pi rejected the request.'),
            ),
          );
        } else {
          final data = frame['data'];
          waiting.complete(data is OmpFrame ? data : const {});
        }
        return;
      }
      if (runtime != null &&
          frame['type'] == 'extension_ui_request' &&
          frame['method'] == 'notify') {
        final prefix = '${runtime!.gate}\n';
        final message = frame['message'];
        if (message is String && message.startsWith(prefix)) {
          _journalNotice(message.substring(prefix.length));
          return;
        }
      }
      if (frame
          case {
            'type': 'extension_ui_request',
            'method': 'notify',
            'notifyType': 'warning',
            'message': final String message,
          }
          when runtime != null && message.startsWith('Open-BaoCode: ')) {
        _warning =
            'Oh My Pi skipped unapproved or unavailable integrations: ${_safe(message.substring(14))}';
        return;
      }
      if (_turn == null) {
        if (frame['type'] == 'extension_ui_request' && id is String) {
          server.write({
            'type': 'extension_ui_response',
            'id': id,
            'cancelled': true,
          });
        }
        return;
      }
      _watch();
      switch (frame['type']) {
        case 'prompt_result' when id == _request:
          _promptDone = true;
          _settled = frame['sessionSettled'] == true;
          if (frame['status'] != 'completed' && !_stopping) {
            _turnError ??= _safe(
              frame['error'] ?? 'Oh My Pi did not complete this request.',
            );
          }
          _settle();
        case 'session_settled':
          _settled = true;
          _settle();
        case 'subagent_event' || 'subagent_lifecycle' || 'subagent_progress':
          if (frame['payload'] case final OmpFrame payload
              when runtime != null) {
            _workerEvent(frame['type'] as String, payload);
          }
        case 'extension_ui_request':
          unawaited(_approve(frame));
        case 'host_tool_call':
          unawaited(_hostTool(frame));
        case 'host_tool_cancel':
          _hostCalls.remove(id);
        case 'auto_compaction_start' || 'manual_compaction_start':
          _system('status', {'status': 'compacting'});
        case 'auto_compaction_end' || 'manual_compaction_end':
          _compacted(frame);
        case 'message_update' ||
            'message_end' ||
            'tool_execution_start' ||
            'tool_execution_end':
          _item(frame);
      }
    } on Object {
      _stop('Oh My Pi returned an invalid RPC event.');
    }
  }

  void _watch() {
    _timer?.cancel();
    if (_approvals > 0 || _hostCalls.isNotEmpty || _closed || _turn == null) {
      return;
    }
    _timer = Timer(
      stallAfter,
      () => _stop(
        'Oh My Pi stopped responding. Check the last operation before retrying.',
      ),
    );
  }

  void _interrupt() {
    if (_turn == null || _stopping) return;
    _stopping = true;
    _abort = Timer(
      const Duration(seconds: 5),
      () => _stop('Oh My Pi cancellation timed out.'),
    );
    _bridge.failAll('Cancelled');
    unawaited(
      _rpc('abort').then<void>(
        (_) {},
        onError: (Object _) {
          if (_stopping && _turn != null) {
            _stop('Oh My Pi could not cancel this request.');
          }
        },
      ),
    );
  }

  void _settle() {
    if (!_promptDone || !_settled || _turn == null || _pendingSnapshots > 0) {
      return;
    }
    _finish();
  }

  void _finish() {
    if (_turn == null || _closed) return;
    _timer?.cancel();
    _abort?.cancel();
    _started.stop();
    _flush();
    _retireConsole();
    _finishJobs(closing: _stopping || _failure != null);
    for (final child in _agents.values.where((c) => !c.ended)) {
      _endAgent(child, 'stopped');
    }
    _agents.clear();
    _spawns.clear();
    final failed = _turnError != null && !_stopping;
    if (!failed && !_stopping && _failure == null) {
      history?.checkpoint(store.leaf);
    }
    _turn = null;
    _request = null;
    _bridge.failAll('Turn ended');
    _hostCalls.clear();
    _system('status', {'status': null});
    _emit({
      'type': 'result',
      'subtype': failed || _stopping ? 'error_during_execution' : 'success',
      'is_error': failed,
      'retry_interrupted': failed,
      'result': ?_turnError,
      'duration_ms': _started.elapsedMilliseconds,
      'usage': _usage,
    });
    _system('session_state_changed', {'state': 'idle'});
    if (failed || _failure != null) {
      for (final id in _queue.keys) {
        _lifecycle(id, 'cancelled');
      }
      _queue.clear();
    } else {
      scheduleMicrotask(_next);
    }
  }

  void _stop(String reason) {
    if (_closed) return;
    _failure = reason;
    _turnError = reason;
    _finish();
    close();
  }

  void _ended() {
    if (!_closed) {
      _stop('Oh My Pi exited unexpectedly. Check its version and API channel.');
    }
    if (!_exited.isCompleted) _exited.complete();
  }

  @override
  void close() {
    if (_closed) return;
    if (_failure != null) {
      _emit(ClaudeExit.message(1, _failure!, executable: launch.ompExecutable));
    }
    _retireConsole();
    _finishJobs(closing: true);
    _closed = true;
    _timer?.cancel();
    _abort?.cancel();
    if (!_ready.isCompleted) _ready.complete();
    _bridge.failAll('Oh My Pi stopped.');
    for (final c in _requests.values) {
      if (!c.isCompleted) c.completeError(StateError('Oh My Pi stopped.'));
    }
    _requests.clear();
    _queue.clear();
    launch.channelScope?.close();
    server.close();
    unawaited(_out.close());
  }
}
