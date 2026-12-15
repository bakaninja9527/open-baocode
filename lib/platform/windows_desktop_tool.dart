import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../kernel/claude_code/claude_sdk_tools.dart';
import '../kernel/kernel_types.dart';
import '../l10n/app_localizations.dart';
import '../remote/remote_location.dart';
import '../workspace/editor_launcher.dart' show openExternal;

/// A launch owned by the Windows desktop, independent of the command that
/// built an app. A normal shell command retains its timeout and cancellation.
abstract final class WindowsDesktopTool {
  static const name = 'desktop_open';

  static void start(AppLocalizations Function() words) {
    if (!Platform.isWindows) return;
    ClaudeSdkTools.register(tool(words));
  }

  static bool _local(String cwd) =>
      !RemoteLocation.isRemote(cwd) && ClaudeSdkTools.asksUser(cwd);

  static ClaudeSdkTool tool(
    AppLocalizations Function() words, {
    Future<bool> Function(String target) open = openExternal,
  }) => ClaudeSdkTool(
    name: name,
    description:
        'On Windows, open an HTTP(S) URL in the default browser or '
        'launch a built project .exe in a separate window for the user. '
        'Use after building, instead of starting the GUI in the build command. '
        'It stays open after the turn. No shell, arguments or output capture.',
    inputSchema: const {
      'type': 'object',
      'properties': {
        'target': {
          'type': 'string',
          'description': 'An HTTP(S) URL or a project .exe path, absolute or relative to the project.',
        },
      },
      'required': ['target'],
      'additionalProperties': false,
    },
    alwaysLoad: true,
    offeredIn: _local,
    asksItself: true,
    summary: (input, _) => '${input['target'] ?? ''}',
    run: (input, call) async {
      if (!_local(call.cwd) ||
          input.length != 1 ||
          input['target'] is! String) {
        throw const FormatException('Expected one local desktop target.');
      }
      final target = await resolveTarget(call.cwd, input['target'] as String);
      final l = words();
      var cancelled = false;
      unawaited(
        call.cancelled?.then((_) {
          cancelled = true;
        }),
      );
      final decision = await call.ask?.call(
        ApprovalRequest(
          id: '',
          title: l.desktopOpenTitle,
          toolName: 'mcp__${ClaudeSdkTools.server}__$name',
          reason: l.desktopOpenReason,
          preview: TextPreview(target),
        ),
      );
      if (decision != ApprovalDecision.allowOnce || cancelled) {
        throw StateError('Desktop launch was not approved or was cancelled.');
      }
      // Resolve links again after approval, including the project root.
      if (await resolveTarget(call.cwd, target) != target || cancelled) {
        throw StateError(
          'The desktop target changed or the request was cancelled.',
        );
      }
      if (!await open(target)) {
        throw StateError('Windows did not open the target.');
      }
      return 'Requested a separate desktop window. The application controls its lifetime.';
    },
  );

  static Future<String> resolveTarget(String cwd, String raw) async {
    final target = raw.trim();
    if (target.isEmpty || RegExp(r'[\x00-\x1f\x7f"]').hasMatch(raw)) {
      throw const FormatException('Invalid desktop target.');
    }
    final uri = Uri.tryParse(target);
    if (uri != null &&
        (uri.isScheme('https') || uri.isScheme('http')) &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !target.contains(r'\')) {
      return uri.toString();
    }
    // Never resolve a UNC, device, drive-relative or non-file URI via the shell.
    if (p.windows.extension(target).toLowerCase() != '.exe' ||
        target.startsWith(r'\') ||
        target.startsWith('//') ||
        target.replaceFirst(RegExp(r'^[a-zA-Z]:[\\/]'), '').contains(':')) {
      throw const FormatException(
        'Expected an HTTP(S) URL or local project .exe.',
      );
    }
    final root = await Directory(cwd).resolveSymbolicLinks();
    final file = File(p.normalize(p.join(root, target)));
    if (!p.isWithin(root, file.path) || !await file.exists()) {
      throw const FormatException(
        'Expected an existing .exe inside the project.',
      );
    }
    final path = await file.resolveSymbolicLinks();
    if (!p.isWithin(root, path) || p.extension(path).toLowerCase() != '.exe') {
      throw const FormatException(
        'The executable must resolve inside the project.',
      );
    }
    return path;
  }
}
