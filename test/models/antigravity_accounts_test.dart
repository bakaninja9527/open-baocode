import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/claude_code/claude_haiku.dart';
import 'package:baocode/models/codex/codex_accounts_io.dart';
import 'package:baocode/models/codex/codex_service.dart';
import 'package:baocode/models/image_api.dart';
import 'package:baocode/models/image_generation_io.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/model_runtime.dart';
import 'package:baocode/models/provider_accounts_io.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ModelProvider legacy;
  late ModelProviders store;
  late CodexAccounts codex;
  late ProviderAccounts accounts;
  late ModelProxy proxy;
  late int hits;
  late int keyReads;
  setUp(() async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    final old = ModelProviders.current;
    hits = keyReads = 0;
    final trap = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${trap.port}';
    trap.listen((request) async {
      hits++;
      await request.drain<void>();
      request.response.statusCode = 500;
      await request.response.close();
    });
    legacy = ModelProvider(
      id: 'old',
      name: 'Previous',
      protocol: ProviderProtocol.antigravity,
      baseUrl: base,
      modelsUrl: '$base/models',
      accounts: const [ProviderAccount(id: 'archived')],
      models: const [
        ProviderModel(id: 'gemini-test'),
        ProviderModel(id: 'sample-image', kind: ModelKind.image),
      ],
    );
    store = ModelProviders.current = ModelProviders.memory(
      providers: [
        legacy,
        ModelProvider(
          id: 'paid',
          name: 'API',
          protocol: ProviderProtocol.gemini,
          baseUrl: base,
          models: const [ProviderModel(id: 'gemini-test')],
        ),
      ],
    );
    await store.setDefaultModel('@old/gemini-test');
    await store.setGroupAutomatically(true);
    codex = CodexAccounts(providers: () => store);
    accounts = ProviderAccounts(providers: () => store, codex: codex);
    proxy = ModelProxy(
      provider: store.provider,
      key: (_) async {
        keyReads++;
        return 'fake';
      },
    );
    addTearDown(() async {
      await proxy.close();
      accounts.dispose();
      codex.close();
      store.dispose();
      ModelProviders.current = old;
      HttpOverrides.global = previous;
      await trap.close(force: true);
      expect(hits, 0);
      expect(keyReads, 0);
    });
  });

  test('archived subscriptions remain readable but cannot refresh, sign in, generate or start agents', () async {
    final saved = store.provider('old')!.toJson();
    expect(legacy.connected, isFalse);
    expect(store.defaultModel, '@old/gemini-test');
    expect(store.enabled.map((e) => e.id), ['paid']);
    expect(store.imageModels, isEmpty);
    expect(
      store.channels.candidates('@paid/gemini-test').map((c) => c.provider.id),
      ['paid'],
    );
    expect(store.channels.candidates('@old/gemini-test'), isEmpty);
    await accounts.refreshUsage(legacy);
    await accounts.refreshAccountUsage(legacy, 'archived');
    expect(accounts.accountFor(legacy), isNull);
    expect(accounts.usage('old', 'archived'), isNull);
    await expectLater(accounts.login('old'), throwsA(isA<CodexException>()));
    await expectLater(
      listUpstreamModels(legacy, null),
      throwsA(isA<UpstreamException>()),
    );
    await expectLater(
      providerLaunchEnvironment(legacy, 'gemini-test'),
      throwsA(isA<UpstreamException>()),
    );
    await expectLater(
      askClaudeHaiku('system', 'task', model: '@old/gemini-test'),
      throwsA(isA<ClaudeHaikuException>()),
    );
    final images = ImageGenerator(
      codex: codex,
      key: (_) async {
        keyReads++;
        return null;
      },
    );
    await expectLater(
      images.generate(
        legacy,
        legacy.models.last,
        const ImageRequest(prompt: 'test'),
      ),
      throwsA(isA<UpstreamException>()),
    );
    expect(store.provider('old')!.toJson(), saved);
  });

  test(
    'direct, role, search and count routes stop before preflight or forwarding',
    () async {
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      for (final provider in ['old', 'paid']) {
        final endpoint = await proxy.endpoint(provider);
        for (final path in ['/v1/messages', '/v1/messages/count_tokens']) {
          final req = await client.postUrl(
            Uri.parse('${endpoint.baseUrl}$path'),
          );
          req.headers.set('authorization', 'Bearer ${endpoint.token}');
          req.write(
            jsonEncode({
              'model': provider == 'old' ? 'gemini-test' : '@old/gemini-test',
              'messages': [
                {'role': 'user', 'content': 'fixture'},
              ],
              'tools': [
                {'type': 'web_search_20250305', 'name': 'web_search'},
              ],
            }),
          );
          final response = await req.close();
          final body = await utf8.decodeStream(response);
          expect(response.statusCode, 410);
          expect(body, contains('ACP'));
        }
      }
    },
  );

  test('opening ACP reuses an empty, independent native provider and changes no defaults', () async {
    final before = store.provider('old')!.toJson();
    final id = await store.openAgyChannel();
    expect(await store.openAgyChannel(), id);
    final native = store.provider(id)!;
    expect(native.protocol, ProviderProtocol.agy);
    expect(native.accounts, isEmpty);
    expect(native.models, isEmpty);
    expect(native.baseUrl, isEmpty);
    expect(store.defaultModel, '@old/gemini-test');
    expect(store.provider('old')!.toJson(), before);
    expect(
      store.channels.members.keys,
      everyElement(isNot(startsWith('@$id/'))),
    );
  });
}
