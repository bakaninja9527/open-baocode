part of 'change_review.dart';

/// A command is evidence of execution, not proof that no other file changed.
/// Only recognizable, simple verification commands are shared, never output,
/// interpolations, environment assignments, literals or arbitrary arguments.
class JournalCommand {
  const JournalCommand(this.source, this.command, this.status, this.finished);

  final ChangeOrigin source;
  final String? command;
  final String status;
  final int? finished;

  Map<String, Object?> toJson() => {
    ...source.toJson(),
    'command': ?command,
    'status': status,
    'finished': ?finished,
  };

  static String? verification(String? text) {
    if (text == null || text.length > 320) return null;
    final trimmed = text.trim();
    if (!RegExp(
          r'^(?:(?:dart|flutter) (?:test|analyze)|(?:npm|pnpm|yarn|bun|cargo|go|dotnet) (?:test|check|lint)|(?:python3? -m )?pytest|make test|gradlew test|mvn test)(?: [\w./-]+)*$',
        ).hasMatch(trimmed) ||
        RegExp(
          r'password|secret|token|auth|key|credential|(?:^| )/|\.\.',
          caseSensitive: false,
        ).hasMatch(trimmed)) {
      return null;
    }
    return trimmed;
  }
}

/// Null plus a known side means absence. Unknown sides never produce an
/// addition or deletion diff. A time interval does not prove authorship.
class JournalEdit {
  JournalEdit._(
    this._source,
    this.path,
    this.before,
    this.serial,
    this.flags, {
    this.movedFrom,
  });

  ChangeOrigin _source;
  ChangeOrigin get source => _source;
  final String path;
  final String? movedFrom;
  final ReviewBlob? before;
  ReviewBlob? _after;
  ReviewBlob? get after => _after;
  int serial;
  int? _finished;
  int? get finished => _finished;
  final Set<String> flags;
  bool get missing =>
      flags.contains('unknownBefore') || flags.contains('unknownAfter');
  bool get conflict => flags.contains('conflict');
  bool get gap => flags.contains('gap');
  bool get changed => missing || before != after || movedFrom != null;

  Map<String, Object?> _json() => {
    ...source.toJson(),
    'path': path,
    'serial': serial,
    'before': before?.toJson(),
    'after': after?.toJson(),
    'finished': _finished,
    'flags': flags.toList(),
    'from': ?movedFrom,
  };

  factory JournalEdit._load(Map json) {
    final flags = (json['flags'] as List).cast<String>().toSet();
    final before = _blob(json['before']);
    final after = _blob(json['after']);
    if (!json.containsKey('before') ||
        (before == null && json['before'] != null)) {
      flags.add('unknownBefore');
    }
    if (json['finished'] == null ||
        !json.containsKey('after') ||
        (after == null && json['after'] != null)) {
      flags.add('unknownAfter');
    }
    return JournalEdit._(
        ChangeOrigin.fromJson(json),
        json['path'] as String,
        before,
        json['serial'] as int,
        flags,
        movedFrom: json['from'] as String?,
      )
      .._after = after
      .._finished = json['finished'] as int?;
  }

  static ReviewBlob? _blob(Object? raw) {
    final blob = ReviewBlob.fromJson(raw);
    if (blob == null || !RegExp(r'^[a-f0-9]{64}$').hasMatch(blob.oid)) {
      return null;
    }
    return blob;
  }
}

/// Only project files are eligible for cross-agent review. Do not disclose a
/// home-directory path, build tree or secret merely because a tool named it.
bool journalPathAllowed(String name) {
  if (name.isEmpty ||
      name.length > 1024 ||
      RegExp(r'[\x00-\x1f\x7f:]|^[/\\]').hasMatch(name)) {
    return false;
  }
  final parts = name.toLowerCase().split(RegExp(r'[/\\]'));
  const excluded = {
    '',
    '.',
    '..',
    '.git',
    '.hg',
    '.svn',
    '.ssh',
    '.gnupg',
    '.aws',
    '.azure',
    '.kube',
    '.cache',
    '.dart_tool',
    '.venv',
    'venv',
    '__pycache__',
    'node_modules',
    'vendor',
    'dist',
    'out',
    'build',
    'target',
    '.next',
    'pods',
    '.gradle',
    '.idea',
    '.vscode',
    '.claude',
    '.codex',
    '.gemini',
    '.omp',
    '.pi',
    '.npmrc',
    '.netrc',
    '.pypirc',
    'auth.json',
    'credentials',
    'id_rsa',
    'id_ed25519',
  };
  return !parts.any(
    (part) =>
        excluded.contains(part) ||
        RegExp(
          r'(?:^|[._-])(?:env|secrets?|credentials?|api[-_]?keys?|private[-_]?keys?|token|password|keystore)(?:[._-]|$)|[.](?:pem|p12|key|pfx|kdbx|jks|der|crt|cer|sqlite|db|lockb)$',
        ).hasMatch(part),
  );
}

/// Short, bounded provenance alongside the original rewind snapshots. All
/// mutations run on ChangeReview's queue, including native fallback events.
class ChangeJournal {
  ChangeJournal._(this._owner);
  final ChangeReview _owner;
  ReviewStore get _store => _owner._store;
  p.Context get _paths => _owner._paths;
  String _relative(String path) =>
      _paths.relative(path, from: _owner.root).replaceAll(r'\', '/');
  int _serial = 0;
  final List<JournalEdit> _records = [];
  final Map<String, JournalCommand> _commands = {};
  final Map<String, Set<String>> _notices = {};
  final Set<String> _order = {};
  final Map<(String, String), ({ChangeOrigin source, ReviewBlob? blob})>
  _native = {};
  final Map<String, List<JournalEdit>> _writing = {};

  // Detect overlapping observed writers in separate open conversations.
  // Other processes can still write, hence the "observed" evidence label.
  static final _writers = <String, Set<JournalEdit>>{};
  String _lock(String path) {
    final canonical = _paths.join(
      _owner.realRoot ?? _owner.root,
      _relative(path),
    );
    return _paths.style == p.Style.windows
        ? canonical.toLowerCase()
        : canonical;
  }

  List<JournalEdit> get records => List.unmodifiable(_records);
  List<JournalCommand> get commands => List.unmodifiable(_commands.values);
  bool get isEmpty => _order.isEmpty;
  bool containsTurn(String turn) => _order.contains(turn);
  void _touch(String turn) {
    _order.add(turn);
    if (_order.length > ChangeReview.maxTurns) _forget({_order.first});
  }

  void _warn(String turn, String message) {
    _touch(turn);
    (_notices[turn] ??= {}).add(message);
  }

  bool _within(String path) =>
      _paths.isWithin(_owner.root, path) && journalPathAllowed(_relative(path));

  Future<bool> _eligible(String path) async {
    if (!_within(path) || _owner._remote) return false;
    return journalLocalPath(_owner.root, path);
  }

  // A command may still be running when another window finishes an edit.
  // Mark both observations while their periods overlap, even if the command
  // result arrives on a later turn. Never turn an observation into ownership.
  void _observe(JournalEdit edit, {required bool live}) {
    if (_owner._remote || _owner._disposed || _owner._failure != null) return;
    final key = _lock(edit.path);
    final active = _writers[key];
    if (active != null && active.isNotEmpty) {
      edit.flags.add('conflict');
      for (final other in active) {
        other.flags.add('conflict');
      }
    }
    if (live) (_writers[key] ??= {}).add(edit);
  }

  void _release(JournalEdit edit) {
    final key = _lock(edit.path);
    final active = _writers[key]?..remove(edit);
    if (active != null && active.isEmpty) _writers.remove(key);
    final pending = _writing[edit.path]?..remove(edit);
    if (pending != null && pending.isEmpty) _writing.remove(edit.path);
  }

  void _close() {
    for (final id in _scripts.keys.toList()) {
      _releaseCommand(id);
    }
    for (final e in _writing.values.expand((l) => l).toList()) {
      _release(e);
    }
  }

  bool _forget(Set<String> turns) {
    final n = _order.length;
    _order.removeAll(turns);
    for (final id
        in _scripts.keys.where((k) => turns.contains(k.$1)).toList()) {
      _releaseCommand(id);
    }
    for (final turn in turns) {
      _notices.remove(turn);
    }
    _commands.removeWhere((_, c) => turns.contains(c.source.turn));
    _native.removeWhere((_, v) => turns.contains(v.source.turn));
    _records.removeWhere((e) {
      if (!turns.contains(e.source.turn)) return false;
      _release(e);
      return true;
    });
    return n != _order.length;
  }

  JournalEdit? _last(String path) =>
      _records.reversed.where((e) => _paths.equals(e.path, path)).firstOrNull;

  JournalEdit? _begin(
    ChangeOrigin? source,
    String key,
    ReviewBlob? before, {
    Set<String> flags = const {},
    String? movedFrom,
    bool live = true,
  }) {
    if (source == null) return null;
    if (!_within(key) || (movedFrom != null && !_within(movedFrom))) {
      _warn(source.turn, 'excluded');
      return null;
    }
    _touch(source.turn);
    final edit = JournalEdit._(source, key, before, ++_serial, {
      'observed',
      ...flags,
    }, movedFrom: movedFrom);
    final previous = _last(movedFrom ?? key);
    if (previous != null &&
        (previous.missing ||
            previous.after != before ||
            edit.flags.contains('unknownBefore'))) {
      edit.flags.add('gap');
    }
    // Reading Git or restoring old snapshots isn't a live writer.
    if (!flags.contains('legacy') && !flags.contains('unattributed')) {
      _observe(edit, live: live);
    }
    if (live) (_writing[key] ??= []).add(edit);
    _records.add(edit);
    while (_records.length > 4000) {
      final stale = _records.removeAt(0);
      _release(stale);
      _warn(stale.source.turn, 'evicted');
    }
    return edit;
  }

  JournalEdit? _pending(String key, ChangeOrigin? source) {
    final pending = _writing[key];
    if (pending == null) return null;
    if (source?.tool != null) {
      return pending
          .where(
            (e) =>
                e.source.tool == source?.tool && e.source.turn == source?.turn,
          )
          .firstOrNull;
    }
    return pending
        .where((e) => source == null || e.source.turn == source.turn)
        .firstOrNull;
  }

  void _finish(
    JournalEdit? edit,
    ReviewBlob? after, {
    Set<String> flags = const {},
  }) {
    if (edit == null) return;
    _release(edit);
    edit
      .._after = after
      .._finished = DateTime.now().microsecondsSinceEpoch
      ..serial = ++_serial;
    edit.flags.addAll(flags);
  }

  bool _has(ChangeOrigin source, String key) =>
      source.tool != null &&
      _records.reversed.any(
        (e) =>
            e.source.turn == source.turn &&
            e.source.tool == source.tool &&
            _paths.equals(e.path, key),
      );

  // Provisional observations do not appear in the journal or undo list.
  // Only a real change from the captured version becomes a journal edit.
  final _scripts = <(String, String), List<JournalEdit>>{};

  void _releaseCommand((String, String) id) {
    final pending = _scripts.remove(id);
    if (pending == null) return;
    for (final edit in pending) {
      _release(edit);
    }
  }

  /// Use a bounded set of explicitly named, small source files and the
  /// files already touched this turn. A command can also change any other
  /// path, so even a successful comparison retains the shell warning.
  Future<void> _beforeCommand(ChangeOrigin source, String command) async {
    final tool = source.tool;
    if (tool == null || _owner._remote) return;
    _warn(source.turn, 'shell');
    final candidates = <String>{
      for (final file in _records.reversed)
        if (file.source.turn == source.turn) file.path,
    };
    final token = RegExp(
      r'''(?:^|[\s'"(>])([\w./\\-]+\.(?:txt|md|dart|[jt]sx?|py|java|kt|c|cpp|h|swift|rs|go|css|html|yaml|toml|sh|ps1))(?=$|[\s'")])''',
      caseSensitive: false,
    );
    if (command.length < 4096) {
      for (final match in token.allMatches(command)) {
        candidates.add(_owner._key(match[1]!));
      }
    }
    final id = (source.turn, tool);
    _releaseCommand(id);
    if (_scripts.length >= 48) {
      final first = _scripts.keys.first;
      _releaseCommand(first);
      _warn(first.$1, 'partial');
    }
    final files = _scripts[id] = [];
    final clock = Stopwatch()..start();
    for (final path in candidates.take(12)) {
      if (clock.elapsedMilliseconds > 800) break;
      if (!await _eligible(path) || !await journalSmallFile(path)) continue;
      try {
        final blob = await _store.take(path);
        if (_owner._disposed || _owner._failure != null) return;
        final observation = JournalEdit._(source, path, blob, _serial, {});
        files.add(observation);
        _observe(observation, live: true);
      } on Exception {
        _warn(source.turn, 'partial');
      }
    }
  }

  Future<void> _afterCommand(ChangeOrigin source, String status) async {
    final tool = source.tool;
    if (tool == null) return;
    final id = (source.turn, tool);
    final pending = _scripts[id];
    if (pending == null) return;
    try {
      for (final observation in pending) {
        final path = observation.path;
        if (!await _eligible(path) || !await journalSmallFile(path)) {
          _warn(source.turn, 'partial');
          continue;
        }
        final now = await _store.take(path);
        _release(observation);
        if (observation.before == now) continue;
        final intervening = (_last(path)?.serial ?? 0) > observation.serial;
        final record = _begin(
          source,
          path,
          observation.before,
          live: false,
          flags: {
            'shell',
            if (status != 'succeeded') 'incomplete',
            if (intervening || observation.conflict) 'conflict',
          },
        );
        _finish(record, now);
      }
    } finally {
      _releaseCommand(id);
    }
  }

  void _command(ChangeOrigin source, String raw, String status) {
    final tool = source.tool;
    if (tool == null) return;
    _touch(source.turn);
    final id = '${source.turn}\u0000$tool';
    final old = _commands[id];
    final active = status == 'running' || status == 'background';
    _commands[id] = JournalCommand(
      source,
      JournalCommand.verification(raw) ?? old?.command,
      status,
      active ? null : DateTime.now().microsecondsSinceEpoch,
    );
    _warn(source.turn, 'shell');
    while (_commands.length > 500) {
      _commands.remove(_commands.keys.first);
    }
  }

  /// Each notification replaces the cumulative patch, including an empty
  /// one. Use both IDs and keep this evidence separate from actual snapshots.
  Future<void> _updateDiff(ChangeOrigin source, String patch) async {
    final thread = source.thread;
    final turn = source.nativeTurn;
    if (thread == null || turn == null) return;
    _touch(source.turn);
    final id = (thread, turn);
    if (patch.length > 1024 * 1024 || !_safePatch(patch)) {
      _native[id] = (source: source, blob: null);
      _warn(source.turn, 'nativePatchUnavailable');
      return;
    }
    final blob = await _store.store(utf8.encode(patch), mode: '100644');
    _native[id] = (source: source, blob: blob);
  }

  bool _safePatch(String patch) {
    if (patch.isEmpty) return true;
    var paths = 0;
    for (final line in const LineSplitter().convert(patch)) {
      if (!line.startsWith('--- ') &&
          !line.startsWith('+++ ') &&
          !line.startsWith('rename from ') &&
          !line.startsWith('rename to ')) {
        continue;
      }
      final path = line
          .replaceFirst(
            RegExp(r'^(?:--- |\+\+\+ |rename from |rename to )'),
            '',
          )
          .replaceFirst(RegExp('^[ab]/'), '');
      if (path == '/dev/null') continue;
      if (!journalPathAllowed(path)) return false;
      paths++;
    }
    return paths > 0;
  }

  Future<String?> nativeDiff(String thread, String turn) async {
    await _owner._queue;
    final blob = _native[(thread, turn)]?.blob;
    return blob == null ? null : utf8.decode(await _store.read(blob));
  }

  Iterable<ReviewBlob> get _blobs sync* {
    for (final e in _records) {
      if (e.before != null) yield e.before!;
      if (e.after != null) yield e.after!;
    }
    for (final files in _scripts.values) {
      for (final observation in files) {
        if (observation.before != null) yield observation.before!;
      }
    }
    for (final diff in _native.values) {
      if (diff.blob != null) yield diff.blob!;
    }
  }

  Map<String, Object?> _json() => {
    'root': _owner.root,
    'serial': _serial,
    'order': _order.toList(),
    'edits': [for (final e in _records) e._json()],
    'native': [
      for (final e in _native.values)
        {...e.source.toJson(), 'blob': e.blob?.toJson()},
    ],
    'commands': [for (final c in _commands.values) c.toJson()],
    'limits': {for (final e in _notices.entries) e.key: e.value.toList()},
  };

  void _load(Map? json) {
    if (json == null || json['root'] != _owner.root) return;
    _serial = (json['serial'] as int?) ?? 0;
    _order.addAll((json['order'] as List).cast<String>());
    for (final value in (json['edits'] as List).whereType<Map>()) {
      final edit = JournalEdit._load(value);
      if (_within(edit.path) &&
          (edit.movedFrom == null || _within(edit.movedFrom!))) {
        _records.add(edit);
      }
    }
    for (final value in (json['native'] as List).whereType<Map>()) {
      final source = ChangeOrigin.fromJson(value);
      _native[(source.thread!, source.nativeTurn!)] = (
        source: source,
        blob: JournalEdit._blob(value['blob']),
      );
    }
    for (final value in (json['commands'] as List).whereType<Map>()) {
      final source = ChangeOrigin.fromJson(value);
      _commands['${source.turn}\u0000${source.tool}'] = JournalCommand(
        source,
        JournalCommand.verification(value['command'] as String?),
        value['status'] as String,
        value['finished'] as int?,
      );
    }
    for (final e in (json['limits'] as Map).entries) {
      _notices[e.key as String] = (e.value as List).cast<String>().toSet();
    }
  }

  /// Only fold adjacent edits when the exact versions, including mode, join.
  /// A non-selected edit on the same path breaks the chain as well.
  Future<FrozenChanges> _freeze(
    List<String> candidates, {
    required bool latest,
    Set<String>? paths,
  }) async {
    final warnings = <String>{};
    final selected = <String>{};
    final requested = paths?.map(_owner._key).toSet();
    // "Last edit" describes a user turn. A file filter may narrow its
    // contents, never walk further back to an unrelated request.
    final wanted = _records
        .where(
          (e) =>
              (latest ||
                  requested == null ||
                  requested.contains(e.path) ||
                  requested.contains(e.movedFrom)) &&
              (e.changed || e.finished == null || e.conflict),
        )
        .map((e) => e.source.turn)
        .toSet();
    for (final turn in candidates.reversed) {
      if (wanted.contains(turn)) {
        selected.add(turn);
        if (latest) break;
      } else if (_notices[turn]?.isNotEmpty == true ||
          _native.values.any((e) => e.source.turn == turn)) {
        if (!latest) selected.add(turn);
        if (latest && selected.isEmpty) warnings.add('laterActivity');
      } else if (!latest) {
        warnings.add('noEvidence');
      }
    }
    if (selected.isEmpty && candidates.isNotEmpty) {
      final uncertain = candidates.reversed
          .where((turn) => _order.contains(turn))
          .firstOrNull;
      if (uncertain != null) selected.add(uncertain);
    }
    final turns = selected.toList().reversed.toList();
    for (final turn in turns) {
      warnings.addAll(_notices[turn] ?? const {});
    }
    final chains = <List<JournalEdit>>[];
    final open = <String, List<JournalEdit>>{};
    for (final edit in _records) {
      if (!selected.contains(edit.source.turn) ||
          (requested != null &&
              !requested.contains(edit.path) &&
              !requested.contains(edit.movedFrom))) {
        open.remove(edit.path);
        continue;
      }
      if (edit.movedFrom != null) open.remove(edit.movedFrom);
      final chain = open[edit.path];
      final last = chain?.last;
      if (chain != null &&
          last != null &&
          !last.conflict &&
          !edit.conflict &&
          !last.missing &&
          !edit.missing &&
          last.finished != null &&
          !edit.gap &&
          edit.movedFrom == null &&
          last.after == edit.before) {
        chain.add(edit);
      } else {
        final next = [edit];
        open[edit.path] = next;
        chains.add(next);
      }
    }
    final files = <FrozenFile>[];
    final versions = <String, ({String name, ReviewBlob? blob})>{};
    var remaining = 8 * 1024 * 1024;
    Future<String?> content(ReviewBlob? blob, Set<String> flags) async {
      if (blob == null) return null;
      if (blob.isLink || remaining <= 0) {
        flags.addAll({'missing', 'excluded'});
        return null;
      }
      try {
        final bytes = await _store.read(blob);
        if (bytes.length > remaining ||
            bytes.length > 2 * 1024 * 1024 ||
            isBinary(bytes)) {
          flags.addAll({'missing', 'binaryOrLarge'});
          return null;
        }
        remaining -= bytes.length;
        try {
          return utf8.decode(bytes);
        } on FormatException {
          // Windows projects frequently mix UTF-8 and legacy CJK source
          // files. Only present a guessed version if it round-trips exactly.
          final decoded = decodeTextBytes(bytes);
          if (!decoded.guessed ||
              decoded.text.contains('\uFFFD') ||
              !const {
                'gbk',
                'gb18030',
                'cp950',
                'shiftjis',
                'eucjp',
                'euckr',
              }.contains(decoded.encoding) ||
              !listEquals(
                bytes,
                TextEncodings.encode(decoded.text, decoded.encoding),
              )) {
            rethrow;
          }
          flags.add('encoding:${decoded.encoding}');
          return decoded.text;
        }
      } on Object {
        flags.add('missing');
        return null;
      }
    }

    for (final chain in chains) {
      final first = chain.first;
      final last = chain.last;
      final path = last.path;
      final from = first.movedFrom;
      if (files.length >= 200) {
        warnings.add('fileLimit');
        break;
      }
      if (!await _eligible(path) || (from != null && !await _eligible(from))) {
        warnings.add('excluded');
        continue;
      }
      final flags = <String>{for (final e in chain) ...e.flags};
      if (last.finished == null) flags.addAll({'unknownAfter', 'inProgress'});
      if (flags.contains('unknownBefore') || flags.contains('unknownAfter')) {
        flags.add('missing');
      }
      if (flags.contains('gap')) warnings.add('gap');
      if (first.before == last.after &&
          !flags.contains('missing') &&
          !flags.contains('conflict') &&
          from == null) {
        continue;
      }
      if (flags.contains('disputed')) flags.add('missing');
      final old = flags.contains('disputed')
          ? null
          : await content(first.before, flags);
      final now = flags.contains('disputed')
          ? null
          : await content(last.after, flags);
      final name = _relative(path);
      final kind = flags.contains('missing')
          ? 'unknown'
          : from != null
          ? 'rename'
          : first.before == null
          ? 'create'
          : last.after == null
          ? 'delete'
          : chain.any((e) => e.after == null)
          ? 'recreate'
          : 'edit';
      files.add(
        FrozenFile._(
          name,
          List.unmodifiable(chain.map((e) => e.source)),
          old,
          now,
          first.before?.mode,
          last.after?.mode,
          List.unmodifiable(flags),
          kind,
          from == null ? null : _relative(from),
        ),
      );
      if (!flags.contains('unknownAfter')) {
        versions[path] = (name: name, blob: last.after);
      }
      if (from != null) versions[from] = (name: _relative(from), blob: null);
    }
    if (!selected.any(wanted.contains) || chains.isEmpty) {
      warnings.add('noEvidence');
    } else if (files.isEmpty && !warnings.contains('excluded')) {
      warnings.add('noNetChange');
    }
    final commands = _commands.values.where(
      (c) => selected.contains(c.source.turn),
    );
    return FrozenChanges._(
      _owner.root,
      _owner.session,
      '${DateTime.now().microsecondsSinceEpoch}-$_serial',
      List.unmodifiable(turns),
      List.unmodifiable(files),
      List.unmodifiable(warnings),
      List.unmodifiable(commands),
      versions,
      _store,
      this,
      _serial,
      paths != null,
    );
  }
}
