import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_menu.dart';
import '../../ide/ide_modal.dart';
import '../../models/engine_route.dart';
import '../../models/model_providers.dart';
import '../../settings/pages/settings_dropdown.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../chat_session.dart';
import 'channel_controls.dart';

/// A local-only read, never a message to the model or a transcript entry.
class PromptButton extends StatelessWidget {
  const PromptButton({super.key, required this.session});
  final ChatSession session;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: context.l10n.promptView,
    icon: const Icon(Icons.article_outlined, size: 16),
    color: AppColors.textMuted,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 28, height: 26),
    onPressed: () => showCurrentPrompt(context, session),
  );
}

void showCurrentPrompt(BuildContext context, ChatSession session) {
  final inspector = session.promptInspector;
  if (inspector == null) return;
  unawaited(
    showIdeModal<void>(
      context,
      builder: (_) => PromptInspectorDialog(
        read: inspector.inspectPrompt,
        session: session,
      ),
    ),
  );
}

class PromptInspectorDialog extends StatefulWidget {
  const PromptInspectorDialog({super.key, required this.read, this.session});
  final ChatSession? session;
  final Future<Map<String, Object?>> Function() read;
  @override
  State<PromptInspectorDialog> createState() => _PromptInspectorDialogState();
}

class _PromptInspectorDialogState extends State<PromptInspectorDialog> {
  late Future<Map<String, Object?>> snapshot = widget.read();

  Widget _routing(ChatSession session) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final route = session.routing;
      if (route == null) return const SizedBox.shrink();
      final l = context.l10n;
      String label(ModelEngine e) => e == ModelEngine.auto
          ? '${l.engineAuto} · ${route.effectiveEngine.label}'
          : e.label;
      String rules(String profile) => switch (profile) {
        'auto' => l.ruleModelDefault,
        'none' => l.engineNoRules,
        'GPT' => ModelEngine.codex.label,
        'Claude' => ModelEngine.claude.label,
        'Gemini' => ModelEngine.agy.label,
        'OMP' => ModelEngine.omp.label,
        'builtin' => ModelEngine.builtin.label,
        _ => profile,
      };
      void pick({ModelEngine? engine, String? profile}) {
        if (!mounted || !route.canSelectEngine) return;
        route.selectEngine(engine: engine, rules: profile);
        setState(() => snapshot = widget.read());
      }

      final style = TextStyle(fontSize: 12, color: AppColors.textMuted);
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (route.canSelectEngine)
              Wrap(
                spacing: 20,
                runSpacing: 8,
                children: [
                  if (route.availableEngines.length > 2)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(l.engineSession, style: style),
                        const SizedBox(height: 4),
                        SettingsDropdown(
                          current: label(route.engineChoice),
                          semanticLabel: l.engineSession,
                          entries: () => [
                            for (final e in route.availableEngines)
                              IdeMenuAction(
                                e == ModelEngine.omp
                                    ? l.ompApiOption
                                    : label(e),
                                checked: route.engineChoice == e,
                                onSelected: () => pick(engine: e),
                              ),
                          ],
                        ),
                      ],
                    ),
                  if (route.channels.extensionEnabled)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(l.engineProfile, style: style),
                        const SizedBox(height: 4),
                        SettingsDropdown(
                          current: rules(route.rulesChoice),
                          semanticLabel: l.engineProfile,
                          entries: () => [
                            for (final p in SelectsEngine.profiles)
                              IdeMenuAction(
                                rules(p),
                                checked: route.rulesChoice == p,
                                onSelected: () => pick(profile: p),
                              ),
                          ],
                        ),
                      ],
                    ),
                ],
              ),
            if (route.canSelectEngine && route.availableEngines.length > 2)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(l.engineNext, style: style),
              ),
            if (route.codexUnavailable) Text(l.engineCliMissing, style: style),
            if (route.effectiveEngine == ModelEngine.omp)
              Text(
                ModelProviders.current.ompExecutable == null
                    ? l.ompMissing
                    : l.ompBilling,
                style: style,
              ),
            ChannelControls(
              channels: route.channels,
              nativeCodex: route.effectiveEngine == ModelEngine.codex,
              changed: () => setState(() => snapshot = widget.read()),
            ),
          ],
        ),
      );
    },
  );
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final muted = TextStyle(
      fontSize: 12,
      height: 1.5,
      color: AppColors.textMuted,
    );
    return IdeModal(
      width: 760,
      height: 620,
      title: l.promptView,
      headerTrailing: IconButton(
        tooltip: l.promptReload,
        icon: const Icon(Icons.refresh, size: 16),
        color: AppColors.textMuted,
        onPressed: () {
          final next = widget.read();
          setState(() {
            snapshot = next;
          });
        },
      ),
      child: FutureBuilder<Map<String, Object?>>(
        future: snapshot,
        builder: (context, result) {
          if (result.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final data = result.data;
          if (data == null || data['stale'] == true) {
            return Center(child: Text(l.promptStale, style: muted));
          }
          if (data['remote'] == true) {
            return ListView(
              children: [
                if (widget.session case final session?) _routing(session),
                Text(l.promptRemote, style: muted),
              ],
            );
          }
          final live = data['live'] == true;
          final external = data['external'] == true;
          String text(String k) => data[k]?.toString() ?? '';
          final files = (data['files'] as List? ?? const []).join('\n');
          final skipped = data['preset'] == true;
          final template = text('routedTemplate');
          final sections = <String, String>{
            if (!skipped && template.isNotEmpty)
              l.channelExtension: template
            else if (!skipped && text('rules').isNotEmpty)
              l.promptRuleText: text('rules'),
            if (text('system').isNotEmpty)
              external ? l.promptAppend : l.promptSystem: text('system'),
            if (text('context').isNotEmpty) l.promptContext: text('context'),
            if (text('reminders').isNotEmpty)
              l.promptReminders: text('reminders'),
            if (files.isNotEmpty) l.promptFiles: files,
          };
          return ListView(
            key: ObjectKey(snapshot),
            children: [
              if (widget.session case final session?) _routing(session),
              SelectableText(
                [
                  if (text('engine').isNotEmpty)
                    text('engine')
                  else if (text('engineName').isNotEmpty)
                    text('engineName'),
                  text('loadedModel'),
                ].join('  ·  '),
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                !live
                    ? l.promptPreview
                    : external
                    ? l.promptExternal
                    : data['last'] == true
                    ? l.promptLast
                    : l.promptPrepared,
                style: muted,
              ),
              if (text('model').isNotEmpty)
                SelectableText(
                  '${l.promptActual} · ${text("model")}',
                  style: muted,
                ),
              if (data['pending'] == true) ...[
                const SizedBox(height: 8),
                SelectableText(
                  '${l.promptNext} · ${text("selected")}\n${text("next").isEmpty ? l.ruleUnconfigured : text("next")}',
                  style: muted.copyWith(color: AppColors.accent),
                ),
              ],
              const SizedBox(height: 14),
              if (skipped)
                Text(
                  l.channelSkipped,
                  style: muted.copyWith(color: AppColors.accent),
                ),
              Text(l.ruleTitle, style: muted),
              SelectableText(
                text('path').isEmpty ? l.ruleUnconfigured : text('path'),
                style: TextStyle(
                  fontFamily: AppFonts.mono,
                  fontSize: 12,
                  color: AppColors.textPrimary,
                ),
              ),
              if (data['problem'] != null)
                Text(switch (text('problem')) {
                  'missing' => l.ruleMissing,
                  'empty' => l.ruleEmpty,
                  'large' => l.ruleLarge,
                  _ => l.ruleUnreadable,
                }, style: muted),
              if (data['native'] == true) Text(l.promptNative, style: muted),
              if (external && text('system').isEmpty)
                Text(l.promptNoSnapshot, style: muted),
              const SizedBox(height: 12),
              for (final entry in sections.entries)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(
                    border: Border.all(color: AppColors.borderStrong),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: ExpansionTile(
                    tilePadding: const EdgeInsets.symmetric(horizontal: 12),
                    dense: true,
                    iconColor: AppColors.textMuted,
                    collapsedIconColor: AppColors.textMuted,
                    shape: const Border(),
                    collapsedShape: const Border(),
                    title: Text(
                      entry.key,
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 13,
                      ),
                    ),
                    subtitle: entry.key == l.promptFiles
                        ? null
                        : Text(
                            '≈ ${(entry.value.length / 4).ceil()} tokens',
                            style: muted,
                          ),
                    childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SelectableText(
                        entry.value,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.55,
                          fontFamily: AppFonts.mono,
                          color: themeColors['editor.foreground'],
                        ),
                      ),
                    ],
                  ),
                ),
              Text(l.promptEstimate, style: muted),
            ],
          );
        },
      ),
    );
  }
}
