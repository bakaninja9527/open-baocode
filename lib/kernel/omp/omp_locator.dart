import 'dart:convert';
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

/// Standalone binaries and other versions keep the portable RPC transport.
/// Resolve the selected CLI directly. No package manager runs at launch.
class OmpInstallation {
  const OmpInstallation(this.bun, this.root);
  final String bun;
  final String root;
  static const supported = '19.6.1';

  static OmpInstallation? find(String executable, Map<String, String> env) {
    if (!p.isAbsolute(executable) ||
        p.extension(executable).toLowerCase() == '.exe') {
      return null;
    }
    final dir = p.dirname(executable);
    try {
      final canonical = File(executable).resolveSymbolicLinksSync();
      final bins = {
        dir,
        if ((env['USERPROFILE'] ?? env['HOME']) case final String home)
          p.join(home, '.bun', 'bin'),
        if (Platform.isMacOS) ...['/opt/homebrew/bin', '/usr/local/bin'],
        for (final entry in (env['PATH'] ?? env['Path'] ?? '').split(
          Platform.isWindows ? ';' : ':',
        ))
          if (p.isAbsolute(entry)) entry,
      };
      final bun = bins
          .map((bin) => p.join(bin, Platform.isWindows ? 'bun.exe' : 'bun'))
          .where(
            (path) =>
                p.isAbsolute(path) &&
                File(path).existsSync() &&
                (Platform.isWindows ||
                    (FileStat.statSync(path).mode & 0x49) != 0),
          )
          .firstOrNull;
      if (bun == null) return null;
      final resolved = p.dirname(p.dirname(canonical));
      final targets = {
        if (p.basename(resolved) == 'pi-coding-agent' &&
            p.basename(p.dirname(resolved)) == '@oh-my-pi')
          resolved,
        if (p.basename(executable).toLowerCase() == 'omp.cmd' ||
            (p.basename(executable) == 'omp' && p.basename(dir) == 'bin'))
          for (final modules in [
            if (p.basename(dir) == '.bin') p.dirname(dir),
            p.join(dir, 'node_modules'),
            if (p.basename(dir) == 'bin')
              p.join(p.dirname(dir), 'node_modules'),
          ])
            p.join(modules, '@oh-my-pi', 'pi-coding-agent'),
      };
      for (final root in targets) {
        final manifest = File(p.join(root, 'package.json'));
        if (!manifest.existsSync() ||
            manifest.lengthSync() > 512 * 1024 ||
            !File(p.join(root, 'src', 'sdk.ts')).existsSync() ||
            !File(p.join(root, 'src', 'modes', 'rpc', 'rpc-mode.ts'))
                .existsSync()) {
          continue;
        }
        if (jsonDecode(manifest.readAsStringSync()) case {
          'name': '@oh-my-pi/pi-coding-agent',
          'version': supported,
          'bin': {'omp': 'dist/cli.js'},
        }) {
          return OmpInstallation(
            bun,
            Directory(root).resolveSymbolicLinksSync(),
          );
        }
      }
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
    return null;
  }
}
