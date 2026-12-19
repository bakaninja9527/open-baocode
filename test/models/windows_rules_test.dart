import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:baocode/chat/panels/current_prompt.dart';
import 'package:baocode/models/global_rules.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/model_provider.dart';

void main() {
  test(
    'detect user profiles, overrides, plugin and alternate global locations',
    () {
      final tmp = Directory.systemTemp.createTempSync('bao windows 规则 ');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final env = {'USERPROFILE': tmp.path, 'HOME': tmp.path};
      String file(String path, String value) {
        final f = File(p.normalize(p.join(tmp.path, path)))
          ..createSync(recursive: true)
          ..writeAsStringSync(value);
        return f.path;
      }

      String detect(String key) => GlobalRules.detect(key, env: env);
      expect(detect('GPT'), isEmpty);
      final regular = file('.codex/AGENTS.md', 'regular');
      expect(detect('GPT'), regular);
      file('.codex/AGENTS.override.md', '  ');
      expect(detect('GPT'), regular);
      final override = file('.codex/AGENTS.override.md', 'override');
      expect(detect('GPT'), override);
      env['CODEX_HOME'] = p.join(tmp.path, 'custom');
      final custom = file('custom/AGENTS.md', 'custom');
      expect(detect('GPT'), custom);
      final cc = file('.claude/CLAUDE.md', 'Claude');
      expect(detect('Claude'), cc);
      env['CLAUDE_CONFIG_DIR'] = p.join(tmp.path, 'alternative');
      final alt = file('alternative/CLAUDE.md', 'Claude2');
      expect(detect('Claude'), alt);
      final g = file('.gemini/config/GEMINI.md', 'gemini');
      expect(detect('Gemini'), g);
      final personal = file(
        '.gemini/config/plugins/personal-rules/rules/AGENTS.md',
        'personal',
      );
      expect(detect('Gemini'), personal);
      File(personal).deleteSync();
      expect(detect('Gemini'), g);
      expect(detect('unknown'), isEmpty);
    },
  );
  test('auto discovery is optional and manual file always wins', () async {
    const gw = ModelProvider(
      id: 'p',
      name: 'test',
      protocol: ProviderProtocol.codex,
      accounts: [ProviderAccount(id: 'one')],
      models: [ProviderModel(id: 'gpt-test')],
    );
    final s = ModelProviders.memory(providers: const [gw]);
    addTearDown(s.dispose);
    String file() => s.profilePath(
      s.planFor('@p/gpt-test', engine: ModelEngine.codex).profile,
    );
    expect(s.autoRules, isTrue);
    await s.setAutoRules(false);
    expect(file(), isEmpty);
    await s.setGlobalRule('GPT', '~/a.md');
    await s.setAutoRules(true);
    expect(file(), '~/a.md');
    await s.setGlobalRule('provider:p', '~/b.md');
    expect(file(), '~/b.md');
    await s.setGlobalRule('@p/gpt-test', '~/c.md');
    expect(file(), '~/c.md');
    if (Platform.isWindows) {
      expect(
        GlobalRules.expand(r'%USERPROFILE%\.codex\AGENTS.md'),
        GlobalRules.expand(GlobalRules.codex),
      );
    }
  });
  testWidgets('prompt viewer expands actual text and refreshes on demand', (
    tester,
  ) async {
    var count = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PromptInspectorDialog(
            read: () async => {
              'engine': 'Open-BaoCode',
              'live': true,
              'last': true,
              'loadedModel': 'GPT',
              'system': 'SAMPLE_${++count}',
              'path': 'C:/test.md',
              'files': ['project · example.md'],
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('System prompt'), findsOneWidget);
    await tester.tap(find.text('System prompt'));
    await tester.pumpAndSettle();
    expect(find.text('SAMPLE_1'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pumpAndSettle();
    expect(count, 2);
    expect(find.text('SAMPLE_1'), findsNothing);
  });
}
