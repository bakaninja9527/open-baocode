import 'dart:io';

import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/l10n/app_localizations_en.dart';
import 'package:baocode/platform/windows_desktop_tool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory project;
  late ClaudeSdkTool tool;
  late List<String> opened;
  late List<String> approved;

  setUp(() async {
    final tmp = await Directory.systemTemp.createTemp('open-bao-window-');
    addTearDown(() => tmp.delete(recursive: true));
    project = await Directory(p.join(tmp.path, 'project')).create();
    opened = [];
    approved = [];
    tool = WindowsDesktopTool.tool(
      () => AppLocalizationsEn(),
      open: (path) async {
        opened.add(path);
        return true;
      },
    );
  });

  Future<Object> invoke(
    String target, {
    String? cwd,
    ApprovalDecision decision = ApprovalDecision.allowOnce,
    Future<void>? cancelled,
  }) => tool.run(
    {'target': target},
    ClaudeSdkCall(
      cwd: cwd ?? project.path,
      cancelled: cancelled,
      ask: (request) async {
        approved.add((request.preview! as TextPreview).text);
        return decision;
      },
    ),
  );

  test('opens the approved project app without executing a shell', () async {
    final exe = File(p.join(project.path, 'Preview & Test.exe'));
    await exe.writeAsString('a test fixture, never executed');
    await invoke(p.basename(exe.path));
    expect(opened, [await exe.resolveSymbolicLinks()]);
    expect(approved, opened);
  });

  test('HTTP targets are passed as one URL to the default browser', () async {
    const url = 'https://example.org/preview?a=1&b=2';
    await invoke(url);
    expect(opened, [url]);
    expect(approved, opened);
  });

  test('a cancelled or refused request cannot open a target', () async {
    const url = 'http://localhost:8080';
    await expectLater(
      invoke(url, decision: ApprovalDecision.deny),
      throwsStateError,
    );
    await expectLater(invoke(url, cancelled: Future.value()), throwsStateError);
    await expectLater(
      tool.run({'target': url}, ClaudeSdkCall(cwd: project.path)),
      throwsStateError,
    );
    expect(opened, isEmpty);
  });

  test(
    'no SSH access, shell strings, non-web schemes or unrelated executables',
    () async {
      expect(tool.offeredIn!('ssh://host/work'), isFalse);
      await expectLater(
        invoke('https://example.org', cwd: 'ssh://host/work'),
        throwsFormatException,
      );
      await File(p.join(project.parent.path, 'outside.exe')).create();
      for (final input in [
        '../outside.exe',
        'relative.cmd',
        'a.exe --flag',
        'https://user:pass@example.org/',
        'file:///C:/test.exe',
        'custom:open',
        r'\\server\share\other.exe',
        'https://example.org/\narg',
      ]) {
        await expectLater(invoke(input), throwsFormatException, reason: input);
      }
      expect(approved, isEmpty);
      expect(opened, isEmpty);
    },
  );

  test(
    'does not follow a project link outside the project',
    () async {
      final outside = File(p.join(project.parent.path, 'outside.exe'));
      await outside.create();
      await Link(p.join(project.path, 'linked.exe')).create(outside.path);
      await expectLater(invoke('linked.exe'), throwsFormatException);
      expect(opened, isEmpty);
    },
    skip: Platform.isWindows,
  ); // Creating a symlink can require admin privileges.
}
