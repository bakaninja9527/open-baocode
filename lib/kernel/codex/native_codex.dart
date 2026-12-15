import '../claude_code/claude_code_transport.dart';
import 'native_codex_stub.dart'
    if (dart.library.io) 'native_codex_io.dart'
    as platform;

Future<ClaudeCodeTransport> startNativeCodex(ClaudeLaunch launch) =>
    platform.startNativeCodex(launch);
