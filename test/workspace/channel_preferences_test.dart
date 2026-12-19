import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import '../workspace_test.dart' show claude, FakeCatalog;

void main() {
  test(
    'privacy survives preferences eviction and re-opening a transcript',
    () async {
      final previous = ModelProviders.current;
      final store = MemoryPreferenceStore({
        'agents': {
          'protected': {SelectsChannels.privateKey: 'true'},
          'locked': {SelectsChannels.pinKey: '@a/model'},
          for (var i = 0; i < 501; i++) 'old-$i': {'mode': 'ask'},
          FakeCatalog.kept.id: {'model': '@a/model'},
        },
      });
      const provider = ModelProvider(
        id: 'a',
        name: 'A',
        protocol: ProviderProtocol.anthropic,
        baseUrl: 'https://test.invalid',
        models: [ProviderModel(id: 'model')],
      );
      final providers = ModelProviders.memory(providers: const [provider]);
      ModelProviders.current = providers;
      addTearDown(() {
        ModelProviders.current = previous;
        providers.dispose();
      });
      await providers.setAutoRules(false);
      await providers.setChannelRule(
        'provider:a',
        ChannelRule(trust: ChannelRule.fingerprint(provider)),
      );
      var titles = 0;
      Workspace create() => Workspace(
        kernels: [claude],
        preferences: store,
        titler: (message, {location, session, model}) async {
          titles++;
          return 'No private requests';
        },
      );
      final first = create();
      await first.load();
      final thread = first.threads.firstWhere(
        (item) => item.record?.id == FakeCatalog.kept.id,
      );
      final session = thread.session;
      await pumpEventQueue();
      session.channels!.setRestricted(true);
      await pumpEventQueue();
      final saved = store.preferences['agents'] as Map;
      expect(saved['protected'][SelectsChannels.privateKey], 'true');
      expect(saved['locked'][SelectsChannels.pinKey], '@a/model');
      expect(saved.containsKey('old-0'), isFalse);
      expect(saved[FakeCatalog.kept.id][SelectsChannels.privateKey], 'true');
      expect(await first.summarizeTitle(thread), isNull);
      expect(titles, 0);
      first.dispose();
      final second = create();
      addTearDown(second.dispose);
      await second.load();
      final restored = second.threads.firstWhere(
        (item) => item.record?.id == FakeCatalog.kept.id,
      );
      expect(second.isRestricted(restored), isTrue);
      expect(restored.session.channels!.restricted, isTrue);
      expect(second.create().session.channels!.restricted, isFalse);
      await pumpEventQueue();
    },
  );
}
