part of 'change_review.dart';

/// Native evidence is never used to rewind a file. An edit reported after
/// the fact is weaker than a pre-write snapshot and is labelled accordingly.
extension _NativeChanges on ChangeReview {
  Future<void> _observed(
    ChangeOrigin source,
    String key, {
    FileOriginal? original,
    String? afterText,
    String? movedFrom,
    Set<String> flags = const {},
    bool deleted = false,
  }) async {
    if (!await journal._eligible(key) ||
        (movedFrom != null && !await journal._eligible(movedFrom))) {
      journal._warn(source.turn, 'excluded');
      return;
    }
    final coverage = {'reported', ...flags};
    ReviewBlob? now;
    ReviewBlob? old;
    try {
      now = await _store.take(key);
      if (now?.isLink == true) {
        journal._warn(source.turn, 'excluded');
        return;
      }
    } on Exception {
      coverage.add('unknownAfter');
    }
    if (deleted && now != null) coverage.add('conflict');
    try {
      if (afterText != null) {
        final actual = now == null ? null : utf8.decode(await _store.read(now));
        if (actual != afterText) {
          if (original is OriginalText &&
              original.text != null &&
              actual != null &&
              afterText.isNotEmpty) {
            original = OriginalByEdits([
              (before: original.text!, after: afterText),
            ]);
            coverage.add('fragment');
          } else {
            coverage.add('conflict');
            original = null;
          }
        }
      }
      if (original == null) {
        coverage.add('unknownBefore');
      } else if (original is OriginalText) {
        if (original.text != null) {
          old = await _store.store(
            utf8.encode(original.text!),
            mode: now?.mode ?? '100644',
          );
        }
      } else if (now != null) {
        final decoded = decodeTextBytes(await _store.read(now));
        final before = switch (original) {
          OriginalByPatch(:final diff) => unpatch(decoded.text, diff),
          OriginalByEdits() => original.undo(decoded.text),
          _ => null,
        };
        if (before == null) {
          coverage.addAll({'unknownBefore', 'conflict'});
        } else {
          old = await _store.store(
            TextEncodings.encode(before, decoded.encoding),
            mode: now.mode,
          );
        }
      } else {
        coverage.add('unknownBefore');
      }
    } on Object {
      coverage.addAll({'unknownBefore', 'conflict'});
    }
    final edit = journal._begin(
      source,
      key,
      old,
      flags: coverage,
      movedFrom: movedFrom,
      live: false,
    );
    journal._finish(edit, now);
  }

  Future<void> _nativeChanges(
    ChangeOrigin source,
    Map<String, Object?> event,
  ) async {
    if (event case {'kind': 'cumulative', 'diff': final String patch}) {
      await journal._updateDiff(source, patch);
      return;
    }
    if (event['partial'] == true) journal._warn(source.turn, 'partial');
    if (event['failed'] == true) journal._warn(source.turn, 'failed');
    final changes = event['changes'];
    if (changes is! List || changes.isEmpty) {
      journal._warn(source.turn, 'missing');
      return;
    }
    if (event['kind'] == 'omp_journal') {
      await _ompChanges(source, changes, failed: event['failed'] == true);
      return;
    }
    final byPath = <String, List<Map>>{};
    for (final raw in changes.whereType<Map>()) {
      if (raw['path'] case final String path when path.isNotEmpty) {
        (byPath[_key(path)] ??= []).add(raw);
      }
    }
    for (final entry in byPath.entries) {
      final raw = entry.value.first;
      if (journal._has(source, entry.key)) continue;
      final kind = raw['kind'];
      final move = kind is Map
          ? kind['move_path'] ?? kind['movePath']
          : raw['movePath'];
      final mode = kind is Map ? kind['type'] : kind;
      final path = move is String && move.isNotEmpty ? _key(move) : entry.key;
      final flags = {
        if (event['partial'] == true) 'partial',
        if (event['failed'] == true) 'failed',
      };
      FileOriginal? original;
      String? after;
      if (event['failed'] != true) {
        if (event['kind'] == 'blocks') {
          // The same path may occur more than once. Reverse all blocks as
          // a chain, never drop one or assume that a snippet is a full file.
          final edits = <({String before, String after})>[];
          for (final value in entry.value) {
            if (value case {
              'oldText': final String before,
              'newText': final String text,
            }) {
              edits.add((before: before, after: text));
            }
          }
          if (edits.length == entry.value.length) {
            if (edits.length == 1) {
              original = OriginalText(edits.single.before);
              after = edits.single.after;
            } else if (edits.indexed
                .skip(1)
                .every((e) => edits[e.$1 - 1].after == e.$2.before)) {
              original = OriginalText(edits.first.before);
              after = edits.last.after;
            } else {
              flags.add('fragment');
              original = OriginalByEdits(edits);
            }
          } else if (entry.value.length == 1 &&
              raw['newText'] is String &&
              raw['oldText'] == null &&
              source.engine == 'agy') {
            original = const OriginalText(null);
            after = raw['newText'] as String;
          }
        } else if (raw['diff'] case final String patch) {
          original = switch (mode) {
            'add' => const OriginalText(null),
            'delete' => OriginalText(_deletedText(patch)),
            _ when patch.contains('@@ ') => OriginalByPatch(patch),
            _ => null,
          };
          if (mode == 'delete' &&
              original is OriginalText &&
              original.text == null) {
            original = null;
          }
          if (mode == 'add' && !patch.startsWith('@@ ')) after = patch;
        }
      }
      if (move != null) flags.add('rename');
      await _observed(
        source,
        path,
        original: original,
        afterText: after,
        flags: flags,
        movedFrom: move == null ? null : entry.key,
        deleted: mode == 'delete',
      );
    }
  }

  String? _deletedText(String patch) {
    // Codex fileChange may carry the complete deleted text, or a patch.
    if (!patch.contains('@@ ')) return patch.isEmpty ? null : patch;
    if (!RegExp(r'^@@ -1(?:,\d+)? \+0,0 @@', multiLine: true).hasMatch(patch)) {
      return null;
    }
    return unpatch('', patch);
  }

  Future<void> _nativeFallback(String turn) async {
    for (final diff in journal._native.values.where(
      (e) => e.source.turn == turn,
    )) {
      if (diff.blob == null) continue;
      try {
        final text = utf8.decode(await _store.read(diff.blob!));
        if (text.isEmpty) {
          journal._warn(turn, 'nativeEmpty');
          continue;
        }
        // Cumulative events are only a fallback when no individual edit
        // was observed. A newer cumulative patch never counts as a second edit.
        final files = text.split(RegExp(r'(?=^diff --git )', multiLine: true));
        for (final patch in files.where((s) => s.isNotEmpty)) {
          final a = RegExp(
            r'^--- (.+)$',
            multiLine: true,
          ).allMatches(patch).toList();
          final b = RegExp(
            r'^\+\+\+ (.+)$',
            multiLine: true,
          ).allMatches(patch).toList();
          if (a.length != 1 || b.length != 1) {
            journal._warn(turn, 'nativePatchUnavailable');
            continue;
          }
          final old = a.single[1]!;
          final next = b.single[1]!;
          final name = (next == '/dev/null' ? old : next).replaceFirst(
            RegExp('^[ab]/'),
            '',
          );
          if (!journalPathAllowed(name)) {
            journal._warn(turn, 'excluded');
            continue;
          }
          final key = _key(name);
          if (journal._records.any(
            (e) => e.source.turn == turn && e.path == key,
          )) {
            continue;
          }
          final from = old.replaceFirst(RegExp('^a/'), '');
          final deleted = next == '/dev/null';
          final prior = deleted ? _deletedText(patch) : null;
          await _observed(
            diff.source,
            key,
            original: old == '/dev/null'
                ? const OriginalText(null)
                : deleted
                ? (prior == null ? null : OriginalText(prior))
                : OriginalByPatch(patch),
            flags: {'cumulative'},
            deleted: deleted,
            movedFrom: old != '/dev/null' && from != name ? _key(from) : null,
          );
        }
      } on Object {
        journal._warn(turn, 'nativePatchUnavailable');
      }
    }
  }
}
