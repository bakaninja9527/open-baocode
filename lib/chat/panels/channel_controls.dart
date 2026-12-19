import 'dart:async';

import 'package:flutter/material.dart';

import '../../ide/ide_dialog.dart';
import '../../ide/ide_menu.dart';
import '../../l10n/l10n.dart';
import '../../models/channel_routing.dart';
import '../../settings/pages/settings_dropdown.dart';
import '../../settings/pages/settings_widgets.dart';
import '../../theme/app_theme.dart';

/// Routing decisions live next to the engine and the prompt they affect.
class ChannelControls extends StatefulWidget {
  const ChannelControls({
    super.key,
    required this.channels,
    required this.nativeCodex,
    required this.changed,
  });
  final SelectsChannels channels;
  final bool nativeCodex;
  final VoidCallback changed;

  @override
  State<ChannelControls> createState() => _ChannelControlsState();
}

class _ChannelControlsState extends State<ChannelControls> {
  String? error;
  bool saving = false;

  Future<void> _save(
    FutureOr<void> Function() update, {
    bool confirm = false,
  }) async {
    if (saving || !widget.channels.canSelectChannel) return;
    setState(() => saving = true);
    try {
      if (confirm) {
        final l = context.l10n;
        final choice = await showIdeDialog(
          context,
          message: l.channelUnrestrict,
          detail: l.channelUnrestrictHelp,
          buttons: [l.commonOk],
        );
        if (choice != 0 || !mounted || !widget.channels.canSelectChannel) {
          return;
        }
      }
      await update();
      if (mounted) {
        error = null;
        widget.changed();
      }
    } on Object catch (e) {
      if (mounted) error = e.toString();
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final c = widget.channels;
    final ref = c.selectedChannel;
    final pin = c.pinnedChannel;
    final channels = ref == null ? const <ModelChannel>[] : c.channelsFor(ref);
    final locked = channels.where((item) => item.ref == pin).firstOrNull;
    final last = c.lastChannel;
    final mixed =
        channels.any((item) => item.responses) &&
        channels.any((item) => !item.responses);
    final editable = !saving && c.canSelectChannel;
    final project = ChannelCatalog.normalize(c.projectLocation);
    final inherited = c.projectRestricted && !c.projectManagedHere;
    final muted = TextStyle(
      fontSize: 12,
      height: 1.5,
      color: AppColors.textMuted,
    );

    String name(ModelChannel channel) =>
        '${channel.provider.name} · ${channel.model.id}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Row(
          children: [
            Icon(
              c.restricted ? Icons.lock_outline : Icons.hub_outlined,
              color: c.restricted ? AppColors.accent : AppColors.textMuted,
              size: 15,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                c.restricted ? l.channelRestricted : l.channelAutomaticShort,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          c.restricted ? l.channelPrivateHelp : l.channelSharedHelp,
          style: muted,
        ),
        if (!c.canSelectChannel) Text(l.channelBusy, style: muted),
        if (error case final message?)
          Text(message, style: muted.copyWith(color: AppColors.caution)),
        if (project.isNotEmpty)
          SettingsSwitchRow(
            label: l.channelProject,
            description: inherited ? '${l.ruleInherited} · $project' : project,
            enabled: editable && !inherited,
            value: c.projectRestricted,
            onChanged: (v) =>
                _save(() => c.setProjectRestricted(v), confirm: !v),
          ),
        SettingsSwitchRow(
          label: l.channelPrivate,
          enabled: editable,
          value: c.sessionRestricted,
          onChanged: (v) => _save(
            () => c.setRestricted(v),
            confirm: !v && !c.projectRestricted,
          ),
        ),
        if (pin != null || channels.isNotEmpty)
          SettingsRow(
            label: l.channelLock,
            description: widget.nativeCodex
                ? l.channelCodexHelp
                : mixed
                ? l.channelMixedHelp
                : null,
            trailing: !editable
                ? Text(
                    locked?.provider.name ??
                        (pin == null ? l.channelAuto : l.channelPinBlocked),
                    style: muted,
                  )
                : SettingsDropdown(
                    semanticLabel: l.channelLock,
                    current: pin == null
                        ? l.channelAuto
                        : locked?.provider.name ?? l.channelPinBlocked,
                    width: 208,
                    entries: () => [
                      IdeMenuAction(
                        l.channelAuto,
                        checked: pin == null,
                        onSelected: () => _save(() => c.setChannel(null)),
                      ),
                      for (final channel in channels)
                        IdeMenuAction(
                          name(channel),
                          icon: channel.trusted
                              ? const Icon(Icons.shield_outlined, size: 14)
                              : null,
                          checked: pin == channel.ref,
                          onSelected: () =>
                              _save(() => c.setChannel(channel.ref)),
                        ),
                    ],
                  ),
          ),
        if (pin != null && locked == null || c.restricted && channels.isEmpty)
          Text(
            pin == null ? l.channelBlocked : l.channelPinBlocked,
            style: muted.copyWith(color: AppColors.caution),
          ),
        SettingsSwitchRow(
          label: l.channelExtension,
          enabled: editable,
          value: c.extensionEnabled,
          onChanged: (v) => _save(() => c.setExtension(v)),
        ),
        if (last != null)
          SelectableText(
            '${l.channelActual} · ${name(last)} · ${last.preset ? l.channelPreset : l.channelRaw}',
            style: muted,
          ),
      ],
    );
  }
}
