import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_input.dart';
import '../../ide/ide_modal.dart';
import '../../l10n/l10n.dart';
import '../../models/model_icons.dart';
import '../../models/model_providers.dart';
import '../../models/model_runtime.dart';
import '../../models/upstream.dart';
import '../../models/upstream_import.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import 'model_dialogs.dart';
import 'channels_page.dart';

/// Asks whether to add the upstream a site handed over ([UpstreamImport]):
/// the host, editable name, destination endpoint, protocol
/// requests go, how, and its key masked; then fetches its models ([list])
/// for the user to check those to offer, and adds it with them; or, when it
/// is one there already, gives that one the key. Nothing is added without
/// the user's yes. Completes with the upstream's id; null when the user
/// said no, to either.
Future<String?> showUpstreamImportDialog(
  BuildContext context,
  UpstreamImport import, {
  ModelProviders? providers,
  ModelLister list = listUpstreamModels,
}) async {
  final store = providers ?? ModelProviders.current;
  final l10n = context.l10n;
  final existing = import.existingIn(store.providers);
  final hasKey = import.key.isNotEmpty;
  final buttons = [
    if (existing == null)
      l10n.modelsImportAdd
    else ...[
      hasKey
          ? l10n.modelsImportUpdateKey(existing.name)
          : l10n.modelsImportOpenExisting(existing.name),
      l10n.modelsImportAsNew,
    ],
  ];
  final result = await showIdeModal<(int, String)>(
    context,
    barrierDismissible: false,
    alignment: const Alignment(0, -0.6),
    builder: (context) => _ImportDialog(
      import: import,
      existing: existing?.name,
      buttons: buttons,
    ),
  );
  if (result == null) return null;
  final (button, typed) = result;
  if (existing != null && button == 0) {
    if (hasKey) await store.setKey(existing.id, import.key);
    return existing.id;
  }
  final name = typed.trim().isEmpty ? import.name : typed.trim();
  final id = store.newId(name);
  final provider = UpstreamImport(
    name: name,
    protocol: import.protocol,
    baseUrl: import.baseUrl,
  ).toProvider(id);
  if (!context.mounted) return null;
  final models = await showFetchModelsDialog(
    context,
    provider: provider,
    key: () async => hasKey ? import.key : null,
    list: list,
    apply: context.l10n.modelsImportFinish,
    skip: context.l10n.modelsImportWithoutModels,
    loading: context.l10n.modelsImportPreparing,
    // The site, and the upstream's name, while its models are got.
    loadingLead: Row(
      children: [
        _SiteLogo(import: import, size: 28),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: themeColors['editorWidget.foreground'],
            ),
          ),
        ),
      ],
    ),
    minLoading: const Duration(seconds: 2),
  );
  if (models == null) return null;
  await store.save(provider.copyWith(models: models));
  if (hasKey) await store.setKey(id, import.key);
  return id;
}

/// The import's dialog, in the IDE's dialog's chrome (see `ide_dialog.dart`):
/// the site at the top, what is imported as a form, the buttons, Cancel
/// last. Pops with the button chosen and the name typed; null when
/// dismissed.
class _ImportDialog extends StatefulWidget {
  const _ImportDialog({
    required this.import,
    required this.existing,
    required this.buttons,
  });

  final UpstreamImport import;

  /// The name of the upstream it is there as already.
  final String? existing;
  final List<String> buttons;

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  late final _name = TextEditingController(text: widget.import.name);
  var _closed = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// Once: Enter in the name is both a shortcut here and its submission.
  void _close(int? button) {
    if (_closed) return;
    _closed = true;
    Navigator.pop(context, button == null ? null : (button, _name.text));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = themeColors;
    final import = widget.import;
    final foreground = colors['editorWidget.foreground'];
    final dim = colors['descriptionForeground'];
    final width = math.max(
      480.0,
      math.min(560.0, MediaQuery.sizeOf(context).width * .9),
    );

    Widget field(String label, Widget value) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          SizedBox(
            width: 56,
            child: Text(label, style: TextStyle(fontSize: 12, color: dim)),
          ),
          Expanded(child: value),
        ],
      ),
    );
    Widget text(String value, {Color? color}) => SelectableText(
      value,
      maxLines: 1,
      style: TextStyle(fontSize: 13, color: color ?? foreground),
    );
    Widget note(IconData icon, String value) => Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 14, color: dim),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              value,
              style: TextStyle(fontSize: 12, height: 18 / 12, color: dim),
            ),
          ),
        ],
      ),
    );

    final buttons = [...widget.buttons, l10n.commonCancel];
    final buttonOrder = [for (var i = buttons.length - 1; i >= 0; i--) i];
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => _close(null),
        const SingleActivator(LogicalKeyboardKey.enter): () => _close(0),
      },
      child: Focus(
        autofocus: true,
        child: IdeModal(
          width: width,
          alignment: const Alignment(0, -0.4),
          title: l10n.modelsImportTitle(import.host),
          onClose: () => _close(null),
          handleEscape: false,
          autofocusScope: false,
          footer: Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final index in buttonOrder)
                IdeButton(
                  label: buttons[index],
                  secondary: index > 0,
                  onPressed: () =>
                      _close(index == buttons.length - 1 ? null : index),
                ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _SiteLogo(import: import),
                  const SizedBox(width: 12),
                  Expanded(
                    child: field(
                      l10n.modelsImportNamePlaceholder,
                      IdeInputBox(
                        controller: _name,
                        placeholder: import.name,
                        autofocus: true,
                        semanticsLabel: l10n.modelsImportNamePlaceholder,
                        onSubmitted: (_) => _close(0),
                      ),
                    ),
                  ),
                ],
              ),
              field(
                l10n.modelsImportProtocol,
                text(
                  ChannelsSettingsPage.protocolName(context, import.protocol),
                ),
              ),
              field(l10n.modelsImportUrl, text(import.baseUrl)),
              field(
                l10n.modelsImportKeyLabel,
                import.key.isEmpty
                    ? text(l10n.modelsImportNoKey, color: dim)
                    : text(import.maskedKey),
              ),
              const SizedBox(height: 10),
              if (widget.existing case final name?)
                note(Codicons.info, l10n.modelsImportExisting(name)),
            ],
          ),
        ),
      ),
    );
  }
}

/// The import host icon, falling back to a globe.
class _SiteLogo extends StatelessWidget {
  const _SiteLogo({required this.import, this.size = 40});

  final UpstreamImport import;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = themeColors;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: colors['list.hoverBackground'],
        borderRadius: BorderRadius.circular(size / 4),
      ),
      child: ProviderIconView(
        icon: null,
        site: UpstreamUrls.parse(import.baseUrl),
        size: size * .55,
        color: colors['descriptionForeground'],
      ),
    );
  }
}
