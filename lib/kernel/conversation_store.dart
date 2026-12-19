import 'dart:io';

import 'package:bao_shared/conversation.dart'
    show AgentPaths, SessionStore, newUuid;

import 'claude_code/claude_code_transport.dart';
import 'claude_code/claude_environment.dart';

/// Shared user-visible history for external native runtimes. Never resume a
/// provider's private state or a different runtime's tool/permission session.
Future<SessionStore> openConversationStore(
  ClaudeLaunch launch,
  Map<String, String> base,
) async {
  final paths = AgentPaths.from({
    ...base,
    ...ClaudeEnvironment.stateDirectory(base),
  });
  final id = launch.resume ?? newUuid();
  final file =
      (launch.resume != null ? paths.findSession(id) : null) ??
      paths.sessionFile(launch.cwd, id);
  return launch.resume != null && File(file).existsSync()
      ? await SessionStore.resumeAsync(
          sessionId: id,
          cwd: launch.cwd,
          file: file,
          persist: launch.persist,
        )
      : SessionStore(
          sessionId: id,
          cwd: launch.cwd,
          file: launch.persist ? file : null,
        );
}
