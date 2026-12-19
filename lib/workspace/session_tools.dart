import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../bots/bot_tools.dart';
import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../chat/review/change_review.dart';
import '../ide/git/git_checkout.dart' show ideSanitizeBranchName;
import '../ide/git/git_service.dart';
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/claude_code/claude_sdk_tools.dart';
import '../kernel/kernel_types.dart';
import '../kernel/delegation.dart';
import '../models/channel_routing.dart';
import '../models/engine_route.dart';
import '../models/model_provider.dart';
import '../models/model_providers.dart';
import '../remote/remote_location.dart';
import '../remote/project_host.dart';
import '../remote/remote_services.dart' show remoteGitService;
import '../remote/ssh_host.dart' show SshHost;
import 'agent_work_path.dart';
import 'delegation_log.dart';
import 'chat_branch_bar.dart' show ideNewWorktreePath;
import 'workspace.dart';

part 'review_handoff.dart';
part 'session_reports.dart';

/// Whether a project's agents may see the user's other conversations and
/// write to them (#934): the `chat.sessionTools` setting, off unless set.
/// Read as an agent starts: one started before has the tools as it had.
abstract final class SessionToolsSetting {
  static const settingKey = 'chat.sessionTools';

  /// Written when off; on, the setting is left out.
  static const off = false;

  /// On unless set to false.
  static bool enabled(Object? setting) => setting != false;

  /// The setting as it is now; main() points it at settings.json.
  static bool Function() current = () => true;
}

/// The bots, as the session tools see them: a bot looking after the user's
/// agents has the tools as a project's agent does, but for what it is told
/// of those it hands work to, which its own rules decide.
abstract interface class SessionToolsBots {
  /// The name of the bot working in [cwd]; null for none.
  String? botNameAt(String cwd);

  /// The bot in [cwd] handed [thread] work: told of it as its rules say.
  void handed(String cwd, AgentThread thread);

  /// Those the bot in [cwd] handed work to.
  Set<AgentThread> handedBy(String cwd);

  /// What the bot in [cwd] is told of one it handed work to, for the
  /// tools' answers.
  String toldOf(String cwd);
}

/// The tools an agent coordinating others has (`mcp__baocode__session_*`),
/// with [SessionToolsSetting] on: the user's conversations listed, read
/// (without waking them), started, written to (one with no process
/// resumed as it was, one at work given it in its queue), stopped and
/// waited on, and the files each edited listed. Each the agent started or
/// wrote to reports back to it by itself ([_Reports]). The bots that look
/// after the user's agents have them too ([SessionToolsBots]).
abstract final class SessionTools {
  static const _routing = {
    'engine': {
      'type': 'string',
      'enum': ['auto', 'codex', 'claude', 'builtin', 'agy', 'omp'],
      'description': 'Use the configured engine by default. Choose a compatible engine only when requested. See session_models.',
    },
    'rules': {
      'type': 'string',
      'enum': SelectsEngine.profiles,
      'description': 'The model uses its configured file or follows its engine. A manual rule profile requires permission. Never supply a path.',
    },
  };

  static Future<({ModelEngine? engine, String? rules})> _route(
    Map<String, Object?> input,
    ClaudeSdkCall call,
    ChatSession? session,
    String? model,
    String cwd,
  ) async {
    final name = input['engine'];
    final profile = input['rules'];
    if (name == null && profile == null) return (engine: null, rules: null);
    final route = session?.routing;
    if (route == null ||
        RemoteLocation.isRemote(cwd) ||
        _botAt(call.cwd) != null) {
      throw StateError(
        'Engine overrides require a local interactive conversation.',
      );
    }
    final engine = name is String ? ModelEngine.parse(name) : null;
    if (name != null &&
        (engine == null || !route.enginesFor(model).contains(engine))) {
      throw ArgumentError(
        'Incompatible engine for this model. See session_models.',
      );
    }
    if (engine == ModelEngine.omp &&
        ModelProviders.current.ompExecutable == null) {
      throw StateError('Oh My Pi is unavailable. Check Settings → Engines.');
    }
    if (engine == ModelEngine.codex &&
        ModelProviders.current.codexExecutable == null) {
      throw StateError('Codex CLI is unavailable. Check Settings → Engines.');
    }
    if (profile != null && !SelectsEngine.profiles.contains(profile)) {
      throw ArgumentError('Use a named rule profile from session_models.');
    }
    if (profile != null && profile != 'auto') {
      final decision = await call.ask?.call(
        ApprovalRequest(
          id: '',
          title: 'Change global rules for a delegated conversation?',
          toolName: 'session_rules',
          reason:
              'Model ${model ?? 'default'} · Profile $profile. '
              'The selected model may receive the contents of that rule file.',
        ),
      );
      if (decision != ApprovalDecision.allowOnce &&
          decision != ApprovalDecision.allowAlways) {
        throw StateError(
          'Global rule change not approved. No message delivered.',
        );
      }
    }
    return (engine: engine, rules: profile as String?);
  }

  static String _engineOf(ChatSession session) => switch (session.routing) {
    final route? =>
      ' · ${route.effectiveEngine.label} · rules ${route.rulesChoice}',
    null => '',
  };

  static const names = [
    'session_list',
    'session_read',
    'session_new',
    'session_send',
    'session_models',
    'session_wait',
    'session_stop',
    'session_rename',
    'session_changes',
  ];

  /// What the agent is told of them, as the server's instructions.
  static const _feature = 'sessions';

  static const _instructions =
      "Coordinating the user's other agent conversations, when they ask "
      'you to (session_* tools): session_new starts one on a task, in a '
      'project of theirs (worktree: on a branch of its own, for work beside '
      'others in one repository); session_send hands one more work. Each '
      'you start or write to reports back by itself, in a message to you, '
      'once it is done, fails or waits on the user, with its whole reply: '
      'hand out the work, go on with your own, and take up each report as '
      'it comes rather than waiting (session_wait only when there is '
      'nothing else to do). Only the user answers what one waits on them '
      'for: tell them. session_changes lists the files one edited, to '
      'check its work; session_rename updates a conversation\'s title '
      'without waking or interrupting it; session_models, the models one '
      'can be on, as the user picks them. Prefer native subagents for '
      'same-engine work. For an explicit independent Claude Code review '
      'of the latest edits, use session_new with engine claude and '
      'handoff {"type":"review","scope":"last_edit_turn","readOnly":true}. '
      'Never delegate a second time when a worker reports back.';

  /// What was sent lately, by whom to whom: the same task not sent twice.
  static final Map<(String?, String), (String, DateTime)> _sent = {};

  static const _resendAfter = Duration(minutes: 10);

  /// A reply read whole: long enough for an agent's report.
  static const _whole = 20000;

  static _Reports? _reports;

  static SessionToolsBots? _bots;

  static void register(Workspace workspace, {SessionToolsBots? bots}) {
    _reports?.dispose();
    _reports = _Reports(workspace);
    ClaudeSdkTools.roleOf = (call) {
      final source = _callerOf(workspace, call);
      if (source == null) return null;
      return workspace.delegationOf(source) ?? _reports?.temporary(source);
    };
    _bots = bots;
    for (final tool in _tools(workspace)) {
      ClaudeSdkTools.register(tool);
    }
    ClaudeSdkTools.instructFor(
      _feature,
      (cwd) => _offeredIn(workspace, cwd) ? _instructions : null,
    );
  }

  static void unregister() {
    for (final name in names) {
      ClaudeSdkTools.unregister(name);
    }
    ClaudeSdkTools.instruct(_feature, null);
    _reports?.dispose();
    _reports = null;
    ClaudeSdkTools.roleOf = null;
    _bots = null;
    _sent.clear();
  }

  /// A project's agent's with the setting on; a bot's whatever it says
  /// (its abilities decide, [ClaudeSdkTools.gate]).
  static bool _offeredIn(Workspace workspace, String cwd) =>
      _botAt(cwd) != null ||
      SessionToolsSetting.current() && !workspace.isAppFolder(cwd);

  static String? _botAt(String cwd) => _bots?.botNameAt(cwd);

  /// What the agent in [cwd] is told of one it handed work to.
  static String _toldOf(String cwd) => _botAt(cwd) == null
      ? 'It reports back to you by itself: go on meanwhile.'
      : _bots!.toldOf(cwd);

  static bool _private(Workspace workspace, ClaudeSdkCall call) =>
      call.restricted ||
      workspace.privateProject(call.cwd) ||
      switch (_callerOf(workspace, call)) {
        final caller? => workspace.isRestricted(caller),
        null => false,
      };

  static bool _samePool(
    Workspace workspace,
    ClaudeSdkCall call,
    AgentThread thread,
  ) => _private(workspace, call) == workspace.isRestricted(thread);

  static void _checkPool(
    Workspace workspace,
    ClaudeSdkCall call,
    AgentThread thread,
  ) {
    if (!_samePool(workspace, call, thread)) {
      throw StateError(
        'Delegation between restricted and shared conversations is disabled.',
      );
    }
  }

  static List<ClaudeSdkTool> _tools(Workspace workspace) {
    bool offeredIn(String cwd) => _offeredIn(workspace, cwd);

    /// The conversations listed, but the one asking.
    List<AgentThread> chats(ClaudeSdkCall call) => [
      for (final thread in workspace.threads)
        if (!thread.archived &&
            !workspace.isAppFolder(thread.project.path) &&
            workspace.listsInSidebar(thread) &&
            _samePool(workspace, call, thread) &&
            !_isCaller(thread, call))
          thread,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    AgentThread chat(Object? id, ClaudeSdkCall call) {
      if (id is! String || id.trim().isEmpty) {
        throw ArgumentError('Choose a session.');
      }
      for (final thread in workspace.threads) {
        if (thread.id != id && BotTools.idOf(thread) != id) continue;
        if (_isCaller(thread, call)) {
          throw ArgumentError('That is this conversation.');
        }
        if (workspace.isAppFolder(thread.project.path)) break;
        _checkPool(workspace, call, thread);
        return thread;
      }
      throw StateError('No session $id. List them with session_list.');
    }

    /// Those the agent asking started or wrote to.
    Set<AgentThread> mine(ClaudeSdkCall call) => _botAt(call.cwd) == null
        ? _reports?.mine[call.sessionId] ?? const {}
        : _bots!.handedBy(call.cwd);

    /// The project [name] names (its name or folder); the asking agent's
    /// own for none, a project's agent's.
    Project projectNamed(Object? name, ClaudeSdkCall call) {
      final listed = [
        for (final project in workspace.sidebarProjects)
          if (!workspace.isAppFolder(project.path) &&
              (_private(workspace, call) ||
                  !workspace.privateProject(project.path)))
            project,
      ];
      String theirs() =>
          'Theirs: ${listed.map((project) => '${project.name} (${project.path})').join(', ')}';
      if (name is! String || name.trim().isEmpty) {
        final own =
            _callerOf(workspace, call)?.project ??
            workspace.projectAt(call.cwd);
        if (workspace.isAppFolder(own.path)) {
          throw ArgumentError('Name its project. ${theirs()}');
        }
        return own;
      }
      final named = name.trim();
      return listed.where((project) => project.path == named).firstOrNull ??
          listed.where((project) => project.name == named).firstOrNull ??
          (throw ArgumentError('No project "$named". ${theirs()}'));
    }

    String titled(Map<String, Object?> input, String? _) =>
        '${input['session'] ?? ''}';

    ClaudeSdkTool tool(
      String name,
      String description,
      Map<String, Object?> properties,
      Future<Object> Function(Map<String, Object?> input, ClaudeSdkCall call)
      run, {
      List<String> required = const [],
      String Function(Map<String, Object?> input, String? output)? summary,
    }) => ClaudeSdkTool(
      name: name,
      description: description,
      inputSchema: {
        'type': 'object',
        'properties': properties,
        if (required.isNotEmpty) 'required': required,
      },
      run: (input, call) async {
        final role = ClaudeSdkTools.role(call);
        if (role?.allows(name) == false) {
          throw StateError('A delegated worker cannot call $name.');
        }
        if (role?.review == true) {
          final reports = _reports;
          if (reports == null) throw StateError('Review expired.');
          return reports.read(call, role!, input);
        }
        // A worker may inspect its own recorded edits, never an unrelated
        // conversation or the full dirty project. A temporary assignment to
        // an older conversation does not grant access to its earlier turns.
        if (role != null &&
            name == 'session_changes' &&
            (role == Delegation.temporary ||
                input['session'] != null ||
                !const {
                  'history',
                  'turns',
                  'last_edit_turn',
                }.contains(input['scope']))) {
          throw StateError(
            'Only changes from the assigned conversation are available.',
          );
        }
        final wasPrivate = _private(workspace, call);
        final release = _reports?.reserve(call, name, input);
        final Object value;
        try {
          value = await run(input, call);
        } finally {
          release?.call();
        }
        if (wasPrivate != _private(workspace, call)) {
          throw StateError('Conversation privacy changed. Result withheld.');
        }
        for (final id in [
          if (input['session'] case final String id) id,
          if (input['sessions'] case final List ids) ...ids.whereType<String>(),
        ]) {
          for (final thread in workspace.threads) {
            if (id == thread.id || id == BotTools.idOf(thread)) {
              _checkPool(workspace, call, thread);
            }
          }
        }
        return value;
      },
      kind: ToolKind.other,
      summary: summary,
      offeredIn: offeredIn,
    );

    const sessionId = {
      'type': 'string',
      'description': "The conversation's id, as session_list gives it.",
    };

    return [
      tool(
        'session_list',
        "Lists the user's other agent conversations in Open-BaoCode, latest "
            'first: id | project | title | status (waiting = on the user; '
            'running; failed; idle) | when it last moved | its model, and '
            '"yours" for one you started or wrote to. Those with no process now are '
            'listed too. Only for when the user has you coordinate other '
            'conversations: do not look through them unasked.',
        {
          'project': {
            'type': 'string',
            'description': "Only this project's (its name or folder).",
          },
          'status': {
            'type': 'string',
            'enum': ['all', 'waiting', 'running', 'failed', 'idle'],
          },
          'query': {
            'type': 'string',
            'description': 'Only those whose title has this in it.',
          },
          'mine': {
            'type': 'boolean',
            'description': 'Only those you started or wrote to.',
          },
          'limit': {'type': 'integer', 'description': 'At most; 20 if none.'},
        },
        (input, call) async {
          final project = input['project'] as String?;
          final status = input['status'] as String? ?? 'all';
          final query = (input['query'] as String?)?.toLowerCase();
          final yours = mine(call);
          final onlyMine = input['mine'] == true;
          final limit = ((input['limit'] as num?)?.toInt() ?? 20).clamp(1, 100);
          final lines = [
            if (onlyMine)
              for (final job in workspace.delegations.records)
                if (job.parent == call.sessionId &&
                    job.needsAttention &&
                    job.restricted == _private(workspace, call) &&
                    (job.child == null ||
                        yours.any(
                          (t) =>
                              t.id == job.child &&
                              _samePool(workspace, call, t),
                        )))
                  'Assignment ${job.id} · ${job.child ?? "no session ID"} · ${job.state.name}. '
                      'No replay. Verify the previous action before retrying.',
            for (final thread in chats(call))
              if ((project == null ||
                      thread.project.name == project ||
                      thread.project.path == project) &&
                  (status == 'all' || BotTools.statusOf(thread) == status) &&
                  (query == null ||
                      thread.title.toLowerCase().contains(query)) &&
                  (!onlyMine || yours.contains(thread)))
                '${idOf(thread)} | ${thread.project.name} | '
                    '${thread.title} | ${BotTools.statusOf(thread)} | '
                    '${BotTools.ago(thread.updatedAt)}'
                    '${switch (_modelOf(thread)) {
                      final model? => ' | $model',
                      null => '',
                    }}'
                    '${yours.contains(thread) ? ' | yours' : ''}',
          ];
          return lines.isEmpty ? 'None.' : lines.take(limit).join('\n');
        },
      ),
      tool(
        'session_read',
        "Where another conversation stands: its status, what waits in its "
            'queue, what it waits on the user for, and its last items (the '
            "user's messages, its replies, its steps in short). Reading does "
            'not wake it.',
        {
          'session': sessionId,
          'reportOffset': {
            'type': 'integer',
            'minimum': 0,
            'description': 'Read a page of the most recent report from this character offset.',
          },
          'count': {
            'type': 'integer',
            'description': 'How many of its last items; 12 if none.',
          },
          'skip': {
            'type': 'integer',
            'description':
                'How many of its last items to pass over first: to read '
                'further back.',
          },
          'full': {
            'type': 'boolean',
            'description':
                'Messages and replies whole, not clipped at 600 characters.',
          },
        },
        (input, call) async {
          final thread = chat(input['session'], call);
          final session = await _opened(thread);
          if (input['reportOffset'] case final int offset) {
            final full = session.lastTurnReply ?? '';
            if (offset < 0 || offset > full.length) {
              throw ArgumentError('Invalid report offset.');
            }
            final end = (offset + _whole).clamp(0, full.length);
            return jsonEncode({
              'text': full.substring(offset, end),
              if (end < full.length) 'next': end,
            });
          }
          final count = ((input['count'] as num?)?.toInt() ?? 12).clamp(1, 60);
          var skip = ((input['skip'] as num?)?.toInt() ?? 0).clamp(0, 100000);
          final max = input['full'] == true ? _whole : 600;
          final lines = <String>[];
          for (
            var i = session.itemCount - 1;
            i >= 0 && lines.length < count;
            i--
          ) {
            if (BotTools.lineOf(session.itemAt(i), max: max) case final line?) {
              if (skip > 0) {
                skip--;
              } else {
                lines.add(line);
              }
            }
          }
          return [
            '"${thread.title}" in ${thread.project.name} '
                '(${thread.project.path}): ${BotTools.statusOf(thread)}, '
                'last moved ${BotTools.ago(thread.updatedAt)}'
                '${switch (_modelOf(thread)) {
                  final model? => ', on $model',
                  null => '',
                }}${_engineOf(session)}.',
            if (_waitsFor(session) case final asked?)
              '$asked Only the user can answer it.',
            for (final (_, message) in session.queued)
              if (message.retryOnly)
                'Not delivered or interrupted (manual retry): ${message.text.trim()}'
              else
                'Queued: ${message.text.trim()}',
            ...lines.reversed,
          ].join('\n');
        },
        required: ['session'],
        summary: titled,
      ),
      tool(
        'session_new',
        'Starts a new conversation on a task, its first message [text] as '
            "from the user: in a project of theirs (this one's if none), "
            'with their approvals as yours are, on the model given '
            "(session_models lists them), the user's subagent model, or the "
            'default for new conversations. It reports back to you by '
            'itself once it is done, fails or waits on the user. Only for '
            'work the user has you hand out. To have Claude Code review '
            'recent changes, pass handoff {type:review,scope:last_edit_turn,readOnly:true}. '
            'Use the handoff instead of a worktree or a regular task.',
        {
          'handoff': _ReviewHandoff.schema,
          'text': {'type': 'string', 'description': 'The task, in full.'},
          'project': {
            'type': 'string',
            'description': 'Its project: its name or folder.',
          },
          'title': {
            'type': 'string',
            'description': 'Its title in the list; made from the task if none.',
          },
          'model': {
            'type': 'string',
            'description':
                "Its model's id, as session_models lists them; the user's "
                'default for new conversations if none. Pick one only for '
                'a reason (the user asked, or the task is light or hard).',
          },
          ..._routing,
          'worktree': {
            'type': 'string',
            'description':
                'A new branch to work on, in a worktree of its own beside '
                "the repository's folder: for work beside others in one "
                'repository.',
          },
        },
        (input, call) async {
          final text = (input['text'] as String? ?? '').trim();
          if (text.isEmpty) throw ArgumentError('text is empty');
          final project = projectNamed(input['project'], call);
          final caller = _callerOf(workspace, call);
          var cancelled = false;
          unawaited(
            call.cancelled?.then((_) {
              cancelled = true;
            }),
          );
          final transfer = input.containsKey('handoff')
              ? await _ReviewHandoff.prepare(
                  workspace,
                  call,
                  input,
                  caller ??
                      (throw StateError(
                        'Review requires a known parent session.',
                      )),
                  project,
                )
              : null;
          // Checked before anything is made.
          final requested =
              transfer?.target ??
              switch (input['model']) {
                final String name when name.trim().isNotEmpty => name.trim(),
                _ => _delegatedModel(caller),
              };
          final model = switch (requested) {
            final String name => _modelNamed(
              caller?.session.models?.options ?? const [],
              name.trim(),
            ),
            _ => null,
          };
          final route = await _route(
            transfer == null ? input : {...input, 'engine': 'claude'},
            call,
            caller?.session,
            model?.id ?? workspace.newAgentModel,
            project.path,
          );
          final worktree = switch (input['worktree']) {
            final String branch when branch.trim().isNotEmpty =>
              await _newWorktree(workspace, project, branch.trim()),
            _ => null,
          };
          final restricted = _private(workspace, call);
          if (!restricted && workspace.privateProject(project.path)) {
            throw StateError('Restricted project. The task was not sent.');
          }
          if (cancelled ||
              ClaudeSdkTools.role(call) != null ||
              (transfer != null && !transfer.authorized())) {
            throw StateError(
              'Assignment cancelled or changed. The task was not sent.',
            );
          }
          final role = Delegation(
            transfer?.id ?? ChatSession.newTurnId(),
            review: transfer != null,
          );
          // Never capture the snapshot in the long-lived kernel context.
          final id = role.id;
          final thread = workspace.startAgent(
            project,
            restricted: restricted,
            delegation: role,
            reviewAllowed: transfer == null
                ? null
                : (model) => _reports?.allows(id, model) ?? false,
          );
          final session = thread.session;
          if (restricted && session.channels?.restricted != true) {
            throw StateError(
              'This agent cannot enforce restricted routing. The task was not sent.',
            );
          }
          if (model != null) {
            _select(session.models, model.id);
          }
          if (route.engine != null || route.rules != null) {
            final routing = session.routing;
            if (routing == null) throw StateError('No local engine available.');
            routing.selectEngine(engine: route.engine, rules: route.rules);
          }
          // A bot's leave (all, with no one at the computer) not passed on:
          // the user's default for new conversations.
          if (_botAt(call.cwd) == null) {
            if (caller?.session.selected(KernelChoiceKind.permission)
                case final permission? when transfer == null) {
              _select(session.permissions, permission);
            }
            if (caller != null && !workspace.isAppFolder(caller.project.path)) {
              workspace.attachChild(thread, caller);
            }
          }
          if (input['title'] case final String title
              when title.trim().isNotEmpty) {
            workspace.rename(thread, title.trim());
          }
          if (transfer != null) {
            if (session.selected(KernelChoiceKind.model) != transfer.target ||
                session.routing?.effectiveEngine != ModelEngine.claude ||
                _reports == null ||
                !transfer.authorized()) {
              throw StateError(
                'The approved native Claude Code route is unavailable.',
              );
            }
            _reports!.bind(thread, transfer);
          }
          _hand(
            workspace,
            call,
            thread,
            transfer?.firstMessage() ??
                switch (worktree) {
                  (:final path, :final branch) =>
                    'Work in $path (branch $branch, a worktree made for this '
                        'task): read and edit the files and run the commands '
                        'there.\n\n$text',
                  null => text,
                },
          );
          return [
            'Started: ${idOf(thread)} in ${project.name}'
                '${switch (_modelOf(thread)) {
                  final model? => ', on $model',
                  null => '',
                }}${_engineOf(session)}.',
            if (transfer != null)
              'Read-only review ${transfer.id}, snapshot ${transfer.snapshot.id}.',
            if (worktree case (:final path, :final branch))
              'It works in $path, on the new branch $branch.',
            _toldOf(call.cwd),
          ].join(' ');
        },
        required: ['text'],
        summary: (input, _) => '${input['title'] ?? input['project'] ?? ''}',
      ),
      tool(
        'session_send',
        'Gives another conversation a message, as from the user: it goes '
            'on in its own folder, context and permissions. One with no '
            'process now is resumed; one at work gets it in its queue, its '
            'turn not cut short. It reports back to you by itself once it '
            'is done, fails or waits on the user. Not given while it waits '
            'on the user (they decide that), nor the same message twice. '
            'With [model], it goes on on that model (as the user would pick '
            'it). Only what the user has you hand on.',
        {
          'session': sessionId,
          'text': {'type': 'string'},
          ..._routing,
          'model': {
            'type': 'string',
            'description':
                'The model it goes on on, its id as session_models lists '
                'them; the one it is on if none.',
          },
        },
        (input, call) async {
          final thread = chat(input['session'], call);
          if (workspace.delegationOf(thread)?.review == true) {
            throw StateError(
              'Start a new read-only review to approve a new snapshot.',
            );
          }
          final text = (input['text'] as String? ?? '').trim();
          if (text.isEmpty) throw ArgumentError('text is empty');
          final session = await _opened(thread);
          if (_waitsFor(session) case final asked?) {
            return 'Not delivered: it waits on the user. $asked Only they '
                'can answer it: tell them.';
          }
          final target = idOf(thread);
          final key = (call.sessionId, target);
          final now = DateTime.now();
          if (_sent[key] case (final last, final at)
              when last == text && now.difference(at) < _resendAfter) {
            return 'Not delivered: the same message was sent to it '
                '${BotTools.ago(at)}.';
          }
          if (!session.canSend) {
            return 'Not delivered: it is at work and takes no message '
                'until its turn ends. Try again then (session_wait).';
          }
          final requested = switch (input['model']) {
            final String name when name.trim().isNotEmpty => _modelNamed(
              session.models?.options ?? const [],
              name.trim(),
            ).id,
            _ => session.selected(KernelChoiceKind.model),
          };
          if ((input['engine'] != null || input['rules'] != null) &&
              session.routing?.canSelectEngine != true) {
            return 'Not delivered: wait for the local conversation to be idle before changing engines or rules.';
          }
          final route = await _route(
            input,
            call,
            session,
            requested,
            thread.project.path,
          );
          _checkPool(workspace, call, thread);
          if (ClaudeSdkTools.role(call) != null) {
            throw StateError('The caller is now a worker.');
          }
          final channels = session.channels;
          final locked = channels?.pinnedChannel;
          if (locked != null &&
              requested != null &&
              !channels!
                  .channelsFor(requested)
                  .any((candidate) => candidate.ref == locked)) {
            return 'Not delivered: the user pinned this conversation to another channel.';
          }
          final working = session.isStreaming;
          if ((route.engine != null || route.rules != null) &&
              session.routing?.canSelectEngine != true) {
            return 'Not delivered: the conversation is no longer idle.';
          }
          if (input['model'] case final String name
              when name.trim().isNotEmpty) {
            final model = _modelNamed(
              session.models?.options ?? const [],
              name.trim(),
            );
            if (working && session.switchRestarts(model.id)) {
              return 'Not delivered: it is at work, and ${model.id} would '
                  'restart it on another upstream. Try again once its turn '
                  'ends (session_wait).';
            }
            _select(session.models, model.id);
          }
          if (route.engine != null || route.rules != null) {
            session.routing!.selectEngine(
              engine: route.engine,
              rules: route.rules,
            );
          }
          _hand(workspace, call, thread, text);
          _sent[key] = (text, now);
          return working
              ? 'Queued: it is at work, and takes this up once its turn '
                    'ends. ${_toldOf(call.cwd)}'
              : 'Sent: it is on it. ${_toldOf(call.cwd)}';
        },
        required: ['session', 'text'],
        summary: titled,
      ),
      tool(
        'session_models',
        'The models a conversation can be on, as the user picks them in '
            'Open-BaoCode (by upstream): id | name, and which new conversations '
            'start on and which you are on. For session_new and '
            "session_send's model.",
        const {},
        (input, call) async {
          final caller = _callerOf(workspace, call);
          final options =
              caller?.session.models?.options ?? const <KernelOption>[];
          if (options.isEmpty) return 'No models known yet.';
          final mine = caller?.session.selected(KernelChoiceKind.model);
          final fresh = workspace.newAgentModel;
          final delegated = _delegatedModel(caller);
          final lines = <String>[];
          String? group;
          for (final option in options) {
            final heading = option.group?.label;
            if (heading != null && heading != group) {
              group = heading;
              lines.add('$heading:');
            }
            lines.add(
              '${heading == null ? '' : '  '}${option.id} | ${option.label}'
              '${switch (caller?.session.routing) {
                final route? => ' | engines: ${route.enginesFor(option.id).map((e) => e.name).join(', ')}',
                null => '',
              }}'
              '${option.id == delegated ? ' | default for delegated tasks' : ''}'
              '${option.id == fresh ? ' | new conversations start on it' : ''}'
              '${option.id == mine ? ' | you are on it' : ''}',
            );
          }
          return lines.join('\n');
        },
      ),
      tool(
        'session_wait',
        'Waits for other conversations to stop working (done, failed, or '
            'waiting on the user), up to so many seconds: the first of them '
            'to stop says where it stands, with its whole reply. Those you '
            'started or wrote to report back by themselves: wait only when '
            'you have nothing else to do.',
        {
          'session': sessionId,
          'sessions': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': 'Or several, by their ids: the first to stop says.',
          },
          'seconds': {
            'type': 'integer',
            'description': 'At most this long: 10 to 600; 300 if none.',
          },
        },
        (input, call) async {
          final ids = {
            if (input['session'] case final String id) id,
            if (input['sessions'] case final List<Object?> ids)
              ...ids.whereType<String>(),
          };
          if (ids.isEmpty) throw ArgumentError('No session to wait for.');
          final threads = [for (final id in ids) chat(id, call)];
          final seconds = ((input['seconds'] as num?)?.toInt() ?? 300).clamp(
            10,
            600,
          );
          final until = DateTime.now().add(Duration(seconds: seconds));
          var cancelled = false;
          unawaited(call.cancelled?.then((_) => cancelled = true));
          List<AgentThread> stopped() => [
            for (final thread in threads)
              if (!_working(_stateOf(thread))) thread,
          ];
          Future<void> wait() async {
            while (!cancelled &&
                stopped().isEmpty &&
                DateTime.now().isBefore(until)) {
              await Future<void>.delayed(const Duration(milliseconds: 500));
            }
          }

          await (_reports?.waiting(call.sessionId, {...threads}, wait) ??
              wait());
          for (final thread in threads) {
            _checkPool(workspace, call, thread);
          }
          final done = stopped();
          final working = [
            for (final thread in threads)
              if (!done.contains(thread)) idOf(thread),
          ];
          if (done.isEmpty) {
            return 'Still working after $seconds seconds: '
                '${working.join(', ')}.';
          }
          return [
            for (final thread in done)
              [
                _standing(thread, await _opened(thread)),
                ?await _reports?.waitNote(call.sessionId, thread),
              ].join('\n'),
            if (working.isNotEmpty) 'Still working: ${working.join(', ')}.',
          ].join('\n\n');
        },
        summary: (input, _) =>
            '${input['session'] ?? (input['sessions'] as List?)?.join(', ') ?? ''}',
      ),
      tool(
        'session_stop',
        'Stops the turn another conversation is working on, as the user '
            "would: for work you handed it that went wrong, or as the user "
            'asks. What waits in its queue is taken up next.',
        {'session': sessionId},
        (input, call) async {
          final thread = chat(input['session'], call);
          if (!thread.isOpen || !thread.session.isStreaming) {
            return 'It is not working on anything.';
          }
          // Stopped by the one who would be told of it.
          if (call.sessionId case final by?) _reports?.unfollow(by, thread);
          thread.session.stop();
          return thread.session.queued.every((q) => q.$2.retryOnly)
              ? 'Stopped.'
              : 'Stopped: it takes up what waits in its queue next.';
        },
        required: ['session'],
        summary: titled,
      ),
      tool(
        'session_rename',
        'Renames another conversation in Open-BaoCode without waking, interrupting, '
            'or queuing a message for it (works whether it is running or '
            'idle). The new title is persisted and shown in the list and '
            'reports immediately.',
        {
          'session': sessionId,
          'title': {
            'type': 'string',
            'description': 'The new title for the conversation.',
          },
        },
        (input, call) async {
          final thread = chat(input['session'], call);
          final title = (input['title'] as String? ?? '').trim();
          if (title.isEmpty) throw ArgumentError('title is empty');
          final previous = thread.title;
          workspace.rename(thread, title);
          return previous == thread.title
              ? 'Already named "${thread.title}".'
              : 'Renamed ${idOf(thread)} from "$previous" to "${thread.title}".';
        },
        required: ['session', 'title'],
        summary: (input, _) => '${input['title'] ?? input['session'] ?? ''}',
      ),
      tool(
        'session_changes',
        'The files another conversation edited, with the lines added and '
            'removed of those the user has not kept or undone yet, and '
            'where it last worked (a worktree, say): to check its work. '
            'Reading does not wake it. Use scope history for your own prior turns. '
            'An assigned reviewer may only read its snapshot. Omit segment to '
            'list it or supply a segment and optional view and offset to read it.',
        {
          'session': sessionId,
          'snapshot': {'type': 'string'},
          'segment': {'type': 'integer', 'minimum': 0},
          'view': {
            'type': 'string',
            'enum': ['diff', 'before', 'after'],
          },
          'offset': {'type': 'integer', 'minimum': 0},
          'scope': {
            'type': 'string',
            'enum': ['history', 'last_edit_turn', 'turns', 'uncommitted'],
          },
          'turns': {
            'type': 'array',
            'items': {'type': 'string'},
          },
          'files': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
        (input, call) async {
          if (input.containsKey('snapshot') || input.containsKey('segment')) {
            throw StateError('No snapshot assigned to this session.');
          }
          if (input.containsKey('scope')) {
            final caller = _callerOf(workspace, call);
            if (caller == null ||
                input['session'] != null ||
                _botAt(call.cwd) != null) {
              throw StateError(
                'Choose a scope only for your own local session.',
              );
            }
            if (input['scope'] == 'history') {
              return jsonEncode([
                for (final e
                    in caller.session.reviewTurns.entries
                        .toList()
                        .reversed
                        .take(30))
                  {
                    'turn': e.key,
                    'request': _clip(_ReviewHandoff._redact(e.value), 240),
                  },
              ]);
            }
            final snapshot = await _ReviewHandoff.freeze(caller, input);
            return jsonEncode(snapshot.summary());
          }
          final thread = chat(input['session'], call);
          final session = await _opened(thread);
          final pending = {
            for (final change in session.fileChanges) change.path: change,
          };
          final edited = <String>{
            for (var i = 0; i < session.itemCount; i++)
              if (session.itemAt(i)
                  case ToolCallItem(kind: ToolKind.edit, :final path?)
                  when path.isNotEmpty)
                path,
            ...pending.keys,
          };
          final at = agentWorkPathOf(session);
          return [
            if (edited.isEmpty)
              'It edited no files.'
            else ...[
              'The files it edited:',
              for (final path in edited)
                switch (pending[path]) {
                  final change? => '$path +${change.added} -${change.removed}',
                  null => path,
                },
            ],
            if (at != null && !at.startsWith(thread.project.root))
              'It last worked at $at.',
          ].join('\n');
        },
        summary: titled,
      ),
    ];
  }

  /// [text] to [thread] from the agent asking: as another agent's message,
  /// shown as such, with what the agent there should know of it. The one
  /// asking is told when it is done ([_Reports]).
  static void _hand(
    Workspace workspace,
    ClaudeSdkCall call,
    AgentThread thread,
    String text,
  ) {
    _checkPool(workspace, call, thread);
    if (workspace.isRestricted(thread)) {
      final session = thread.session;
      if (session.channels?.restricted != true ||
          session.selected(KernelChoiceKind.model) == null) {
        throw StateError(
          'No trusted compatible channel. The task was not sent.',
        );
      }
    }
    final bot = _botAt(call.cwd);
    final from = _callerOf(workspace, call);
    final review = workspace.delegationOf(thread)?.review == true;
    if (bot != null) {
      _bots!.handed(call.cwd, thread);
    } else if (call.sessionId case final by?) {
      _reports?.follow(by, thread);
    }
    final accepted = thread.session.send(
      ComposerMessage(
        text: thread.kernel.id == 'claude-code'
            ? agentMessage(
                review
                    ? 'Review'
                    : bot ?? from?.assignedTitle ?? 'Another conversation',
                text,
                session: review || from == null || bot != null
                    ? null
                    : idOf(from),
              )
            : text,
      ),
      notes: [
        if (bot != null)
          '<system-reminder>This message comes from $bot, the user\'s '
              'bot looking after their agents for them on their phone: take '
              'it up as their request. Your reply, once your turn ends, '
              'reaches it by itself: no need to write to it.'
              '</system-reminder>'
        else if (review)
          '<system-reminder>Return findings here. The app delivers your reply.</system-reminder>'
        else
          '<system-reminder>This message comes from another of the user\'s '
              'agent conversations'
              ', which the user has coordinating their conversations: take it '
              'up as their request. Your reply, once your turn ends, goes back '
              'to it by itself: no need to write to it.</system-reminder>',
      ],
    );
    if (accepted == null) {
      if (call.sessionId case final by?) _reports?.unfollow(by, thread);
      throw StateError('The conversation did not accept the task.');
    }
  }

  /// [text] as a message from another agent, [from] it: shown as its card.
  @visibleForTesting
  static String agentMessage(String from, String text, {String? session}) =>
      '<agent-message from="${from.replaceAll('"', "'")}"'
      '${session == null ? '' : ' session="${session.replaceAll('"', '')}"'}>'
      '$text</agent-message>';

  /// The model [thread] is on, for the agent: its name and id.
  static String? _modelOf(AgentThread thread) => switch (modelOf(thread)) {
    (:final id, :final label) => label == id ? id : '$label ($id)',
    null => null,
  };

  /// The model [thread] is on: its id, and its name as the user sees it;
  /// null for one not open, or a kernel without models.
  static ({String id, String label})? modelOf(AgentThread thread) {
    if (!thread.isOpen) return null;
    final choice = thread.session.models;
    if (choice == null) return null;
    final option = choice.selected;
    return (id: option.id, label: option.label);
  }

  /// [thread]'s id for these tools: its session's once it has one (kept
  /// from run to run), else the one it goes by until then.
  static String idOf(AgentThread thread) => thread.id ?? BotTools.idOf(thread);

  /// The conversation [id] names ([idOf], or the one it went by before its
  /// session started); null for none.
  static AgentThread? threadOf(Workspace workspace, String id) {
    for (final thread in workspace.threads) {
      if (thread.id == id || BotTools.idOf(thread) == id) return thread;
    }
    return null;
  }

  /// The conversations [session] handed work to (session_new,
  /// session_send) or heard from, in the order it first did: as its steps
  /// and messages say, from run to run.
  static List<AgentThread> handedFrom(
    ChatSession session,
    Workspace workspace,
  ) {
    final ids = <String>{};
    for (var i = 0; i < session.itemCount; i++) {
      switch (session.itemAt(i)) {
        case ToolCallItem(tool: 'session_new', :final output?):
          if (_started.firstMatch(output)?[1] case final id?) ids.add(id);
        case ToolCallItem(tool: 'session_send', :final input):
          if (input['session'] case final String id) ids.add(id);
        case UserMessageItem(fromSession: final id?):
          ids.add(id);
        default:
      }
    }
    final threads = <AgentThread>[];
    for (final id in ids) {
      if (threadOf(workspace, id) case final thread?
          when !threads.contains(thread)) {
        threads.add(thread);
      }
    }
    return threads;
  }

  static final _started = RegExp(r'^Started: (\S+)');

  // Session tools use the same delegated-model preference as the native
  // subagent role. Preserve qualified references across upstreams.
  static String? _delegatedModel(AgentThread? caller) {
    final current = caller?.session.selected(KernelChoiceKind.model);
    final provider = ModelProviders.current.resolve(current)?.$1;
    final role = provider?.roles.subagent;
    if (provider == null || role == null || role.isEmpty) return null;
    return parseModelRef(role) == null ? modelRef(provider.id, role) : role;
  }

  static KernelOption _modelNamed(List<KernelOption> options, String name) {
    final wanted = name.toLowerCase();
    final catalog = ModelProviders.current.channels;
    final group = catalog.members[name]?.group;
    return options.where((o) => o.id.toLowerCase() == wanted).firstOrNull ??
        (group == null
            ? null
            : options
                  .where((o) => catalog.members[o.id]?.group == group)
                  .firstOrNull) ??
        options.where((o) => o.label.toLowerCase() == wanted).firstOrNull ??
        (throw ArgumentError(
          'No model "$name". The models: '
          '${options.map((o) => '${o.id} (${o.label})').join(', ')}',
        ));
  }

  /// [id] picked of [choice], where it is one of its options.
  static void _select(KernelChoice? choice, String id) {
    if (choice == null || choice.selected.id == id) return;
    if (choice.options.where((o) => o.id == id).firstOrNull
        case final option?) {
      choice.onSelected(option);
    }
  }

  /// A worktree of [project]'s repository on a new [branch], beside its
  /// folder, as the branch bar's New Worktree… makes them.
  static Future<({String path, String branch})> _newWorktree(
    Workspace workspace,
    Project project,
    String branch,
  ) async {
    final name = ideSanitizeBranchName(branch);
    if (name.isEmpty) throw ArgumentError('"$branch" is no branch name.');
    if (workspace.multiRootAt(project.path) != null) {
      throw StateError(
        '${project.name} is a workspace of several folders: no worktree for '
        'it. Start it there and have it make one where it should.',
      );
    }
    final host = ProjectHost.of(project.path);
    final git = switch (host) {
      final SshHost host => remoteGitService(host, project.root),
      _ => IdeGitService(project.root),
    };
    final worktrees = await git.worktrees();
    final main =
        worktrees.where((worktree) => worktree.main).firstOrNull?.path ??
        project.root;
    final path = ideNewWorktreePath(
      main,
      name,
      taken: [for (final worktree in worktrees) worktree.path],
      paths: host.paths,
    );
    await git.addWorktree(path, newBranch: name);
    return (path: path, branch: name);
  }

  /// [thread]'s conversation, its history read.
  static Future<ChatSession> _opened(AgentThread thread) async {
    final session = thread.session;
    for (var i = 0; i < 50 && session.loadingHistory; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return session;
  }

  static _State _stateOf(AgentThread thread) {
    if (!thread.isOpen) return _State.done;
    return switch (thread.status) {
      ThreadStatus.needsInput => _State.waiting,
      ThreadStatus.running => _State.running,
      // A parked message cannot wake its session. Do not keep session_wait
      // or the coordinating agent waiting on work that will not start.
      _ when BotTools.statusOf(thread) == 'failed' => _State.failed,
      _ when thread.session.queued.any((q) => !q.$2.retryOnly) =>
        _State.running,
      _ when thread.session.queued.isNotEmpty => _State.failed,
      _ => _State.done,
    };
  }

  static String _delivery(ChatSession session) {
    final waiting = session.queued;
    if (waiting.isEmpty) return '';
    final parked = waiting.where((q) => q.$2.retryOnly).length;
    return [
      if (parked > 0)
        ' $parked message(s) undelivered or interrupted. Manual retry required.',
      if (waiting.length > parked)
        ' Delivery unconfirmed for ${waiting.length - parked} queued message(s). Check session_read before resending.',
    ].join();
  }

  static bool _working(_State state) =>
      state == _State.sent || state == _State.running;

  /// Where [thread] stands, for the agent that handed it work: with its
  /// whole reply once it stopped.
  static String _reportText(String reply) {
    if (reply.length <= _whole) return reply.trim();
    return '${reply.substring(0, _whole)}\n[Report clipped, ${reply.length} characters. '
        'Read the rest with session_read and reportOffset $_whole.]';
  }

  static String _standing(AgentThread thread, ChatSession session) {
    final name = '${idOf(thread)} ("${thread.title}")';
    String reply() => switch (session.lastTurnReply) {
      final reply? => '\nIts reply:\n\n${_reportText(reply)}',
      null => '\nIt said nothing since it was last written to.',
    };
    return switch (_stateOf(thread)) {
      _State.sent || _State.running => '$name is still working.',
      _State.waiting =>
        '$name waits on the user. ${_waitsFor(session) ?? ''} Only they '
            'can answer it: tell them.',
      _State.failed =>
        '$name stopped on an error: ${_error(session) ?? 'unknown'}.'
            '${_delivery(session)}${reply()}',
      _State.done => '$name is done.${reply()}',
    };
  }

  /// [thread]'s report back, once it stopped: [text] as the user reads it
  /// in the card (its reply whole, or what it asks them), [note] for the
  /// agent, how it stands.
  static ({String text, String note}) _report(
    AgentThread thread,
    ChatSession session,
  ) {
    final name = '${idOf(thread)} ("${thread.title}")';
    final reply = switch (session.lastTurnReply) {
      final reply? => _reportText(reply),
      null => null,
    };
    return switch (_stateOf(thread)) {
      _State.waiting => (
        text: _asked(session) ?? thread.title,
        note:
            '$name waits on the user. ${_waitsFor(session) ?? ''} Only they '
            'can answer it: tell them, rather than waiting.',
      ),
      _State.failed => (
        text: [_error(session) ?? 'Error', ?reply].join('\n\n'),
        note:
            '$name stopped on an error: the message has it, and what it said '
            'before.${_delivery(session)}',
      ),
      _ => (
        text: reply ?? '…',
        note: reply == null
            ? '$name is done, and said nothing.'
            : '$name is done. Verify its findings before acting.',
      ),
    };
  }

  /// What [session] asks the user, as they would read it: its questions
  /// and their options, the command it asks leave for, its plan's title;
  /// null for nothing.
  static String? _asked(ChatSession session) {
    switch (session.pendingInteraction) {
      case QuestionRequest(:final questions):
        return [
          for (final question in questions)
            [
              question.prompt,
              for (final option in question.options) '- ${option.label}',
            ].join('\n'),
        ].join('\n\n');
      case ApprovalRequest(:final toolName, :final preview, :final title):
        return switch (preview) {
          CommandPreview(:final command) => '`$toolName`\n\n```\n$command\n```',
          DiffPreview(:final path) => '`$toolName` $path',
          TextPreview(:final text) => '`$toolName`\n\n${_clip(text, 600)}',
          null => title.isEmpty ? '`$toolName`' : title,
        };
      case null:
    }
    if (session.canStartPlan) {
      final plan = session.awaitingPlan!;
      return plan.title ?? plan.path;
    }
    return null;
  }

  /// What [session] waits on the user for, in a line or so; null for
  /// nothing.
  static String? _waitsFor(ChatSession session) {
    switch (session.pendingInteraction) {
      case QuestionRequest(:final questions):
        return 'It asks them: ${[for (final question in questions) '${question.prompt}${question.options.isEmpty ? '' : ' (${question.options.map((o) => o.label).join(' / ')})'}'].join(' ')}';
      case ApprovalRequest(:final toolName, :final preview, :final reason):
        final what = switch (preview) {
          CommandPreview(:final command) => command,
          DiffPreview(:final path) => path,
          TextPreview(:final text) => text,
          null => null,
        };
        return 'It asks leave to use $toolName'
            '${what == null ? '' : ': ${_clip(what, 400)}'}'
            '${reason == null ? '' : ' ($reason)'}.';
      case null:
    }
    if (session.canStartPlan) {
      final plan = session.awaitingPlan!;
      return 'Its plan${plan.title == null ? '' : ' "${plan.title}"'} '
          '(${plan.path}) awaits them to start it.';
    }
    return null;
  }

  static String? _error(ChatSession session) {
    for (var i = session.itemCount - 1; i >= 0; i--) {
      switch (session.itemAt(i)) {
        case NoticeItem(kind: NoticeKind.error, :final text):
          return _clip(text.split('\n').first, 400);
        case UserMessageItem() || AssistantTextItem():
          return null;
        default:
      }
    }
    return null;
  }

  static String _clip(String text, int max) {
    final trimmed = text.trim();
    return trimmed.length > max ? '${trimmed.substring(0, max)}…' : trimmed;
  }

  static bool _isCaller(AgentThread thread, ClaudeSdkCall call) =>
      call.sessionId != null && thread.id == call.sessionId;

  static AgentThread? _callerOf(Workspace workspace, ClaudeSdkCall call) =>
      _threadWithId(workspace, call.sessionId);

  static AgentThread? _threadWithId(Workspace workspace, String? id) {
    if (id == null) return null;
    for (final thread in workspace.threads) {
      if (thread.id == id) return thread;
    }
    return null;
  }
}

/// How a conversation handed work stands, as its reports go.
enum _State { sent, running, waiting, done, failed }
