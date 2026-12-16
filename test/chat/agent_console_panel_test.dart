import 'package:baocode/chat/panels/agent_console_panel.dart';
import 'package:baocode/ide/terminal/terminal_view.dart';
import 'package:baocode/kernel/agent_console.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'console frames preserve non-BMP text and stale handles ignore new input',
    () {
      final frames = <Map<String, Object?>>[];
      final console = AgentConsole('/sample', frames.add);
      final text = '${'A' * 8191}🌿\r';
      console.write(text);
      expect(frames.map((f) => f['value']).join(), text);
      expect(frames.first['value'], hasLength(8191));
      console.write('\x1b[A');
      expect(frames.last, {'action': 'key', 'value': 'up'});
      console.stop();
      expect(frames.last, {'action': 'stop'});
      console.end();
      final count = frames.length;
      console
        ..resize(100, 25)
        ..write('late')
        ..paint(['late'])
        ..stop();
      expect(console.screen, isEmpty);
      expect(frames, hasLength(count));
    },
  );

  testWidgets(
    'the desktop terminal displays only its own screen, keeps input local and detaches without signalling another command',
    (tester) async {
      final left = <Map<String, Object?>>[];
      final right = <Map<String, Object?>>[];
      final a = AgentConsole('/sample', left.add);
      final b = AgentConsole('/sample', right.add);
      addTearDown(a.end);
      addTearDown(b.end);
      Future<void> show(AgentConsole console, {double width = 650}) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: width,
                  child: AgentConsolePanel(console),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
      }

      TerminalView view() =>
          tester.widget<TerminalView>(find.byType(TerminalView));
      String screen() {
        final lines = view().instance.terminal.buffer.lines;
        return [
          for (var i = 0; i < lines.length; i++)
            lines.get(i)?.translateToString(true),
        ].join('\n');
      }

      a.paint(['\x1b[32mREADY_A\x1b[0m', 'Choose: ']);
      b.paint(['READY_B']);
      await show(a);
      expect(screen(), contains('READY_A'));
      expect(view().instance.focusNode.hasFocus, isFalse);
      view().instance.focus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(
        left.any((e) => e['action'] == 'input' && e['value'] == '\r'),
        isTrue,
      );
      await tester.tap(find.byTooltip('Collapse'));
      await tester.pump();
      expect(find.byType(TerminalView), findsNothing);
      await tester.tap(find.byTooltip('Expand'));
      await tester.pump();
      await show(b, width: 330);
      expect(screen(), contains('READY_B'));
      expect(screen(), isNot(contains('READY_A')));
      final count = left.length;
      a.paint(['STALE_A']);
      b.paint([
        'B \x1b[6n',
      ]); // A display row is not an instruction to query the terminal.
      await tester.pump(const Duration(milliseconds: 30));
      expect(screen(), isNot(contains('STALE_A')));
      expect(right.where((e) => e['action'] == 'input'), isEmpty);
      view().instance.writeText('answer\r');
      expect(right.last, {'action': 'input', 'value': 'answer\r'});
      await tester.tap(find.text('Stop'));
      await tester.pump();
      expect(right.last, {'action': 'stop'});
      expect(left, hasLength(count));
      expect(left.where((e) => e['action'] == 'stop'), isEmpty);
      await show(a);
      expect(screen(), contains('STALE_A'));
      a.end();
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );
}
