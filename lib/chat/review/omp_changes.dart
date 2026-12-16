part of 'change_review.dart';

/// OMP snapshots are independently reconstructed from its change journal.
/// Keep them out of the undo stack. A process may have finished a long
/// time ago, so the current working tree is never the "after" side here.
extension _OmpChanges on ChangeReview {
  Future<void> _ompChanges(
    ChangeOrigin source,
    List changes, {
    required bool failed,
  }) async {
    if (source.engine != 'omp' ||
        source.tool == null ||
        source.tool!.isEmpty ||
        changes.length > 48) {
      journal._warn(source.turn, 'partial');
      return;
    }
    final files = <String, List<Map>>{};
    var budget = 240 * 1024;
    for (final change in changes) {
      if (change is! Map ||
          change['path'] is! String ||
          !change.containsKey('before') ||
          !change.containsKey('after')) {
        journal._warn(source.turn, 'partial');
        return;
      }
      final path = change['path'] as String;
      if (!_paths.isAbsolute(path) ||
          path.contains('\x00') ||
          path.length > 4096) {
        journal._warn(source.turn, 'excluded');
        continue;
      }
      for (final value in [change['before'], change['after']]) {
        if (value == null) continue;
        if (value is! String ||
            value.length > budget ||
            value.contains('\x00') ||
            value.contains('\uFFFD') ||
            (budget -= utf8.encode(value).length) < 0) {
          journal._warn(source.turn, 'partial');
          return;
        }
      }
      (files[_key(path)] ??= []).add(change);
    }

    for (final entry in files.entries) {
      final key = entry.key;
      try {
        if (!await journal._eligible(key)) {
          journal._warn(source.turn, 'excluded');
          continue;
        }
        await _ompFile(source, key, entry.value, failed: failed);
      } on Object {
        journal._warn(source.turn, 'nativePatchUnavailable');
      }
    }
  }

  Future<void> _ompFile(
    ChangeOrigin source,
    String key,
    List<Map> rows, {
    required bool failed,
  }) async {
    final seen = journal._records
        .where(
          (e) =>
              e.source.turn == source.turn &&
              e.source.tool == source.tool &&
              _paths.equals(e.path, key),
        )
        .toList();
    if (seen.any((e) => e.flags.contains('native'))) return;
    final captured = seen.firstOrNull;
    // A missing blob and a file known to have been absent are distinct.
    final mode =
        captured?.after?.mode ??
        captured?.before?.mode ??
        (await _store.current(key))?.mode ??
        '100644';
    if (mode == '120000') {
      journal._warn(source.turn, 'excluded');
      return;
    }
    Future<ReviewBlob?> version(Object? value) async => value == null
        ? null
        : _store.store(utf8.encode(value as String), mode: mode);
    final versions = [
      for (final row in rows)
        (
          before: await version(row['before']),
          after: await version(row['after']),
          gap: row['gap'] == true,
        ),
    ];
    final split = <int>[0];
    for (var i = 1; i < versions.length; i++) {
      if (versions[i].gap || versions[i - 1].after != versions[i].before) {
        split.add(i);
      }
    }
    final flags = {
      'native',
      if (failed) 'failed',
      if (versions.first.gap) 'gap',
    };

    if (captured != null) {
      // Preserve the matched pre/post hooks, including overlapping writer
      // flags and original file modes. Enrich their source once, even when
      // OMP sends the same final event again.
      captured._source = source;
      captured.serial = ++journal._serial;
      captured.flags.addAll(flags);
      if (seen.length != 1 ||
          captured.finished == null ||
          captured.missing ||
          captured.before?.oid != versions.first.before?.oid ||
          captured.after?.oid != versions.last.after?.oid) {
        // Do not hand another writer's data to a reviewer as this agent's diff.
        captured.flags.addAll({'conflict', 'gap', 'disputed'});
        journal._warn(source.turn, 'partial');
        return;
      }
      if (split.length == 1) return;
      // The outer boundaries agree, but an external edit occurred INSIDE
      // the operation. Split at that gap instead of counting it as our edit.
      final at = journal._records.indexOf(captured);
      final segments = <JournalEdit>[];
      for (final (i, start) in split.indexed) {
        final last = i + 1 < split.length
            ? split[i + 1] - 1
            : versions.length - 1;
        segments.add(
          JournalEdit._(
              source,
              key,
              i == 0 ? captured.before : versions[start].before,
              ++journal._serial,
              {...captured.flags, if (i > 0) 'gap'},
            )
            .._after = last == versions.length - 1
                ? captured.after
                : versions[last].after
            .._finished = captured.finished,
        );
      }
      journal._records.replaceRange(at, at + 1, segments);
      return;
    }

    for (final row in versions) {
      final edit = journal._begin(
        source,
        key,
        row.before,
        live: false,
        flags: {'native', 'reported', if (failed) 'failed', if (row.gap) 'gap'},
      );
      journal._finish(edit, row.after);
    }
  }
}
