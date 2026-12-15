import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_menu.dart';
import '../../l10n/l10n.dart';
import '../../models/engine_route.dart';
import '../../models/global_rules.dart';
import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import '../../workspace/window_controls.dart';
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// The same editor serves family defaults and per-upstream overrides.
class GlobalRulesGroup extends StatefulWidget {
  const GlobalRulesGroup({super.key, required this.store, this.provider});
  final ModelProviders store;
  final ModelProvider? provider;

  @override
  State<GlobalRulesGroup> createState() => _GlobalRulesGroupState();
}

class _GlobalRulesGroupState extends State<GlobalRulesGroup> {
  bool open = false;
  String? selection;
  String? error;

  Future<void> save(String key, String path) async {
    try {
      await widget.store.setGlobalRule(key, path);
      if (mounted) setState(() => error = null);
    } on Object catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  Future<void> _update(Future<void> Function() save) async {
    try {
      await save();
      if (mounted) setState(() => error = null);
    } on Object catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  Widget _engine(
    String key,
    String label,
    ProviderProtocol protocol, {
    bool inherit = false,
  }) {
    final l = context.l10n;
    final store = widget.store;
    final provider = widget.provider!;
    final choices = ModelEngine.compatible(
      protocol,
      builtinOnly: store.builtinCoreOnly(provider),
    );
    final value = store.engines[key];
    final selected = choices.contains(value) ? value! : ModelEngine.auto;
    String name(ModelEngine engine) => engine == ModelEngine.auto
        ? (inherit ? l.ruleInherited : l.engineAuto)
        : engine.label;
    return SettingsRow(
      label: label,
      description:
          selected == ModelEngine.codex && store.codexExecutable == null
          ? l.engineCliMissing
          : null,
      trailing: SettingsDropdown(
        current: name(selected),
        semanticLabel: label,
        entries: () => [
          for (final engine in choices)
            IdeMenuAction(
              name(engine),
              checked: selected == engine,
              onSelected: () =>
                  unawaited(_update(() => store.setEngine(key, engine))),
            ),
        ],
      ),
    );
  }

  Widget editor(
    String key,
    String label, {
    String? suggestion,
    String? inherited,
  }) {
    return RuleFileEditor(
      key: ValueKey(key),
      store: widget.store,
      target: key,
      label: label,
      save: save,
      inherited: inherited,
      suggestion: suggestion,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final provider = widget.provider;
    final paths = widget.store.globalRules;
    final models =
        provider?.models.where((m) => m.enabled).toList() ?? <ProviderModel>[];
    final selected =
        models.where((m) => m.id == selection).firstOrNull ??
        models.firstOrNull;
    final providerKey = 'provider:${provider?.id}';
    final count = provider == null
        ? ['GPT', 'Claude', 'Gemini'].where(paths.containsKey).length
        : paths.keys
              .where(
                (k) => k == providerKey || k.startsWith('@${provider.id}/'),
              )
              .length;
    return SettingsFolding(
      title: l.engineRulesTitle,
      open: open,
      summary: count == 0
          ? (provider == null ? l.ruleByFamily : l.ruleByProvider)
          : '$count · ${l.ruleConfigured}',
      onToggle: () => setState(() => open = !open),
      description: provider == null ? l.ruleFamilyHelp : l.ruleProviderHelp,
      children: !open
          ? const []
          : [
              if (error case final message?) SettingsRow(label: message),
              if (provider == null) ...[
                SettingsSwitchRow(
                  label: l.engineMatch,
                  description: l.engineMatchHelp,
                  value: widget.store.autoEngine,
                  onChanged: (value) =>
                      _update(() => widget.store.setAutoEngine(value)),
                ),
                SettingsRow(
                  label: l.engineCli,
                  description:
                      widget.store.codexExecutable ?? l.engineCliMissing,
                  below: [
                    LayoutBuilder(
                      builder: (context, box) => SettingsTextField(
                        key: ValueKey(('codex', widget.store.codexPath)),
                        value: widget.store.codexPath ?? '',
                        semanticLabel: l.engineCli,
                        hint: l.engineCliHelp,
                        width: box.maxWidth,
                        onSubmitted: (value) => unawaited(
                          _update(() => widget.store.setCodexPath(value)),
                        ),
                      ),
                    ),
                    Wrap(
                      spacing: 6,
                      children: [
                        IdeButton(
                          label: l.ruleBrowse,
                          secondary: true,
                          onPressed: () async {
                            final paths = await WindowControls.pickOpenFiles(
                              multiple: false,
                            );
                            if (mounted && paths.isNotEmpty) {
                              await _update(
                                () => widget.store.setCodexPath(paths.first),
                              );
                            }
                          },
                        ),
                        if (widget.store.codexPath != null)
                          IdeButton(
                            label: l.ruleClear,
                            secondary: true,
                            onPressed: () => unawaited(
                              _update(() => widget.store.setCodexPath('')),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
                SettingsSwitchRow(
                  label: l.ruleAuto,
                  description: l.ruleAutoHelp,
                  value: widget.store.autoRules,
                  onChanged: (value) async {
                    try {
                      await widget.store.setAutoRules(value);
                      if (mounted) setState(() => error = null);
                    } on Object catch (e) {
                      if (mounted) setState(() => error = e.toString());
                    }
                  },
                ),
                editor('GPT', 'GPT · Codex', suggestion: GlobalRules.codex),
                editor(
                  'Claude',
                  'Claude · Claude Code',
                  suggestion: GlobalRules.claude,
                ),
                editor(
                  'Gemini',
                  'Gemini · Antigravity',
                  suggestion: GlobalRules.gemini,
                ),
              ] else ...[
                _engine(providerKey, l.engineProvider, provider.protocol),
                editor(providerKey, l.ruleProviderDefault),
                if (selected != null) ...[
                  SettingsRow(
                    label: l.ruleModel,
                    trailing: SettingsDropdown(
                      current: provider.labelOf(selected),
                      semanticLabel: l.ruleModel,
                      width: 210,
                      entries: () => [
                        for (final model in models)
                          IdeMenuAction(
                            '${provider.labelOf(model)}${paths.containsKey(modelRef(provider.id, model.id)) ? ' · ${l.ruleConfigured}' : ''}',
                            checked: model.id == selected.id,
                            onSelected: () =>
                                setState(() => selection = model.id),
                          ),
                      ],
                    ),
                  ),
                  _engine(
                    modelRef(provider.id, selected.id),
                    l.engineModel,
                    provider.protocolOf(selected),
                    inherit: true,
                  ),
                  editor(
                    modelRef(provider.id, selected.id),
                    selected.id,
                    inherited: widget.store.ruleFor(provider, selected),
                  ),
                ],
              ],
            ],
    );
  }
}

/// A single path to an original file. Family, provider, model and shared
/// channel rules all validate and preview the same way.
class RuleFileEditor extends StatelessWidget {
  const RuleFileEditor({
    super.key,
    required this.store,
    required this.target,
    required this.label,
    required this.save,
    this.inherited,
    this.suggestion,
  });
  final ModelProviders store;
  final String target;
  final String label;
  final Future<void> Function(String, String) save;
  final String? inherited;
  final String? suggestion;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final inherited = this.inherited;
    final suggestion = this.suggestion;
    final path = store.globalRules[target] ?? '';
    final detected = store.autoRules && suggestion != null && path.isEmpty
        ? GlobalRules.automatic(target)
        : '';
    final effective = path.isNotEmpty ? path : inherited ?? detected;
    return SettingsRow(
      key: ValueKey(target),
      label: label,
      description: path.isNotEmpty
          ? path
          : detected.isNotEmpty
          ? '${l.ruleAuto} · $detected'
          : inherited != null && inherited.isNotEmpty
          ? '${l.ruleInherited} · $inherited'
          : l.ruleUnconfigured,
      below: [
        LayoutBuilder(
          builder: (context, box) => SettingsTextField(
            key: ValueKey((target, path)),
            value: path,
            semanticLabel: label,
            hint: detected.isNotEmpty
                ? detected
                : suggestion ?? inherited ?? l.rulePathHint,
            width: box.maxWidth,
            onSubmitted: (value) => unawaited(save(target, value)),
          ),
        ),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            IdeButton(
              label: l.ruleBrowse,
              secondary: true,
              onPressed: () async {
                final paths = await WindowControls.pickOpenFiles(
                  multiple: false,
                );
                if (context.mounted && paths.isNotEmpty) {
                  await save(target, paths.first);
                }
              },
            ),
            if (suggestion != null && suggestion != path && detected.isEmpty)
              IdeButton(
                label: l.ruleSuggested,
                secondary: true,
                onPressed: () => unawaited(save(target, suggestion)),
              ),
            if (path.isNotEmpty)
              IdeButton(
                label: l.ruleClear,
                secondary: true,
                onPressed: () => unawaited(save(target, '')),
              ),
          ],
        ),
        if (effective.isNotEmpty)
          _RuleStatus(key: ValueKey(effective), path: effective),
      ],
    );
  }
}

class _RuleStatus extends StatefulWidget {
  const _RuleStatus({super.key, required this.path});
  final String path;
  @override
  State<_RuleStatus> createState() => _RuleStatusState();
}

class _RuleStatusState extends State<_RuleStatus> {
  late final status = GlobalRules.load(widget.path)
      .then((rule) => rule.problem ?? 'ok');
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return FutureBuilder<String>(
      future: status,
      builder: (context, snapshot) => Text(switch (snapshot.data) {
        'ok' => l.ruleReady,
        'empty' => l.ruleEmpty,
        'missing' => l.ruleMissing,
        'path' => l.rulePathHint,
        'large' => l.ruleLarge,
        null => '…',
        _ => l.ruleUnreadable,
      }, style: SettingsText.description),
    );
  }
}
