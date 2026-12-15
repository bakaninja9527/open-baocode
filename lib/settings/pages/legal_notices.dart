import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_modal.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../update/version.dart';

/// Shipped with the app, so reading the license never requires a network.
Future<void> showLegalNotices(BuildContext context) {
  final text = Future.wait([
    rootBundle.loadString('NOTICE.md'),
    rootBundle.loadString('LICENSE'),
  ]);
  return showIdeModal<void>(
    context,
    builder: (context) => IdeModal(
      title: context.l10n.aboutLicense,
      maxWidth: 680,
      onClose: () => Navigator.of(context).pop(),
      actions: [
        IdeButton(
          label: context.l10n.aboutComponents,
          secondary: true,
          onPressed: () => showLicensePage(
            context: context,
            applicationName: 'Open-BaoCode',
            applicationVersion: currentAppVersion.toString(),
          ),
        ),
        IdeButton(
          label: context.l10n.commonClose,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .55,
        child: FutureBuilder<List<String>>(
          future: text,
          builder: (context, snapshot) {
            if (snapshot.hasError) return Text(snapshot.error.toString());
            if (!snapshot.hasData) return const SizedBox.shrink();
            return SingleChildScrollView(
              child: SelectableText(
                snapshot.requireData.join('\n\n'),
                style: TextStyle(
                  color: AppColors.textPrimary,
                  height: 1.45,
                  fontSize: 13,
                ),
              ),
            );
          },
        ),
      ),
    ),
  );
}
