import 'dart:io';

import 'package:baocode/chat/panels/channel_controls.dart';
import 'package:baocode/chat/panels/current_prompt.dart';
import 'package:baocode/kernel/claude_code/claude_haiku.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/channel_session.dart';
import 'package:baocode/models/launch_environment.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/model_runtime.dart';
import 'package:baocode/settings/pages/model_channels_group.dart';
import 'package:baocode/settings/pages/settings_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'kernel_models_test.dart' show start;

const a = ModelProvider(
  id: 'a',
  name: 'Public',
  baseUrl: 'https://a.invalid',
  protocol: ProviderProtocol.anthropic,
  models: [
    ProviderModel(id: 'standalone-1'),
    ProviderModel(id: 'claude-opus'),
    ProviderModel(id: 'standalone-2'),
  ],
  env: {
    'ANTHROPIC_BASE_URL': 'https://unwanted.invalid',
    'ANTHROPIC_AUTH_TOKEN': 'other',
    'CLAUDE_CODE_USE_BEDROCK': 'true',
    'HTTPS_PROXY': 'http://unwanted.invalid',
  },
);
const b = ModelProvider(
  id: 'b',
  name: 'Internal',
  baseUrl: 'https://b.invalid',
  protocol: ProviderProtocol.anthropic,
  models: [ProviderModel(id: 'vendor/claude-opus-20261201')],
);
const mainRef = '@a/claude-opus';
const otherRef = '@b/vendor/claude-opus-20261201';

void main() {
  late ModelProviders providers;
  late ChannelSession choice;
  var idle = true;
  final previous = ModelProviders.current;
  final overrides = HttpOverrides.current;
  setUp(() async {
    HttpOverrides.global = null;
    providers = ModelProviders.memory(providers: const [a, b]);
    ModelProviders.current = providers;
    await providers.setAutoRules(false);
    idle = true;
    choice = ChannelSession(
      providers: providers,
      location: () => '/p',
      folders: () => const ['/q/src'],
      isIdle: () => idle,
      selected: () => mainRef,
      changed: () {},
      policyChanged: () {},
      settings: const {},
    );
  });
  tearDown(() async {
    choice.close();
    await stopModelProxy();
    providers.dispose();
    ModelProviders.current = previous;
    HttpOverrides.global = overrides;
  });
  Future<void> group() async {
    await providers.setGroupAutomatically(true);
    await providers.setChannelRule(
      'provider:b',
      ChannelRule(priority: 5, trust: ChannelRule.fingerprint(b)),
    );
  }

  test(
    'project and conversation restrictions combine, saved locks cannot broaden',
    () async {
      await group();
      choice.setChannel(mainRef);
      choice.setExtension(false);
      final scope = choice.start(mainRef, 'not added')!;
      expect(scope.template, isEmpty);
      expect(scope.candidates(mainRef).single.provider.id, 'a');
      await providers.setProjectRestricted('/q', true);
      expect(scope.candidates(mainRef), isEmpty);
      expect(choice.restricted, isTrue);
      expect(choice.projectManagedHere, isFalse);
      expect(() => choice.setChannel(mainRef), throwsArgumentError);
      choice.setChannel(null);
      expect(scope.closed, isTrue);
      expect(choice.eligible(mainRef), otherRef);
      choice.setChannel(otherRef);
      choice.setRestricted(true);
      await providers.setProjectRestricted('/q', false);
      expect(choice.restricted, isTrue);
      expect(choice.savedChannels, {
        SelectsChannels.privateKey: 'true',
        SelectsChannels.pinKey: otherRef,
        SelectsChannels.groupKey: 'group:claude-opus',
        SelectsChannels.templateKey: 'false',
      });
      idle = false;
      expect(() => choice.setChannel(null), throwsStateError);
      expect(() => choice.setRestricted(false), throwsStateError);
      final session = start(providers, {
        'model': mainRef,
        ...choice.savedChannels,
      });
      addTearDown(session.kernel.dispose);
      expect(session.kernel.model.selected, otherRef);
      expect(session.kernel.channels.restricted, isTrue);
      expect(session.kernel.channels.extensionEnabled, isFalse);
      await providers.setChannelRule('provider:b', const ChannelRule());
      expect(session.kernel.model.selected, isNull);
      expect(session.kernel.model.options, isEmpty);
    },
  );

  test(
    'one logical picker item, scheduled extension only on the scoped request',
    () async {
      await group();
      final tmp = await Directory.systemTemp.createTemp('open-channel');
      addTearDown(() async => tmp.delete(recursive: true));
      final rule = File('${tmp.path}/template.md')
        ..writeAsStringSync('shared model rules');
      await providers.setGlobalRule('group:claude-opus', rule.path);
      final session = start(providers, const {'model': mainRef});
      final kernel = session.kernel;
      addTearDown(kernel.dispose);
      final options = kernel.model.options;
      expect(options.where((o) => o.label == 'Claude-opus').single.id, mainRef);
      expect(
        options.where((o) => o.group?.id == 'a').map((o) => o.id),
        containsAll(['@a/standalone-1', '@a/standalone-2']),
      );
      expect(options.first.group, isNull);
      kernel.prepare();
      for (var i = 0; i < 200 && session.launches.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(session.launches, hasLength(1), reason: '${kernel.health}');
      final launch = session.launches.single;
      expect(launch.channelScope!.template, contains('shared model rules'));
      expect(launch.instructions, isNot(contains('shared model rules')));
      expect(
        launch.env!['ANTHROPIC_BASE_URL'],
        startsWith('http://127.0.0.1:'),
      );
      expect(launch.env!['ANTHROPIC_AUTH_TOKEN'], isNot('other'));
      expect(launch.env!['CLAUDE_CODE_USE_BEDROCK'], isEmpty);
      expect(launch.env!.keys, isNot(contains('HTTPS_PROXY')));
      final candidates = launch.channelScope!.candidates(mainRef);
      expect(candidates.map((c) => c.ref), [otherRef, mainRef]);
      launch.channelScope!.onSelected!(candidates.first);
      expect((await kernel.inspectPrompt())['channel'], 'Internal');
      kernel.channels.setRestricted(true);
      expect(kernel.model.selected, otherRef);
      expect(launch.channelScope!.closed, isTrue);
      expect(kernel.model.options.single.id, otherRef);
      await providers.setChannelRule('provider:b', const ChannelRule());
      expect(kernel.model.options, isEmpty);
    },
  );

  test(
    'removing an original selection never sends a thread to a different model',
    () async {
      await group();
      final session = start(providers, const {'model': mainRef});
      final kernel = session.kernel;
      addTearDown(kernel.dispose);
      expect(kernel.channels.logicalModel, 'group:claude-opus');
      final saved = {'model': mainRef, ...kernel.channels.savedChannels};
      await providers.remove('a');
      expect(kernel.model.selected, otherRef);
      final reopened = start(providers, saved).kernel;
      addTearDown(reopened.dispose);
      expect(reopened.model.selected, otherRef);
      await providers.save(
        const ModelProvider(
          id: 'unrelated',
          name: 'Another',
          baseUrl: 'https://other.invalid',
          protocol: ProviderProtocol.anthropic,
          models: [ProviderModel(id: 'other-model')],
        ),
      );
      await providers.remove('b');
      expect(kernel.channels.selectedChannel, isNull);
      expect(reopened.channels.selectedChannel, isNull);
      reopened.prepare();
      await pumpEventQueue();
      expect(reopened.health.noModel, isTrue);
      reopened.model.select('@unrelated/other-model');
      expect(reopened.channels.logicalModel, isNull);
      expect(reopened.model.selected, '@unrelated/other-model');
    },
  );

  test('an untrusted auxiliary model cannot summarize private files', () async {
    await providers.setProjectRestricted('/p', true);
    await expectLater(
      askClaudeHaiku(
        'describe',
        'a private diff',
        model: mainRef,
        location: '/p/src',
      ),
      throwsA(
        isA<ClaudeHaikuException>().having(
          (e) => e.message,
          'message',
          contains('trusted'),
        ),
      ),
    );
    expect(
      () => launchEnvironment(provider: a, model: 'claude-opus', managed: true),
      throwsStateError,
    );
  });

  Future<void> render(WidgetTester tester, Widget child) async {
    await tester.binding.setSurfaceSize(const Size(840, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: child)),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('channel editor writes only the selected destination and model', (
    tester,
  ) async {
    await render(tester, ModelChannelsGroup(store: providers, provider: b));
    await tester.tap(find.text('Channel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Trusted channel'));
    await tester.pumpAndSettle();
    expect(providers.channels.members[otherRef]!.trusted, isTrue);
    expect(providers.channels.members[mainRef]!.trusted, isFalse);
    await tester.tap(find.text('Server preset'));
    await tester.pumpAndSettle();
    expect(providers.channels.members[otherRef]!.preset, isTrue);
    Finder field(String name) => find.descendant(
      of: find.byWidgetPredicate(
        (w) => w is SettingsTextField && w.semanticLabel == name,
      ),
      matching: find.byType(EditableText),
    );
    for (final pair in [
      ('Unified name', 'My Opus'),
      ('Channel priority', '7'),
      ('Model cost', '0.3'),
    ]) {
      await tester.enterText(field(pair.$1), pair.$2);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
    }
    final saved = providers.channels.members[otherRef]!;
    expect(saved.label, 'My Opus');
    expect(saved.cost, 0.3);
    expect(saved.priority, 7);
    expect(find.text('My Opus'), findsWidgets);
    await tester.tap(find.text('Keep this model separate'));
    await tester.pumpAndSettle();
    expect(providers.channels.members[otherRef]!.alias, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'conversation controls require confirmation before sharing again',
    (tester) async {
      await group();
      await render(
        tester,
        StatefulBuilder(
          builder: (context, refresh) => ChannelControls(
            channels: choice,
            nativeCodex: false,
            changed: () => refresh(() {}),
          ),
        ),
      );
      await tester.tap(find.text('Restrict this conversation'));
      await tester.pumpAndSettle();
      expect(choice.restricted, isTrue);
      expect(choice.channelsFor(mainRef).single.ref, otherRef);
      await tester.tap(find.text('Restrict this conversation'));
      await tester.pumpAndSettle();
      expect(find.text('Allow shared routing?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(choice.restricted, isTrue);
      await tester.tap(find.text('Restrict the whole project'));
      await tester.pumpAndSettle();
      expect(providers.projectRestricted('/p/sub'), isTrue);
      await tester.tap(find.text('Restrict this conversation'));
      await tester.pumpAndSettle();
      expect(choice.sessionRestricted, isFalse);
      expect(choice.restricted, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('server preset is not shown as an effective local rule', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PromptInspectorDialog(
            read: () async => {
              'live': true,
              'loadedModel': 'Opus',
              'preset': true,
              'rules': 'hidden rule',
              'routedTemplate': 'hidden template',
              'system': 'project context',
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Local extension omitted'), findsOneWidget);
    expect(find.text('Local prompt extension'), findsNothing);
    await tester.tap(find.text('System prompt'));
    await tester.pumpAndSettle();
    expect(find.text('project context'), findsOneWidget);
    expect(find.textContaining('hidden'), findsNothing);
  });

  test('pinning a trusted implicit default persists the model but never bypasses later revocation', () async {
    await group();
    await providers.setProjectRestricted('/p', true);
    final session = start(providers, const {});
    final kernel = session.kernel;
    addTearDown(kernel.dispose);
    expect(kernel.model.selected, otherRef);
    kernel.channels.setChannel(otherRef);
    expect(kernel.model.selected, otherRef);
    expect(kernel.channels.storedSelection, otherRef);
    expect(kernel.channels.logicalModel, 'group:claude-opus');
    final settings = kernel.channels.savedChannels;
    final resumed = start(providers, settings);
    addTearDown(resumed.kernel.dispose);
    expect(resumed.kernel.model.selected, otherRef);
    await providers.setChannelRule('provider:b', const ChannelRule());
    for (final k in [kernel, resumed.kernel]) {
      expect(k.channels.selectedChannel, isNull);
      expect(k.channels.pinnedChannel, otherRef);
      expect(k.channels.storedSelection, otherRef);
    }
  });
}
