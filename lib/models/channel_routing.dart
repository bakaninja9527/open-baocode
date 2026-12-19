import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:path/path.dart' as p;

import '../remote/remote_location.dart';
import 'model_provider.dart';

/// User-approved mapping of a local provider or a single model. Trust is
/// bound to the actual destination, not a reusable provider name.
class ChannelRule {
  const ChannelRule({
    this.alias = '',
    this.priority,
    this.cost,
    this.preset,
    this.trust,
    this.separate = false,
  });

  final String alias;
  final int? priority;
  final double? cost;
  final bool? preset;
  final String? trust;
  final bool separate;

  factory ChannelRule.fromJson(Object? value) {
    if (value is! Map) return const ChannelRule();
    return ChannelRule(
      alias: switch (value['alias']) {
        final String name when name.trim().length <= 100 => name.trim(),
        _ => '',
      },
      priority: switch (value['priority']) {
        final int n when n >= 0 && n <= 9999 => n,
        _ => null,
      },
      cost: switch (value['cost']) {
        final num n when n.isFinite && n >= 0 => n.toDouble(),
        _ => null,
      },
      preset: value['preset'] is bool ? value['preset'] as bool : null,
      trust: value['trust'] is String ? value['trust'] as String : null,
      separate: value['separate'] == true,
    );
  }

  Map<String, Object> toJson() => {
    if (alias.isNotEmpty) 'alias': alias,
    'priority': ?priority,
    'cost': ?cost,
    'preset': ?preset,
    'trust': ?trust,
    if (separate) 'separate': true,
  };

  ChannelRule withField(String key, Object? value) =>
      ChannelRule.fromJson({...toJson(), key: value});

  static String providerKey(String id) => 'provider:$id';

  static String fingerprint(ModelProvider provider) {
    final endpoints = <String>{
      for (final model in provider.models)
        if (model.protocol != null || model.endpointUrl != null)
          jsonEncode([
            model.id,
            provider.protocolOf(model).name,
            provider.endpointOf(model)?.trim(),
          ]),
    }.toList()..sort();
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              provider.id,
              provider.protocol.name,
              provider.baseUrl.trim(),
              provider.endpointUrl?.trim(),
              endpoints,
              provider.follows,
            ]),
          ),
        )
        .toString();
  }

  bool trusts(ModelProvider provider) =>
      trust != null && trust == fingerprint(provider);
}

class ModelChannel {
  const ModelChannel({
    required this.provider,
    required this.model,
    required this.alias,
    required this.priority,
    required this.cost,
    required this.preset,
    required this.trusted,
    required this.order,
  });
  final ModelProvider provider;
  final ProviderModel model;
  final String alias;
  final int priority;
  final double? cost;
  final bool preset;
  final bool trusted;
  final int order;

  String get ref => modelRef(provider.id, model.id);
  String get group => alias.isEmpty ? ref : 'group:${alias.toLowerCase()}';
  String get label => alias.isEmpty ? provider.labelOf(model) : alias;
  ProviderProtocol get protocol => provider.protocolOf(model);
  // The review worker needs a Claude model as well as Claude Code.
  // Generic names, subscriptions and labels alone are insufficient.
  bool get reviewModel =>
      ProviderProtocol.forModels.contains(protocol) &&
      !provider.protocol.usesAccounts &&
      RegExp(
        r'(^|[/.:_-])claude(?:[._:/-]|$)',
        caseSensitive: false,
      ).hasMatch(model.id);
  bool get responses =>
      protocol == ProviderProtocol.openaiResponses ||
      protocol == ProviderProtocol.codex;

  static int compare(ModelChannel a, ModelChannel b) {
    final rank = a.priority.compareTo(b.priority);
    if (rank != 0) return rank;
    final price = (a.cost ?? double.infinity).compareTo(
      b.cost ?? double.infinity,
    );
    return price != 0 ? price : a.order.compareTo(b.order);
  }
}

/// Built only from enabled conversation models. CLI-only agents do not
/// have an HTTP destination and cannot participate in a failover pool.
class ChannelCatalog {
  ChannelCatalog(List<ModelProvider> providers, Object? settings) {
    if (settings is Map) {
      automatic = settings['automatic'] == true;
      if (settings['rules'] case final Map map) {
        for (final entry in map.entries) {
          if (entry.key is String) {
            rules[entry.key as String] = ChannelRule.fromJson(entry.value);
          }
        }
      }
    }
    for (final provider in providers) {
      if (!provider.enabled || provider.protocol.retired) continue;
      final defaults = rule(ChannelRule.providerKey(provider.id));
      final trusted = defaults.trusts(provider);
      for (final model in provider.enabledModels) {
        if (provider.protocolOf(model) == ProviderProtocol.agy) continue;
        final ref = modelRef(provider.id, model.id);
        final own = rule(ref);
        final alias = own.separate
            ? ''
            : own.alias.isNotEmpty
            ? own.alias
            : automatic
            ? suggest(model.id)
            : '';
        final channel = ModelChannel(
          provider: provider,
          model: model,
          alias: alias,
          priority: own.priority ?? defaults.priority ?? 100,
          cost: own.cost ?? defaults.cost,
          preset: own.preset ?? defaults.preset ?? false,
          trusted: trusted,
          order: members.length,
        );
        members[ref] = channel;
        groups.putIfAbsent(channel.group, () => []).add(channel);
      }
    }
    for (final channels in groups.values) {
      channels.sort(ModelChannel.compare);
    }
  }

  static const key = 'models.channels';
  static const projectsKey = 'models.privateProjects';
  final rules = <String, ChannelRule>{};
  bool automatic = false;
  final members = <String, ModelChannel>{};
  final groups = <String, List<ModelChannel>>{};

  ChannelRule rule(String key) => rules[key] ?? const ChannelRule();
  bool get enabled => automatic || rules.isNotEmpty;
  Map<String, Object> toJson() => {
    if (automatic) 'automatic': true,
    if (rules.isNotEmpty)
      'rules': {
        for (final entry in rules.entries) entry.key: entry.value.toJson(),
      },
  };

  // Strip only vendor namespaces and a complete snapshot date. Keep
  // variant, model generation, context length and capability suffixes.
  static String suggest(String id) {
    final name = id
        .trim()
        .split('/')
        .last
        .replaceFirst(
          RegExp(
            r'[-_](?:20\d{2})-?(?:0[1-9]|1[0-2])-?(?:0[1-9]|[12]\d|3[01])$',
          ),
          '',
        );
    if (!RegExp(
      r'^(?:gpt-|o[134](?:-|$)|claude-|deepseek-|gemini-|grok-)',
      caseSensitive: false,
    ).hasMatch(name)) {
      return '';
    }
    return name.toLowerCase().replaceFirstMapped(
      RegExp(r'^(gpt|claude|deepseek|gemini|grok)(?=-)'),
      (m) => const {
        'gpt': 'GPT',
        'claude': 'Claude',
        'deepseek': 'DeepSeek',
        'gemini': 'Gemini',
        'grok': 'Grok',
      }[m[0]]!,
    );
  }

  List<ModelChannel> candidates(
    String ref, {
    bool restricted = false,
    String? pin,
    bool responsesOnly = false,
  }) {
    return inGroup(
      members[ref]?.group,
      restricted: restricted,
      pin: pin,
      responsesOnly: responsesOnly,
    );
  }

  List<ModelChannel> inGroup(
    String? key, {
    bool restricted = false,
    String? pin,
    bool responsesOnly = false,
  }) {
    final group = groups[key];
    if (group == null) return const [];
    return [
      for (final channel in group)
        if ((!restricted || channel.trusted) &&
            (pin == null || pin == channel.ref) &&
            (!responsesOnly || channel.responses))
          channel,
    ];
  }

  static String normalize(String location) {
    final name = location.trim();
    if (name.isEmpty || name == '.') return '';
    if (RemoteLocation.isRemote(name)) {
      final path = RemoteLocation.pathOf(name);
      // Use the remote filesystem's semantics even on a different host OS.
      return RemoteLocation.of(RemoteLocation.hostOf(name), normalize(path));
    }
    if (name.contains('://')) return name.replaceFirst(RegExp(r'/+$'), '');
    if (name.startsWith('//') || name.startsWith(r'\\')) {
      final unc = name.replaceAll('/', r'\');
      return p.windows.normalize(unc).replaceAll(r'\', '/').toLowerCase();
    }
    if (p.windows.isAbsolute(name) && !name.startsWith('/')) {
      return p.windows.normalize(name).replaceAll(r'\', '/').toLowerCase();
    }
    return p.posix.normalize(name);
  }

  // A picker may check hundreds of models in one build. Share a path lookup
  // only within that synchronous pass. A later attempt must recheck links.
  static final _resolved = <String, String>{};

  /// Bind new restrictions to the actual directory, so reopening a project
  /// via a symlink or macOS's /var alias does not change its routing policy.
  /// Keep SSH locations and foreign paths entirely lexical.
  static String projectDirectory(String location) {
    final path = normalize(location);
    if (path.isEmpty ||
        kIsWeb ||
        path.contains('://') ||
        path.startsWith('//') ||
        !p.isAbsolute(path)) {
      return path;
    }
    if (_resolved.isEmpty) scheduleMicrotask(_resolved.clear);
    return _resolved.putIfAbsent(location, () {
      var directory = location;
      final tail = <String>[];
      while (true) {
        try {
          var real = Directory(directory).resolveSymbolicLinksSync();
          if (Platform.isWindows && real.startsWith(r'\\?\')) {
            real = real.startsWith(r'\\?\UNC\')
                ? r'\\' + real.substring(8)
                : real.substring(4);
          }
          return normalize(p.joinAll([real, ...tail.reversed]));
        } on FileSystemException {
          // A just-created worktree or a future subfolder can be missing.
          final parent = p.dirname(directory);
          if (parent == directory || tail.length >= 32) return path;
          tail.add(p.basename(directory));
          directory = parent;
        } on ArgumentError {
          return path;
        }
      }
    });
  }

  static bool covers(String root, String location) {
    final path = normalize(location);
    final dir = normalize(root);
    return dir.isNotEmpty &&
        (path == dir || path.startsWith(dir.endsWith('/') ? dir : '$dir/'));
  }
}

typedef ReasoningReceipt = ({
  String actor,
  String channel,
  String group,
  String route,
  int version,
  bool trusted,
});

class ConversationReasoning {
  ConversationReasoning([this.credentialVersion]);
  final int Function(String)? credentialVersion;
  int version(String provider) => credentialVersion?.call(provider) ?? 0;
  final receipts = <String, Set<ReasoningReceipt>>{};
}

/// A capability issued for one agent process. The policy is re-evaluated on
/// each attempt, including compact requests, role overrides and retries.
class ChannelScope {
  ChannelScope({
    required this.origin,
    required this.catalog,
    required this.restricted,
    this.pin,
    this.template = '',
    this.localExtensions = true,
    this.roleTemplate,
    this.onSelected,
    this.compatible,
    this.mainOnly = false,
    this.ompSelection,
    this.reviewOnly = false,
    ConversationReasoning? reasoning,
    this.firstResponseTimeout = const Duration(seconds: 90),
  }) : reasoning = reasoning ?? ConversationReasoning(),
       group = catalog().members[origin]?.group;

  final ConversationReasoning reasoning;

  final String origin;
  final String? group;
  final ChannelCatalog Function() catalog;
  final bool Function() restricted;
  final String? pin;
  final String template;
  final bool localExtensions;
  final bool mainOnly;
  // Frozen at launch. Background workers never inherit a paid speed tier.
  final ({String? effort, bool fast})? ompSelection;
  final bool reviewOnly;
  // OMP's global discovery is isolated. Its project layer stays with
  // the conversation, including on channels that replace the global file.
  String projectInstructions = '';
  final Future<String> Function(ModelChannel)? roleTemplate;
  final void Function(ModelChannel)? onSelected;

  // In replace mode the embedded engine prepares a normal core. Only the
  // local gateway swaps this exact leading block on a raw channel. A preset
  // gets the normal engine instructions and all project-specific reminders.
  ({String standard, String custom})? _core;

  String? prepareCore(String standard, String? custom) {
    if (!localExtensions || custom == null) return null;
    _core = (standard: standard, custom: custom);
    return standard;
  }

  String renderCore(String system, {required bool preset}) {
    final pair = _core;
    if (preset ||
        pair == null ||
        (system != pair.standard &&
            !system.startsWith('${pair.standard}\n\n'))) {
      return system;
    }
    return pair.custom + system.substring(pair.standard.length);
  }

  final bool Function(ModelChannel)? compatible;
  final Duration firstResponseTimeout;

  bool _closed = false;
  bool get closed => _closed;
  final _closers = <void Function()>[];
  void onClose(void Function() release) {
    if (_closed) {
      release();
    } else {
      _closers.add(release);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final release in _closers) {
      release();
    }
    _closers.clear();
  }

  bool isMain(String ref) =>
      origin == ref ||
      (group != null && catalog().members[ref]?.group == group);

  List<ModelChannel> candidates(String ref, {bool responsesOnly = false}) {
    if (closed || (mainOnly && ref != origin)) return const [];
    final current = catalog();
    final source = current.members[ref];
    final originNow = current.members[origin];
    if (group == null || (originNow != null && originNow.group != group)) {
      return const [];
    }
    final main = ref == origin || source?.group == group;
    final result = current
        .inGroup(
          main ? group : source?.group,
          restricted: restricted(),
          pin: main ? pin : null,
          responsesOnly: responsesOnly,
        )
        .where((c) => compatible?.call(c) ?? true)
        .toList();
    if (main || pin == null) return result;
    // A manual pin covers auxiliary calls too. Never use a different host.
    return result
        .where((c) => c.provider.id == current.members[pin]?.provider.id)
        .toList();
  }

  String instructionsFor(ModelChannel channel, {String? roleInstructions}) => [
    if (channel.group == group && projectInstructions.isNotEmpty)
      projectInstructions,
    if (!channel.preset && localExtensions)
      (roleInstructions ?? (channel.group == group ? template : '')),
  ].where((part) => part.trim().isNotEmpty).join('\n\n');

  /// Work on a fresh request for each attempt. Keep project instructions,
  /// tool definitions and conversation history intact, even for presets.
  Map<String, Object?> body(
    Map<String, Object?> clean,
    ModelChannel channel, {
    required bool responses,
    bool countFragment = false,
    String suffix = '',
    String? roleInstructions,
  }) {
    final body = <String, Object?>{
      ...clean,
      'model': '${channel.model.id}$suffix',
    };
    if (reviewOnly) {
      // Bare mode can still advertise platform-dependent built-ins. Restrict
      // tool definitions in every retry as well as the SDK and permission gates.
      final offered = body['tools'];
      if (offered is List) {
        body['tools'] = [
          for (final tool in offered.whereType<Map>())
            if (tool['name'] == 'mcp__baocode__session_changes')
              {
                for (final item in tool.entries)
                  if (item.key != 'defer_loading') item.key: item.value,
              },
        ];
      }
      body.remove('tool_choice');
    }
    if (countFragment) return body;
    final key = responses ? 'instructions' : 'system';
    if (!channel.preset &&
        localExtensions &&
        _core != null &&
        channel.group == group &&
        !responses) {
      if (body[key] case [final Map first, ...final rest]
          when first['text'] is String) {
        final original = first['text'] as String;
        final rendered = renderCore(original, preset: false);
        if (rendered != original) {
          body[key] = [
            {...first, 'text': rendered},
            ...rest,
          ];
        }
      }
    }
    final template = instructionsFor(
      channel,
      roleInstructions: roleInstructions,
    );
    if (template.trim().isEmpty) return body;
    final existing = body[key];
    if (existing is List && !responses) {
      if (!existing.any((v) => v is Map && v['text'] == template)) {
        body[key] = [
          ...existing,
          {'type': 'text', 'text': template},
        ];
      }
    } else if (existing == null || existing == '') {
      body[key] = template;
    } else if (existing is String && !existing.contains(template)) {
      body[key] = '$existing\n\n$template';
    }
    return body;
  }
}

abstract interface class SelectsChannels {
  static const privateKey = 'conversationRestricted';
  static const pinKey = 'conversationChannel';
  static const templateKey = 'conversationTemplate';
  static const groupKey = 'conversationLogicalModel';
  static const keys = {privateKey, pinKey, templateKey, groupKey};
  String? get logicalModel;
  String? get storedSelection;
  bool get sessionRestricted;
  bool get projectRestricted;
  bool get projectManagedHere;
  String? get selectedChannel;
  ModelChannel? get lastChannel;
  bool get restricted;
  bool get extensionEnabled;
  String? get pinnedChannel;
  String? get actualChannel;
  String get projectLocation;
  bool get canSelectChannel;
  List<ModelChannel> channelsFor(String ref);
  void setChannel(String? pin);
  void setRestricted(bool enabled);
  Future<void> setProjectRestricted(bool enabled);
  void setExtension(bool enabled);
}

extension SavedChannels on SelectsChannels {
  Map<String, String> get savedChannels => {
    if (sessionRestricted) SelectsChannels.privateKey: 'true',
    if (!extensionEnabled) SelectsChannels.templateKey: 'false',
    SelectsChannels.pinKey: ?pinnedChannel,
    SelectsChannels.groupKey: ?logicalModel,
  };
}
