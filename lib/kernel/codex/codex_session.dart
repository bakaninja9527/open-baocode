import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:bao_agent/bao_agent.dart' show SessionStore, newUuid;
import 'package:bao_remote/acp.dart' show handoffReminder;

import '../../models/launch_environment.dart';
import '../../update/version.dart';
import '../claude_code/claude_code_translator.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_sdk_tools.dart';
import '../claude_code/control_channel.dart';
import 'codex_transport.dart';

part 'codex_items.dart';
part 'codex_tools.dart';

typedef _Json = Map<String, Object?>;

/// The desktop session protocol also used by the built-in engine and agy.
/// Codex owns its native thread, approvals, tool loop and compaction.
/// The shared JSONL contains user-visible items for replay and handoff,
/// never an app-server token, reasoning ciphertext or provider config.
class CodexSession
    implements ClaudeCodeTransport, LocalPromptTransport, SessionProcess {
  CodexSession({
    required this.launch,
    required this.server,
    required this.store,
    required this.endpoint,
    this.stallAfter = const Duration(minutes: 30),
  }) : _mode = launch.permissionMode ?? 'default' {
    server.messages.listen(
      _receive,
      onDone: _ended,
      onError: (Object _) {
        _stop('Codex app-server output could not be read.');
      },
    );
  }

  final ClaudeLaunch launch;
  final CodexTransport server;
  final SessionStore store;
  final NativeCodexEndpoint endpoint;
  final Duration stallAfter;
  NativeCodexTarget get target => launch.codex!;
  late final ControlChannel _kernel = ControlChannel(_emit);
  final _out = StreamController<_Json>();
  final _exited = Completer<void>();
  final _pending = <int, Completer<_Json>>{};
  final _queue = <String, _Json>{};
  final _tools = <String>{};
  final _calls = <String, String>{};
  final _texts = <String, StringBuffer>{};
  final _completedItems = <String>{};
  final _serverRequests = <Object>{};
  final _heartbeats = Stopwatch();
  int _nextId = 0;
  int _toolId = 0;
  bool _closed = false;
  bool _initialized = false;
  bool _stopping = false;
  bool _first = true;
  String _mode;
  String? _thread;
  String? _turn;
  String? _localTurn;
  String? _failure;
  String? _lastError;
  Timer? _timer;
  Timer? _cancelTimer;
  int _used = 0;
  int? _window;
  _Json _usage = const {};
  final _started = Stopwatch();

  @override
  String get promptEngine => 'Codex app-server';
  @override
  String? submittedPrompt;
  @override
  Stream<Map<String, Object?>> get messages => _out.stream;
  @override
  Future<void> get exited => _exited.future;

  void _emit(_Json message) {
    if (!_closed) _out.add({...message, 'session_id': store.sessionId});
  }

  void _system(String subtype, _Json fields) =>
      _emit({'type': 'system', 'subtype': subtype, ...fields});

  void _reply(String id, [_Json result = const {}, String? error]) => _emit({
    'type': 'control_response',
    'response': {
      'request_id': id,
      'subtype': error == null ? 'success' : 'error',
      if (error == null) 'response': result else 'error': error,
    },
  });

  @override
  void write(Map<String, Object?> message) {
    if (_closed || _kernel.receive(message)) return;
    if (message case {
      'type': 'control_request',
      'request_id': final String id,
      'request': final _Json request,
    }) {
      unawaited(_control(id, request));
    } else if (message case {
      'type': 'user',
      'uuid': final String id,
      'message': final _Json user,
    }) {
      if (_localTurn == id || _queue.containsKey(id)) return;
      _queue[id] = user;
      _next();
    }
  }

  Future<void> _control(String id, _Json request) async {
    try {
      switch (request['subtype']) {
        case 'initialize':
          await _initialize();
          _reply(id, {
            'commands': [
              {
                'name': 'compact',
                'description': 'Compact the current Codex thread',
              },
            ],
            'models': const [],
            'current_permission_mode': _mode,
          });
          _next();
        case 'get_settings':
          _reply(id, {
            'applied': {'model': launch.model, 'effort': target.effort},
          });
        case 'set_permission_mode':
          _mode = request['mode'] as String? ?? 'default';
          _reply(id);
        case 'get_context_usage':
          _reply(id, _context);
        case 'cancel_async_message':
          final key = request['message_uuid'];
          final cancelled = _queue.remove(key) != null;
          if (cancelled) {
            _emit({
              'type': 'command_lifecycle',
              'command_uuid': key,
              'state': 'cancelled',
            });
          }
          _reply(id, {'cancelled': cancelled});
        case 'interrupt':
          _reply(id);
          _interrupt();
        case 'rename_session':
          final title = '${request['title'] ?? ''}'.trim();
          if (title.isEmpty) throw StateError('A title is required');
          store.note({'type': 'custom-title', 'customTitle': title});
          _reply(id);
          _system('session_title_changed', {'title': title});
        case 'rewind_conversation':
          final key = request['target_message_uuid'];
          final rewound =
              _localTurn == null &&
              _queue.isEmpty &&
              key is String &&
              store.rewindTo(key);
          if (rewound) {
            _thread = null;
            _first = true;
            _used = 0;
          }
          _reply(id, {'rewound': rewound});
        case 'set_model':
          if (request['model'] != launch.model) {
            throw StateError(
              'A new Codex connection is required for this model',
            );
          }
          _reply(id);
        case 'apply_flag_settings' || 'mcp_status' || 'get_usage':
          _reply(id);
        default:
          _reply(
            id,
            const {},
            'Unsupported Codex control: ${request['subtype']}',
          );
      }
    } on Object catch (error) {
      _reply(id, const {}, _safe(error));
    }
  }

  String _safe(Object error) =>
      '$error'.replaceAll(endpoint.token, '[local connection]');

  Future<_Json> _rpc(String method, _Json params) async {
    if (_closed) throw StateError('Codex app-server stopped');
    final id = ++_nextId;
    final pending = _pending[id] = Completer<_Json>();
    try {
      server.write({'id': id, 'method': method, 'params': params});
      return await pending.future.timeout(const Duration(seconds: 45));
    } finally {
      _pending.remove(id);
    }
  }

  Future<void> _initialize() async {
    await _rpc('initialize', {
      'clientInfo': {
        'name': 'open_baocode',
        'title': 'Open-BaoCode',
        'version': appVersionString.split('+').first,
      },
      'capabilities': {'experimentalApi': true},
    });
    server.write({
      'method': 'initialized',
      'params': const <String, Object?>{},
    });
    _initialized = true;
  }

  String get _approval => switch (_mode) {
    'plan' || 'dontAsk' => 'never',
    'acceptEdits' => 'on-request',
    _ => 'untrusted',
  };

  bool get _readOnly => _mode == 'plan' || _mode == 'dontAsk';

  Future<String> _startThread() async {
    final tools = await _sessionTools();
    final prompt = [
      launch.systemPrompt,
      if (_tools.contains('session_new'))
        'When the user delegates work to an agent on another model or engine, '
            'use session_models and session_new. Check session_wait or session_read '
            'for completion, failure or a pending approval. Do not repeat failed '
            'operations without checking what already ran. '
            'For an independent Claude Code review of recent edits, use '
            'session_new with engine "claude" and handoff '
            '{"type":"review","scope":"last_edit_turn","readOnly":true}. '
            'The desktop freezes the edited versions and returns the report. '
            'Do not use a new worktree, send the whole chat or silently switch '
            'to another reviewer. Review alone never authorizes a fix.',
    ].join('\n\n');
    submittedPrompt = prompt;
    const provider = 'open_baocode';
    final result = await _rpc('thread/start', {
      'modelProvider': provider,
      'model': target.modelId,
      'cwd': launch.cwd,
      'ephemeral': true,
      'approvalPolicy': _approval,
      'sandbox': _readOnly ? 'read-only' : 'workspace-write',
      'developerInstructions': prompt,
      if (tools.isNotEmpty) 'dynamicTools': tools,
      'config': {
        'model_provider': provider,
        'model_providers': {
          provider: {
            'name': 'Open-BaoCode',
            'base_url': endpoint.baseUrl,
            'experimental_bearer_token': endpoint.token,
            'wire_api': 'responses',
            'supports_websockets': false,
            'request_max_retries': 0,
            'stream_max_retries': 0,
          },
        },
        'model_context_window': ?launch.autocompact,
        // Keep native AGENTS.md precedence. Projects from other engines
        // can supply the instruction file they already maintain.
        'project_doc_fallback_filenames': ['CLAUDE.md', 'GEMINI.md'],
        'check_for_update_on_startup': false,
        'analytics.enabled': false,
      },
    });
    if (result['modelProvider'] != provider ||
        result['model'] != target.modelId) {
      throw StateError('Codex did not accept the selected model and provider.');
    }
    final thread = (result['thread'] as Map?)?['id'];
    if (thread is! String || thread.isEmpty) {
      throw StateError('Codex returned no thread id.');
    }
    return _thread = thread;
  }

  void _next() {
    if (_closed || !_initialized || _localTurn != null || _queue.isEmpty) {
      return;
    }
    final id = _queue.keys.first;
    _localTurn = id;
    _started
      ..reset()
      ..start();
    _usage = const {};
    _lastError = null;
    _stopping = false;
    _completedItems.clear();
    final user = _queue.remove(id)!;
    unawaited(
      _startTurn(id, user).catchError((Object error) {
        if (!_closed && id == _localTurn) _finish(error: _safe(error));
      }),
    );
  }

  Future<void> _startTurn(String id, _Json user) async {
    final history = _first ? handoffReminder(store.chain) : null;
    final content = user['content'];
    final blocks = content is List
        ? content
        : [
            {'type': 'text', 'text': '$content'},
          ];
    final inputs = <_Json>[
      if (history != null) {'type': 'text', 'text': history},
      if (_mode == 'plan')
        {'type': 'text', 'text': 'Plan only. Do not make changes.'},
      for (final block in blocks)
        if (block case {'type': 'text', 'text': final String text})
          {'type': 'text', 'text': text}
        else if (block case {
          'type': 'image',
          'source': {
            'media_type': final String mime,
            'data': final String data,
          },
        })
          {'type': 'image', 'url': 'data:$mime;base64,$data'},
    ];
    final compact = switch (blocks.lastOrNull) {
      {'type': 'text', 'text': '/compact'} => true,
      _ => false,
    };
    final entry = store.append({
      'uuid': id,
      'type': 'user',
      'message': {'role': 'user', 'content': blocks},
    });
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
      'message': entry['message'],
      'timestamp': entry['timestamp'],
      'parent_tool_use_id': null,
      'isReplay': true,
    });
    _emit({
      'type': 'command_lifecycle',
      'command_uuid': id,
      'state': 'started',
    });
    _watch();
    if (compact && _thread == null) {
      throw StateError('No active Codex thread to compact.');
    }
    final thread = _thread ?? await _startThread();
    if (_closed || id != _localTurn) return;
    if (_stopping) return _finish(interrupted: true);
    if (compact) {
      _system('status', {'status': 'compacting'});
      await _rpc('thread/compact/start', {'threadId': thread});
      return;
    }
    final result = await _rpc('turn/start', {
      'threadId': thread,
      'model': target.modelId,
      'input': inputs,
      'approvalPolicy': _approval,
      'sandboxPolicy': _readOnly
          ? {'type': 'readOnly'}
          : {
              'type': 'workspaceWrite',
              'writableRoots': launch.directories,
              'networkAccess': false,
            },
      if (target.effort case final String level
          when const {
            'minimal',
            'low',
            'medium',
            'high',
            'xhigh',
            'max',
          }.contains(level))
        'effort': level,
      if (target.fast) 'serviceTier': 'priority',
    });
    if (_closed || id != _localTurn) return;
    _first = false;
    _turn ??= (result['turn'] as Map?)?['id'] as String?;
    if (_stopping) _sendInterrupt();
  }

  _Json get _context => {
    'totalTokens': _used,
    'maxTokens': _window ?? launch.autocompact ?? 200000,
    'categories': [
      if (_used > 0) {'name': 'Messages', 'tokens': _used},
    ],
  };

  void _receive(_Json message) {
    if (_closed) return;
    final id = message['id'];
    final method = message['method'];
    if (method is! String) {
      final c = _pending.remove(id);
      if (c == null) return;
      if (message['error'] case final Map error) {
        c.completeError(
          StateError(_safe(error['message'] ?? 'Codex request failed')),
        );
      } else {
        c.complete((message['result'] as Map?)?.cast<String, Object?>() ?? {});
      }
      return;
    }
    final params = (message['params'] as Map?)?.cast<String, Object?>() ?? {};
    if (id != null) {
      unawaited(_serverCall(id, method, params));
      return;
    }
    if (_localTurn == null ||
        params['threadId'] != _thread ||
        _thread == null) {
      return;
    }
    if (params['turnId'] case final String turn
        when _turn != null && turn != _turn) {
      return;
    }
    _heartbeats.reset();
    try {
      switch (method) {
        case 'turn/started':
          _turn ??= (params['turn'] as Map?)?['id'] as String?;
          _first = false;
          if (_stopping) _sendInterrupt();
        case 'turn/diff/updated':
          if (_turn != null &&
              params['turnId'] == _turn &&
              params['diff'] is String) {
            _system('open_bao_changes', {
              'kind': 'cumulative',
              'threadId': _thread,
              'turnId': _turn,
              'diff': params['diff'],
            });
          }
        case 'turn/completed':
          if (params['turn'] case final Map turn) {
            if (_turn != null && turn['id'] != _turn) return;
            final status = turn['status'];
            final error = (turn['error'] as Map?)?['message'];
            _finish(
              interrupted: status == 'interrupted' || _stopping,
              error: status == 'completed' || status == 'interrupted'
                  ? null
                  : _safe(error ?? _lastError ?? 'Codex turn failed'),
            );
          }
        case 'error':
          if (params['willRetry'] != true) {
            _lastError = _safe(
              (params['error'] as Map?)?['message'] ?? 'Codex error',
            );
          }
        case 'thread/tokenUsage/updated':
          _recordUsage(params);
        case 'thread/compacted':
          _compacted();
        default:
          _item(method, params);
      }
    } on Object catch (error) {
      _stop('Codex event could not be read. ${_safe(error)}');
    }
  }

  void _watch() {
    _heartbeats
      ..reset()
      ..start();
    _timer?.cancel();
    _timer = Timer.periodic(
      stallAfter < const Duration(minutes: 1)
          ? stallAfter
          : const Duration(minutes: 1),
      (_) {
        if (_serverRequests.isNotEmpty) _heartbeats.reset();
        if (_heartbeats.elapsed >= stallAfter) {
          _stop(
            'Codex stopped responding. Check the last actions before retrying.',
          );
        }
      },
    );
  }

  void _interrupt() {
    if (_localTurn == null || _stopping) return;
    _stopping = true;
    if (_turn != null) _sendInterrupt();
    _cancelTimer = Timer(const Duration(seconds: 5), () {
      if (!_closed && _localTurn != null) {
        _stop('Codex did not acknowledge cancellation.');
      }
    });
  }

  String? _interrupting;
  void _sendInterrupt() {
    if (_turn == null || _turn == _interrupting) return;
    _interrupting = _turn;
    unawaited(
      _rpc('turn/interrupt', {
        'threadId': _thread,
        'turnId': _turn,
      }).then<void>((_) {}, onError: (Object _) {}),
    );
  }

  void _finish({String? error, bool interrupted = false}) {
    if (_localTurn == null || _closed) return;
    _timer?.cancel();
    _cancelTimer?.cancel();
    _heartbeats.stop();
    _started.stop();
    _flushItems();
    final stopped = _stopping || interrupted;
    _localTurn = null;
    _turn = null;
    _interrupting = null;
    _kernel.failAll('Turn ended');
    _system('status', {'status': null});
    _emit({
      'type': 'result',
      'subtype': error == null && !stopped
          ? 'success'
          : 'error_during_execution',
      'is_error': error != null && !stopped,
      if (error != null && !stopped) 'retry_interrupted': true,
      'result': ?error,
      'duration_ms': _started.elapsedMilliseconds,
      'usage': _usage,
    });
    _system('session_state_changed', {'state': 'idle'});
    if (error != null && !stopped) {
      // The desktop retains these drafts for explicit retry.
      for (final id in _queue.keys) {
        _emit({
          'type': 'command_lifecycle',
          'command_uuid': id,
          'state': 'cancelled',
        });
      }
      _queue.clear();
    } else {
      scheduleMicrotask(_next);
    }
  }

  void _stop(String reason) {
    _failure ??= reason;
    if (_localTurn != null) _finish(error: reason);
    close();
  }

  void _ended() {
    if (!_closed) {
      _failure ??=
          'Codex app-server exited. Check the last actions before retrying.';
      if (_localTurn != null) _finish(error: _failure);
      close();
    }
    if (!_exited.isCompleted) _exited.complete();
  }

  @override
  void close() {
    if (_closed) return;
    if (_failure != null) {
      _emit(
        ClaudeExit.message(1, _failure!, executable: launch.codexExecutable),
      );
    }
    _closed = true;
    _timer?.cancel();
    _cancelTimer?.cancel();
    _kernel.failAll('Codex stopped');
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('Codex stopped'));
    }
    _pending.clear();
    _queue.clear();
    endpoint.close();
    server.close();
    unawaited(_out.close());
  }
}
