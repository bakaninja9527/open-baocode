import '../claude_code/claude_code_transport.dart';

Future<ClaudeCodeTransport> startNativeCodex(ClaudeLaunch launch) async =>
    throw const ClaudeUnavailable('Codex requires a local desktop project.');
