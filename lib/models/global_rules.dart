import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/app_paths.dart';
import 'model_provider.dart';

/// Only paths are persisted. Keys identify families, providers or qualified
/// models. A provider can serve several families (notably Antigravity).
class GlobalRules {
  static const key = 'models.globalRuleFiles';
  static const codex = '~/.codex/AGENTS.md';
  static const claude = '~/.claude/CLAUDE.md';
  static const personal =
      '~/.gemini/config/plugins/personal-rules/rules/AGENTS.md';
  static const legacy = '~/.gemini/GEMINI.md';
  static const maxBytes = 1024 * 1024;

  static const autoKey = 'models.detectGlobalRules';

  // Do not search projects, other users' homes or unrelated plugin folders.
  static List<String> candidates(String group, {Map<String, String>? env}) {
    if (kIsWeb) return const [];
    final vars = env ?? Platform.environment;
    final home = AppPaths.home(vars);
    if (home.isEmpty) return const [];
    String directory(List<String> keys, String fallback) {
      for (final k in keys) {
        final raw = vars[k]?.trim() ?? '';
        if (p.isAbsolute(raw)) return p.normalize(raw);
        if (raw.startsWith('~/') || raw.startsWith('~\\')) {
          return p.join(home, raw.substring(2));
        }
      }
      return p.join(home, fallback);
    }

    final cx = directory(['CODEX_HOME'], '.codex');
    final cc = directory([
      'BAOCODE_CLAUDE_DATA_PATH',
      'CLAUDE_CONFIG_DIR',
    ], '.claude');
    final ag = directory(['GEMINI_CLI_HOME'], '.gemini');
    return switch (group) {
      'OMP' => [
        p.join(
          directory(['PI_CODING_AGENT_DIR'], p.join('.omp', 'agent')),
          'AGENTS.md',
        ),
      ],
      'GPT' => [p.join(cx, 'AGENTS.override.md'), p.join(cx, 'AGENTS.md')],
      'Claude' => [p.join(cc, 'CLAUDE.md')],
      'Gemini' => [
        p.join(ag, 'config', 'plugins', 'personal-rules', 'rules', 'AGENTS.md'),
        for (final base in [ag, p.join(ag, 'config')])
          for (final f in ['AGENTS.md', 'GEMINI.md']) p.join(base, f),
      ],
      _ => const [],
    };
  }

  static String detect(String group, {Map<String, String>? env}) {
    final options = candidates(group, env: env);
    String? empty;
    for (final path in options) {
      try {
        final stat = FileStat.statSync(path);
        if (stat.type != FileSystemEntityType.file) continue;
        if (stat.size == 0) {
          empty ??= path;
          continue;
        }
        if (group == 'GPT' &&
            path.endsWith('AGENTS.override.md') &&
            stat.size <= maxBytes &&
            File(path).readAsStringSync().trim().isEmpty) {
          empty ??= path;
          continue;
        }
        return path;
      } on FileSystemException {
        continue;
      } on FormatException {
        return path;
      }
    }
    return empty ?? '';
  }

  static String automatic(String family) {
    final path = detect(family);
    if (path.isNotEmpty || kIsWeb) return path;
    final defaults = candidates(family);
    // Keep a missing file distinct from unconfigured. In particular,
    // a GPT session must not fall back to Claude user memory.
    if (defaults.isEmpty) return '';
    return family == 'GPT' ? defaults.last : defaults.first;
  }

  static String get gemini =>
      !kIsWeb && File(expand(personal)).existsSync() ? personal : legacy;

  static String expand(String path) {
    if (kIsWeb || path.isEmpty) return '';
    if (Platform.isWindows) {
      path = path.replaceAllMapped(
        RegExp(
          r'%(USERPROFILE|CODEX_HOME|CLAUDE_CONFIG_DIR|GEMINI_CLI_HOME)%',
          caseSensitive: false,
        ),
        (m) => Platform.environment[m[1]!.toUpperCase()] ?? m[0]!,
      );
    }
    if (path.startsWith('~/') || path.startsWith('~\\')) {
      final home = AppPaths.home(Platform.environment);
      if (home.isEmpty) return '';
      path = p.join(home, path.substring(2));
    }
    return p.isAbsolute(path) ? p.normalize(path) : '';
  }

  static String family(String id, ProviderProtocol? protocol) {
    final name = id.toLowerCase().split('/').last;
    if (name.startsWith('claude')) return 'Claude';
    if (name.startsWith('gemini')) return 'Gemini';
    if (name.startsWith('gpt-') ||
        name.startsWith('codex') ||
        RegExp(r'^o[1-9](?:-|$)').hasMatch(name)) {
      return 'GPT';
    }
    return switch (protocol) {
      ProviderProtocol.codex => 'GPT',
      ProviderProtocol.gemini => 'Gemini',
      null => 'Claude',
      _ => '',
    };
  }

  static String stamp(String path) {
    if (path.isEmpty) return '';
    final resolved = expand(path);
    if (resolved.isEmpty) return path;
    final info = FileStat.statSync(resolved);
    return jsonEncode([
      path,
      info.size,
      info.modified.microsecondsSinceEpoch,
      info.changed.microsecondsSinceEpoch,
    ]);
  }

  static Future<RuleSource> load(String path) async {
    if (path.isEmpty) return const RuleSource();
    final file = expand(path);
    if (file.isEmpty) return const RuleSource(problem: 'path');
    final native = candidates('Claude').any((path) => p.equals(file, path));
    try {
      final stat = await FileStat.stat(file);
      if (stat.type != FileSystemEntityType.file) {
        return RuleSource(native: native, problem: 'missing');
      }
      if (stat.size > maxBytes) {
        return RuleSource(native: native, problem: 'large');
      }
      final text = (await File(file).readAsString()).trim();
      if (text.contains('\u0000')) {
        return RuleSource(native: native, problem: 'text');
      }
      return RuleSource(
        native: native,
        text: text,
        problem: text.isEmpty ? 'empty' : null,
      );
    } on FileSystemException {
      return RuleSource(native: native, problem: 'read');
    } on FormatException {
      return RuleSource(native: native, problem: 'text');
    }
  }

  static List<String> get excludes => excludesFor(Platform.environment);

  // The desktop launched by Finder and the user's login shell can have
  // different homes and CLI config directories. Exclude the files that the
  // actual process can see, without touching the files on disk.
  static List<String> excludesFor(Map<String, String> env) {
    final home = AppPaths.home(env);
    final dirs = <String>{
      if (p.isAbsolute(home)) p.join(home, '.claude'),
      for (final path in candidates('Claude', env: env))
        if (p.isAbsolute(path)) p.dirname(path),
      for (final key in ['CLAUDE_CONFIG_DIR', 'BAOCODE_CLAUDE_DATA_PATH'])
        if (env[key] case final String dir when p.isAbsolute(dir)) dir,
    };
    return [
      for (final dir in dirs) ...[
        p.join(dir, 'CLAUDE.md').replaceAll('\\', '/'),
        p.join(dir, 'rules', '**').replaceAll('\\', '/'),
      ],
    ];
  }
}

class RuleSource {
  const RuleSource({this.text = '', this.native = false, this.problem});
  final String text;
  final bool native;
  final String? problem;

  // For the normal Claude path defer to its loader, including @imports.
  String? appendTo(String? instructions, {bool nativeLoader = true}) {
    if ((native && nativeLoader) || text.isEmpty) return instructions;
    return [
      'Global user instructions for the current model (project-specific rules take precedence):\n$text',
      if (instructions != null && instructions.isNotEmpty) instructions,
    ].join('\n\n');
  }

  String digest(String path) =>
      sha256.convert(utf8.encode(jsonEncode([path, text]))).toString();
}
