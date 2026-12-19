import 'package:baocode/platform/context_menu.dart';
import 'package:baocode/settings/pages/general_page.dart';
import 'package:baocode/settings/pages/settings_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Settings → General's context menu row: what it shows of the menu, and
/// what its buttons ask.
class _Menu implements ContextMenuInstaller {
  _Menu({this.status_ = ContextMenuStatus.off, this.failure});

  ContextMenuStatus status_;
  final String? failure;
  final List<Object> calls = [];

  @override
  Future<ContextMenuStatus> status() async => status_;

  @override
  Future<void> install(ContextMenuLabels labels) async {
    calls.add(labels);
    if (failure case final failure?) throw ContextMenuException(failure);
    status_ = ContextMenuStatus.on;
  }

  @override
  Future<void> uninstall() async {
    calls.add('uninstall');
    status_ = ContextMenuStatus.off;
  }

  @override
  Future<void> Function()? get openSystemSettings =>
      () async => calls.add('settings');
}

Future<_Menu> _pump(WidgetTester tester, _Menu menu) async {
  tester.view.physicalSize = const Size(1000, 3200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final previous = ContextMenu.debugInstaller;
  addTearDown(() => ContextMenu.debugInstaller = previous);
  ContextMenu.debugInstaller = menu;
  await tester.pumpWidget(
    const MaterialApp(home: Scaffold(body: GeneralSettingsPage())),
  );
  await tester.pumpAndSettle();
  // This card follows the expandable general preferences. Scroll the
  // actual list so the last card is built at any font size.
  final list = find.byType(ListView).first;
  final controller = tester.widget<ListView>(list).controller!;
  controller.jumpTo(controller.position.maxScrollExtent);
  await tester.pumpAndSettle();
  return menu;
}

Finder menuStatus(String status) => find.descendant(
  of: find.byWidgetPredicate(
    (w) => w is SettingsRow && w.label.endsWith('Context Menu'),
  ),
  matching: find.text(status),
);

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.ensureVisible(find.text(label));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
}

void main() {
  final mac = TargetPlatformVariant.only(TargetPlatform.macOS);
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  testWidgets('macOS: Finder\'s, turned on with its items named, off, and '
      'System Settings\' extensions a button away', (tester) async {
    final menu = await _pump(tester, _Menu());
    expect(find.text('Finder Context Menu'), findsOneWidget);
    expect(menuStatus('Off'), findsOneWidget);

    await _tap(tester, 'Turn On');
    await tester.pumpAndSettle();
    expect(menu.calls, [
      (agent: 'Open with Open-BaoCode', ide: 'Open with Fast Ide'),
    ]);
    expect(menuStatus('On'), findsOneWidget);

    await _tap(tester, 'Turn Off');
    await tester.pumpAndSettle();
    expect(menu.calls.last, 'uninstall');
    expect(menuStatus('Off'), findsOneWidget);

    await _tap(tester, 'System Settings…');
    await tester.pump();
    expect(menu.calls.last, 'settings');
  }, variant: mac);

  testWidgets('Windows: Explorer\'s; what failed is told under it', (
    tester,
  ) async {
    await _pump(tester, _Menu(failure: 'Access is denied.'));
    expect(find.text('File Explorer Context Menu'), findsOneWidget);
    await _tap(tester, 'Turn On');
    await tester.pumpAndSettle();
    expect(
      find.text('Could not change the context menu: Access is denied.'),
      findsOneWidget,
    );
    expect(menuStatus('Off'), findsOneWidget);
  }, variant: windows);

  testWidgets('a build without the Finder extension says so, its buttons '
      'off', (tester) async {
    await _pump(tester, _Menu(status_: ContextMenuStatus.unsupported));
    expect(
      find.text('This build of the app has no Finder extension.'),
      findsOneWidget,
    );
    await _tap(tester, 'Turn On');
    await tester.pumpAndSettle();
    expect(menuStatus('On'), findsNothing);
  }, variant: mac);
}
