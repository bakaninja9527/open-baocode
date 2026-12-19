part of 'change_review.dart';

/// Only versions materialized at selection time are handed to an agent. These
/// immutable copies also survive eviction of the source turn or blob cleanup.
class FrozenChanges {
  FrozenChanges._(
    this.root,
    this.session,
    this.id,
    this.turns,
    this.files,
    this.warnings,
    this.commands,
    this._latest,
    this._store,
    this._journal,
    this._revision,
    this._scoped,
  );

  final String root;
  final String? session;
  final String id;
  final List<String> turns;
  final List<FrozenFile> files;
  final List<String> warnings;
  final List<JournalCommand> commands;
  final Map<String, ({String name, ReviewBlob? blob})> _latest;
  final ReviewStore _store;
  final ChangeJournal? _journal;
  final int _revision;
  final bool _scoped;

  /// Narrow a frozen selection after user approval. Never re-read the
  /// working tree to construct its content. Reindex only the permitted files.
  FrozenChanges only(Set<String> paths) {
    final kept = files.where((f) => paths.contains(f.path)).toList();
    if (kept.isEmpty || !kept.any((f) => !f.missing)) {
      throw const ReviewUnavailable('No reviewable files were selected.');
    }
    if (kept.length == files.length) return this;
    final selected = {
      for (final f in kept) ...[f.path, ?f.movedFrom],
    };
    final covered = {
      for (final f in kept)
        for (final origin in f.sources) origin.turn,
    };
    return FrozenChanges._(
      root,
      session,
      id,
      List.unmodifiable(turns.where(covered.contains)),
      List.unmodifiable(kept),
      warnings,
      List.unmodifiable(commands.where((c) => covered.contains(c.source.turn))),
      {
        for (final e in _latest.entries)
          if (selected.contains(e.value.name)) e.key: e.value,
      },
      _store,
      _journal,
      _revision,
      true,
    );
  }

  /// Never attach newer content to the old request. Compare even when the
  /// live review UI has accepted or undone these files in the meantime.
  Future<List<String>> stale() async {
    final changed = <String>{};
    for (final entry in _latest.entries) {
      try {
        if (await _store.current(entry.key) != entry.value.blob) {
          changed.add(entry.value.name);
        }
      } on Object {
        changed.add(entry.value.name);
      }
    }
    if (_journal case final journal?) {
      for (final edit in journal._records) {
        if (turns.contains(edit.source.turn) && edit.serial > _revision) {
          final name = journal._relative(edit.path);
          if (journalPathAllowed(name) &&
              (!_scoped ||
                  files.any((f) => f.path == name || f.movedFrom == name))) {
            changed.add(name);
          }
        }
      }
    }
    return changed.toList();
  }

  /// Relative names only. Content is read by segment, never by a path
  /// supplied by the reviewer.
  Map<String, Object?> summary() => {
    'snapshot': id,
    'turns': turns,
    'files': [for (final (i, file) in files.indexed) file.summary(i)],
    if (warnings.isNotEmpty) 'limits': warnings,
    if (commands.isNotEmpty) 'commands': [for (final c in commands) c.toJson()],
  };

  Map<String, Object?> read(
    int segment,
    String view, {
    int offset = 0,
    int limit = 16000,
  }) {
    if (segment < 0 || segment >= files.length) {
      throw const ReviewUnavailable('No such file segment.');
    }
    final file = files[segment];
    final text = switch (view) {
      'before' => file.before,
      'after' => file.after,
      'diff' => file.diff,
      _ => throw const ReviewUnavailable('Use before, after or diff.'),
    };
    if (text == null) {
      return {...file.summary(segment), 'view': view, 'unavailable': true};
    }
    if (offset < 0 ||
        offset > text.length ||
        limit < 1 ||
        (offset < text.length && _lowSurrogate(text.codeUnitAt(offset)))) {
      throw const ReviewUnavailable('Invalid content offset or length.');
    }
    var end = (offset + limit.clamp(2, 24000)).clamp(offset, text.length);
    if (end < text.length && _lowSurrogate(text.codeUnitAt(end))) end--;
    return {
      ...file.summary(segment),
      'view': view,
      'offset': offset,
      if (end < text.length) 'next': end,
      'text': text.substring(offset, end),
    };
  }
}

bool _lowSurrogate(int code) => code >= 0xdc00 && code <= 0xdfff;

/// One uninterrupted chain. Distinct chains on the same path stay separate.
class FrozenFile {
  FrozenFile._(
    this.path,
    this.sources,
    this.before,
    this.after,
    this.oldMode,
    this.newMode,
    this.flags,
    this.kind,
    this.movedFrom,
  );

  final String path;
  final List<ChangeOrigin> sources;
  final String? before;
  final String? after;
  final String? oldMode;
  final String? newMode;
  final List<String> flags;
  final String kind;
  final String? movedFrom;

  bool get missing => flags.contains('missing');
  bool get conflict => flags.contains('conflict');
  bool get gap => flags.contains('gap');
  bool get absentBefore => oldMode == null && !flags.contains('unknownBefore');
  bool get absentAfter => newMode == null && !flags.contains('unknownAfter');

  Map<String, Object?> summary(int segment) => {
    'segment': segment,
    'path': path,
    'kind': kind,
    'from': ?movedFrom,
    'before': absentBefore
        ? 'absent'
        : before == null
        ? 'unavailable'
        : oldMode,
    'after': absentAfter
        ? 'absent'
        : after == null
        ? 'unavailable'
        : newMode,
    'coverage': flags,
    'edits': sources.length,
    'turns': sources.map((e) => e.turn).toSet().toList(),
  };

  late final String? diff = missing
      ? null
      : _unified(
          path,
          before ?? '',
          after ?? '',
          oldMode: oldMode,
          newMode: newMode,
          movedFrom: movedFrom,
        );
}

/// A line-oriented diff over snapshots. Keeps CRLF and the distinction
/// between the final newline and an unterminated line. Never runs Git.
String _unified(
  String path,
  String before,
  String after, {
  String? oldMode,
  String? newMode,
  String? movedFrom,
}) {
  List<String> lines(String text) {
    if (text.isEmpty) return const [];
    final parts = text.split('\n');
    return [
      for (var i = 0; i < parts.length - 1; i++) '${parts[i]}\n',
      if (parts.last.isNotEmpty) parts.last,
    ];
  }

  final a = lines(before);
  final b = lines(after);
  final hunks = diffLines(a, b, maxEdits: 800);
  final out = StringBuffer();
  if (movedFrom != null) {
    out.writeln('rename from $movedFrom');
    out.writeln('rename to $path');
  }
  if (oldMode != newMode) {
    if (oldMode == null) {
      out.writeln('new file mode $newMode');
    } else if (newMode == null) {
      out.writeln('deleted file mode $oldMode');
    } else {
      out.writeln('old mode $oldMode');
      out.writeln('new mode $newMode');
    }
  }
  out.writeln(oldMode == null ? '--- /dev/null' : '--- a/${movedFrom ?? path}');
  out.writeln(newMode == null ? '+++ /dev/null' : '+++ b/$path');
  void line(String prefix, String text) {
    out.write('$prefix$text');
    if (!text.endsWith('\n')) out.writeln('\n\\ No newline at end of file');
  }

  String range(int start, int end) {
    final n = end - start;
    return n == 0
        ? '$start,0'
        : n == 1
        ? '${start + 1}'
        : '${start + 1},$n';
  }

  for (var i = 0; i < hunks.length;) {
    final first = hunks[i];
    var end = i + 1;
    while (end < hunks.length && hunks[end].aStart - hunks[end - 1].aEnd <= 6) {
      end++;
    }
    final last = hunks[end - 1];
    final left = first.aStart.clamp(0, 3);
    final right = (a.length - last.aEnd).clamp(0, 3);
    final ra = range(first.aStart - left, last.aEnd + right);
    final rb = range(first.bStart - left, last.bEnd + right);
    out.writeln('@@ -$ra +$rb @@');
    var pos = first.aStart - left;
    for (; i < end; i++) {
      final h = hunks[i];
      while (pos < h.aStart) {
        line(' ', a[pos++]);
      }
      while (pos < h.aEnd) {
        line('-', a[pos++]);
      }
      for (var j = h.bStart; j < h.bEnd; j++) {
        line('+', b[j]);
      }
    }
    while (pos < last.aEnd + right) {
      line(' ', a[pos++]);
    }
  }
  return out.toString();
}
