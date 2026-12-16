import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_shared/conversation.dart' show newUuid;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart';

/// A native transcript belongs to exactly one desktop conversation, checkout
/// and delegation. The executable, environment, model registry and approvals
/// never go in this directory. A stale checkpoint starts a new native branch.
final class OmpHistory {
  OmpHistory._(this._root, this._lock, this._binding, this._done);

  static final _owners = <String, Completer<void>>{};
  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  static String _key(String text) =>
      sha256.convert(utf8.encode(text)).toString();
  static Directory _folder(String sessionId) => Directory(
    p.join(
      DataDirectory.current.stateDir,
      'omp',
      _key(sessionId).substring(0, 32),
    ),
  );

  final Directory _root;
  final RandomAccessFile _lock;
  final String _binding;
  final Completer<void> _done;
  late final String id;
  late final Directory directory;
  String? _file;
  bool _resumed = false;
  bool _checkpointed = false;
  bool _closed = false;
  final origins = <String, Map<String, List<String>>>{};
  bool get resumed => _resumed;
  String? get resumeFile => _resumed ? p.join(directory.path, _file!) : null;

  static void _directory(Directory dir) {
    dir.createSync(recursive: true);
    if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FileSystemException(
        'Oh My Pi history directory is not local.',
      );
    }
  }

  static bool _plain(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.file;

  static Future<OmpHistory> acquire({
    required String sessionId,
    required String cwd,
    required String? leaf,
    required String? delegation,
    required bool restricted,
    required String model,
    List<String> roles = const [],
    Duration wait = const Duration(seconds: 7),
  }) async {
    final canonical = await Directory(cwd).resolveSymbolicLinks();
    final owner = _folder(sessionId);
    final busy = _owners[owner.path];
    if (busy != null) {
      await busy.future.timeout(
        wait,
        onTimeout: () =>
            throw StateError('Oh My Pi is still using this conversation.'),
      );
    }
    if (_owners.containsKey(owner.path)) {
      throw StateError('Oh My Pi is already running in this conversation.');
    }
    final done = _owners[owner.path] = Completer<void>();
    RandomAccessFile? lock;
    try {
      _directory(owner.parent);
      _directory(owner);
      final file = File(p.join(owner.path, '.lock'));
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.notFound &&
          !_plain(file.path)) {
        throw const FileSystemException('Unexpected Oh My Pi history lock.');
      }
      lock = file.openSync(mode: FileMode.append);
      lock.lockSync(FileLock.exclusive);
      final binding = _key(
        jsonEncode([
          Platform.isWindows ? canonical.toLowerCase() : canonical,
          sessionId,
          delegation,
          restricted,
          model,
          if (roles.isNotEmpty) roles,
        ]),
      );
      final history = OmpHistory._(owner, lock, binding, done);
      history._open(leaf);
      return history;
    } on Object {
      try {
        lock?.closeSync();
      } finally {
        _owners.remove(owner.path);
        done.complete();
      }
      rethrow;
    }
  }

  File get _marker => File(p.join(_root.path, 'checkpoint.json'));
  void _open(String? leaf) {
    if (leaf != null &&
        _plain(_marker.path) &&
        _marker.lengthSync() <= 2 * 1024 * 1024) {
      try {
        final row = jsonDecode(_marker.readAsStringSync());
        if (row is Map &&
            row['version'] == 1 &&
            row['binding'] == _binding &&
            row['leaf'] == leaf &&
            row['native'] is String &&
            row['file'] is String) {
          final native = row['native'] as String;
          final file = row['file'] as String;
          final folder = Directory(p.join(_root.path, native));
          if (_uuid.hasMatch(native) &&
              _validName(file, native) &&
              FileSystemEntity.typeSync(folder.path, followLinks: false) ==
                  FileSystemEntityType.directory &&
              _plain(p.join(folder.path, file)) &&
              _atCheckpoint(File(p.join(folder.path, file)), row['size'])) {
            if (row['origins'] case final Map saved) {
              for (final role in saved.entries) {
                if (role.key is! String || role.value is! Map) continue;
                final entries = <String, List<String>>{};
                for (final item in (role.value as Map).entries) {
                  final key = item.key;
                  if (key is! String ||
                      !RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) {
                    continue;
                  }
                  // A single hash was used for an entire agent in the first
                  // native protocol build. Never invent missing block receipts.
                  final values = item.value is List
                      ? item.value as List
                      : [item.value];
                  if (values.length <= 16 &&
                      values.every(
                        (v) =>
                            v is String &&
                            RegExp(r'^[0-9a-f]{128}$').hasMatch(v),
                      )) {
                    entries[key] = values.cast<String>().toList();
                  }
                }
                origins[role.key as String] = entries;
              }
            }
            id = native;
            _file = file;
            directory = folder;
            _resumed = _checkpointed = true;
            return;
          }
        }
      } on FormatException {
        // A damaged pointer must never make another native session eligible.
      } on FileSystemException {
        // Retain the visible desktop history for an explicit handoff.
      }
    }
    id = newUuid();
    directory = Directory(p.join(_root.path, id));
    _directory(directory);
  }

  // 19.6 writes a session_exit metadata row *after* session_settled.
  // Accept that trailer, never unconfirmed messages, tools or truncation.
  // Older markers without a byte position keep the legacy non-empty check.
  static bool _atCheckpoint(File transcript, Object? marker) {
    final length = transcript.lengthSync();
    if (length <= 0) return false;
    if (marker == null || marker == length) return true;
    if (marker is! int ||
        marker <= 0 ||
        marker > length ||
        length - marker > 65536) {
      return false;
    }
    final file = transcript.openSync();
    try {
      file.setPositionSync(marker);
      final bytes = file.readSync(length - marker);
      if (bytes.length != length - marker) return false;
      final tail = utf8.decode(bytes);
      if (!tail.endsWith('\n')) return false;
      final records = const LineSplitter().convert(tail);
      return records.isNotEmpty &&
          records.every((row) {
            final entry = jsonDecode(row);
            return entry is Map &&
                entry['type'] == 'custom' &&
                entry['customType'] == 'session_exit';
          });
    } finally {
      file.closeSync();
    }
  }

  bool _validName(String name, String sessionId) =>
      name.length <= 128 &&
      RegExp(r'^[a-zA-Z0-9_.-]+\.jsonl$').hasMatch(name) &&
      (name == '$sessionId.jsonl' || name.endsWith('_$sessionId.jsonl'));

  /// The process must prove which exact transcript it opened before its
  /// first user message. Never use an implicit "most recent" resume.
  void confirm(Map<String, Object?> state) {
    final path = state['sessionFile'];
    if (_closed ||
        state['sessionId'] != id ||
        path is! String ||
        !p.isAbsolute(path) ||
        !p.equals(p.dirname(path), directory.path) ||
        !_validName(p.basename(path), id) ||
        (_resumed &&
            (_file != p.basename(path) || state['messageCount'] == 0)) ||
        (!_resumed && state['messageCount'] != 0) ||
        (state['pendingMessageCount'] ?? state['queuedMessageCount'] ?? 0) !=
            0) {
      throw StateError(
        'Oh My Pi opened an unexpected conversation. No prompt was sent.',
      );
    }
    _file = p.basename(path);
  }

  /// Once a user turn can append to this transcript, its previous checkpoint
  /// is invalid, even if the desktop later rewinds to exactly the old leaf.
  /// Keep the log itself. Only the advisory pointer is retired.
  void beginTurn() {
    if (!_checkpointed || _closed) return;
    if (_plain(_marker.path)) {
      try {
        _marker.deleteSync();
      } on FileSystemException {
        throw StateError('Cannot reserve this native transcript for writing.');
      }
    }
    _checkpointed = false;
  }

  /// Only a completed turn may be restored. Never replay its tools.
  void checkpoint(String? leaf) {
    final name = _file;
    if (_closed ||
        name == null ||
        leaf == null ||
        !_plain(p.join(directory.path, name))) {
      return;
    }
    final temp = File(p.join(_root.path, '.${newUuid()}'));
    try {
      temp.createSync(exclusive: true);
      temp.writeAsStringSync(
        jsonEncode({
          'version': 1,
          'binding': _binding,
          'native': id,
          if (origins.isNotEmpty) 'origins': origins,
          'leaf': leaf,
          'file': name,
          'size': File(p.join(directory.path, name)).lengthSync(),
        }),
        flush: true,
      );
      temp.renameSync(_marker.path);
      _checkpointed = true;
    } on FileSystemException {
      // The visible transcript remains authoritative if the disk is full.
      try {
        if (temp.existsSync()) temp.deleteSync();
      } on FileSystemException {
        /* best effort */
      }
    }
  }

  void release() {
    if (_closed) return;
    _closed = true;
    try {
      _lock.closeSync();
    } finally {
      _owners.remove(_root.path);
      _done.complete();
    }
  }

  /// Called from explicit desktop conversation deletion, never an idle timer.
  static Future<void> forget(String sessionId) async {
    final dir = _folder(sessionId);
    final busy = _owners[dir.path];
    if (busy != null) await busy.future.timeout(const Duration(seconds: 8));
    if (_owners.containsKey(dir.path)) {
      throw StateError('Oh My Pi history is busy.');
    }
    for (final entry in [dir.parent, dir]) {
      if (FileSystemEntity.typeSync(entry.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
    }
    final lockPath = p.join(dir.path, '.lock');
    if (!_plain(lockPath)) return;
    final lock = File(lockPath).openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      for (final child in dir.listSync(followLinks: false)) {
        if (child.path != lockPath) child.deleteSync(recursive: true);
      }
    } finally {
      lock.closeSync();
    }
    dir.deleteSync(recursive: true);
  }
}
