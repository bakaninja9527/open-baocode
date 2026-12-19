import 'dart:io';

import 'package:baocode/models/global_rules.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:bao_agent/src/config/memory.dart';
import 'package:bao_agent/src/config/paths.dart';
import 'package:flutter_test/flutter_test.dart';

import 'kernel_models_test.dart' as fixture;

void main() {
  const gateway = ModelProvider(
    id: 'mix',
    name: 'Gateway',
    protocol: ProviderProtocol.openaiChat,
    baseUrl: 'https://example.com/v1',
    models: [
      ProviderModel(id: 'gpt-5', contextWindow: 200000),
      ProviderModel(id: 'claude-sonnet', contextWindow: 200000),
      ProviderModel(id: 'gemini-4', contextWindow: 200000),
    ],
  );
  late Directory dir;
  late ModelProviders store;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('bao-rule-');
    store = ModelProviders.memory(providers: [gateway]);
  });
  tearDown(() {
    store.dispose();
    dir.deleteSync(recursive: true);
  });
  File file(String name, String text) => File('${dir.path}/$name')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);
  test('per-model overrides take precedence over old provider defaults, then inherit the actual engine', () async {
    await store.setAutoRules(false);
    const gpt = '@mix/gpt-5';
    const other = '@mix/gemini-4';
    String path(String ref) => store.profilePath(store.planFor(ref).profile);
    expect(path(gpt), isEmpty);
    await store.setGlobalRule('GPT', '~/gpt.md');
    await store.setGlobalRule('Claude', '~/cli.md');
    await store.setGlobalRule('builtin', '~/built-in.md');
    await store.setGlobalRule('Gemini', '~/gemini.md');
    // This provider only speaks Chat Completions. Its GPT alias cannot run
    // on native Codex, so its files follow the actual fallback engine.
    final inherited = path(gpt);
    expect(inherited, anyOf('~/cli.md', '~/built-in.md'));
    expect(path(other), inherited);
    await store.setGlobalRule('provider:mix', '~/provider.md');
    await store.setGlobalRule(gpt, '~/specific.md');
    expect(path(gpt), '~/specific.md');
    expect(path(other), '~/provider.md');
    await store.setGlobalRule(gpt, '');
    expect(path(gpt), '~/provider.md');
    await store.setGlobalRule('provider:mix', '');
    expect(path(gpt), inherited);
  });
  test(
    'read original on demand, append project text, handle missing and empty',
    () async {
      final f = file('含 空格.md', 'alpha');
      final a = await GlobalRules.load(f.path);
      expect(a.appendTo('project'), endsWith('project'));
      final stamp = GlobalRules.stamp(f.path);
      f.writeAsStringSync('beta changed');
      expect(GlobalRules.stamp(f.path), isNot(stamp));
      expect((await GlobalRules.load(f.path)).text, 'beta changed');
      f.writeAsStringSync('');
      expect((await GlobalRules.load(f.path)).problem, 'empty');
      f.deleteSync();
      expect((await GlobalRules.load(f.path)).problem, 'missing');
      expect((await GlobalRules.load('relative.md')).problem, 'path');
      expect((await GlobalRules.load(GlobalRules.claude)).native, isTrue);
    },
  );
  test(
    'project memory survives global replacement without ancestor leakage',
    () {
      final home = dir.path;
      file('.claude/CLAUDE.md', 'old_global');
      file('.claude/rules/private.md', 'old_rule');
      file('project/CLAUDE.md', 'project');
      file('project/.claude/rules/guide.md', 'repo_rule');
      final loader = MemoryLoader(
        AgentPaths(home: home, configDir: '$home/.claude'),
      );
      final values = loader
          .load('$home/project', skipUserRules: true)
          .map((f) => f.content);
      expect(values, containsAll(['project', 'repo_rule']));
      expect(values, isNot(contains('old_global')));
      expect(values, isNot(contains('old_rule')));
      expect(
        loader.load('$home/project').map((f) => f.content),
        contains('old_global'),
      );
    },
  );
  test(
    'same upstream and context, switch replaces rules and resumes history',
    () async {
      final a = file('a.md', 'FIRST_MARKER');
      final b = file('b.md', 'SECOND_MARKER');
      await store.setGlobalRule('GPT', a.path);
      await store.setGlobalRule('Gemini', b.path);
      // These models use the same agent. Explicitly opt into distinct
      // profiles instead of the engine's default for this override test.
      await store.setModelChoice('@mix/gpt-5', rules: 'GPT');
      await store.setModelChoice('@mix/gemini-4', rules: 'Gemini');
      final h = fixture.start(store, {'model': '@mix/gpt-5'});
      addTearDown(h.kernel.dispose);
      Future<void> turn(int i) async {
        h.kernel.send(KernelTurn(id: 'u$i', text: 'test'));
        for (
          var n = 0;
          n < 150 &&
              (h.clis.isEmpty ||
                  h.clis.last.users.isEmpty ||
                  h.clis.last.users.last['uuid'] != 'u$i');
          n++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(h.clis.last.users.last['uuid'], 'u$i');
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
      expect(h.launches.single.systemPrompt, contains('FIRST_MARKER'));
      expect(h.launches.single.settings['claudeMdExcludes'], isNotEmpty);
      expect(h.kernel.switchRestarts('@mix/gemini-4'), isTrue);
      h.kernel.model.select('@mix/gemini-4');
      await turn(2);
      expect(h.launches.last.resume, 's1');
      expect(h.launches.last.systemPrompt, contains('SECOND_MARKER'));
      expect(h.launches.last.systemPrompt, isNot(contains('FIRST_MARKER')));
      b.writeAsStringSync('CHANGED_MARKER');
      await turn(3);
      expect(h.launches.last.systemPrompt, contains('CHANGED_MARKER'));
      h.kernel.model.select('@mix/gpt-5');
      await turn(4);
      expect(h.launches.last.systemPrompt, contains('FIRST_MARKER'));
      expect(h.launches.last.systemPrompt, isNot(contains('CHANGED_MARKER')));
    },
  );
}
