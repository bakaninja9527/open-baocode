part of 'omp_session.dart';

extension _OmpTerminal on OmpSession {
  void _retireConsole() {
    final view = _console;
    if (view == null) return;
    _console = null;
    _consoleKey = null;
    view.end();
    _system('open_bao_console', const {});
  }

  void _terminalNotice(OmpFrame event) {
    final sdk = runtime;
    final call = event['call'];
    final handle = event['handle'];
    if (sdk == null ||
        !sdk.profile.terminal ||
        sdk.restricted ||
        launch.delegation != null ||
        handle is! String ||
        handle.isEmpty ||
        handle.length > 80 ||
        call is! String) {
      return;
    }
    final key = (call, handle);
    if (_consoleKey != null && _consoleKey != key) return;
    if (event['status'] == 'closed') {
      if (_consoleKey == key) _retireConsole();
      return;
    }
    final command = _calls[_key(call, null)];
    final screen = event['screen'];
    if (event['status'] != 'screen' ||
        screen is! List ||
        screen.length > 100 ||
        screen.any((s) => s is! String || s.length > 1800) ||
        _turn == null ||
        _stopping ||
        command == null ||
        !command.approved ||
        !command.shell ||
        command.parent != null ||
        command.input['pty'] != true) {
      return;
    }
    if (_console == null) {
      _consoleKey = key;
      _console = AgentConsole(launch.cwd, (request) {
        if (_closed ||
            _consoleKey != key ||
            _calls[_key(call, null)] != command) {
          return;
        }
        final stop =
            request['action'] == 'stop' ||
            _stopping ||
            _readOnly ||
            !sdk.permitted(sdk.roles.first.grant);
        try {
          server.write({
            'type': 'open_bao_terminal',
            'gate': sdk.gate,
            'handle': handle,
            if (stop) 'action': 'stop' else ...request,
          });
        } on Object {
          _stop('Oh My Pi could not receive terminal input.');
        }
      });
      _system('open_bao_console', const {});
    }
    _console?.paint(screen.cast<String>());
  }
}
