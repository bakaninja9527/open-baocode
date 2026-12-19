import 'dart:io';

import 'package:baocode/kernel/codex/codex_locator.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter_test/flutter_test.dart';

import 'kernel_models_test.dart' as fixture;

void main() {
  const relay = ModelProvider(
    id: 'mix',
    name: 'Mix',
    baseUrl: 'https://example.invalid',
    protocol: ProviderProtocol.openaiResponses,
    models: [
      ProviderModel(id: 'gpt-6.3-astra'),
      ProviderModel(id: 'claude-3', protocol: ProviderProtocol.anthropic),
      ProviderModel(id: 'gpt-chat', protocol: ProviderProtocol.openaiChat),
      ProviderModel(id: 'deepseek'),
    ],
  );
  const gpt = '@mix/gpt-6.3-astra';
  const claude = '@mix/claude-3';
  late ModelProviders store;
  setUp(() async {
    final finder = ModelProviders.findCodex;
    ModelProviders.findCodex = (p) => p ?? '/usr/local/bin/codex';
    addTearDown(() => ModelProviders.findCodex = finder);
    store = ModelProviders.memory(
      providers: [
        relay,
        const ModelProvider(
          id: 'sub',
          name: 'ChatGPT',
          protocol: ProviderProtocol.codex,
          accounts: [ProviderAccount(id: 'a')],
          models: [ProviderModel(id: 'custom')],
        ),
        const ModelProvider(
          id: 'ant',
          name: 'Google',
          protocol: ProviderProtocol.agy,
          models: [ProviderModel(id: 'gemini-3')],
        ),
      ],
    );
    addTearDown(store.dispose);
    await store.setAutoRules(false);
  });

  test(
    'automatic routing uses protocol and model identity, including aliases',
    () async {
      final h = fixture.start(store, {'model': gpt});
      addTearDown(h.kernel.dispose);
      expect(h.kernel.effectiveEngine, ModelEngine.codex);
      expect(h.kernel.enginesFor(claude), isNot(contains(ModelEngine.codex)));
      h.kernel.model.select('@mix/gpt-chat');
      expect(h.kernel.effectiveEngine, isNot(ModelEngine.codex));
      h.kernel.model.select('@mix/deepseek');
      expect(h.kernel.effectiveEngine, isNot(ModelEngine.codex));
      h.kernel.model.select('@sub/custom');
      expect(h.kernel.effectiveEngine, ModelEngine.codex);
      h.kernel.model.select('@ant/gemini-3');
      expect(h.kernel.effectiveEngine, ModelEngine.agy);
      expect(h.kernel.availableEngines, [ModelEngine.auto, ModelEngine.agy]);
    },
  );

  test('a missing CLI falls back only for auto selection', () async {
    ModelProviders.findCodex = (_) => null;
    final h = fixture.start(store, {'model': gpt});
    addTearDown(h.kernel.dispose);
    expect(h.kernel.codexUnavailable, isTrue);
    expect(h.kernel.effectiveEngine, isNot(ModelEngine.codex));
    h.kernel.selectEngine(engine: ModelEngine.codex);
    expect(h.kernel.effectiveEngine, ModelEngine.codex);
    expect(h.kernel.codexUnavailable, isTrue);
    expect(
      () => h.kernel.selectEngine(rules: 'file:///tmp/credentials'),
      throwsArgumentError,
    );
  });

  test('conversation, model and upstream choices take precedence over automatic routing', () async {
    await store.setEngine('provider:mix', ModelEngine.claude);
    final h = fixture.start(store, {'model': gpt});
    addTearDown(h.kernel.dispose);
    expect(h.kernel.effectiveEngine, ModelEngine.claude);
    await store.setEngine(gpt, ModelEngine.builtin);
    expect(h.kernel.effectiveEngine, ModelEngine.builtin);
    h.kernel.selectEngine(engine: ModelEngine.codex, rules: 'Gemini');
    expect(h.kernel.effectiveEngine, ModelEngine.codex);
    final saved = h.kernel.savedChoices;
    final other = fixture.start(store, {'model': gpt, ...saved});
    addTearDown(other.kernel.dispose);
    expect(other.kernel.rulesChoice, 'Gemini');
    expect(other.kernel.engineChoice, ModelEngine.codex);
    h.kernel.model.select(claude);
    expect(h.kernel.engineChoice, ModelEngine.auto);
    expect(h.kernel.effectiveEngine, ModelEngine.claude);
    await store.setEngine(gpt, ModelEngine.auto);
    await store.setEngine('provider:mix', ModelEngine.auto);
    expect(store.engines, isEmpty);
    await store.setAutoEngine(false);
    h.kernel.model.select(gpt);
    expect(h.kernel.effectiveEngine, isNot(ModelEngine.codex));
  });

  test(
    'a native turn switches back to Claude and resumes without rule leakage',
    () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      for (final group in ['GPT', 'Claude']) {
        final file = File('${dir.path}/$group.md')
          ..writeAsStringSync('${group}_RULE');
        await store.setGlobalRule(group, file.path);
      }
      final h = fixture.start(store, {
        'model': gpt,
        'effort': 'max',
        'fast': 'fast',
      });
      addTearDown(h.kernel.dispose);
      Future<void> turn(int i) async {
        h.kernel.send(KernelTurn(id: 'u$i', text: 'demo'));
        for (
          var n = 0;
          n < 300 &&
              (h.clis.isEmpty ||
                  h.clis.last.users.lastOrNull?['uuid'] != 'u$i');
          n++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(h.clis.last.users.last['uuid'], 'u$i');
        expect(() => h.kernel.selectEngine(rules: 'none'), throwsStateError);
        h.clis.last
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 's1',
            'model': h.launches.last.model,
          })
          ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
        await pumpEventQueue();
      }

      await turn(1);
      expect(h.launches.last.codex?.modelId, 'gpt-6.3-astra');
      expect(h.launches.last.codex?.effort, 'max');
      expect(h.launches.last.codex?.fast, isTrue);
      expect(h.launches.last.env, isNull);
      expect(h.launches.last.instructions, contains('GPT_RULE'));
      expect(h.environments, isEmpty);
      h.kernel.model.select(claude);
      h.kernel.selectEngine(engine: ModelEngine.claude);
      await turn(2);
      expect(h.launches.last.claudeCli, isTrue);
      expect(h.launches.last.resume, 's1');
      expect(h.launches.last.instructions, contains('Claude_RULE'));
      expect(h.launches.last.instructions, isNot(contains('GPT_RULE')));
      h.kernel.selectEngine(rules: 'none');
      await turn(3);
      expect(h.launches.last.ruleExcludes, isNotEmpty);
      expect(h.launches.last.instructions, isNull);
      expect(h.launches, hasLength(3));
    },
  );

  test('Windows discovery checks absolute PATH and the npm shim only', () {
    const npm = r'C:\Users\Ada Lovelace\AppData\Roaming\npm\codex.cmd';
    String? find(String? value) => CodexLocator.find(
      configured: value,
      windows: true,
      env: const {
        'APPDATA': r'C:\Users\Ada Lovelace\AppData\Roaming',
        'PATH': r'.;bin;C:\other',
      },
      exists: (file) => [npm, 'codex.cmd', r'bin\codex.exe'].contains(file),
    );
    expect(find(null), npm);
    expect(find('codex.cmd'), isNull);
    expect(find(r'C:\missing\codex.exe'), isNull);
  });

  test('macOS GUI can find Codex and an explicit local path wins', () {
    String? locate(String? path) => CodexLocator.find(
      configured: path,
      windows: false,
      env: const {'HOME': '/Users/example', 'PATH': '/bin'},
      exists: (file) => [
        '/opt/homebrew/bin/codex',
        '/Users/example/tools/codex',
      ].contains(file),
    );
    expect(locate(null), '/opt/homebrew/bin/codex');
    expect(locate('~/tools/codex'), '/Users/example/tools/codex');
  });
}
