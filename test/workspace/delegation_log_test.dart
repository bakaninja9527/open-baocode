import 'dart:convert';

import 'package:baocode/workspace/delegation_log.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Assignment receipt(String id, {DateTime? when}) => Assignment(
    id: id,
    parent: 'parent',
    child: 'child',
    delivery: 'deliver-$id',
    restricted: true,
    review: true,
    started: when,
  );

  test('restore turns interrupted execution and ambiguous delivery into non-replayable states', () async {
    final prefs = MemoryPreferenceStore();
    final before = Workspace(preferences: prefs);
    addTearDown(before.dispose);
    for (final state in DeliveryState.values) {
      final a = receipt(state.name)
        ..finish('sensitive reply', error: true)
        ..state = state;
      await before.delegations.keep(a);
    }
    final encoded = jsonEncode(prefs.preferences['delegations']);
    expect(encoded, isNot(contains('sensitive reply')));
    final loaded = DelegationLog(() async {})..restore(jsonDecode(encoded));
    expect(loaded.records.map((a) => a.state), [
      DeliveryState.interrupted,
      DeliveryState.ready,
      DeliveryState.uncertain,
      DeliveryState.accepted,
      DeliveryState.read,
      DeliveryState.interrupted,
      DeliveryState.uncertain,
      DeliveryState.revoked,
    ]);
    for (final row in loaded.records) {
      expect(row.matches('sensitive reply'), isTrue);
      expect(row.matches('unrelated reply'), isFalse);
      expect(row.review && row.restricted && row.failed, isTrue);
      expect(row.delivery, 'deliver-${row.id}');
    }
  });

  test('skip broken, obsolete and expired records and keep live receipts under pressure', () async {
    final log = DelegationLog(() async {})
      ..restore([
        null,
        'invalid',
        {},
        receipt('old', when: DateTime(2000)).toJson(),
        {...receipt('broken').toJson(), 'state': 'obsolete'},
        {...receipt('incomplete').toJson()}..remove('restricted'),
        {...receipt('invalid').toJson(), 'started': -1},
      ]);
    expect(log.records, isEmpty);
    await log.keep(receipt('active'));
    for (var i = 0; i < 300; i++) {
      await log.keep(receipt('$i')..state = DeliveryState.accepted);
    }
    expect(log.records.length, 256);
    expect(log.records.first.id, 'active');
    expect(log.records.last.id, '299');
  });
}
