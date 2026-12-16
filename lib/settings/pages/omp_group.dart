import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_dialog.dart';
import '../../ide/ide_menu.dart';
import '../../kernel/omp/omp_locator.dart';
import '../../l10n/l10n.dart';
import '../../models/model_providers.dart';
import '../../models/omp_file_choice.dart';
import '../../models/omp_policy.dart';
import '../../workspace/window_controls.dart';
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// Optional OMP-specific choices. Channel trust, pinning and rule paths stay
/// in their existing editors, and disabled roles keep their saved bindings.
class OmpSettingsGroup extends StatefulWidget {
  const OmpSettingsGroup({super.key, required this.store});
  final ModelProviders store;

  @override
  State<OmpSettingsGroup> createState() => _OmpSettingsState();
}

class _OmpSettingsState extends State<OmpSettingsGroup> {
  bool _error = false;
  ModelProviders get store => widget.store;

  Future<void> _save(OmpProfile profile) async {
    try {
      await store.setOmpProfile(profile);
      if (mounted) setState(() => _error = false);
    } on Object {
      if (mounted) setState(() => _error = true);
    }
  }

  Future<void> _attach(OmpFileKind kind) async {
    final l = context.l10n;
    try {
      final selection = await WindowControls.pickOpenFiles(
        multiple: kind == OmpFileKind.skill,
      );
      if (!mounted || selection.isEmpty) return;
      final files = await Future.wait([
        for (final file in selection) OmpFileChoice.inspect(file, kind),
      ]);
      if (!mounted) return;
      if (kind != OmpFileKind.skill) {
        final index = await showIdeDialog(
          context,
          message: l.ompTrustHint,
          detail: '${files.single.path}\n\n${l.ompProgramDetail}',
          buttons: [l.ompTrust],
          cancel: l.commonCancel,
        );
        if (!mounted || index != 0) return;
      }
      await _save(files.fold(store.ompProfile, (p, file) => file.apply(p)));
    } on Object {
      if (mounted) setState(() => _error = true);
    }
  }

  Widget _files(OmpFileKind kind, String title, List<String> paths) {
    final l = context.l10n;
    return SettingsRow(
      label: title,
      trailing: IdeButton(
        label: l.ompAttach,
        secondary: true,
        onPressed: () => _attach(kind),
      ),
      below: [
        for (final path in paths)
          _SelectedFile(
            key: ValueKey((kind, path, store.ompProfile.approvals[path])),
            path: path,
            kind: kind,
            approval: store.ompProfile.approvals[path],
            onRemove: () => _save(OmpFileChoice.remove(store.ompProfile, path)),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final exe = store.ompExecutable;
      if (exe == null) return const SizedBox.shrink();
      final l = context.l10n;
      final profile = store.ompProfile;
      final sdk = OmpInstallation.find(exe, Platform.environment);
      if (sdk == null) {
        return SettingsGroup(
          title: 'Oh My Pi',
          children: [SettingsRow(label: l.ompPortableReason)],
        );
      }
      final models = <String, String>{
        OmpProfile.off: l.ompDisabled,
        '': l.ompInherit,
        for (final entry in store.channels.groups.entries)
          if (entry.value.any(OmpGrant.supports))
            entry.key: entry.value.firstWhere(OmpGrant.supports).label,
      };
      Widget role(OmpRole role, String label) {
        final current = profile.choice(role);
        return SettingsRow(
          label: label,
          description: role == OmpRole.advisor ? l.ompCharge : null,
          trailing: SettingsDropdown(
            key: ValueKey(role),
            width: 210,
            current: models[current] ?? l.ompNoRoute,
            semanticLabel: label,
            entries: () => [
              for (final item in models.entries)
                IdeMenuAction(
                  item.value,
                  checked: current == item.key,
                  onSelected: () => unawaited(
                    _save(store.ompProfile.withRole(role, item.key)),
                  ),
                ),
            ],
          ),
        );
      }

      void toggle(String key, bool value) => unawaited(
        _save(OmpProfile.read({...store.ompProfile.toJson(), key: value})),
      );
      return SettingsGroup(
        title: 'Oh My Pi',
        children: [
          SettingsSwitchRow(
            label: l.ompPortable,
            value: profile.compatibility,
            onChanged: (v) => toggle('compatibility', v),
          ),
          if (!profile.compatibility) ...[
            role(OmpRole.task, l.ompTasks),
            role(OmpRole.review, l.ompReview),
            role(OmpRole.advisor, l.ompAdvisor),
            role(OmpRole.helper, l.ompHelper),
            _files(OmpFileKind.skill, 'Skills', profile.skills),
            SettingsSwitchRow(
              label: l.ompLsp,
              value: profile.languageServers,
              onChanged: (v) => toggle('languageServers', v),
              description: l.ompExternal,
            ),
            SettingsSwitchRow(
              label: l.ompTerminal,
              value: profile.terminal,
              onChanged: (v) => toggle('terminal', v),
            ),
            _files(OmpFileKind.extension, l.ompExtensions, profile.extensions),
            _files(OmpFileKind.mcp, l.ompMcp, [
              if (profile.mcp.isNotEmpty) profile.mcp,
            ]),
          ],
          if (_error) SettingsRow(label: l.ompFileInvalid),
        ],
      );
    },
  );
}

class _SelectedFile extends StatefulWidget {
  const _SelectedFile({
    super.key,
    required this.path,
    required this.kind,
    required this.approval,
    required this.onRemove,
  });
  final String path;
  final OmpFileKind kind;
  final String? approval;
  final VoidCallback onRemove;
  @override
  State<_SelectedFile> createState() => _SelectedFileState();
}

class _SelectedFileState extends State<_SelectedFile> {
  late final Future<bool> _approved = OmpFileChoice.inspect(
    widget.path,
    widget.kind,
  ).then((file) => file.hash == widget.approval, onError: (Object _) => false);
  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Tooltip(
              message: widget.path,
              child: Text(
                widget.path,
                style: SettingsText.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            FutureBuilder<bool>(
              future: _approved,
              builder: (_, snapshot) => snapshot.data == false
                  ? Text(
                      context.l10n.ompNeedsApproval,
                      style: SettingsText.description,
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
      IconButton(
        icon: const Icon(Icons.clear, size: 14),
        tooltip: context.l10n.ruleClear,
        constraints: const BoxConstraints.tightFor(width: 28, height: 28),
        padding: EdgeInsets.zero,
        onPressed: widget.onRemove,
      ),
    ],
  );
}
