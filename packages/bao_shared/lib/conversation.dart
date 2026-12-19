/// Conversation state and bounded, visible history for all local agents.
library;

export 'config/paths.dart' show AgentPaths;
export 'conversation/handoff.dart';
export 'engine/session_store.dart' show SessionStore, agentVersion;
export 'util/ids.dart' show newUuid;
