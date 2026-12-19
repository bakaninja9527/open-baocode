import 'dart:async';

import 'package:flutter/material.dart';

import '../ide/ide_modal.dart';
import '../icons/brand_logos.dart';
import '../ide/ide_button.dart';
import '../l10n/l10n.dart';
import '../settings/pages/channels_page.dart' show ChannelsSettingsPage;
import '../settings/settings_dialog.dart' show SettingsOpener, SettingsSection;
import '../settings/user_settings.dart' show GlobalStorage;
import '../theme/app_theme.dart';
import '../tips/welcome_dialog.dart';
import 'model_provider.dart';
import 'model_providers.dart';

/// Show the local channel setup, then hand off to the provider editor.
Future<void> showModelWelcome(
  BuildContext context, {
  ModelProviders? providers,
  void Function(SettingsSection section)? openSettings,
}) {
  final store = providers ?? ModelProviders.current;
  final open = openSettings ?? SettingsOpener.maybeOf(context);
  final name = context.l10n.modelsNewProviderName;
  ModelWelcome.welcomed = true;
  return showWelcomeDialog(
    context,
    builder: (context) => ModelWelcome(
      providers: store,
      addUpstream: open == null
          ? null
          : () async {
              final id = await ChannelsSettingsPage.addUpstream(store, name);
              ChannelsSettingsPage.reveal.value = id;
              if (context.mounted) Navigator.pop(context);
              open(SettingsSection.channels);
            },
    ),
  );
}

class ModelWelcome extends StatefulWidget {
  const ModelWelcome({super.key, required this.providers, this.addUpstream});

  final ModelProviders providers;

  /// Adds an upstream and opens its page in Settings → Channels; no button
  /// without it.
  final Future<void> Function()? addUpstream;

  /// Where [welcomed] is kept (main.dart sets it).
  static GlobalStorage? storage;
  static const welcomedKey = 'models.welcomed';

  /// Whether the welcome has shown, by itself or asked for: it shows by
  /// itself once. As if it had where nothing is kept (a test).
  static bool get welcomed =>
      _welcomed ?? (storage == null || storage!.get<bool>(welcomedKey) == true);
  static bool? _welcomed;

  static set welcomed(bool welcomed) {
    _welcomed = welcomed;
    unawaited(
      storage
          ?.set(welcomedKey, welcomed)
          .catchError((Object error) => debugPrint('$welcomedKey: $error')),
    );
  }

  @override
  State<ModelWelcome> createState() => _ModelWelcomeState();
}

class _ModelWelcomeState extends State<ModelWelcome> {
  bool _adding = false;

  Future<void> _add() async {
    setState(() => _adding = true);
    try {
      await widget.addUpstream!();
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.providers,
    builder: (context, _) {
      final l = context.l10n;
      final store = widget.providers;
      final ready =
          store.resolve(store.defaultModel) ?? store.resolve(store.firstModel);
      final selected = switch (ready) {
        (final provider, final model) =>
          store
                      .channels
                      .members[modelRef(provider.id, model.id)]
                      ?.alias
                      .isNotEmpty ==
                  true
              ? store.channels.members[modelRef(provider.id, model.id)]!.label
              : '${provider.name} · ${provider.labelOf(model)}',
        null => null,
      };
      return IdeModal(
        width: 440,
        headerLeading: BaoCodeLogo(size: 20, color: AppColors.textPrimary),
        title: selected == null
            ? l.modelWelcomeTitle
            : l.modelWelcomeReadyTitle,
        actions: [
          IdeButton(
            label: selected == null ? l.modelWelcomeSkip : l.modelWelcomeStart,
            secondary: selected == null,
            onPressed: () => Navigator.pop(context),
          ),
          if (selected == null && widget.addUpstream != null)
            IdeButton(
              label: l.modelsAddProvider,
              spinning: _adding,
              onPressed: _adding ? null : () => unawaited(_add()),
            ),
        ],
        child: SingleChildScrollView(
          child: Text(
            selected == null
                ? l.modelWelcomeStep
                : l.modelWelcomeReady(selected),
            style: TextStyle(
              fontSize: 13,
              height: 1.5,
              color: AppColors.textPrimary,
            ),
          ),
        ),
      );
    },
  );
}
