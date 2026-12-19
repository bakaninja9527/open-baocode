import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../platform/app_paths.dart';

/// Resolve an absolute executable, never a command assembled from a model's
/// text. macOS GUI applications often inherit a minimal PATH.
abstract final class CodexLocator {
  static DateTime? _checked;
  static String? _result;
  static String? _configured;

  static String? locate(String? configured) {
    final now = DateTime.now();
    if (_configured == configured &&
        _checked != null &&
        now.difference(_checked!) < const Duration(seconds: 20)) {
      return _result;
    }
    _configured = configured;
    _checked = now;
    return _result = find(
      configured: configured,
      env: Platform.environment,
      windows: Platform.isWindows,
      exists: (file) {
        try {
          final stat = FileStat.statSync(file);
          return stat.type == FileSystemEntityType.file &&
              (Platform.isWindows || (stat.mode & 0x49) != 0);
        } on FileSystemException {
          return false;
        }
      },
    );
  }

  @visibleForTesting
  static String? find({
    String? configured,
    required Map<String, String> env,
    required bool windows,
    required bool Function(String file) exists,
  }) {
    final ctx = p.Context(style: windows ? p.Style.windows : p.Style.posix);
    final home = windows ? env['USERPROFILE'] ?? '' : AppPaths.home(env);
    final path = configured?.trim() ?? '';
    if (path.isNotEmpty) {
      final resolved = path.startsWith('~/') || path.startsWith('~\\')
          ? ctx.join(home, path.substring(2))
          : path;
      return ctx.isAbsolute(resolved) && exists(resolved) ? resolved : null;
    }
    final dirs = {
      for (final d in (env['PATH'] ?? env['Path'] ?? '').split(
        windows ? ';' : ':',
      ))
        d.trim().replaceAll('"', ''),
      if (home.isNotEmpty) ctx.join(home, '.local', 'bin'),
      if (home.isNotEmpty) ctx.join(home, '.cargo', 'bin'),
      if (windows && env['APPDATA'] != null) ctx.join(env['APPDATA']!, 'npm'),
      if (!windows) ...[
        '/opt/homebrew/bin',
        '/usr/local/bin',
        '/Applications/Codex.app/Contents/Resources',
      ],
    };
    for (final dir in dirs) {
      if (!ctx.isAbsolute(dir)) continue;
      for (final name in windows ? ['codex.exe', 'codex.cmd'] : ['codex']) {
        final file = ctx.join(dir, name);
        if (exists(file)) return file;
      }
    }
    return null;
  }
}
