import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_modal.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../chat_session.dart';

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
      builder: (_) => PromptInspectorDialog(read: inspector.inspectPrompt),
    ),
  );
}

class PromptInspectorDialog extends StatefulWidget {
  const PromptInspectorDialog({super.key, required this.read});
  final Future<Map<String, Object?>> Function() read;
  @override
  State<PromptInspectorDialog> createState() => _PromptInspectorDialogState();
}

class _PromptInspectorDialogState extends State<PromptInspectorDialog> {
  late Future<Map<String, Object?>> snapshot = widget.read();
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
            return Center(child: Text(l.promptRemote, style: muted));
          }
          final live = data['live'] == true;
          final external = data['external'] == true;
          String text(String k) => data[k]?.toString() ?? '';
          final files = (data['files'] as List? ?? const []).join('\n');
          final sections = <String, String>{
            if (text('rules').isNotEmpty) l.promptRuleText: text('rules'),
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
              SelectableText(
                [
                  if (text('engine').isNotEmpty) text('engine'),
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
