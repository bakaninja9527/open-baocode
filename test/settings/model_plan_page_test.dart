import 'dart:io';

import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/settings/pages/builtin_core_page.dart';
import 'package:baocode/settings/pages/channels_page.dart';
import 'package:baocode/settings/pages/models_page.dart';
import 'package:baocode/settings/pages/settings_dropdown.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/theme/ui_zoom.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<ModelProviders> sampleRoutes() async {
  final store = ModelProviders.memory(
    providers: const [
      ModelProvider(
        id: 'one',
        name: 'Main',
        baseUrl: 'https://main.invalid',
        protocol: ProviderProtocol.openaiResponses,
        models: [
          ProviderModel(id: 'gpt-6.3-astra'),
          ProviderModel(
            id: 'deepseek-v4.1-flash',
            protocol: ProviderProtocol.openaiChat,
          ),
          ProviderModel(
            id: 'claude-opus',
            protocol: ProviderProtocol.anthropic,
          ),
        ],
      ),
      ModelProvider(
        id: 'two',
        name: 'Backup',
        baseUrl: 'https://backup.invalid',
        protocol: ProviderProtocol.openaiResponses,
        models: [
          ProviderModel(id: 'gateway/gpt-6.3-astra-20261201'),
          ProviderModel(
            id: 'gateway/claude-opus',
            protocol: ProviderProtocol.anthropic,
          ),
        ],
      ),
      ModelProvider(
        id: 'google',
        name: 'Google',
        protocol: ProviderProtocol.agy,
        models: [ProviderModel(id: 'gemini-4', label: 'Gemini 4')],
      ),
    ],
  );
  await store.setAutoRules(false);
  for (final entry in {
    '@one/gpt-6.3-astra': 'GPT-6.3 Astra',
    '@two/gateway/gpt-6.3-astra-20261201': 'GPT-6.3 Astra',
    '@one/deepseek-v4.1-flash': 'DeepSeek V4.1 Flash',
    '@one/claude-opus': 'Claude Opus',
    '@two/gateway/claude-opus': 'Claude Opus',
  }.entries) {
    await store.setChannelRule(entry.key, ChannelRule(alias: entry.value));
  }
  await store.setChannelRule(
    'provider:two',
    ChannelRule(
      trust: ChannelRule.fingerprint(store.provider('two')!),
      preset: true,
      priority: 200,
    ),
  );
  return store;
}

void main() {
  late ModelProviders store;
  setUp(() async {
    final finder = ModelProviders.findCodex;
    ModelProviders.findCodex = (_) => '/local/bin/codex';
    addTearDown(() => ModelProviders.findCodex = finder);
    store = await sampleRoutes();
  });
  tearDown(() => store.dispose());

  Future<void> show(
    WidgetTester tester,
    Widget page, {
    double zoom = 1,
    Locale? locale,
  }) async {
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: buildAppTheme(),
        home: Scaffold(
          body: UiZoom(scale: zoom, child: page),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'select a model file, switch engines and restore engine inheritance',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('model-rule-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final path = File('${tmp.path}/standards.md')
        ..writeAsStringSync('shared file');
      final messenger = tester.binding.defaultBinaryMessenger;
      const host = MethodChannel('baocode/window');
      var calls = 0;
      messenger.setMockMethodCallHandler(host, (call) async {
        if (call.method != 'pickOpenFiles') return null;
        expect(call.arguments, {'multiple': false});
        calls++;
        return [path.path];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(host, null));
      await show(tester, ModelsSettingsPage(providers: store));
      expect(find.text('GPT-6.3 Astra'), findsOneWidget);
      expect(find.text('Claude Opus'), findsOneWidget);
      expect(
        find.text('Follow engine'),
        findsNWidgets(store.builtinOffered ? 5 : 4),
      );
      const ref = '@one/gpt-6.3-astra';
      final row = find.byKey(ValueKey('model-plan-${store.planFor(ref).key}'));
      final dropdown = find.descendant(
        of: row,
        matching: find.byType(SettingsDropdown),
      );
      expect(dropdown, findsNWidgets(2));
      Future<void> select(Finder picker, String label) async {
        await tester.ensureVisible(picker);
        await tester.tap(picker);
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      await select(dropdown.last, englishLocalizations.ruleBrowse);
      expect(calls, 1);
      expect(store.planFor(ref).profile, path.path);
      expect(
        store.planFor('@two/gateway/gpt-6.3-astra-20261201').profile,
        path.path,
      );
      expect(store.planFor('@one/claude-opus').profile, 'Claude');
      expect(find.text('standards.md'), findsOneWidget);
      await select(dropdown.first, 'Open-BaoCode');
      expect(store.planFor(ref).engine, ModelEngine.builtin);
      expect(store.planFor(ref).profile, path.path);
      await select(dropdown.last, 'Follow engine');
      expect(store.planFor(ref).profile, 'builtin');
      expect(find.text('standards.md'), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.desktop(),
  );

  testWidgets(
    'local CLI models share the file picker across context variants',
    (tester) async {
      final core = ClaudeCore.current;
      final cache = ClaudeCodeKernel.modelCache;
      ClaudeCore.current = () => ClaudeCore.cli;
      final tmp = Directory.systemTemp.createTempSync('open-local-');
      addTearDown(() {
        ClaudeCore.current = core;
        ClaudeCodeKernel.modelCache = cache;
        tmp.deleteSync(recursive: true);
      });
      await tester.runAsync(() async {
        final storage = GlobalStorage(
          '${tmp.path}/models.json',
          debounce: Duration.zero,
        );
        await storage.load();
        await storage.set(ClaudeCodeKernel.modelCacheKey, [
          {'value': 'opus[1m]', 'displayName': 'Opus long'},
          {'value': 'opus', 'displayName': 'Opus (recommended)'},
          {'value': 'sonnet', 'displayName': 'Sonnet'},
        ]);
        ClaudeCodeKernel.modelCache = storage;
        await store.setModelChoice(
          store.planFor('opus').key,
          rules: '${tmp.path}/opus.md',
        );
      });
      await show(tester, ModelsSettingsPage(providers: store));
      expect(find.text('Opus'), findsOneWidget);
      expect(find.text('Sonnet'), findsOneWidget);
      expect(find.text('opus.md'), findsOneWidget);
      expect(store.planFor('opus[1m]').profile, endsWith('opus.md'));
      expect(store.planFor('sonnet').profile, 'Claude');
      expect(store.planFor(null).key, store.planFor('default').key);
      expect(tester.takeException(), isNull);
    },
  );

  for (final locale in ['zh', 'en', 'vi']) {
    testWidgets('compact model, engine and channel pages at 200% ($locale)', (
      tester,
    ) async {
      for (final page in <Widget>[
        ModelsSettingsPage(providers: store),
        BuiltinCoreSettingsPage(store: store),
        ChannelsSettingsPage(providers: store),
      ]) {
        await show(tester, page, zoom: 2, locale: Locale(locale));
        expect(tester.takeException(), isNull);
      }
    });
  }
}
