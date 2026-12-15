part of 'model_providers.dart';

/// The engine and the source of its global instructions are decisions about
/// a logical model. Neither depends on cost, health, trust, pin or last hit.
/// The request router uses the resolved engine to filter physical channels.
class ModelPlan {
  const ModelPlan({
    required this.key,
    required this.name,
    required this.options,
    required this.choice,
    required this.engine,
    required this.rulesChoice,
    required this.profile,
    required this.codexMissing,
    this.ompUnavailable = false,
  });

  final String key;
  final String name;
  final List<ModelEngine> options;
  final ModelEngine choice;
  final ModelEngine engine;
  final String rulesChoice;
  final String profile;
  final bool codexMissing;
  final bool ompUnavailable;
}

extension ModelPlanning on ModelProviders {
  static const choicesKey = 'models.modelDefaults';

  Map<String, Map<String, String>> get modelChoices =>
      switch (_read(choicesKey)) {
        final Map entries => {
          for (final entry in entries.entries)
            if (entry.key is String && entry.value is Map)
              entry.key as String: {
                for (final pair in (entry.value as Map).entries)
                  if (pair.key is String && pair.value is String)
                    pair.key as String: pair.value as String,
              },
        },
        _ => {},
      };

  /// Older hand-picked values stay intact. An explicit Auto or Follow in
  /// the new editor supersedes those entries without deleting a provider's
  /// defaults for other models, or the settings of a group later split up.
  Future<void> setModelChoice(
    String key, {
    ModelEngine? engine,
    String? rules,
  }) {
    final choices = modelChoices;
    final entry = choices[key] ?? <String, String>{};
    if (engine != null) entry['engine'] = engine.name;
    if (rules != null) {
      final value = rules.trim();
      if (!SelectsEngine.profiles.contains(value) &&
          GlobalRules.expand(value).isEmpty) {
        throw ArgumentError('Choose a profile or an absolute rule file path.');
      }
      entry['rules'] = value;
    }
    if (entry.isNotEmpty) choices[key] = entry;
    return _write(choicesKey, choices);
  }

  /// Engine file keys retain the existing GPT, Claude and Gemini paths.
  String profilePath(String profile) {
    if (profile == 'none') return '';
    if (!SelectsEngine.profiles.contains(profile)) return profile;
    final path = globalRules[profile];
    if (path != null) return path;
    if (!autoRules) return '';
    return GlobalRules.automatic(profile == 'builtin' ? 'Claude' : profile);
  }

  /// A single resolver serves the model list, main conversation, forks
  /// and delegated tasks. Old per-model choices precede old per-provider
  /// choices. A group's stable ID breaks conflicting legacy ties.
  ModelPlan planFor(
    String? ref, {
    ModelEngine engine = ModelEngine.auto,
    String rules = 'auto',
    String? logicalModel,
    bool local = true,
  }) {
    final fallback = ClaudeCore.current();
    final installed = local && codexExecutable != null;
    final cacheKey = (
      ref,
      logicalModel,
      engine,
      rules,
      local,
      fallback,
      installed,
    );
    if (_plans[cacheKey] case final cached?) return cached;
    final channel = channels.members[ref];
    final source = resolve(ref);
    final builtin = parseModelRef(ref) == null;
    // The CLI exposes 1M context as a variant, not a second model.
    final key =
        logicalModel ??
        channel?.group ??
        (builtin
            ? modelRef(
                'builtin',
                (ref ?? 'default').replaceFirst(
                  RegExp(r'\[1m\]$', caseSensitive: false),
                  '',
                ),
              )
            : ref!);
    final group = channels.groups[key];
    final paths = globalRules;
    final savedEngines = engines;
    final selected = modelChoices;
    final aliases = [
      if (group != null)
        for (final c in group) c.ref
      else if (source != null)
        modelRef(source.$1.id, source.$2.id),
    ]..sort();
    final upstreams = {
      for (final member in aliases)
        if (parseModelRef(member) case final id?)
          ChannelRule.providerKey(id.provider),
    }.toList()..sort();
    final targets = <String>{
      key,
      ...aliases,
      ...upstreams,
      if (source == null && group == null) ...[
        if (builtin) modelRef('builtin', ref ?? 'default'),
        if (builtin) 'provider:builtin',
      ],
    };
    final protocols = {
      if (group != null)
        for (final c in group) c.protocol
      else if (source != null)
        source.$1.protocolOf(source.$2),
    };
    final agy = protocols.contains(ProviderProtocol.agy);
    final supportsCodex =
        local &&
        (protocols.contains(ProviderProtocol.codex) ||
            protocols.contains(ProviderProtocol.openaiResponses));
    final claude = group != null
        ? group.any((c) => !builtinCoreOnly(c.provider))
        : source == null || !builtinCoreOnly(source.$1);
    final options = [
      ModelEngine.auto,
      if (agy)
        ModelEngine.agy
      else ...[
        if (source != null || group != null) ModelEngine.builtin,
        if (claude) ModelEngine.claude,
        if (supportsCodex) ModelEngine.codex,
        if (local && protocols.any(ProviderProtocol.forModels.contains))
          ModelEngine.omp,
      ],
    ];
    final name =
        channel?.label ??
        group?.firstOrNull?.label ??
        (source == null ? ref ?? 'Claude Code' : source.$1.labelOf(source.$2));
    final stored = [
      for (final id in targets)
        ?(ModelEngine.parse(selected[id]?['engine']) ?? savedEngines[id]),
    ].firstOrNull;
    final choice = options.contains(stored) ? stored! : ModelEngine.auto;
    final explicit = engine != ModelEngine.auto && options.contains(engine)
        ? engine
        : choice;
    final preferCodex =
        supportsCodex &&
        autoEngine &&
        (protocols.contains(ProviderProtocol.codex) ||
            GlobalRules.family(name, ProviderProtocol.openaiResponses) ==
                'GPT' ||
            aliases.any(
              (id) =>
                  GlobalRules.family(id, ProviderProtocol.openaiResponses) ==
                  'GPT',
            ));
    final missing =
        (explicit == ModelEngine.codex ||
            (explicit == ModelEngine.auto && preferCodex)) &&
        !installed;
    final actual = agy
        ? ModelEngine.agy
        : explicit != ModelEngine.auto
        ? explicit
        : preferCodex && !missing
        ? ModelEngine.codex
        : claude &&
              (fallback == ClaudeCore.cli ||
                  !options.contains(ModelEngine.builtin))
        ? ModelEngine.claude
        : ModelEngine.builtin;
    final configured =
        [for (final id in targets) ?(selected[id]?['rules'] ?? paths[id])]
            .firstOrNull ??
        'auto';
    final requested = rules == 'auto' ? configured : rules;
    return _plans[cacheKey] = ModelPlan(
      key: key,
      name: name,
      options: List.unmodifiable(options),
      choice: choice,
      engine: actual,
      rulesChoice: configured,
      profile: requested == 'auto' ? actual.profile : requested,
      codexMissing: missing,
      ompUnavailable:
          local &&
          engine == ModelEngine.auto &&
          stored == ModelEngine.omp &&
          !options.contains(ModelEngine.omp),
    );
  }

  bool compatibleChannel(ModelEngine engine, ModelChannel channel) =>
      switch (engine) {
        ModelEngine.codex => channel.responses,
        ModelEngine.omp =>
          ProviderProtocol.forModels.contains(channel.protocol) &&
              !channel.provider.protocol.usesAccounts,
        ModelEngine.claude => !builtinCoreOnly(channel.provider),
        ModelEngine.agy => false,
        ModelEngine.builtin || ModelEngine.auto => true,
      };
}
