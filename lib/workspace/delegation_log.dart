import 'dart:convert';

import 'package:crypto/crypto.dart';

/// A report is already kept in the child's transcript. The receipt records
/// its identity and digest, not a second copy in preferences. "Accepted"
/// means entered into the parent conversation, not consumed by an upstream.
enum DeliveryState {
  running,
  ready,
  dispatching,
  accepted,
  read,
  interrupted,
  uncertain,
  revoked,
}

final class Assignment {
  Assignment({
    required this.id,
    required this.parent,
    required this.restricted,
    required this.review,
    required this.delivery,
    this.child,
    this.state = DeliveryState.running,
    this.digest,
    this.failed = false,
    DateTime? started,
  }) : started = started ?? DateTime.now();

  final String id;
  final String parent;
  final String delivery;
  final bool restricted;
  final bool review;
  final DateTime started;
  String? child;
  String? digest;
  bool failed;
  DeliveryState state;

  bool get expired =>
      DateTime.now().difference(started) > const Duration(days: 7);
  bool get needsAttention =>
      state == DeliveryState.interrupted || state == DeliveryState.uncertain;
  void finish(String text, {required bool error}) {
    digest = _digest(text);
    failed = error;
    state = DeliveryState.ready;
  }

  String _digest(String text) => sha256.convert(utf8.encode(text)).toString();
  bool matches(String report) => digest == _digest(report);

  Map<String, Object?> toJson() => {
    'id': id,
    'parent': parent,
    'child': ?child,
    'delivery': delivery,
    'restricted': restricted,
    'review': review,
    'started': started.millisecondsSinceEpoch,
    'state': state.name,
    'digest': ?digest,
    if (failed) 'failed': true,
  };

  static Assignment? decode(Object? value) {
    if (value
        case {
          'id': final String id,
          'parent': final String parent,
          'delivery': final String delivery,
          'restricted': final bool restricted,
          'review': final bool review,
          'started': final int stamp,
          'state': final String state,
        }
        when id.isNotEmpty &&
            parent.isNotEmpty &&
            delivery.isNotEmpty &&
            stamp >= 0 &&
            stamp <= 8640000000000000) {
      final status = DeliveryState.values
          .where((s) => s.name == state)
          .firstOrNull;
      if (status == null) return null;
      return Assignment(
        id: id,
        parent: parent,
        delivery: delivery,
        restricted: restricted,
        review: review,
        child: value['child'] is String ? value['child'] as String : null,
        digest: value['digest'] is String ? value['digest'] as String : null,
        started: DateTime.fromMillisecondsSinceEpoch(stamp),
        state: status,
        failed: value['failed'] == true,
      );
    }
    return null;
  }
}

/// Bounded metadata, separate from the live snapshot capability. A restart
/// must not grant read access, execute a task again or repeat a dispatch.
final class DelegationLog {
  DelegationLog(this._save);
  final Future<void> Function() _save;
  final _records = <String, Assignment>{};
  Iterable<Assignment> get records => _records.values;
  List<Map<String, Object?>> encode() => [for (final a in records) a.toJson()];

  void restore(Object? raw) {
    if (raw is! List) return;
    for (final value in raw.reversed.take(256).toList().reversed) {
      final a = Assignment.decode(value);
      if (a == null || a.expired) continue;
      if (a.state == DeliveryState.running) a.state = DeliveryState.interrupted;
      if (a.state == DeliveryState.dispatching) {
        a.state = DeliveryState.uncertain;
      }
      _records[a.id] = a;
    }
  }

  Future<void> keep(Assignment a) async {
    _records
      ..remove(a.id)
      ..[a.id] = a;
    while (_records.length > 256) {
      final oldest = records.firstWhere(
        (e) => !const {
          DeliveryState.running,
          DeliveryState.ready,
          DeliveryState.dispatching,
        }.contains(e.state),
        orElse: () => records.first,
      );
      _records.remove(oldest.id);
    }
    await _save();
  }
}
