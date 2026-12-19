import 'dart:io';

import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter_test/flutter_test.dart';

import 'kernel_models_test.dart' as fixture;

const _gpt = '@one/gpt-6.3-astra';
const _backup = '@two/vendor/gpt-6.3-astra-20261201';
const _chat = '@three/gpt-6.3-astra';
const _deep = '@one/deepseek-v4.1-flash';
const _opus = '@one/claude-opus';
const _agy = '@google/gemini-4';

void main() {
  late ModelProviders store;
  late Directory tmp;
  String file(String id) => File('${tmp.path}/$id.md').path;

  setUp(() async {
    final finder = ModelProviders.findCodex;
    final core = ClaudeCore.current;
    ModelProviders.findCodex = (_) => '/fake/codex';
    ClaudeCore.current = () => ClaudeCore.cli;
    tmp = await Directory.systemTemp.createTemp('open-model-');
    store = ModelProviders.memory(
      providers: const [
        ModelProvider(
          id: 'one',
          name: 'One',
          protocol: ProviderProtocol.openaiResponses,
          baseUrl: 'https://one.invalid',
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
          name: 'Two',
          protocol: ProviderProtocol.openaiResponses,
          baseUrl: 'https://two.invalid',
          models: [ProviderModel(id: 'vendor/gpt-6.3-astra-20261201')],
        ),
        ModelProvider(
          id: 'three',
          name: 'Three',
          protocol: ProviderProtocol.openaiChat,
          baseUrl: 'https://three.invalid',
          models: [ProviderModel(id: 'gpt-6.3-astra')],
        ),
        ModelProvider(
          id: 'google',
          name: 'Google',
          protocol: ProviderProtocol.agy,
          models: [ProviderModel(id: 'gemini-4')],
        ),
      ],
    );
    addTearDown(() async {
      ModelProviders.findCodex = finder;
      ClaudeCore.current = core;
      store.dispose();
      await tmp.delete(recursive: true);
    });
    await store.setGroupAutomatically(true);
    await store.setAutoRules(false);
    for (final id in ['GPT', 'Claude', 'Gemini', 'builtin', 'A', 'B']) {
      await File(file(id)).writeAsString('RULE_$id');
      if (id != 'A' && id != 'B') await store.setGlobalRule(id, file(id));
    }
  });

  test(
    'OMP is opt-in and keeps its own rule file across typed channels',
    () async {
      await store.setGlobalRule('OMP', file('A'));
      final before = store.planFor(_deep);
      expect(before.engine, ModelEngine.claude);
      expect(before.options, contains(ModelEngine.omp));
      expect(store.planFor(_agy).options, isNot(contains(ModelEngine.omp)));
      expect(
        store.planFor(_deep, local: false).options,
        isNot(contains(ModelEngine.omp)),
      );
      expect(store.planFor(null).options, isNot(contains(ModelEngine.omp)));
      await store.setModelChoice(before.key, engine: ModelEngine.omp);
      final next = store.planFor(_deep);
      expect(next.engine, ModelEngine.omp);
      expect(store.profilePath(next.profile), file('A'));
      expect(
        store.planFor(_deep, engine: ModelEngine.claude).profile,
        'Claude',
      );
      await store.setModelChoice(before.key, rules: file('B'));
      expect(
        store.planFor(_deep, engine: ModelEngine.claude).profile,
        file('B'),
      );
      expect(store.planFor(_deep, engine: ModelEngine.omp).profile, file('B'));
      expect(store.planFor(_gpt).engine, ModelEngine.codex);
    },
  );

  for (final (ref, engine) in [
    (_deep, ModelEngine.omp),
    (_gpt, ModelEngine.codex),
  ]) {
    test(
      '${engine.label} startup and exit errors identify the launched engine',
      () async {
        final finder = ModelProviders.findOmp;
        ModelProviders.findOmp = (_) => '/fake/omp';
        addTearDown(() => ModelProviders.findOmp = finder);
        final settings = {
          'model': ref,
          SelectsEngine.engineKey: engine.name,
          SelectsEngine.rulesKey: 'none',
        };
        final first = fixture.start(store, settings, refused: {'initialize'});
        addTearDown(first.kernel.dispose);
        first.kernel.prepare();
        await pumpEventQueue();
        expect(first.launches, hasLength(1));
        expect(first.kernel.health.message, '${engine.label} did not start');
        expect(first.kernel.health.detail, contains('refused'));

        final second = fixture.start(store, settings);
        addTearDown(second.kernel.dispose);
        second.kernel.prepare();
        await pumpEventQueue();
        second.clis.single.push(
          ClaudeExit.message(1, "unknown option '--test'"),
        );
        await pumpEventQueue();
        expect(second.kernel.health.message, '${engine.label} stopped');
        expect(second.kernel.health.detail, contains('--test'));
      },
    );
  }

  test(
    'ACP remains native beside an API channel for the same Gemini ID',
    () async {
      await store.save(
        const ModelProvider(
          id: 'key',
          name: 'Gemini Key',
          protocol: ProviderProtocol.gemini,
          baseUrl: 'https://gemini.invalid',
          models: [ProviderModel(id: 'gemini-4')],
        ),
      );
      const ref = '@key/gemini-4';
      expect(store.planFor(ref).options, contains(ModelEngine.omp));
      expect(store.planFor(_agy).engine, ModelEngine.agy);
      expect(store.planFor(_agy).key, isNot(store.planFor(ref).key));
      expect(store.channels.candidates(ref).map((channel) => channel.ref), [
        ref,
      ]);
      expect(store.channels.candidates(_agy), isEmpty);
      final scope = ChannelScope(
        origin: ref,
        catalog: () => store.channels,
        restricted: () => false,
        mainOnly: true,
      );
      expect(scope.candidates(_gpt), isEmpty);
      expect(scope.candidates(_agy), isEmpty);
      expect(scope.candidates(ref).single.ref, ref);
      scope.close();
      expect(scope.candidates(ref), isEmpty);
    },
  );

  test(
    'engine determines file, including DeepSeek and the native Google CLI',
    () async {
      for (final (ref, engine, rules) in [
        (_gpt, ModelEngine.codex, 'GPT'),
        (_backup, ModelEngine.codex, 'GPT'),
        (_chat, ModelEngine.codex, 'GPT'),
        (_deep, ModelEngine.claude, 'Claude'),
        (_opus, ModelEngine.claude, 'Claude'),
        (_agy, ModelEngine.agy, 'Gemini'),
      ]) {
        final plan = store.planFor(ref);
        expect((plan.engine, plan.profile), (engine, rules));
        final kernel = fixture.start(store, {'model': ref}).kernel;
        addTearDown(kernel.dispose);
        expect(kernel.effectiveEngine, engine);
        expect((await kernel.inspectPrompt())['rules'], 'RULE_$rules');
      }
      ModelProviders.findCodex = (_) => null;
      final fallback = store.planFor(_gpt);
      expect(fallback.engine, ModelEngine.claude);
      expect(fallback.profile, 'Claude');
      expect(fallback.codexMissing, isTrue);
      ClaudeCore.current = () => ClaudeCore.builtin;
      expect(store.planFor(_gpt).profile, 'builtin');
    },
  );

  test(
    'model files win on engine change and reset to the actual engine',
    () async {
      final first = store.planFor(_deep);
      final second = store.planFor(_opus);
      await store.setModelChoice(first.key, rules: file('A'));
      await store.setModelChoice(second.key, rules: file('B'));
      final kernel = fixture.start(store, {'model': _deep}).kernel;
      addTearDown(kernel.dispose);
      expect((await kernel.inspectPrompt())['rules'], 'RULE_A');
      kernel.selectEngine(engine: ModelEngine.builtin);
      expect(kernel.effectiveEngine, ModelEngine.builtin);
      expect((await kernel.inspectPrompt())['rules'], 'RULE_A');
      kernel.model.select(_opus);
      expect((await kernel.inspectPrompt())['rules'], 'RULE_B');
      await store.setModelChoice(second.key, rules: 'auto');
      expect((await kernel.inspectPrompt())['rules'], 'RULE_builtin');
      kernel.selectEngine(engine: ModelEngine.claude);
      expect((await kernel.inspectPrompt())['rules'], 'RULE_Claude');
      kernel.selectEngine(rules: 'GPT');
      kernel.selectEngine(engine: ModelEngine.builtin);
      expect((await kernel.inspectPrompt())['rules'], 'RULE_GPT');
      kernel.selectEngine(rules: 'auto');
      expect((await kernel.inspectPrompt())['rules'], 'RULE_builtin');
    },
  );

  test('a native model stays on its engine and rule across compatible channel pins and priority changes', () async {
    final plan = store.planFor(_gpt);
    await store.setModelChoice(plan.key, rules: file('A'));
    final kernel = fixture.start(store, {'model': _gpt}).kernel;
    addTearDown(kernel.dispose);
    expect(kernel.channels.channelsFor(_gpt).map((c) => c.ref), [
      _gpt,
      _backup,
    ]);
    expect(() => kernel.channels.setChannel(_chat), throwsArgumentError);
    kernel.channels.setChannel(_backup);
    expect(kernel.model.selected, _backup);
    expect(kernel.effectiveEngine, ModelEngine.codex);
    expect((await kernel.inspectPrompt())['rules'], 'RULE_A');
    await store.setChannelRule(
      'provider:three',
      const ChannelRule(priority: 1),
    );
    await store.setChannelRule(
      'provider:two',
      const ChannelRule(preset: true, priority: 2),
    );
    kernel.channels.setChannel(null);
    expect(kernel.effectiveEngine, ModelEngine.codex);
    expect(kernel.channels.channelsFor(_gpt).map((c) => c.ref), [
      _backup,
      _gpt,
    ]);
    expect((await kernel.inspectPrompt())['rules'], 'RULE_A');
    final scope = kernel.channels.start(_gpt, 'RULE_A')!;
    final options = scope.candidates(_gpt);
    expect(options.map((c) => c.ref), [_backup, _gpt]);
    final payload = {'instructions': 'PROJECT_ONLY', 'input': 'user'};
    expect(
      scope.body(payload, options.first, responses: true)['instructions'],
      'PROJECT_ONLY',
    );
    expect(
      scope.body(payload, options.last, responses: true)['instructions'],
      'PROJECT_ONLY\n\nRULE_A',
    );
    expect(payload['instructions'], 'PROJECT_ONLY');
    expect(store.planFor(_backup).rulesChoice, file('A'));
    kernel.selectEngine(engine: ModelEngine.claude);
    expect(kernel.channels.channelsFor(_gpt).first.ref, _chat);
    kernel.channels.setChannel(_chat);
    expect(kernel.effectiveEngine, ModelEngine.claude);
    expect((await kernel.inspectPrompt())['rules'], 'RULE_A');
  });

  test('legacy file overrides and engine pins migrate without rewriting other models', () async {
    await store.setGlobalRule('provider:one', file('B'));
    await store.setGlobalRule(_backup, file('A'));
    await store.setEngine('provider:two', ModelEngine.builtin);
    for (final ref in [_gpt, _backup, _chat]) {
      final plan = store.planFor(ref);
      expect(plan.engine, ModelEngine.builtin);
      expect(plan.profile, file('A'));
    }
    await store.setModelChoice(
      store.planFor(_gpt).key,
      engine: ModelEngine.auto,
      rules: 'auto',
    );
    expect(store.planFor(_backup).engine, ModelEngine.codex);
    expect(store.planFor(_backup).profile, 'GPT');
    expect(store.planFor(_deep).profile, file('B'));
    await store.setChannelRule(_backup, const ChannelRule(separate: true));
    expect(store.planFor(_backup).profile, file('A'));
    expect(store.planFor(_backup).engine, ModelEngine.builtin);
  });
}
