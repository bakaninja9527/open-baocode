import 'package:flutter/foundation.dart';

/// A transient view of the shell selected by this conversation's engine.
/// No input, screen contents, or handles go into the event/turn history.
abstract interface class HasAgentConsole {
  AgentConsole? get activeConsole;
}

class AgentConsole extends ChangeNotifier {
  AgentConsole(this.cwd, this._send);
  final String cwd;
  final void Function(Map<String, Object?> message) _send;

  bool _ended = false;
  bool get ended => _ended;
  List<String> _screen = const [];
  List<String> get screen => _screen;

  void paint(List<String> rows) {
    if (_ended || listEquals(_screen, rows)) return;
    _screen = List.unmodifiable(rows);
    notifyListeners();
  }

  void resize(int columns, int rows) {
    if (_ended) return;
    _send({'action': 'resize', 'columns': columns, 'rows': rows});
  }

  void write(String data) {
    if (_ended || data.isEmpty) return;
    const cursor = {
      '\x1b[A': 'up',
      '\x1b[B': 'down',
      '\x1b[C': 'right',
      '\x1b[D': 'left',
    };
    if (cursor[data] case final key?) {
      _send({'action': 'key', 'value': key});
      return;
    }
    // Split pasted UTF-8 input into bounded RPC frames without breaking
    // a UTF-16 pair at the end of a chunk.
    var i = 0;
    while (i < data.length && !_ended) {
      var end = (i + 8192).clamp(0, data.length);
      if (end < data.length && (data.codeUnitAt(end - 1) & 0xfc00) == 0xd800) {
        end--;
      }
      _send({'action': 'input', 'value': data.substring(i, end)});
      i = end;
    }
  }

  void stop() {
    if (!_ended) _send({'action': 'stop'});
  }

  void end() {
    if (_ended) return;
    _ended = true;
    _screen = const [];
    notifyListeners();
    dispose();
  }
}
