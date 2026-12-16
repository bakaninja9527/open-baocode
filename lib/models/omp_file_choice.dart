import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'omp_policy.dart';

enum OmpFileKind { skill, extension, mcp }

/// Only paths and approvals are stored. A changed program or MCP config must
/// be approved again. Skills are Markdown and continue to follow the original.
class OmpFileChoice {
  const OmpFileChoice._(this.kind, this.path, this.hash);

  final OmpFileKind kind;
  final String path;
  final String? hash;

  static Future<OmpFileChoice> inspect(
    String selected,
    OmpFileKind kind,
  ) async {
    if (!p.isAbsolute(selected) ||
        selected.replaceAll('\\', '/').startsWith('//')) {
      throw const FormatException('Choose a local file.');
    }
    final path = await File(selected).resolveSymbolicLinks();
    final file = File(path);
    if (path.replaceAll('\\', '/').startsWith('//') || !await file.exists()) {
      throw const FormatException('Choose a local file.');
    }
    if (kind == OmpFileKind.skill) {
      if (p.basename(path) != 'SKILL.md') {
        throw const FormatException('SKILL.md');
      }
      return OmpFileChoice._(kind, path, null);
    }
    if (await file.length() > 4 * 1024 * 1024) {
      throw const FormatException('File too large.');
    }
    final bytes = await file.readAsBytes();
    if (kind == OmpFileKind.mcp) {
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map || data['mcpServers'] is! Map) {
        throw const FormatException('mcpServers');
      }
    } else if (!const {
      '.ts',
      '.js',
      '.mjs',
      '.cjs',
      '.mts',
    }.contains(p.extension(path).toLowerCase())) {
      throw const FormatException('Choose an OMP tool extension.');
    }
    return OmpFileChoice._(kind, path, sha256.convert(bytes).toString());
  }

  OmpProfile apply(OmpProfile profile) => OmpProfile.read({
    ...profile.toJson(),
    if (hash != null) 'approvals': {...profile.approvals, path: hash},
    if (kind == OmpFileKind.skill) 'skills': [...profile.skills, path],
    if (kind == OmpFileKind.extension)
      'extensions': [...profile.extensions, path],
    if (kind == OmpFileKind.mcp) 'mcp': path,
  });

  static OmpProfile remove(OmpProfile profile, String path) => OmpProfile.read({
    ...profile.toJson(),
    'skills': profile.skills.where((file) => file != path).toList(),
    'extensions': profile.extensions.where((file) => file != path).toList(),
    'mcp': profile.mcp == path ? '' : profile.mcp,
    'approvals': {...profile.approvals}..remove(path),
  });
}
