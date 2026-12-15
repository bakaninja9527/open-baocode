import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../ide/ide_button.dart';
import '../../l10n/l10n.dart';
import '../../link/link_host.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../update/version.dart';
import '../../workspace/editor_launcher.dart' show openExternal;
import '../../workspace/window_header/about_dialog.dart' show aboutIconAsset;
import 'legal_notices.dart';
import 'settings_widgets.dart';

/// Settings → About, including the source revision and offline license.
class AboutSettingsPage extends StatelessWidget {
  const AboutSettingsPage({super.key, this.host});

  /// The phones' link, whose key is the device id; none, none shown.
  final LinkHost? host;

  static final repository = Uri.parse(
    'https://github.com/bakaninja9527/open-baocode',
  );
  static final issues = Uri.parse('$repository/issues');

  void _open(Uri url) => unawaited(openExternal('$url'));

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final changelog = Uri.parse('$repository/releases');
    return SettingsPage(
      title: l10n.settingsSectionAbout,
      lead: Padding(
        padding: const EdgeInsets.fromLTRB(8, 18, 8, 0),
        child: Row(
          // 图标与右侧三行文字整体垂直居中
          children: [
            // 与标题栏、任务栏同一张应用图标，保留原始配色；
            // 图片自带约 10% 透明边，放大到 72 才能与右侧文字块相称
            Image.asset(
              aboutIconAsset,
              width: 72,
              height: 72,
              filterQuality: FilterQuality.high,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'Open-BaoCode',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        l10n.aboutVersion(
                          currentAppVersion.marketing,
                          currentAppVersion.build,
                        ),
                        style: TextStyle(
                          color: AppColors.textFaint,
                          fontSize: 12,
                          fontFamily: AppFonts.mono,
                          fontFamilyFallback: AppFonts.monoFallbacks,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(l10n.aboutTagline, style: SettingsText.lead),
                  if (buildRevision.isNotEmpty)
                    Text(buildRevision, style: SettingsText.lead),
                ],
              ),
            ),
          ],
        ),
      ),
      children: [
        SettingsCard(
          children: [
            SettingsRow(
              label: 'GitHub',
              description: '${repository.host}${repository.path}',
              trailing: IdeButton(
                label: l10n.aboutOpen,
                secondary: true,
                onPressed: () => _open(repository),
              ),
            ),
            SettingsRow(
              label: l10n.aboutLicense,
              description: 'GPL-3.0-only',
              trailing: IdeButton(
                label: l10n.aboutOpen,
                secondary: true,
                onPressed: () => showLegalNotices(context),
              ),
            ),
            SettingsRow(
              label: l10n.aboutChangelog,
              description: l10n.aboutChangelogDetail,
              trailing: IdeButton(
                label: l10n.aboutOpen,
                secondary: true,
                onPressed: () => _open(changelog),
              ),
            ),
            SettingsRow(
              label: l10n.aboutFeedback,
              description: l10n.aboutFeedbackDetail,
              trailing: IdeButton(
                label: l10n.aboutOpen,
                secondary: true,
                onPressed: () => _open(issues),
              ),
            ),
            if (host case final host?) _DeviceIdRow(host: host),
          ],
        ),
      ],
    );
  }
}

/// This computer's id on the network, copied with a click: what a relay
/// that admits only the devices listed needs on its list.
class _DeviceIdRow extends StatefulWidget {
  const _DeviceIdRow({required this.host});

  final LinkHost host;

  @override
  State<_DeviceIdRow> createState() => _DeviceIdRowState();
}

class _DeviceIdRowState extends State<_DeviceIdRow> {
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _copy(String id) {
    unawaited(Clipboard.setData(ClipboardData(text: id)));
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListenableBuilder(
      listenable: widget.host,
      builder: (context, _) {
        final id = widget.host.id;
        if (id.isEmpty) return const SizedBox.shrink();
        return SettingsRow(
          label: l10n.aboutDeviceId,
          below: [
            Text(
              id,
              style: TextStyle(
                color: AppColors.textMuted,
                fontSize: 12,
                fontFamily: AppFonts.mono,
                fontFamilyFallback: AppFonts.monoFallbacks,
              ),
            ),
          ],
          trailing: IdeButton(
            label: _copied ? l10n.mobilePairCopied : l10n.aboutCopy,
            icon: _copied ? Codicons.check : Codicons.copy,
            secondary: true,
            onPressed: () => _copy(id),
          ),
        );
      },
    );
  }
}
