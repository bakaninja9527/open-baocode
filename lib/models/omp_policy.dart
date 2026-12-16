import 'dart:convert';

import 'channel_routing.dart';
import 'model_provider.dart';

/// Only these roles can receive a local, revocable model capability.
/// An empty choice follows the conversation. Other choices are the logical
/// group keys from ChannelCatalog, including the @provider/id of a singleton.
enum OmpRole { main, task, review, advisor, helper }

class OmpProfile {
  const OmpProfile({
    this.compatibility = false,
    this.models = const {},
    this.skills = const [],
    this.extensions = const [],
    this.mcp = '',
    this.approvals = const {},
    this.languageServers = false,
    this.terminal = false,
  });

  static const off = '!';
  final bool compatibility;
  final Map<OmpRole, String> models;
  final List<String> skills;
  final List<String> extensions;
  final String mcp;
  final Map<String, String> approvals;
  final bool languageServers;
  final bool terminal;

  String choice(OmpRole role) => switch (role) {
    OmpRole.main => '',
    OmpRole.task || OmpRole.review => models[role] ?? '',
    // Auxiliary model calls and external processes require an explicit choice.
    OmpRole.advisor || OmpRole.helper => models[role] ?? off,
  };

  static OmpProfile read(Object? data) {
    if (data is! Map) return const OmpProfile();
    final models = data['models'];
    final hashes = data['approvals'];
    List<String> paths(String key) => switch (data[key]) {
      final List items => List.unmodifiable(
        items
            .whereType<String>()
            .map((p) => p.trim())
            .where((p) => p.isNotEmpty)
            .toSet(),
      ),
      _ => const [],
    };
    return OmpProfile(
      compatibility: data['compatibility'] == true,
      models: Map.unmodifiable({
        if (models is Map)
          for (final role in OmpRole.values.skip(1))
            if (models.containsKey(role.name))
              role: models[role.name] is String
                  ? models[role.name] as String
                  : off,
      }),
      approvals: Map.unmodifiable({
        if (hashes is Map)
          for (final e in hashes.entries)
            if (e.key is String && e.value is String)
              e.key as String: e.value as String,
      }),
      skills: paths('skills'),
      extensions: paths('extensions'),
      mcp: data['mcp'] is String ? (data['mcp'] as String).trim() : '',
      languageServers: data['languageServers'] == true,
      terminal: data['terminal'] == true,
    );
  }

  Map<String, Object?> toJson() => {
    if (compatibility) 'compatibility': true,
    'models': {
      for (final role in OmpRole.values.skip(1)) role.name: choice(role),
    },
    if (skills.isNotEmpty) 'skills': skills,
    if (extensions.isNotEmpty) 'extensions': extensions,
    if (mcp.isNotEmpty) 'mcp': mcp,
    if (approvals.isNotEmpty)
      'approvals': {
        for (final file in [...extensions, mcp])
          if (file.isNotEmpty && approvals.containsKey(file))
            file: approvals[file],
      },
    if (languageServers) 'languageServers': true,
    if (terminal) 'terminal': true,
  };

  String get fingerprint => jsonEncode(toJson());

  OmpProfile withRole(OmpRole role, String value) => read({
    ...toJson(),
    'models': {
      for (final r in OmpRole.values.skip(1))
        r.name: r == role ? value : choice(r),
    },
  });
}

class OmpGrant {
  OmpGrant._(
    this.role,
    this.wireId,
    this.scope,
    this.window,
    ModelChannel source,
  ) : protocol = source.protocol,
      deepSeek = isDeepSeek(source),
      preserveThinking = source.provider.preserveThinking;

  final ProviderProtocol protocol;
  final bool deepSeek;
  final bool preserveThinking;
  // Channel identity only, never a prompt or provider credential. Populated
  // from this specific native conversation once its history lock is held.
  final origins = <String, List<String>>{};
  String? nativeSession;

  String get api => switch (protocol) {
    ProviderProtocol.anthropic => 'anthropic-messages',
    ProviderProtocol.openaiChat => 'openai-completions',
    ProviderProtocol.openaiResponses => 'openai-responses',
    ProviderProtocol.gemini => 'google-generative-ai',
    _ => throw StateError('Unsupported Oh My Pi protocol.'),
  };

  static bool isDeepSeek(ModelChannel channel) => RegExp(
    r'(^|[/._:-])deepseek([/._:-]|$)',
    caseSensitive: false,
  ).hasMatch(channel.model.id);

  final OmpRole role;
  final String wireId;
  final ChannelScope scope;
  final int window;

  static bool supports(ModelChannel channel) =>
      ProviderProtocol.forModels.contains(channel.protocol) &&
      !channel.provider.protocol.usesAccounts;

  /// The role never supplies a provider or an arbitrary ref. Its entire
  /// authority is one model in this conversation. Recheck the parent,
  /// settings, trust, group membership and pin on every outbound attempt.
  static Future<List<OmpGrant>> issue({
    required ChannelScope parent,
    required String model,
    required int window,
    required OmpProfile profile,
    required bool Function() current,
    bool delegated = false,
  }) async {
    if (!parent.mainOnly ||
        parent.reviewOnly ||
        parent.closed ||
        parent.group == null ||
        !current()) {
      throw StateError('No active Oh My Pi conversation.');
    }
    final grants = <OmpGrant>[];
    final names = {model};
    final initiallyPrivate = parent.restricted();
    // Becoming private also invalidates optional networked integrations.
    // Only a freshly launched private profile can continue in that case.
    bool active() =>
        !parent.closed &&
        current() &&
        initiallyPrivate == parent.restricted() &&
        parent.candidates(parent.origin).any(supports);
    for (final role in OmpRole.values) {
      final choice = profile.choice(role);
      if (choice == OmpProfile.off) continue;
      final group = choice.isEmpty ? parent.group! : choice;
      final same = group == parent.group;
      if (delegated && !same) continue;
      final pin = parent.pin;
      bool allowed(ModelChannel c) =>
          active() &&
          c.group == group &&
          supports(c) &&
          (parent.compatible?.call(c) ?? true) &&
          (pin == null ||
              (same
                  ? c.ref == pin
                  : c.provider.id ==
                        parent.catalog().members[pin]?.provider.id));
      final available = parent
          .catalog()
          .inGroup(group, restricted: initiallyPrivate)
          .where(allowed)
          .toList();
      // A revoked or missing explicit selection cannot fall back to the
      // parent's (possibly unrelated) model. Omit its native tool instead.
      if (available.isEmpty) continue;
      final source = available.first;
      // An SDK stream chooses its native codec before the first byte.
      // A retry can only change the physical channel. Switching codecs
      // would reinterpret tool IDs and provider-native response state.
      bool matchesWire(ModelChannel c) =>
          c.protocol == source.protocol &&
          (c.protocol != ProviderProtocol.openaiChat ||
              (isDeepSeek(c) == isDeepSeek(source) &&
                  (isDeepSeek(c) ||
                      c.provider.preserveThinking ==
                          source.provider.preserveThinking)));
      final ref = same ? parent.origin : source.ref;
      if (!active()) break;
      final scope = ChannelScope(
        origin: ref,
        reasoning: ConversationReasoning(parent.reasoning.credentialVersion),
        ompSelection: role == OmpRole.main ? parent.ompSelection : null,
        mainOnly: true,
        catalog: parent.catalog,
        restricted: parent.restricted,
        compatible: (c) => matchesWire(c) && allowed(c),
        pin: same ? pin : null,
        // Preserve one-off overrides on the conversation's model. For a
        // different logical model, resolve its file only when an eligible
        // raw channel actually needs it. A persistent SDK can span edits.
        template: same ? parent.template : '',
        roleTemplate: same || !parent.localExtensions
            ? null
            : parent.roleTemplate,
        localExtensions: parent.localExtensions,
        onSelected: role == OmpRole.main ? parent.onSelected : null,
        firstResponseTimeout: parent.firstResponseTimeout,
      )..projectInstructions = parent.projectInstructions;
      parent.onClose(scope.close);
      var alias = model;
      if (role != OmpRole.main) {
        alias = 'open-bao-${role.name}';
        while (!names.add(alias)) {
          alias = 'v-$alias';
        }
      }
      final size = available.where(matchesWire).fold<int>(
        same ? window : 1000000,
        (limit, item) {
          final tokens = item.model.contextWindow ?? (same ? window : 200000);
          return tokens < limit ? tokens : limit;
        },
      );
      grants.add(
        OmpGrant._(role, alias, scope, size.clamp(4096, 1000000), source),
      );
    }
    if (!active() ||
        grants.isEmpty ||
        grants.first.role != OmpRole.main ||
        grants.first.scope.candidates(parent.origin).isEmpty) {
      for (final grant in grants) {
        grant.scope.close();
      }
      throw StateError('No eligible Oh My Pi channel.');
    }
    return grants;
  }
}
