import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../platform/app_paths.dart';

/// A private installation has a fixed layout. Never search the project,
/// preferences or PATH for any part of it, including in compatibility mode.
class OmpBundle {
  const OmpBundle(this.directory);
  final String directory;
  static const bunVersion = '1.4.5';
  static const requiredInBuild = bool.fromEnvironment(
    'OPEN_BAOCODE_BUNDLED_OMP',
  );
  static const _entry = 'node_modules/@oh-my-pi/pi-coding-agent/dist/cli.js';

  static String get target => switch (Abi.current()) {
    Abi.macosArm64 => 'darwin-arm64',
    Abi.macosX64 => 'darwin-x64',
    Abi.windowsArm64 => 'win32-arm64',
    Abi.windowsX64 => 'win32-x64',
    Abi.linuxArm64 => 'linux-arm64',
    Abi.linuxX64 => 'linux-x64',
    _ => 'unsupported',
  };

  static OmpBundle forHost(String executable) {
    final dir = p.dirname(executable);
    return OmpBundle(
      Platform.isMacOS
          ? p.join(p.dirname(dir), 'Resources', 'omp')
          : p.join(dir, 'omp'),
    );
  }

  String get entry => p.joinAll([directory, ..._entry.split('/')]);
  String get bun =>
      p.join(directory, 'bin', Platform.isWindows ? 'bun.exe' : 'bun');
  String get sdk => p.dirname(p.dirname(entry));
  String get native => p.join(
    directory,
    'node_modules',
    '@oh-my-pi',
    'pi-natives-$target',
    'pi_natives.$target.node',
  );

  static OmpBundle? fromEntry(String file) {
    if (!p.isAbsolute(file) || p.basename(file) != 'cli.js') return null;
    final parts = p.split(file);
    final depth = parts.length - _entry.split('/').length;
    if (depth < 2) return null;
    final dir = p.joinAll(parts.take(depth));
    if (p.basename(dir) != 'omp') return null;
    final bundle = OmpBundle(dir);
    return p.equals(file, bundle.entry) ? bundle : null;
  }

  OmpInstallation? resolve() {
    try {
      final file = File(p.join(directory, 'runtime.json'));
      if (file.lengthSync() > 4096) return null;
      final meta = jsonDecode(file.readAsStringSync());
      if (meta is! Map ||
          meta['format'] != 1 ||
          meta['target'] != target ||
          meta['omp'] != OmpInstallation.supported ||
          meta['bun'] != bunVersion ||
          !OmpLocator._executable(bun) ||
          !OmpInstallation._matches(sdk)) {
        return null;
      }
      for (final path in [entry, native]) {
        if (File(path).lengthSync() == 0) return null;
      }
      return OmpInstallation(bun, sdk);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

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
    return _result = forHost(
      host: Platform.resolvedExecutable,
      configured: configured,
      env: Platform.environment,
    );
  }

  static bool _executable(String file) {
    final stat = FileStat.statSync(file);
    return stat.type == FileSystemEntityType.file &&
        (Platform.isWindows || (stat.mode & 0x49) != 0);
  }

  @visibleForTesting
  static String? forHost({
    required String host,
    required String? configured,
    required Map<String, String> env,
    bool packaged = OmpBundle.requiredInBuild,
  }) {
    if (configured == null || configured.trim().isEmpty) {
      final bundled = OmpBundle.forHost(host);
      // A damaged install must not silently run a different global CLI.
      if (packaged || Directory(bundled.directory).existsSync()) {
        return bundled.resolve() == null ? null : bundled.entry;
      }
    }
    return find(
      configured: configured,
      env: env,
      windows: Platform.isWindows,
      exists: _executable,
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

  static bool _matches(String root) {
    final manifest = File(p.join(root, 'package.json'));
    if (!manifest.existsSync() ||
        manifest.lengthSync() > 512 * 1024 ||
        !File(p.join(root, 'src', 'sdk.ts')).existsSync() ||
        !File(p.join(root, 'src', 'modes', 'rpc', 'rpc-mode.ts'))
            .existsSync()) {
      return false;
    }
    return switch (jsonDecode(manifest.readAsStringSync())) {
      {
        'name': '@oh-my-pi/pi-coding-agent',
        'version': supported,
        'bin': {'omp': 'dist/cli.js'},
      } =>
        true,
      _ => false,
    };
  }

  static OmpInstallation? find(String executable, Map<String, String> env) {
    if (OmpBundle.fromEntry(executable) case final bundle?) {
      return bundle.resolve();
    }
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
        if (_matches(root)) {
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
