import 'dart:async';
import 'dart:io';

import 'acp_connection.dart';
import 'acp_process_transport.dart';
import 'agy_runtime.dart';

/// A single spare for the current official CLI home. A sign-in, account
/// change, upgrade or shutdown can also invalidate a boot still in flight.
/// A process already handed to a conversation is no longer ours to stop.
final class AgySpare<T extends AcpProcessTransport> {
  AgySpare({this.keepFor = const Duration(minutes: 10)});

  final Duration keepFor;
  String? _home;
  T? _ready;
  T? _booting;
  Timer? _expires;
  int _generation = 0;
  bool _warming = false;

  void drop() {
    _generation++;
    _warming = false;
    _home = null;
    _expires?.cancel();
    _expires = null;
    _booting?.close();
    _booting = null;
    _ready?.close();
    _ready = null;
  }

  T? take(String home) {
    if (_home != home) {
      drop();
      return null;
    }
    _expires?.cancel();
    _expires = null;
    final spare = _ready;
    _ready = null;
    return spare == null || spare.ended ? null : spare;
  }

  Future<void> warm(
    String home, {
    required Future<String?> Function() version,
    required Future<T> Function(String) launch,
    required Duration timeout,
  }) async {
    if (_home != home || _ready?.ended == true) drop();
    if (_warming || _ready?.ended == false) return;
    _home = home;
    _warming = true;
    final id = ++_generation;
    try {
      if (await version() == null || id != _generation) return;
      await Directory(home).create(recursive: true);
      if (id != _generation) return;
      final process = await launch(home);
      if (id != _generation) {
        process.close();
        return;
      }
      _booting = process;
      final connection = AcpConnection(
        process,
        onRequest: (method, _) async =>
            throw AcpError(-32601, 'Method not found: $method'),
        onNotification: (_, _) {},
      );
      await connection.request('initialize', agyHello).timeout(timeout);
      if (id != _generation) return;
      // The CLI boots its backend on the first session request.
      await connection.request('session/list', {}).timeout(timeout);
      if (id != _generation) return;
      connection.detach();
      _booting = null;
      _ready = process;
      _expires = Timer(keepFor, drop);
    } on Object {
      // No spare. An actual conversation can still start its own process.
      if (id == _generation) drop();
    } finally {
      if (id == _generation) _warming = false;
    }
  }
}
