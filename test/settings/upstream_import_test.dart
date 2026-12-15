import 'dart:io';

import 'package:baocode/l10n/app_localizations.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/models/upstream.dart';
import 'package:baocode/models/upstream_import.dart';
import 'package:baocode/settings/pages/models_page.dart';
import 'package:baocode/settings/pages/upstream_import_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: child),
);

void main() {
  late MemorySecretStore secrets;
  late ModelProviders providers;

  setUp(() {
    secrets = MemorySecretStore();
    providers = ModelProviders.memory(secrets: secrets);
  });

  group('the import', () {
    late List<String?> listedWith;
    setUp(() => listedWith = []);

    Future<String?> run(
      WidgetTester tester,
      String link, {
      String? button,
      String? rename,
      List<String> check = const [],
      String fetchButton = 'Import',
      bool unlisted = false,
    }) async {
      String? result;
      var done = false;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showUpstreamImportDialog(
                  context,
                  UpstreamImport.parse(link)!,
                  providers: providers,
                    list: (provider, key) async {
                    listedWith.add(key);
                    if (unlisted) throw const HttpException('404');
                    return const [
                      RemoteModel('claude-opus-4-1'),
                      RemoteModel('claude-sonnet-4-5'),
                    ];
                  },
                );
                done = true;
              },
              child: const Text('go'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      if (rename != null) {
        await tester.enterText(
          find.byWidgetPredicate(
            (w) => w is EditableText && w.controller.text == 'Alpha',
          ),
          rename,
        );
        await tester.pump();
      }
      await tester.tap(find.text(button ?? 'Cancel').last);
      await tester.pumpAndSettle();
      // Its models got ready for 2s at least: a timer, not a frame, which
      // pumpAndSettle does not wait for.
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      // A new upstream's models, fetched, to check.
      if (find.textContaining('Models of ').evaluate().isNotEmpty) {
        for (final model in check) {
          await tester.tap(find.text(model));
        }
        await tester.pump();
        await tester.tap(find.text(fetchButton).last);
        await tester.pumpAndSettle();
      }
      expect(done, isTrue);
      return result;
    }

    const link =
        'baocode://provider/import?v=1&name=Alpha&protocol=anthropic'
        '&url=https%3A%2F%2Fapi.alpha.example.com&key=sk-alpha-1234567890';

    testWidgets('nothing is added unless the user says yes', (tester) async {
      final id = await run(tester, link);
      expect(id, isNull);
      expect(providers.providers, isEmpty);
    });

    testWidgets('shows what it imports', (tester) async {
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showUpstreamImportDialog(
                context,
                UpstreamImport.parse(link)!,
                providers: providers,
              ),
              child: const Text('go'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('Import an upstream from api.alpha.example.com'), findsOneWidget);
      expect(find.text('Officially listed'), findsNothing);
      expect(find.text('https://api.alpha.example.com'), findsOneWidget);
      expect(find.text('sk-alp…7890'), findsOneWidget);
      expect(find.textContaining('sk-alpha-1234567890'), findsNothing);
    });

    testWidgets('a click beside it leaves it open', (tester) async {
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showUpstreamImportDialog(
                context,
                UpstreamImport.parse(link)!,
                providers: providers,
              ),
              child: const Text('go'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.text('Import Models'), findsOneWidget);
    });

    testWidgets('identifies any provider by its host', (tester) async {
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showUpstreamImportDialog(
                context,
                UpstreamImport.parse(
                  'baocode://provider/import?v=1&protocol=anthropic'
                  '&url=https%3A%2F%2Fapi.gamma.example.com%2Fv1&name=Gamma',
                )!,
                providers: providers,
              ),
              child: const Text('go'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(
        find.text('Import an upstream from api.gamma.example.com'),
        findsOneWidget,
      );
      expect(find.text('Officially listed'), findsNothing);
      expect(find.text('none, add it afterwards'), findsOneWidget);
    });

    testWidgets('added on yes, with the models checked of those it lists, '
        'its key in the keychain', (tester) async {
      final id = await run(
        tester,
        link,
        button: 'Import Models',
        rename: 'My Alpha',
        check: ['claude-sonnet-4-5'],
      );
      expect(listedWith, ['sk-alpha-1234567890']);
      final provider = providers.provider(id)!;
      expect(
        [
          for (final model in provider.models)
            if (model.enabled) model.id,
        ],
        ['claude-sonnet-4-5'],
      );
      expect(provider.name, 'My Alpha');
      expect(provider.baseUrl, 'https://api.alpha.example.com');
      expect(provider.protocol, ProviderProtocol.anthropic);
      expect(provider.disableNonessentialTraffic, isTrue);
      expect(await secrets.read(provider.keyRef), 'sk-alpha-1234567890');
      expect(provider.toJson().toString(), isNot(contains('sk-alpha')));
    });

    testWidgets('its models are got ready for 2s at least, however soon '
        'the upstream answers', (tester) async {
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => showUpstreamImportDialog(
                context,
                UpstreamImport.parse(link)!,
                providers: providers,
                list: (_, _) async => const [RemoteModel('claude-opus-4-1')],
              ),
              child: const Text('go'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Import Models'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1900));
      expect(find.text('Getting your models ready…'), findsOneWidget);
      // Under the upstream's name.
      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('claude-opus-4-1'), findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('Getting your models ready…'), findsNothing);
      expect(find.text('claude-opus-4-1'), findsOneWidget);
    });

    testWidgets('one that cannot list its models is added without', (
      tester,
    ) async {
      final id = await run(
        tester,
        link,
        button: 'Import Models',
        fetchButton: 'Import Without Models',
        unlisted: true,
      );
      final provider = providers.provider(id)!;
      expect(provider.models, isEmpty);
      expect(await secrets.read(provider.keyRef), 'sk-alpha-1234567890');
    });

    testWidgets('nor when the user says no to its models', (tester) async {
      final id = await run(
        tester,
        link,
        button: 'Import Models',
        fetchButton: 'Cancel',
      );
      expect(id, isNull);
      expect(providers.providers, isEmpty);
      expect(await secrets.read('provider.alpha'), isNull);
    });

    testWidgets('one there already gets the new key', (tester) async {
      await providers.save(
        const ModelProvider(
          id: 'alpha',
          name: 'Old Alpha',
          baseUrl: 'https://api.alpha.example.com/v1',
        ),
      );
      final id = await run(tester, link, button: "Update Old Alpha's Key");
      expect(id, 'alpha');
      expect(providers.providers, hasLength(1));
      expect(await secrets.read('provider.alpha'), 'sk-alpha-1234567890');
    });

    testWidgets('or is kept, the import added beside it', (tester) async {
      await providers.save(
        const ModelProvider(
          id: 'alpha',
          name: 'Old Alpha',
          baseUrl: 'https://api.alpha.example.com',
        ),
      );
      final id = await run(tester, link, button: 'Add as New Upstream');
      expect(id, isNot('alpha'));
      expect(providers.providers, hasLength(2));
      expect(await secrets.read('provider.alpha'), isNull);
    });
  });

  testWidgets('an upstream imported opens on Settings → Models', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await providers.save(
      const ModelProvider(
        id: 'gw',
        name: 'Gateway',
        baseUrl: 'https://gw.example.com',
      ),
    );
    ModelsSettingsPage.reveal.value = 'gw';
    await tester.pumpWidget(
      _app(
        ModelsSettingsPage(
          providers: providers,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Connection'), findsOneWidget);
    expect(ModelsSettingsPage.reveal.value, isNull);
  });
}
