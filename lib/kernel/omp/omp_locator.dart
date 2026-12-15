import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../platform/app_paths.dart';

/// Locate a native executable. Windows package shims are resolved to Bun
/// and a fixed entry point at start, never invoked through cmd.exe.
abstract final class OmpLocator {
  static DateTime? _checked;
  static String? _configured;
  static String? _result;

  static String? locate(String? configured) {
    final now = DateTime.now();
    if (_configured == configured &&
        _checked != null &&
        now.difference(_checked!) < const Duration(seconds: 10)) {
      return _result;
    }
    _checked = now;
    _configured = configured;
    return _result = find(
      configured: configured,
      env: Platform.environment,
      windows: Platform.isWindows,
      exists: (file) {
        final stat = FileStat.statSync(file);
        return stat.type == FileSystemEntityType.file &&
            (Platform.isWindows || (stat.mode & 0x49) != 0);
      },
    );
  }

  @visibleForTesting
  static String? find({
    String? configured,
    required Map<String, String> env,
    required bool windows,
    required bool Function(String) exists,
  }) {
    final ctx = p.Context(style: windows ? p.Style.windows : p.Style.posix);
    final home = windows ? env['USERPROFILE'] ?? '' : AppPaths.home(env);
    final path = configured?.trim() ?? '';
    bool valid(String file) =>
        ctx.isAbsolute(file) &&
        (!windows ||
            const {
              '.exe',
              '.cmd',
            }.contains(ctx.extension(file).toLowerCase())) &&
        exists(file);
    if (path.isNotEmpty) {
      final full = path.startsWith('~/') || path.startsWith('~\\')
          ? ctx.join(home, path.substring(2))
          : path;
      return valid(full) ? full : null;
    }
    final dirs = {
      for (final part in (env['PATH'] ?? env['Path'] ?? '').split(
        windows ? ';' : ':',
      ))
        part.trim().replaceAll('"', ''),
      if (home.isNotEmpty) ...[
        ctx.join(home, '.bun', 'bin'),
        ctx.join(home, '.local', 'bin'),
        ctx.join(home, '.omp', 'bin'),
      ],
      if (windows && env['APPDATA'] != null) ctx.join(env['APPDATA']!, 'npm'),
      if (!windows) ...['/opt/homebrew/bin', '/usr/local/bin'],
    };
    for (final d in dirs) {
      for (final name in windows ? ['omp.exe', 'omp.cmd'] : ['omp']) {
        final f = ctx.join(d, name);
        if (valid(f)) return f;
      }
    }
    return null;
  }
}
