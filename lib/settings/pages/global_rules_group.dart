import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../models/engine_route.dart';
import '../../models/global_rules.dart';
import '../../models/model_providers.dart';
import '../../workspace/window_controls.dart';
import 'settings_widgets.dart';

/// Each engine owns one path. The visible hint is the file that will be
/// detected when no explicit path is set. Only paths are stored.
class GlobalRulesGroup extends StatefulWidget {
  const GlobalRulesGroup({super.key, required this.store});
  final ModelProviders store;
  @override
  State<GlobalRulesGroup> createState() => _GlobalRulesGroupState();
}

class _GlobalRulesGroupState extends State<GlobalRulesGroup> {
  String? error;
  Future<void> _update(Future<void> Function() save) async {
    try {
      await save();
      if (mounted) setState(() => error = null);
    } on Object catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.store,
    builder: (context, _) {
      final store = widget.store;
      final l = context.l10n;
      return SettingsGroup(
        title: l.rulesColumn,
        children: [
          SettingsSwitchRow(
            label: l.ruleAuto,
            description: l.ruleAutoHelp,
            value: store.autoRules,
            onChanged: (enable) => _update(() => store.setAutoRules(enable)),
          ),
          for (final engine in [
            ModelEngine.codex,
            ModelEngine.claude,
            ModelEngine.agy,
            ModelEngine.omp,
            ModelEngine.builtin,
          ])
            EngineFileRow(
              key: ValueKey(engine.profile),
              label: engine.label,
              path: store.globalRules[engine.profile] ?? '',
              detected:
                  store.autoRules && store.globalRules[engine.profile] == null
                  ? GlobalRules.detect(
                      engine == ModelEngine.builtin ? 'Claude' : engine.profile,
                    )
                  : '',
              onSave: (value) =>
                  _update(() => store.setGlobalRule(engine.profile, value)),
            ),
          if (error case final message?) SettingsRow(label: message),
        ],
      );
    },
  );
}

class EngineFileRow extends StatelessWidget {
  const EngineFileRow({
    super.key,
    required this.label,
    required this.path,
    required this.detected,
    required this.onSave,
    this.executable = false,
    this.missingLabel,
    this.invalidExecutable = false,
    this.resetLabel,
  });
  final String label;
  final String path;
  final String detected;
  final Future<void> Function(String) onSave;
  final bool executable;
  final String? missingLabel;
  final bool invalidExecutable;
  final String? resetLabel;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final file = path.isNotEmpty ? path : detected;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: LayoutBuilder(
        builder: (context, box) {
          final stack = box.maxWidth < 500;
          final title = Text(label, style: SettingsText.label);
          final entry = Row(
            children: [
              Expanded(
                child: SettingsTextField(
                  key: ValueKey((label, path)),
                  semanticLabel: label,
                  value: path,
                  hint: detected.isNotEmpty
                      ? detected
                      : executable
                      ? l.engineAuto
                      : l.rulePathHint,
                  onSubmitted: (value) => unawaited(onSave(value)),
                ),
              ),
              IconButton(
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 28,
                ),
                icon: const Icon(Icons.folder_open_outlined, size: 16),
                color: SettingsColors.textSecondary,
                padding: EdgeInsets.zero,
                tooltip: l.ruleBrowse,
                onPressed: () async {
                  final paths = await WindowControls.pickOpenFiles(
                    multiple: false,
                  );
                  if (context.mounted && paths.isNotEmpty) {
                    await onSave(paths.first);
                  }
                },
              ),
              if (path.isNotEmpty)
                IconButton(
                  constraints: const BoxConstraints.tightFor(
                    width: 26,
                    height: 28,
                  ),
                  icon: const Icon(Icons.clear, size: 14),
                  color: SettingsColors.textSecondary,
                  padding: EdgeInsets.zero,
                  tooltip: resetLabel ?? l.ruleClear,
                  onPressed: () => unawaited(onSave('')),
                ),
            ],
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (stack) ...[
                title,
                const SizedBox(height: 6),
                entry,
              ] else
                Row(
                  children: [
                    SizedBox(width: 156, child: title),
                    Expanded(child: entry),
                  ],
                ),
              if (!executable && file.isNotEmpty)
                _RuleStatus(key: ValueKey(file), path: file),
              if (executable && (file.isEmpty || invalidExecutable))
                Text(
                  missingLabel ?? l.engineCliMissing,
                  style: SettingsText.description,
                ),
            ],
          );
        },
      ),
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
      .then((rule) => rule.problem);
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return FutureBuilder<String?>(
      future: status,
      builder: (context, snapshot) {
        final message = switch (snapshot.data) {
          'empty' => l.ruleEmpty,
          'missing' => l.ruleMissing,
          'path' => l.rulePathHint,
          'large' => l.ruleLarge,
          null => null,
          _ => l.ruleUnreadable,
        };
        return message == null
            ? const SizedBox.shrink()
            : Text(message, style: SettingsText.description);
      },
    );
  }
}
