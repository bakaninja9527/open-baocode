import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_code_diff.dart';
import '../../ide/ide_menu.dart';
import '../../ide/ide_modal.dart';
import '../../l10n/l10n.dart';
import '../../settings/pages/settings_dropdown.dart';
import '../../theme/app_theme.dart';
import '../chat_session.dart';
import 'change_review.dart';

void showTurnDiff(BuildContext context, ChatSession session, String turn) {
  unawaited(
    showIdeModal<void>(
      context,
      builder: (_) => TurnDiffDialog(
        request: session.reviewTurns[turn] ?? '',
        read: () => session.freezeChanges(turns: {turn}),
      ),
    ),
  );
}

class TurnDiffDialog extends StatefulWidget {
  const TurnDiffDialog({super.key, required this.request, required this.read});
  final String request;
  final Future<FrozenChanges> Function() read;
  @override
  State<TurnDiffDialog> createState() => _TurnDiffDialogState();
}

class _TurnDiffDialogState extends State<TurnDiffDialog> {
  int index = 0;
  Future<(FrozenChanges, List<String>)> _load() async {
    final snap = await widget.read();
    return (snap, await snap.stale());
  }

  late final _changes = _load();

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final label = TextStyle(fontSize: 12, color: AppColors.textMuted);
    return IdeModal(
      width: 1000,
      height: 680,
      title: l.turnDiff,
      child: FutureBuilder(
        future: _changes,
        builder: (context, result) {
          if (result.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final data = result.data;
          if (data == null) {
            return Center(child: Text(l.turnDiffMissing, style: label));
          }
          final (changes, stale) = data;
          final files = changes.files;
          final file = files.isEmpty ? null : files[index];
          final limits = changes.warnings.toSet();
          final status = <String>[
            if (file != null) ...[
              if (file.missing) l.turnDiffMissing,
              if (file.conflict) l.turnDiffConflict,
              if (file.gap) l.turnDiffGap,
              if (stale.contains(file.path) || stale.contains(file.movedFrom))
                l.turnDiffStale,
              if (file.flags.any(
                const {
                  'partial',
                  'failed',
                  'incomplete',
                  'legacy',
                  'inProgress',
                }.contains,
              ))
                l.turnDiffPartial,
              if (file.kind == 'create') l.turnDiffCreated,
              if (file.kind == 'delete') l.turnDiffDeleted,
              if (file.kind == 'recreate') l.turnDiffRecreated,
              if (file.kind == 'rename') l.turnDiffRenamed,
            ],
            if (limits.contains('shell')) l.turnDiffShell,
            if (limits.contains('excluded')) l.turnDiffExcluded,
            if (limits.difference({
              'shell',
              'excluded',
              'noEvidence',
              'noNetChange',
              'gap',
            }).isNotEmpty)
              l.turnDiffPartial,
          ];
          if (status.isEmpty && file != null) status.add(l.turnDiffObserved);
          String name(int i) {
            final f = files[i];
            final path = f.movedFrom == null
                ? f.path
                : '${f.movedFrom} → ${f.path}';
            return files.length == 1
                ? path
                : '${i + 1}/${files.length}   $path';
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.request.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    widget.request,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: label,
                  ),
                ),
              if (file != null)
                LayoutBuilder(
                  builder: (context, box) => SettingsDropdown(
                    current: name(index),
                    semanticLabel: l.turnDiff,
                    width: box.maxWidth,
                    entries: () => [
                      for (var i = 0; i < files.length; i++)
                        IdeMenuAction(
                          name(i),
                          checked: i == index,
                          onSelected: () {
                            if (mounted) setState(() => index = i);
                          },
                        ),
                    ],
                  ),
                ),
              if (status.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    status.toSet().join(' · '),
                    style: label,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              Expanded(
                child: file == null
                    ? Center(
                        child: Text(
                          limits.contains('noNetChange')
                              ? l.turnDiffEmpty
                              : l.turnDiffMissing,
                          style: label,
                        ),
                      )
                    : file.missing
                    ? const SizedBox.shrink()
                    : IdeCodeDiff(
                        key: ValueKey(index),
                        path: file.path,
                        original: file.before ?? '',
                        modified: file.after ?? '',
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}
