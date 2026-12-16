import 'dart:async';

import 'package:flutter/foundation.dart';

import '../kernel/claude_code/claude_core_setting.dart';
import '../settings/user_settings.dart';
import 'channel_routing.dart';
import 'engine_route.dart';
import 'global_rules.dart';
import 'model_provider.dart';
import 'omp_policy.dart';
import 'secret_store.dart';

part 'model_plan.dart';

/// The upstreams Settings → Models keeps, read from settings.json and
/// written back to it; their keys in the keychain ([SecretStore]).
///
/// Also what the app learned of them while it ran (a failed connection),
/// which the picker marks; not kept.
class ModelProviders extends ChangeNotifier {
  ModelProviders({
    required this._read,
    required this._write,
    Listenable? changes,
    this._secrets,
  }) : _changes = changes {
    changes?.addListener(_changed);
  }

  /// Kept in [settings].
  factory ModelProviders.settings(
    UserSettings settings, {
    SecretStore? secrets,
  }) => ModelProviders(
    read: (key) => settings[key],
    write: settings.update,
    changes: settings,
    secrets: secrets,
  );

  /// Kept in memory, e.g. under test.
  factory ModelProviders.memory({
    List<ModelProvider> providers = const [],
    SecretStore? secrets,
  }) {
    final values = <String, Object?>{
      providersKey: [for (final provider in providers) provider.toJson()],
    };
    late final ModelProviders store;
    store = ModelProviders(
      read: (key) => values[key],
      write: (key, value) async {
        if (value == null) {
          values.remove(key);
        } else {
          values[key] = value;
        }
        store._changed();
      },
      secrets: secrets ?? MemorySecretStore(),
    );
    return store;
  }

  /// The app's; main() points it at settings.json.
  static ModelProviders current = ModelProviders.memory();

  // A conversation asks for the same plan repeatedly as tokens arrive.
  // Cache the decisions only, never a rule file's contents or a scope.
  final _plans =
      <
        (String?, String?, ModelEngine, String, bool, ClaudeCore, bool),
        ModelPlan
      >{};
  ChannelCatalog? _channelCache;
  ChannelCatalog get channels =>
      _channelCache ??= ChannelCatalog(providers, _read(ChannelCatalog.key));

  Future<void> setChannelRule(String key, ChannelRule rule) async {
    final next = ChannelCatalog(providers, _read(ChannelCatalog.key));
    if (rule.toJson().isEmpty) {
      next.rules.remove(key);
    } else {
      next.rules[key] = rule;
    }
    await _write(ChannelCatalog.key, next.enabled ? next.toJson() : null);
  }

  Future<void> setGroupAutomatically(bool enabled) async {
    final next = ChannelCatalog(providers, _read(ChannelCatalog.key))
      ..automatic = enabled;
    await _write(ChannelCatalog.key, next.enabled ? next.toJson() : null);
  }

  Set<String> get privateProjects =>
      switch (_read(ChannelCatalog.projectsKey)) {
        final List paths =>
          paths
              .whereType<String>()
              .map(ChannelCatalog.normalize)
              .where((path) => path.isNotEmpty)
              .toSet(),
        _ => {},
      };

  bool projectRestricted(String path) {
    final projects = privateProjects;
    if (projects.isEmpty) return false;
    if (projects.any((root) => ChannelCatalog.covers(root, path))) return true;
    final target = ChannelCatalog.projectDirectory(path);
    return projects.any(
      (root) =>
          ChannelCatalog.covers(ChannelCatalog.projectDirectory(root), target),
    );
  }

  bool managesProject(String path) {
    final projects = privateProjects;
    if (projects.isEmpty) return false;
    final target = ChannelCatalog.projectDirectory(path);
    return projects.any(
      (root) =>
          root == ChannelCatalog.normalize(path) ||
          ChannelCatalog.projectDirectory(root) == target,
    );
  }

  Future<void> setProjectRestricted(String path, bool value) async {
    final normalized = ChannelCatalog.projectDirectory(path);
    if (normalized.isEmpty) throw ArgumentError('Missing project path');
    final paths = privateProjects;
    if (value) {
      paths.add(normalized);
    } else {
      paths.removeWhere(
        (root) =>
            root == ChannelCatalog.normalize(path) ||
            ChannelCatalog.projectDirectory(root) == normalized,
      );
    }
    await _write(
      ChannelCatalog.projectsKey,
      paths.isEmpty ? null : paths.toList(),
    );
  }

  static const ompProfileKey = 'models.ompProfile';
  OmpProfile get ompProfile => OmpProfile.read(_read(ompProfileKey));
  Future<void> setOmpProfile(OmpProfile profile) =>
      _write(ompProfileKey, profile.toJson());

  static const ompPathKey = 'models.ompExecutable';
  static String? Function(String? configured) findOmp = (_) => null;
  String? get ompPath => switch (_read(ompPathKey)) {
    final String value when value.trim().isNotEmpty => value.trim(),
    _ => null,
  };
  String? get ompExecutable => findOmp(ompPath);
  Future<void> setOmpPath(String path) =>
      _write(ompPathKey, path.trim().isEmpty ? null : path.trim());

  static const enginesKey = 'models.engines';
  static const codexPathKey = 'models.codexExecutable';
  static const autoEngineKey = 'models.autoEngine';
  static String? Function(String? configured) findCodex = (_) => null;

  bool get autoEngine => _read(autoEngineKey) != false;
  Future<void> setAutoEngine(bool value) => _write(autoEngineKey, value);
  String? get codexPath => switch (_read(codexPathKey)) {
    final String value when value.trim().isNotEmpty => value.trim(),
    _ => null,
  };
  String? get codexExecutable => findCodex(codexPath);
  Future<void> setCodexPath(String path) =>
      _write(codexPathKey, path.trim().isEmpty ? null : path.trim());

  Map<String, ModelEngine> get engines => switch (_read(enginesKey)) {
    final Map settings => {
      for (final entry in settings.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: ?ModelEngine.parse(entry.value as String),
    },
    _ => const {},
  };

  Future<void> setEngine(String key, ModelEngine engine) {
    final updated = {...engines};
    if (engine == ModelEngine.auto) {
      updated.remove(key);
    } else {
      updated[key] = engine;
    }
    return _write(
      enginesKey,
      updated.isEmpty
          ? null
          : updated.map((k, value) => MapEntry(k, value.name)),
    );
  }

  bool get autoRules => _read(GlobalRules.autoKey) != false;
  Future<void> setAutoRules(bool value) => _write(GlobalRules.autoKey, value);
  Map<String, String> get globalRules => switch (_read(GlobalRules.key)) {
    final Map map => {
      for (final e in map.entries)
        if (e.key is String &&
            e.value is String &&
            (e.value as String).trim().isNotEmpty)
          e.key as String: (e.value as String).trim(),
    },
    _ => {},
  };

  Future<void> setGlobalRule(String target, String path) async {
    final updated = globalRules;
    if (path.trim().isEmpty) {
      updated.remove(target);
    } else {
      updated[target] = path.trim();
    }
    await _write(GlobalRules.key, updated.isEmpty ? null : updated);
  }

  static const providersKey = 'models.providers';
  static const providersOrderedKey = 'models.providers.ordered';
  static const builtinHiddenKey = 'models.builtin.hidden';
  static const defaultKey = 'models.default';
  static const auxiliaryKey = 'models.auxiliary';
  static const actionsKey = 'models.actions';
  static const imageKey = 'models.image';

  /// [actionsModel]'s value for the auxiliary model, whatever it is.
  static const followAuxiliary = 'auxiliary';

  final Object? Function(String key) _read;
  final Future<void> Function(String key, Object? value) _write;
  final Listenable? _changes;
  final SecretStore? _secrets;

  SecretStore get secrets => _secrets ?? SecretStore.instance;

  List<ModelProvider>? _cache;
  bool? _orderedOverride;

  void _changed() {
    _plans.clear();
    _channelCache = null;
    _cache = null;
    notifyListeners();
  }

  /// All of them, in the order they were added (or kept by [reorder]).
  List<ModelProvider> get providers => _cache ??= [
    for (final json in switch (_read(providersKey)) {
      final List list => list,
      _ => const [],
    })
      ?ModelProvider.fromJson(json),
  ];

  /// Whether the user has ordered [providers] themselves: Settings → Models
  /// keeps the order across restarts.
  bool get providersOrdered =>
      _orderedOverride ?? (_read(providersOrderedKey) == true);

  /// Those offered in the picker.
  List<ModelProvider> get enabled => [
    for (final provider in providers)
      if (provider.enabled && provider.enabledModels.isNotEmpty) provider,
  ];

  ModelProvider? provider(String? id) =>
      providers.where((provider) => provider.id == id).firstOrNull;

  /// Whether [ref] is a model of an Antigravity CLI upstream.
  bool _onAgy(String? ref) =>
      provider(parseModelRef(ref)?.provider)?.protocol == ProviderProtocol.agy;

  /// Qualified names the CLI can use through the local model proxy.
  /// Antigravity is only supported by BaoCode's own core; the Antigravity
  /// CLI is no API, not through the proxy at all.
  List<String> get proxyModelRefs => [
    for (final provider in enabled)
      if (provider.protocol != ProviderProtocol.antigravity &&
          provider.protocol != ProviderProtocol.agy)
        for (final model in provider.enabledModels)
          if (provider.connected || provider.endpointOf(model) != null)
            modelRef(provider.id, model.id),
  ];

  /// Old settings are readable, but a retired selection (including a
  /// role override) must never fall through to a different paid upstream.
  bool retiredSelection(String? ref) {
    final id = parseModelRef(ref);
    if (id == null) return false;
    final source = provider(id.provider);
    return source != null &&
        (source.protocol.retired ||
            source.model(id.model)?.protocol?.retired == true);
  }

  bool hasRetiredRole(ModelProvider source) {
    for (final key in ProviderRoles.keys) {
      final model = source.roles[key];
      if (model == null) continue;
      if (retiredSelection(model) ||
          source.model(model)?.protocol?.retired == true) {
        return true;
      }
    }
    return false;
  }

  bool builtinCoreOnly(ModelProvider provider) => provider.protocol.retired;

  /// The provider and model [ref] (a [modelRef]) picks, if both are there;
  /// the provider's main model when the one picked is gone, or is an image
  /// model (not one to converse with).
  (ModelProvider, ProviderModel)? resolve(String? ref) {
    final parsed = parseModelRef(ref);
    if (parsed == null) return null;
    final provider = this.provider(parsed.provider);
    if (provider == null) return null;
    ProviderModel? chat(String id) => switch (provider.model(id)) {
      final model? when !model.kind.generatesImages => model,
      _ => null,
    };
    final model =
        chat(parsed.model) ??
        switch (provider.roles.main) {
          final main? => chat(main),
          null => null,
        };
    if (model == null) return null;
    return (provider, model);
  }

  /// Whether Claude Code as set up on this machine is left out of the
  /// picker.
  bool get builtinHidden => _read(builtinHiddenKey) == true;

  /// The CLI can also use its own local configuration and account.
  bool get builtinAvailable => ClaudeCore.current() == ClaudeCore.cli;

  /// Whether Claude Code as set up on this machine is in the picker.
  bool get builtinOffered => builtinAvailable && !builtinHidden;

  /// The model a session on BaoCode's own core starts on when the one
  /// picked is no upstream's: the first of the first upstream turned on;
  /// null without one.
  String? get firstModel => switch (enabled.firstOrNull) {
    final provider? => modelRef(provider.id, provider.enabledModels.first.id),
    null => null,
  };

  /// The model new sessions start with (a [modelRef], or a model of the
  /// built-in provider while it is [builtinAvailable]); null for the last
  /// one picked.
  String? get defaultModel => switch (_read(defaultKey)) {
    final String model
        when model.isNotEmpty &&
            (builtinAvailable || parseModelRef(model) != null) =>
      model,
    _ => null,
  };

  /// The auxiliary model, as kept: what the app's own small jobs ask
  /// (agents' titles, commit messages). A [modelRef], or
  /// [builtinProviderId] for Claude Code's own Haiku; null for automatic.
  String? get auxiliaryModel => switch (_read(auxiliaryKey)) {
    final String model when model.isNotEmpty => model,
    _ => null,
  };

  /// What a small job is asked of: the auxiliary model, as it is
  /// ([exact]); automatic, [model] (the session's, or new sessions'
  /// default), by its provider's Haiku tier. A null model is Claude
  /// Code's own Haiku; picked while it is not [builtinAvailable], it is
  /// automatic. The Antigravity CLI's models are not asked (it is no API):
  /// automatic on one is Claude Code's own.
  ({String? model, bool exact}) auxiliary(String? model) =>
      switch (auxiliaryModel) {
        builtinProviderId when builtinAvailable => (model: null, exact: true),
        null || builtinProviderId => (
          model: _onAgy(model) ? null : model,
          exact: false,
        ),
        final String picked => (model: picked, exact: true),
      };

  Future<void> setAuxiliaryModel(String? model) => _write(auxiliaryKey, model);

  /// The model the AI actions a user asks for ask (a stash said clearly,
  /// polished, searched by meaning), picked beside them and shared: a
  /// [modelRef], [builtinProviderId] for Claude Code's own Haiku, or
  /// [followAuxiliary]; null while none is picked (they ask first).
  String? get actionsModel => switch (_read(actionsKey)) {
    final String model when model.isNotEmpty => model,
    _ => null,
  };

  /// What an AI action is asked of ([actionsModel], as [auxiliary] gives
  /// one); the auxiliary model while none is picked (or Claude Code's own
  /// Haiku is, while it is not [builtinAvailable]).
  ({String? model, bool exact}) get actions => switch (actionsModel) {
    builtinProviderId when builtinAvailable => (model: null, exact: true),
    null || followAuxiliary || builtinProviderId => auxiliary(null),
    final String picked => (model: picked, exact: true),
  };

  Future<void> setActionsModel(String? model) => _write(actionsKey, model);

  /// The image model the agents make pictures with unless they name
  /// another (a [modelRef]); null for the first turned on.
  String? get imageModel => switch (_read(imageKey)) {
    final String model when model.isNotEmpty => model,
    _ => null,
  };

  Future<void> setImageModel(String? model) => _write(imageKey, model);

  /// The image models the agents make pictures with: those turned on of the
  /// upstreams turned on, [imageModel] first, the others in order.
  List<({ModelProvider provider, ProviderModel model})> get imageModels {
    final all = [
      for (final provider in providers)
        if (provider.enabled && provider.connected)
          for (final model in provider.imageModels)
            (provider: provider, model: model),
    ];
    final picked = imageModel;
    final index = all.indexWhere(
      (entry) => modelRef(entry.provider.id, entry.model.id) == picked,
    );
    if (index <= 0) return all;
    return [all[index], ...all.take(index), ...all.skip(index + 1)];
  }

  /// Explicit migration opens an existing native channel or an empty one.
  /// No legacy credentials, model IDs or billing defaults are copied.
  Future<String> openAgyChannel() async {
    final existing = providers
        .where((p) => p.protocol == ProviderProtocol.agy)
        .firstOrNull;
    if (existing != null) return existing.id;
    final id = newId('Antigravity ACP');
    await save(
      ModelProvider(
        id: id,
        name: 'Antigravity ACP',
        protocol: ProviderProtocol.agy,
      ),
    );
    return id;
  }

  /// Adds [provider], or replaces the one of its id.
  Future<void> save(ModelProvider provider) async {
    final list = [...providers];
    final index = list.indexWhere((p) => p.id == provider.id);
    if (index < 0) {
      list.add(provider);
    } else {
      list[index] = provider;
    }
    await _writeProviders(list);
  }

  /// Puts [providers] in [ids]'s order (any omitted stay after, in theirs),
  /// and marks the list as ordered by the user ([providersOrdered]).
  Future<void> reorder(List<String> ids) async {
    final current = providers;
    if (current.length < 2) return;
    final byId = {for (final provider in current) provider.id: provider};
    final seen = <String>{};
    final ordered = [
      for (final id in ids)
        if (byId[id] case final provider? when seen.add(id)) provider,
      for (final provider in current)
        if (seen.add(provider.id)) provider,
    ];
    final unchanged =
        providersOrdered &&
        ordered.length == current.length &&
        Iterable<int>.generate(current.length)
            .every((i) => ordered[i].id == current[i].id);
    if (unchanged) return;
    _plans.clear();
    _channelCache = null;
    _cache = ordered;
    _orderedOverride = true;
    notifyListeners();
    try {
      await _write(providersKey, [
        for (final provider in ordered) provider.toJson(),
      ]);
      if (_read(providersOrderedKey) != true) {
        await _write(providersOrderedKey, true);
      }
    } finally {
      _orderedOverride = null;
    }
  }

  /// Adds a copy of provider [id] named [name], its key with it; not its
  /// accounts, signed in to anew, nor the app it follows: the copy is the
  /// user's own. Its id; null without [id].
  Future<String?> duplicate(String id, String name) async {
    final source = provider(id);
    if (source == null) return null;
    final copy = newId(name);
    final json = {...source.toJson(), 'id': copy, 'name': name}
      ..remove('accounts')
      ..remove('follows');
    await save(ModelProvider.fromJson(json)!);
    if (await key(id) case final key? when key.isNotEmpty) {
      await setKey(copy, key);
    }
    return copy;
  }

  /// Unsets the other providers' roles that pick a model of provider
  /// [id] ([ProviderRoles.without]), of its [models] only when given:
  /// they, or it, gone.
  Future<void> forgetRoles(String id, [Set<String>? models]) async {
    final list = providers;
    final kept = [
      for (final provider in list)
        provider.id == id
            ? provider
            : provider.copyWith(roles: provider.roles.without(id, models)),
    ];
    if (Iterable<int>.generate(list.length)
        .every((i) => kept[i].roles == list[i].roles)) {
      return;
    }
    await _writeProviders(kept);
  }

  /// Removes provider [id], and its key (its accounts' tokens); the other
  /// providers' roles on its models with it.
  Future<void> remove(String id) async {
    final accounts = provider(id)?.accounts ?? const [];
    await _writeProviders([
      for (final provider in providers)
        if (provider.id != id)
          provider.copyWith(roles: provider.roles.without(id)),
    ]);
    if (parseModelRef(defaultModel)?.provider == id) {
      await setDefaultModel(null);
    }
    if (parseModelRef(auxiliaryModel)?.provider == id) {
      await setAuxiliaryModel(null);
    }
    if (parseModelRef(actionsModel)?.provider == id) {
      await setActionsModel(null);
    }
    if (parseModelRef(imageModel)?.provider == id) {
      await setImageModel(null);
    }
    final current = channels;
    if (current.rules.keys.any(
      (key) =>
          key == ChannelRule.providerKey(id) ||
          parseModelRef(key)?.provider == id,
    )) {
      final next = ChannelCatalog(providers, _read(ChannelCatalog.key));
      next.rules.removeWhere(
        (key, _) =>
            key == ChannelRule.providerKey(id) ||
            parseModelRef(key)?.provider == id,
      );
      await _write(ChannelCatalog.key, next.enabled ? next.toJson() : null);
    }
    _errors.remove(id);
    _keys.remove(id);
    _credentialVersions[id] = credentialVersion(id) + 1;
    try {
      await secrets.delete(ModelProvider.keyRefFor(id));
      for (final account in accounts) {
        await secrets.delete(ModelProvider.accountRefFor(id, account.id));
      }
    } on SecretStoreException catch (error) {
      debugPrint('Key of $id not removed: $error');
    }
  }

  Future<void> _writeProviders(List<ModelProvider> list) async {
    _plans.clear();
    _channelCache = null;
    _cache = list;
    notifyListeners();
    await _write(providersKey, [
      for (final provider in list) provider.toJson(),
    ]);
  }

  Future<void> setBuiltinHidden(bool hidden) =>
      _write(builtinHiddenKey, hidden ? true : null);

  Future<void> setDefaultModel(String? model) => _write(defaultKey, model);

  /// A fresh id for a new provider, from its [name].
  String newId(String name) {
    final base = name
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final stem = base.isEmpty || base == builtinProviderId ? 'provider' : base;
    var id = stem;
    for (var n = 2; provider(id) != null; n++) {
      id = '$stem-$n';
    }
    return id;
  }

  // --- Keys -------------------------------------------------------------------------

  final Map<String, Future<String?>> _keys = {};

  // Approval scopes need to notice a replacement without loading, logging
  // or persisting the account secret. Unrelated channels remain independent.
  final _credentialVersions = <String, int>{};
  int credentialVersion(String id) => _credentialVersions[id] ?? 0;

  /// Provider [id]'s key, from the keychain (read once: the requests that
  /// arrive while the read is under way wait for that same read).
  Future<String?> key(String id) {
    if (_keys[id] case final read?) return read;
    late final Future<String?> read;
    read = secrets.read(ModelProvider.keyRefFor(id)).catchError((
      Object error,
      StackTrace stack,
    ) {
      // A failure, whatever it is, is not kept: the keychain may read it the
      // next time. Until that read answers them all, none of the requests
      // that arrive starts one of its own (one PowerShell for each was the
      // hang). A key set meanwhile stays.
      if (identical(_keys[id], read)) _keys.remove(id);
      if (error is! SecretStoreException) {
        Error.throwWithStackTrace(error, stack);
      }
      debugPrint('Key of $id not read: $error');
      return null;
    });
    return _keys[id] = read;
  }

  /// Keeps [key] for provider [id]; empty removes it.
  Future<void> setKey(String id, String key) async {
    final trimmed = key.trim();
    if (trimmed.isEmpty) {
      await secrets.delete(ModelProvider.keyRefFor(id));
      _keys[id] = Future.value();
    } else {
      await secrets.write(ModelProvider.keyRefFor(id), trimmed);
      _keys[id] = Future.value(trimmed);
    }
    _credentialVersions[id] = credentialVersion(id) + 1;
    notifyListeners();
  }

  // --- What went wrong ---------------------------------------------------------------

  final Map<String, String> _errors = {};

  /// Why provider [id] last failed, while it is not known to work again.
  String? error(String id) => _errors[id];

  void reportError(String id, String? error) {
    if (_errors[id] == error) return;
    if (error == null) {
      _errors.remove(id);
    } else {
      _errors[id] = error;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _changes?.removeListener(_changed);
    super.dispose();
  }
}
