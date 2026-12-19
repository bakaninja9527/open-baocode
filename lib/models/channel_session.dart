import 'channel_routing.dart';
import 'engine_route.dart';
import 'model_provider.dart';
import 'model_providers.dart';

/// Conversation-owned choices, shared by the picker and the kernel. The
/// current project is looked up at every request, not copied at launch.
class ChannelSession implements SelectsChannels {
  ChannelSession({
    required this.providers,
    required this.location,
    required this.folders,
    required this.isIdle,
    required this.selected,
    this.engineFor,
    this.roleTemplate,
    required this.changed,
    required this.policyChanged,
    required Map<String, String> settings,
  }) : _private = settings[SelectsChannels.privateKey] == 'true',
       _extension = settings[SelectsChannels.templateKey] != 'false',
       _pin = settings[SelectsChannels.pinKey],
       _anchor = settings['model'] ?? settings[SelectsChannels.pinKey],
       _group = settings[SelectsChannels.groupKey];

  final ModelProviders providers;
  late final _reasoning = ConversationReasoning(providers.credentialVersion);
  final String Function() location;
  final Iterable<String> Function() folders;
  final bool Function() isIdle;
  final String? Function() selected;
  final ModelEngine Function(String)? engineFor;
  final Future<String> Function(ModelChannel, ModelEngine)? roleTemplate;
  bool _allows(String ref, ModelChannel channel) => providers.compatibleChannel(
    engineFor?.call(ref) ?? ModelEngine.auto,
    channel,
  );
  final void Function() changed;
  final void Function() policyChanged;
  bool _private;
  bool _extension;
  String? _pin;
  String? _anchor;
  String? _group;

  /// Keep a logical selection even if the original physical provider is
  /// disabled or removed. A manual change is the only way out of an empty pool.
  void remember(String? ref) {
    if (ref != _anchor) {
      _anchor = ref;
      _group = null;
    }
    final channel = providers.channels.members[ref];
    if (channel != null) {
      _group = channel.alias.isEmpty ? null : channel.group;
    }
  }

  @override
  String? get logicalModel => _group;
  @override
  String? get storedSelection =>
      _group != null ||
          restricted ||
          _pin != null ||
          providers.retiredSelection(_anchor)
      ? _anchor
      : null;
  String? get anchor => _anchor;
  bool get bound => restricted || _pin != null || _group != null;
  ModelChannel? _actual;
  ChannelScope? _scope;
  bool _launchedPrivate = false;

  @override
  bool get canSelectChannel => isIdle();
  @override
  String get projectLocation => location();
  @override
  bool get projectRestricted =>
      providers.projectRestricted(location()) ||
      folders().any(providers.projectRestricted);
  @override
  bool get sessionRestricted => _private;
  @override
  bool get restricted => _private || projectRestricted;
  @override
  String? get pinnedChannel => _pin;
  @override
  String? get actualChannel => _actual?.ref;
  @override
  ModelChannel? get lastChannel => _actual;
  @override
  String? get selectedChannel => selected();
  @override
  bool get projectManagedHere => providers.managesProject(projectLocation);
  @override
  bool get extensionEnabled => _extension;
  bool get enabled => bound || !_extension || providers.channels.enabled;
  bool get needsProtection => restricted && !_launchedPrivate && _scope == null;
  ChannelScope? get scope => _scope;

  @override
  List<ModelChannel> channelsFor(String ref) => providers.channels
      .candidates(ref, restricted: restricted)
      .where((c) => _allows(ref, c))
      .toList();

  /// Resolve a previous physical selection to an eligible member of its
  /// original logical model. Never silently pick an unrelated pool.
  String? eligible(String ref) {
    final catalog = providers.channels;
    final key = ref == _anchor && _group != null
        ? _group
        : catalog.members[ref]?.group;
    final choices = catalog
        .inGroup(key, restricted: restricted, pin: _pin)
        .where((c) => _allows(ref, c));
    if (choices.any((c) => c.ref == ref)) return ref;
    return choices.firstOrNull?.ref;
  }

  String fingerprint(String ref) {
    if (!enabled && _extension) return '';
    final channel = providers.channels.members[ref];
    return '|@$ref|${channel?.group}|$_pin|$restricted|$_extension|${providers.channels.enabled}';
  }

  /// Keep the id already stored in a conversation selected in the collapsed
  /// picker, even when the priority order changes.
  bool show(ModelProvider provider, ProviderModel model, String? chosen) {
    final ref = modelRef(provider.id, model.id);
    final catalog = providers.channels;
    final channel = catalog.members[ref];
    if (channel == null) return !restricted;
    if (restricted && !channel.trusted) return false;
    if (channel.alias.isEmpty) return true;
    if (catalog.members[chosen]?.group == channel.group) return chosen == ref;
    return channelsFor(ref).firstOrNull?.ref == ref;
  }

  void _checkIdle() {
    if (!canSelectChannel) {
      throw StateError('Wait for the current turn to finish.');
    }
  }

  @override
  void setChannel(String? pin) {
    _checkIdle();
    final ref = selected();
    if (pin != null &&
        (ref == null || !channelsFor(ref).any((c) => c.ref == pin))) {
      throw ArgumentError('This channel is not eligible for this model.');
    }
    if (_pin == pin) return;
    // The picker can display the first available model without the kernel
    // having an explicit selection. Bind it before applying a channel pin.
    if (pin != null && ref != null && parseModelRef(_anchor) == null) {
      remember(ref);
    }
    _pin = pin;
    _invalidate();
  }

  @override
  void setRestricted(bool enabled) {
    _checkIdle();
    if (_private == enabled) return;
    _private = enabled;
    _invalidate();
  }

  @override
  Future<void> setProjectRestricted(bool enabled) async {
    _checkIdle();
    if (projectManagedHere == enabled) return;
    await providers.setProjectRestricted(projectLocation, enabled);
    _invalidate();
  }

  @override
  void setExtension(bool enabled) {
    _checkIdle();
    if (_extension == enabled) return;
    _extension = enabled;
    _invalidate();
  }

  void _invalidate() {
    close();
    _actual = null;
    policyChanged();
  }

  void modelChanged(String ref, String? previous) {
    if (ref == previous) return;
    if (previous == null ||
        providers.channels.members[ref]?.group !=
            providers.channels.members[previous]?.group) {
      _pin = null;
    }
    _actual = null;
  }

  void close() {
    _scope?.close();
    _scope = null;
  }

  /// Only server-facing extra instructions are managed here. The engine and
  /// project context remain with the agent and survive every channel change.
  ChannelScope? start(
    String? model,
    String template, {
    bool review = false,
    ({String? effort, bool fast})? ompSelection,
    bool Function(String model)? reviewAllowed,
  }) {
    close();
    _launchedPrivate = restricted;
    _actual = null;
    final mainOnly =
        review || (model != null && engineFor?.call(model) == ModelEngine.omp);
    if (model == null ||
        (!enabled && !mainOnly) ||
        !providers.channels.members.containsKey(model)) {
      return null;
    }
    final launchedEngine = engineFor?.call(model) ?? ModelEngine.auto;
    final scope = ChannelScope(
      reasoning: _reasoning,
      ompSelection: launchedEngine == ModelEngine.omp ? ompSelection : null,
      mainOnly: mainOnly,
      reviewOnly: review,
      compatible: (channel) =>
          (!review ||
              (channel.reviewModel && reviewAllowed?.call(model) == true)) &&
          providers.compatibleChannel(launchedEngine, channel),
      origin: model,
      catalog: () => providers.channels,
      restricted: () => _launchedPrivate || restricted,
      pin: _pin,
      template: _extension ? template : '',
      localExtensions: _extension,
      roleTemplate: _extension && roleTemplate != null
          ? (channel) => roleTemplate!(channel, launchedEngine)
          : null,
      onSelected: (channel) {
        if (identical(_actual, channel)) return;
        _actual = channel;
        changed();
      },
    );
    _scope = scope;
    return scope;
  }
}
