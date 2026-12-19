import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_input.dart';
import '../../ide/ide_menu.dart';
import '../../kernel/claude_code/claude_code_kernel.dart';
import '../../l10n/l10n.dart';
import '../../models/auxiliary_model_menu.dart';
import '../../models/engine_route.dart';
import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import '../../workspace/window_controls.dart';
import '../settings_dialog.dart';
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// One row per logical model. Credentials, endpoints and retry order are
/// edited separately under Channels.
class ModelsSettingsPage extends StatefulWidget {
  const ModelsSettingsPage({super.key, required this.providers});
  final ModelProviders providers;

  @override
  State<ModelsSettingsPage> createState() => _ModelsSettingsPageState();
}

class _ModelsSettingsPageState extends State<ModelsSettingsPage> {
  final _search = TextEditingController();
  ModelProviders get _providers => widget.providers;
  String? _error;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _save(String key, {ModelEngine? engine, String? rules}) async {
    try {
      await _providers.setModelChoice(key, engine: engine, rules: rules);
      if (mounted && _error != null) setState(() => _error = null);
    } on Object catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _file(String key) async {
    final paths = await WindowControls.pickOpenFiles(multiple: false);
    if (mounted && paths.isNotEmpty) await _save(key, rules: paths.first);
  }

  String _defaultName(BuildContext context, String? value) {
    final l10n = context.l10n;
    if (value == null) return l10n.modelsDefaultLast;
    final member = _providers.channels.members[value];
    if (member != null && member.alias.isNotEmpty) return member.label;
    if (_providers.resolve(value) case (final provider, final model)) {
      return '${provider.name} · ${provider.labelOf(model)}';
    }
    if (value == 'default') return l10n.modelsBuiltinDefault;
    return ClaudeCodeKernel.localModelLabels[value] ?? value;
  }

  String _auxiliaryName(BuildContext context, String? value) {
    final l10n = context.l10n;
    if (value == null) return l10n.modelsAuxiliaryAuto;
    if (value == builtinProviderId) {
      // Not there on BaoCode's own core: automatic in its place.
      return _providers.builtinAvailable
          ? l10n.modelsAuxiliaryBuiltin
          : l10n.modelsAuxiliaryAuto;
    }
    return _defaultName(context, value);
  }

  /// The auxiliary model: what titles and commit messages ask.
  Widget _auxiliaryRow(BuildContext context) {
    final l10n = context.l10n;
    final current = _providers.auxiliaryModel;
    final shown = _auxiliaryName(context, current);
    void set(String? model) => unawaited(_providers.setAuxiliaryModel(model));
    return SettingsRow(
      label: l10n.modelsAuxiliary,
      trailing: SettingsDropdown(
        current: shown,
        semanticLabel: l10n.modelsChoiceLabel(l10n.modelsAuxiliary, shown),
        entries: () => auxiliaryModelEntries(
          l10n,
          _providers,
          current: current,
          onPick: set,
        ),
      ),
    );
  }

  /// The image model: what the agents make pictures with.
  Widget _imageRow(BuildContext context) {
    final l10n = context.l10n;
    final current = _providers.imageModel;
    final models = _providers.imageModels;
    // The default first among them, where it is still there.
    final shown = switch ((current, models.firstOrNull)) {
      (_, null) => l10n.modelsImageNone,
      (final String picked, (:final provider, :final model))
          when modelRef(provider.id, model.id) == picked =>
        '${provider.name} · ${model.displayName}',
      _ => l10n.modelsImageFirst,
    };
    void set(String? model) => unawaited(_providers.setImageModel(model));
    final providers = <ModelProvider>[];
    for (final (:provider, model: _) in models) {
      if (!providers.contains(provider)) providers.add(provider);
    }
    return SettingsRow(
      label: l10n.modelsImage,
      trailing: SettingsDropdown(
        current: shown,
        semanticLabel: l10n.modelsChoiceLabel(l10n.modelsImage, shown),
        entries: () => [
          IdeMenuAction(
            l10n.modelsImageFirst,
            checked: current == null,
            enabled: models.isNotEmpty,
            onSelected: () => set(null),
          ),
          if (providers.isNotEmpty) const IdeMenuSeparator(),
          for (final provider in providers)
            IdeMenuAction(
              provider.name,
              checked: parseModelRef(current)?.provider == provider.id,
              submenu: [
                for (final model in provider.imageModels)
                  IdeMenuAction(
                    model.displayName,
                    checked: current == modelRef(provider.id, model.id),
                    onSelected: () => set(modelRef(provider.id, model.id)),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  List<({ModelPlan plan, String ref})> _rows() {
    final result = <({ModelPlan plan, String ref})>[];
    final seen = <String>{};
    final catalog = _providers.channels;
    if (_providers.builtinOffered) {
      for (final ref in {
        'default',
        ...ClaudeCodeKernel.localModelLabels.keys,
      }) {
        result.add((plan: _providers.planFor(ref), ref: ref));
      }
    }
    for (final provider in _providers.enabled) {
      for (final model in provider.enabledModels) {
        final ref = modelRef(provider.id, model.id);
        final channel = catalog.members[ref];
        if (!seen.add(channel?.group ?? ref)) continue;
        result.add((plan: _providers.planFor(ref), ref: ref));
      }
    }
    return result;
  }

  Widget _modelDefaults(
    BuildContext context,
    List<({ModelPlan plan, String ref})> rows,
  ) {
    final l = context.l10n;
    final current = _providers.defaultModel;
    final selected = current == null ? null : _providers.planFor(current).key;
    final shown = _defaultName(context, current);
    return SettingsCard(
      children: [
        SettingsRow(
          label: l.modelsDefault,
          trailing: SettingsDropdown(
            current: shown,
            semanticLabel: l.modelsChoiceLabel(l.modelsDefault, shown),
            entries: () => [
              IdeMenuAction(
                l.modelsDefaultLast,
                checked: current == null,
                onSelected: () => unawaited(_providers.setDefaultModel(null)),
              ),
              if (rows.isNotEmpty) const IdeMenuSeparator(),
              for (final row in rows)
                IdeMenuAction(
                  _defaultName(context, row.ref),
                  checked: row.plan.key == selected,
                  onSelected: () =>
                      unawaited(_providers.setDefaultModel(row.ref)),
                ),
            ],
          ),
        ),
        _auxiliaryRow(context),
        _imageRow(context),
      ],
    );
  }

  Widget _grid(
    BuildContext context,
    Widget name,
    Widget engine,
    Widget rules,
  ) => LayoutBuilder(
    builder: (context, box) {
      final narrow = box.maxWidth < 540;
      final controls = Row(
        children: [
          Expanded(child: engine),
          const SizedBox(width: 12),
          Expanded(child: rules),
        ],
      );
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        child: narrow
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [name, const SizedBox(height: 6), controls],
              )
            : Row(
                children: [
                  Expanded(flex: 4, child: name),
                  const SizedBox(width: 12),
                  Expanded(flex: 6, child: controls),
                ],
              ),
      );
    },
  );

  Widget _row(BuildContext context, ModelPlan plan, String ref, String label) {
    final l = context.l10n;
    final options = plan.options;
    final rules = plan.rulesChoice;
    String profile(String key) => switch (key) {
      'auto' => l.ruleFollow,
      'none' => l.engineNoRules,
      'builtin' => ModelEngine.builtin.label,
      'Claude' => ModelEngine.claude.label,
      'GPT' => ModelEngine.codex.label,
      'Gemini' => ModelEngine.agy.label,
      'OMP' => ModelEngine.omp.label,
      _ => key.split(RegExp(r'[/\\]')).last,
    };
    final engine = options.length <= 2
        ? Text(plan.engine.label, style: SettingsText.description)
        : SettingsDropdown(
            current: plan.engine.label,
            width: double.infinity,
            semanticLabel: '$label · ${l.engineColumn}',
            entries: () => [
              for (final engine in options)
                IdeMenuAction(
                  engine == ModelEngine.auto
                      ? l.engineAuto
                      : engine == ModelEngine.omp
                      ? l.ompApiOption
                      : engine.label,
                  checked: plan.choice == engine,
                  onSelected: () => unawaited(_save(plan.key, engine: engine)),
                ),
            ],
          );
    return KeyedSubtree(
      key: ValueKey('model-plan-${plan.key}'),
      child: _grid(
        context,
        Tooltip(
          message: plan.engine == ModelEngine.omp
              ? '$ref\n${_providers.ompExecutable == null ? l.ompMissing : l.ompBilling}'
              : ref,
          child: Text(
            label,
            style: SettingsText.label,
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
          ),
        ),
        engine,
        SettingsDropdown(
          current: profile(rules),
          width: double.infinity,
          semanticLabel: '$label · ${l.rulesColumn}',
          entries: () => [
            for (final p in SelectsEngine.profiles)
              IdeMenuAction(
                profile(p),
                checked: rules == p,
                onSelected: () => unawaited(_save(plan.key, rules: p)),
              ),
            const IdeMenuSeparator(),
            if (!SelectsEngine.profiles.contains(rules))
              IdeMenuAction(rules, checked: true, enabled: false),
            IdeMenuAction(
              l.ruleBrowse,
              onSelected: () => unawaited(_file(plan.key)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _providers,
    builder: (context, _) {
      final l = context.l10n;
      final rows = _rows();
      final query = _search.text.trim().toLowerCase();
      final visible = rows.where(
        (row) =>
            query.isEmpty ||
            '${row.plan.name} ${row.ref} ${_defaultName(context, row.ref)} ${row.plan.engine.label}'
                .toLowerCase()
                .contains(query),
      );
      final duplicates = <String>{};
      final labels = <String>{};
      for (final row in rows) {
        if (!labels.add(row.plan.name)) duplicates.add(row.plan.name);
      }
      final open = SettingsOpener.maybeOf(context);
      return SettingsPage(
        title: l.modelsTitle,
        children: [
          _modelDefaults(context, rows),
          if (_error case final error?)
            Text(error, style: SettingsText.description),
          if (rows.length > 10 || query.isNotEmpty)
            IdeInputBox(
              controller: _search,
              placeholder: l.modelsSearch,
              semanticsLabel: l.modelsSearch,
              onChanged: (_) => setState(() {}),
            ),
          if (rows.isNotEmpty)
            SettingsCard(
              children: [
                _grid(
                  context,
                  Text(l.modelColumn, style: SettingsText.heading),
                  Text(l.engineColumn, style: SettingsText.heading),
                  Text(l.rulesColumn, style: SettingsText.heading),
                ),
                for (final row in visible)
                  _row(
                    context,
                    row.plan,
                    row.ref,
                    duplicates.contains(row.plan.name) ||
                            parseModelRef(row.ref) == null
                        ? _defaultName(context, row.ref)
                        : row.plan.name,
                  ),
                if (visible.isEmpty) SettingsRow(label: l.modelsNoMatch),
              ],
            ),
          if (rows.isEmpty && open != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: IdeButton(
                label: l.modelsAddProvider,
                onPressed: () => open(SettingsSection.channels),
              ),
            ),
        ],
      );
    },
  );
}
