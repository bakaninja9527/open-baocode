import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_menu.dart';
import '../../l10n/l10n.dart';
import '../../models/channel_routing.dart';
import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import 'global_rules_group.dart';
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// The overview shows the actual routing order. Source IDs, aliases and
/// destination-bound trust live alongside the provider they refer to.
class ModelChannelsGroup extends StatefulWidget {
  const ModelChannelsGroup({super.key, required this.store, this.provider});
  final ModelProviders store;
  final ModelProvider? provider;
  @override
  State<ModelChannelsGroup> createState() => _ModelChannelsGroupState();
}

class _ModelChannelsGroupState extends State<ModelChannelsGroup> {
  bool open = false;
  String? selected;
  String? error;
  ModelProviders get store => widget.store;
  ChannelCatalog get catalog => store.channels;

  Future<void> _update(Future<void> Function() save) async {
    try {
      await save();
      if (mounted) setState(() => error = null);
    } on Object catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  void _set(String ref, String key, Object? value) {
    unawaited(
      _update(
        () =>
            store.setChannelRule(ref, catalog.rule(ref).withField(key, value)),
      ),
    );
  }

  Widget _number(String ref, String key, String label, String hint) {
    final value = catalog.rule(ref).toJson()[key]?.toString() ?? '';
    return SettingsRow(
      label: label,
      trailing: SettingsTextField(
        key: ValueKey((ref, key, value)),
        semanticLabel: label,
        value: value,
        hint: hint,
        width: 128,
        onSubmitted: (text) {
          if (text.isEmpty) {
            _set(ref, key, null);
            return;
          }
          final n = key == 'priority'
              ? int.tryParse(text)
              : double.tryParse(text);
          if (n == null ||
              !n.isFinite ||
              n < 0 ||
              (key == 'priority' && n > 9999)) {
            setState(() => error = context.l10n.channelNumberHelp);
            return;
          }
          _set(ref, key, n);
        },
      ),
    );
  }

  String _order(List<ModelChannel> group) => group
      .map(
        (c) => [
          if (c.trusted) '✓',
          c.provider.name,
          '(${c.priority}${c.cost == null ? '' : ' · ${c.cost}'})',
        ].join(' '),
      )
      .join('  →  ');

  List<Widget> _overview() {
    final l = context.l10n;
    final groups = catalog.groups.values.where((g) => g.length > 1);
    return [
      SettingsSwitchRow(
        label: l.channelAutomatic,
        description: l.channelAutomaticHelp,
        value: catalog.automatic,
        onChanged: (yes) => _update(() => store.setGroupAutomatically(yes)),
      ),
      if (groups.isEmpty)
        SettingsRow(label: l.channelGroupEmpty, description: l.channelMapHelp)
      else ...[
        SettingsRow(label: l.channelOrder, description: l.channelOrderHelp),
        for (final group in groups)
          SettingsRow(label: group.first.label, description: _order(group)),
      ],
      if (store.privateProjects.isNotEmpty)
        SettingsRow(
          label: l.channelProject,
          description: store.privateProjects.join('\n'),
        ),
    ];
  }

  List<Widget> _details(ModelProvider provider) {
    final l = context.l10n;
    final key = ChannelRule.providerKey(provider.id);
    final rule = catalog.rule(key);
    final trusted = rule.trusts(provider);
    final models = provider.enabledModels
        .where((m) => provider.protocolOf(m) != ProviderProtocol.agy)
        .toList();
    final model =
        models.where((m) => m.id == selected).firstOrNull ?? models.firstOrNull;
    return [
      SettingsSwitchRow(
        label: l.channelTrusted,
        description: rule.trust != null && !trusted
            ? l.channelTrustChanged
            : l.channelTrustHelp,
        value: trusted,
        onChanged: (yes) =>
            _set(key, 'trust', yes ? ChannelRule.fingerprint(provider) : null),
      ),
      SettingsSwitchRow(
        label: l.channelPreset,
        description: l.channelPresetHelp,
        value: rule.preset == true,
        onChanged: (yes) => _set(key, 'preset', yes ? true : null),
      ),
      SettingsRow(label: l.channelOrder, description: l.channelOrderHelp),
      _number(key, 'priority', l.channelPriority, '100'),
      _number(key, 'cost', l.channelCost, '—'),
      if (model != null) ...[
        SettingsRow(
          label: l.ruleModel,
          description: model.id,
          trailing: SettingsDropdown(
            current: provider.labelOf(model),
            semanticLabel: l.ruleModel,
            width: 210,
            entries: () => [
              for (final m in models)
                IdeMenuAction(
                  provider.labelOf(m),
                  checked: model.id == m.id,
                  onSelected: () => setState(() => selected = m.id),
                ),
            ],
          ),
        ),
        ..._model(provider, model, rule),
      ],
    ];
  }

  List<Widget> _model(
    ModelProvider provider,
    ProviderModel model,
    ChannelRule defaults,
  ) {
    final l = context.l10n;
    final ref = modelRef(provider.id, model.id);
    final rule = catalog.rule(ref);
    final auto = ChannelCatalog.suggest(model.id);
    final channel = catalog.members[ref];
    String preset(bool? flag) => switch (flag) {
      true => l.channelPreset,
      false => l.channelRaw,
      null => l.ruleInherited,
    };
    return [
      SettingsSwitchRow(
        label: l.channelSeparate,
        value: rule.separate,
        onChanged: (yes) => _set(ref, 'separate', yes),
      ),
      if (!rule.separate)
        SettingsRow(
          label: l.channelAlias,
          description: l.channelMapHelp,
          below: [
            LayoutBuilder(
              builder: (context, box) => SettingsTextField(
                key: ValueKey((ref, 'alias', rule.alias)),
                width: box.maxWidth,
                semanticLabel: l.channelAlias,
                hint: auto.isNotEmpty && catalog.automatic
                    ? auto
                    : provider.labelOf(model),
                value: rule.alias,
                onSubmitted: (value) {
                  if (value.length > 100 || value.contains('\n')) {
                    setState(() => error = l.channelAliasHelp);
                    return;
                  }
                  _set(ref, 'alias', value);
                },
              ),
            ),
          ],
        ),
      if (channel != null && channel.alias.isNotEmpty) ...[
        SettingsRow(
          label: channel.label,
          description: _order(catalog.groups[channel.group]!),
        ),
        RuleFileEditor(
          key: ValueKey(channel.group),
          store: store,
          target: channel.group,
          label: l.channelTemplate,
          inherited: store.ruleFor(provider, model),
          save: (key, value) => _update(() => store.setGlobalRule(key, value)),
        ),
      ],
      SettingsRow(
        label: l.channelModelPreset,
        trailing: SettingsDropdown(
          current: preset(rule.preset),
          semanticLabel: l.channelModelPreset,
          width: 200,
          entries: () => [
            for (final choice in [null, true, false])
              IdeMenuAction(
                preset(choice),
                checked: choice == rule.preset,
                onSelected: () => _set(ref, 'preset', choice),
              ),
          ],
        ),
      ),
      _number(
        ref,
        'priority',
        l.channelModelPriority,
        '${defaults.priority ?? 100}',
      ),
      _number(
        ref,
        'cost',
        l.channelModelCost,
        defaults.cost?.toString() ?? '—',
      ),
    ];
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final l = context.l10n;
      final provider = widget.provider;
      return SettingsFolding(
        title: l.channelTitle,
        open: open,
        onToggle: () => setState(() => open = !open),
        description: provider == null
            ? l.channelSharedHelp
            : l.channelProviderHelp,
        children: [
          if (open) ...[
            if (error case final message?) SettingsRow(label: message),
            if (provider == null) ..._overview() else ..._details(provider),
          ],
        ],
      );
    },
  );
}
