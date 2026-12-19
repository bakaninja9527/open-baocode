import 'channel_routing.dart';

/// Engines that can run a conversation locally. Protocols describe the
/// upstream connection, not the agent that owns the tool loop.
enum ModelEngine {
  auto('Auto'),
  builtin('Open-BaoCode'),
  claude('Claude Code'),
  codex('Codex'),
  omp('Oh My Pi'),
  agy('Antigravity');

  const ModelEngine(this.label);
  final String label;

  String get profile => switch (this) {
    codex => 'GPT',
    omp => 'OMP',
    claude => 'Claude',
    agy => 'Gemini',
    builtin => 'builtin',
    auto => 'auto',
  };

  static ModelEngine? parse(String? value) =>
      values.where((engine) => engine.name == value).firstOrNull;
}

/// A per-conversation choice, independent of the defaults for new chats.
/// Only named profiles can be supplied through collaboration tools.
abstract interface class SelectsEngine {
  static const engineKey = 'conversationEngine';
  static const rulesKey = 'conversationRules';
  static const profiles = [
    'auto',
    'GPT',
    'Claude',
    'Gemini',
    'OMP',
    'builtin',
    'none',
  ];

  SelectsChannels get channels;
  ModelEngine get engineChoice;
  ModelEngine get effectiveEngine;
  String get rulesChoice;
  List<ModelEngine> get availableEngines;
  List<ModelEngine> enginesFor(String? model);
  bool get canSelectEngine;
  bool get codexUnavailable;

  /// Validate both values before applying either. Never interrupt a turn.
  void selectEngine({ModelEngine? engine, String? rules});
}

extension SavedEngineChoice on SelectsEngine {
  Map<String, String> get savedChoices => {
    if (engineChoice != ModelEngine.auto)
      SelectsEngine.engineKey: engineChoice.name,
    if (rulesChoice != 'auto') SelectsEngine.rulesKey: rulesChoice,
  };
}
