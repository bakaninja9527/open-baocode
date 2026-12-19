import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../ide/terminal/pty.dart';
import '../../ide/terminal/terminal_instance.dart';
import '../../ide/terminal/terminal_view.dart';
import '../../kernel/agent_console.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import 'interaction_panel.dart' show PanelButton;
import 'panel_card.dart';

/// A per-conversation view of an existing PTY. Attaching a view never
/// launches a second shell. Navigating away detaches only this view.
class AgentConsolePanel extends StatefulWidget {
  AgentConsolePanel(this.console) : super(key: ObjectKey(console));
  final AgentConsole console;

  @override
  State<AgentConsolePanel> createState() => _AgentConsolePanelState();
}

class _AgentConsolePanelState extends State<AgentConsolePanel> {
  bool _collapsed = false;
  late final TerminalInstance _terminal;

  @override
  void initState() {
    super.initState();
    final console = widget.console;
    _terminal = TerminalInstance(
      id: identityHashCode(console),
      root: console.cwd,
      config: TerminalLaunchConfig(
        isTransient: true,
        isFeatureTerminal: true,
        customPty: (instance) async {
          final pty = _AttachedPty(console);
          pty.resize(instance.columns, instance.rows);
          return pty;
        },
      ),
    );
  }

  @override
  void dispose() {
    _terminal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final height = (MediaQuery.sizeOf(context).height * 0.27).clamp(
      90.0,
      300.0,
    );
    return PanelCard(
      collapsed: _collapsed,
      maxBodyHeight: height + 10,
      header: Row(
        children: [
          Icon(Codicons.terminal, size: 15, color: AppColors.textMuted),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(
                text: l.ompTerminal,
                children: [
                  if (!_collapsed)
                    TextSpan(
                      text: '   ${l.ompTerminalCaution}',
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontWeight: FontWeight.normal,
                      ),
                    ),
                ],
              ),
              style: TextStyle(
                color: AppColors.text,
                fontSize: DockAction.fontSize,
                fontWeight: FontWeight.w500,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          PanelButton(label: l.chatStop, onTap: widget.console.stop),
          IconButton(
            tooltip: _collapsed ? l.interactionExpand : l.interactionCollapse,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 28, height: 26),
            icon: Icon(
              _collapsed ? Codicons.chevronRight : Codicons.chevronDown,
              size: 16,
              color: AppColors.textMuted,
            ),
            onPressed: () {
              _terminal.focusNode.unfocus();
              setState(() => _collapsed = !_collapsed);
            },
          ),
        ],
      ),
      child: SizedBox(
        height: height,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: TerminalView(_terminal, onKill: widget.console.stop),
        ),
      ),
    );
  }
}

class _AttachedPty extends Pty {
  _AttachedPty(this.source) {
    if (!source.ended) source.addListener(_paint);
    _paint();
  }
  final AgentConsole source;
  final _output = StreamController<Uint8List>();
  final _closed = Completer<int>();
  bool _paused = false;
  @override
  int get pid => 0;
  @override
  Future<int> get exitCode => _closed.future;
  @override
  Stream<Uint8List> get output => _output.stream;

  // The engine has already parsed the display. Accept text and SGR colors
  // only. Never replay terminal controls, queries or hyperlinks from a row.
  static final _control = RegExp(
    r'\x1b(?!\[[\d:;]{0,65}m)|[\x00-\x1a\x1c-\x1f\x7f-\x9f]',
  );
  void _paint() {
    if (_closed.isCompleted) return;
    if (source.ended) {
      kill();
      return;
    }
    if (_paused) return;
    final frame = StringBuffer('\x1b[?25l\x1b[?7l\x1b[0m\x1b[2J\x1b[H');
    for (final (index, row) in source.screen.indexed) {
      if (row.isEmpty) continue;
      frame.write('\x1b[${index + 1};1H\x1b[0m');
      frame.write(row.replaceAll(_control, ''));
    }
    _output.add(utf8.encode(frame.toString()));
  }

  @override
  void write(Uint8List data) {
    if (_closed.isCompleted) return;
    try {
      source.write(utf8.decode(data));
    } on FormatException {
      // Mouse reports and IME data must be complete UTF-8 text.
    }
  }

  @override
  void resize(int columns, int rows) {
    if (!_closed.isCompleted) source.resize(columns, rows);
  }

  @override
  void pause() => _paused = true;
  @override
  void resume() {
    _paused = false;
    _paint();
  }

  @override
  void kill([PtySignal signal = PtySignal.hangup]) {
    if (_closed.isCompleted) return;
    source.removeListener(_paint);
    _closed.complete(0);
    unawaited(_output.close());
  }
}
