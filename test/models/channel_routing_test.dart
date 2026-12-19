import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/launch_environment.dart';
import 'package:baocode/models/omp_policy.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'offline_search.dart';

const _secret = 'private-project-contents';
const _template = 'shared-local-template';
const _model = 'gpt-6.3-astra';

void main() {
  late ModelProviders providers;
  late ModelProxy proxy;
  late OfflineSearch search;
  late HttpServer server;
  late List<String> hits;
  late List<Map<String, dynamic>> bodies;
  late List<String?> keys;
  late Map<String, FutureOr<void> Function(HttpResponse)> replies;
  late String base;
  late String origin;
  late bool restricted;
  late List<String> selected;

  Future<void> add(
    String id, {
    int priority = 100,
    bool trusted = false,
    double? cost,
    bool preset = false,
    String? model,
    String? alias = 'Astra',
    ProviderProtocol protocol = ProviderProtocol.anthropic,
  }) async {
    final provider = ModelProvider(
      id: id,
      name: id,
      protocol: protocol,
      baseUrl: '$base/$id/v1',
      models: [ProviderModel(id: model ?? '$id/$_model')],
    );
    await providers.save(provider);
    await providers.setChannelRule(
      ChannelRule.providerKey(id),
      ChannelRule(
        priority: priority,
        cost: cost,
        preset: preset,
        trust: trusted ? ChannelRule.fingerprint(provider) : null,
      ),
    );
    if (alias != null) {
      await providers.setChannelRule(
        modelRef(id, provider.models.single.id),
        ChannelRule(alias: alias),
      );
    }
  }

  ChannelScope scope({String? pin, int ms = 1500, bool? private}) =>
      ChannelScope(
        origin: origin,
        catalog: () => providers.channels,
        pin: pin,
        restricted: () => private ?? restricted,
        template: _template,
        onSelected: (c) => selected.add(c.provider.id),
        firstResponseTimeout: Duration(milliseconds: ms),
      );

  Future<(int, String)> ask(
    ChannelScope current, {
    String? model,
    bool native = false,
    String? credential,
    String? path,
    bool stream = false,
    bool webSearch = false,
    bool count = false,
    bool fragment = false,
    String? system,
    String? actor,
    String? previous,
    String? signature,
    String? redaction,
  }) async {
    final baseRef = parseModelRef(origin)!;
    final endpoint = native
        ? await proxy.openCodexEndpoint(
            (
              providerId: baseRef.provider,
              modelId: baseRef.model,
              fast: true,
              effort: null,
            ),
            'test-session',
            scope: current,
          )
        : null;
    final messages = native
        ? null
        : await proxy.channelEndpoint(baseRef.provider, current);
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final req = await client.postUrl(
        Uri.parse(
          path ??
              (native
                  ? '${endpoint!.baseUrl}/responses'
                  : '${messages!.baseUrl}/v1/messages${count ? '/count_tokens' : ''}'),
        ),
      );
      req.headers
        ..set(
          'Authorization',
          'Bearer ${credential ?? endpoint?.token ?? messages!.token}',
        )
        ..contentType = ContentType.json;
      if (actor != null) req.headers.set('x-claude-code-agent-id', actor);
      req.write(
        jsonEncode({
          'model': model ?? baseRef.model,
          'stream': native || stream,
          if (webSearch)
            'tools': [
              {'type': 'web_search_20250305', 'name': 'web_search'},
            ],
          if (native) ...{
            'instructions': system ?? 'engine rules',
            'input': [
              {'role': 'user', 'content': _secret},
            ],
          } else ...{
            if (!fragment)
              'system': [
                {'type': 'text', 'text': system ?? 'project rules'},
              ],
            'messages': [
              if (previous != null) ...[
                {'role': 'user', 'content': 'initial'},
                {
                  'role': 'assistant',
                  'content': [
                    if (redaction != null)
                      {'type': 'redacted_thinking', 'data': redaction}
                    else
                      {
                        'type': 'thinking',
                        'thinking': previous,
                        'signature': ?signature,
                      },
                    {'type': 'text', 'text': 'answer'},
                  ],
                },
              ],
              {'role': 'user', 'content': _secret},
            ],
          },
        }),
      );
      final response = await req.close().timeout(const Duration(seconds: 6));
      return (response.statusCode, await utf8.decodeStream(response));
    } finally {
      endpoint?.close();
      client.close(force: true);
    }
  }

  void failure(String id, int status, {String reason = 'unavailable'}) {
    replies[id] = (r) {
      r.statusCode = status;
      r.write(
        jsonEncode({
          'error': {'message': reason},
        }),
      );
    };
  }

  setUp(() async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    hits = [];
    bodies = [];
    keys = [];
    replies = {};
    selected = [];
    restricted = false;
    providers = ModelProviders.memory();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    origin = modelRef('a', 'a/$_model');
    server.listen((request) async {
      final id = request.uri.pathSegments.first;
      final body =
          jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      hits.add(id);
      bodies.add(body);
      keys.add(
        request.headers.value('authorization') ??
            request.headers.value('x-api-key'),
      );
      final response = request.response;
      try {
        if (replies[id] case final reply?) {
          await reply(response);
        } else if (request.uri.path.endsWith('/responses')) {
          response.headers.contentType = ContentType('text', 'event-stream');
          response.write(
            'data: {"type":"response.completed","response":{"output":[]}}\n\n',
          );
        } else {
          response.headers.contentType = ContentType.json;
          response.write(
            '{"type":"message","role":"assistant","content":[{"type":"text","text":"hello"}]}',
          );
        }
        await response.close();
      } on SocketException {
        // An expired deadline closes the previous attempt.
      } on HttpException {
        // Client closed by test.
      }
    });
    search = OfflineSearch();
    proxy = ModelProxy(
      webSearch: search,
      provider: providers.provider,
      key: (id) async => 'key-$id',
    );
  });
  tearDown(() async {
    await proxy.close();
    await server.close(force: true);
    providers.dispose();
  });

  Future<int> roleRequest(
    ProxyEndpoint endpoint,
    String model, {
    String? path,
  }) async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final req = await client.postUrl(
        Uri.parse('${path ?? endpoint.baseUrl}/v1/messages'),
      );
      req.headers.set('authorization', 'Bearer ${endpoint.token}');
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({
          'model': model,
          'max_tokens': 2048,
          'system': [
            {'type': 'text', 'text': 'Native core'},
          ],
          'messages': [
            {'role': 'user', 'content': _secret},
          ],
        }),
      );
      final result = await req.close();
      await result.drain<void>();
      return result.statusCode;
    } finally {
      client.close(force: true);
    }
  }

  ChannelScope ompParent({
    String? pin,
    String project = 'project',
    ({String? effort, bool fast})? selection,
  }) => ChannelScope(
    origin: origin,
    catalog: () => providers.channels,
    restricted: () => restricted,
    pin: pin,
    mainOnly: true,
    ompSelection: selection,
    template: _template,
    compatible: OmpGrant.supports,
    roleTemplate: (c) async => 'role-${c.group}',
    onSelected: (c) => selected.add(c.provider.id),
  )..projectInstructions = project;

  Future<Map<OmpRole, OmpGrant>> issue(
    ChannelScope parent, {
    OmpProfile profile = const OmpProfile(),
    bool delegated = false,
    bool Function()? active,
  }) async => {
    for (final grant in await OmpGrant.issue(
      parent: parent,
      model: _model,
      window: 120000,
      profile: profile,
      delegated: delegated,
      current: active ?? () => true,
    ))
      grant.role: grant,
  };

  test(
    'virtual OMP roles bind one model, project and endpoint per window',
    () async {
      await add('a');
      await add('b', alias: 'Review');
      final first = ompParent(project: 'first project');
      final second = ompParent(project: 'second project');
      const profile = OmpProfile(models: {OmpRole.review: 'group:review'});
      final a = await issue(first, profile: profile);
      final b = await issue(second, profile: profile);
      expect(a.keys, [OmpRole.main, OmpRole.task, OmpRole.review]);
      final main = await proxy.ompEndpoint('first', a[OmpRole.main]!);
      final grant = a[OmpRole.review]!;
      final review = await proxy.ompEndpoint('first', grant);
      final other = await proxy.ompEndpoint('second', b[OmpRole.review]!);
      expect({main.token, review.token, other.token}, hasLength(3));
      expect(main.baseUrl, review.baseUrl);
      expect(main.baseUrl, isNot(other.baseUrl));
      expect(await roleRequest(main, grant.wireId), 403);
      expect(await roleRequest(review, _model), 403);
      expect(await roleRequest(review, grant.scope.origin), 403);
      expect(await roleRequest(review, grant.wireId, path: other.baseUrl), 401);
      expect(hits, isEmpty);
      expect(await roleRequest(main, _model), 200);
      expect(await roleRequest(review, grant.wireId), 200);
      first.close();
      expect(await roleRequest(review, grant.wireId), 401);
      expect(await roleRequest(other, grant.wireId), 200);
      expect(hits, ['a', 'b', 'b']);
      expect(selected, ['a']);
      expect(
        keys.every(
          (key) =>
              key != null &&
              ![main.token, review.token, other.token].any(key.contains),
        ),
        isTrue,
      );
      expect(bodies[0]['system'].toString(), contains(_template));
      expect(bodies[1]['model'], 'b/$_model');
      expect(
        bodies[1]['system'].toString(),
        allOf(
          contains('Native core'),
          contains('first project'),
          contains('role-group:review'),
          isNot(contains(_template)),
        ),
      );
      expect(
        bodies.last['system'].toString(),
        allOf(contains('second project'), isNot(contains('first project'))),
      );
      second.close();
    },
  );

  test('OMP background roles follow trust changes and preset-to-raw relay independently', () async {
    restricted = true;
    await add('a', trusted: true);
    await add('p', alias: 'Utility', priority: 1);
    await add('b', alias: 'Utility', trusted: true, preset: true, priority: 2);
    await add('c', alias: 'Utility', trusted: true, priority: 3);
    failure('b', 429);
    var active = true;
    final parent = ompParent();
    final choices = await issue(
      parent,
      active: () => active,
      profile: const OmpProfile(
        models: {
          OmpRole.task: OmpProfile.off,
          OmpRole.review: 'missing',
          OmpRole.advisor: 'group:utility',
          OmpRole.helper: 'group:utility',
        },
      ),
    );
    expect(choices.keys, [OmpRole.main, OmpRole.advisor, OmpRole.helper]);
    final helper = choices[OmpRole.helper]!;
    final endpoint = await proxy.ompEndpoint('parent', helper);
    expect(await roleRequest(endpoint, helper.wireId), 200);
    expect(selected, isEmpty);
    expect(hits, ['b', 'c']);
    expect(
      bodies[0]['system'].toString(),
      allOf(contains('project'), isNot(contains('role-'))),
    );
    expect(
      bodies[1]['system'].toString(),
      allOf(contains('project'), contains('role-group:utility')),
    );
    final advisor = choices[OmpRole.advisor]!;
    final review = await proxy.ompEndpoint('parent', advisor);
    replies['b'] = (out) async {
      await providers.setChannelRule(
        ChannelRule.providerKey('c'),
        const ChannelRule(),
      );
      out.statusCode = 503;
    };
    expect(await roleRequest(review, advisor.wireId), 503);
    expect(hits, ['b', 'c', 'b']);
    active = false;
    expect(await roleRequest(endpoint, helper.wireId), 403);
    expect(hits, ['b', 'c', 'b']);
    parent.close();
  });

  test('OMP pins, delegated tasks and subscription models cannot widen an assignment', () async {
    await add('a');
    await add('b', alias: 'Worker');
    await add('c', alias: 'Account', protocol: ProviderProtocol.codex);
    const options = OmpProfile(
      models: {
        OmpRole.task: 'group:worker',
        OmpRole.review: 'group:account',
        OmpRole.helper: 'group:deleted',
      },
    );
    final normal = await issue(ompParent(), profile: options);
    expect(normal.keys, [OmpRole.main, OmpRole.task]);
    final pinned = await issue(ompParent(pin: origin), profile: options);
    expect(pinned.keys, [OmpRole.main]);
    final child = await issue(ompParent(), profile: options, delegated: true);
    expect(child.keys, [OmpRole.main]);
    final endpoint = await proxy.ompEndpoint('child', child.values.first);
    restricted = true;
    expect(await roleRequest(endpoint, _model), 403);
    expect(hits, isEmpty);
  });

  test('OMP accepts only explicit optional role assignments and preserves user choices', () async {
    final defaults = providers.ompProfile;
    expect(defaults.choice(OmpRole.task), '');
    expect(defaults.choice(OmpRole.helper), OmpProfile.off);
    expect(defaults.choice(OmpRole.advisor), OmpProfile.off);
    final custom = defaults
        .withRole(OmpRole.advisor, 'group:extra')
        .withRole(OmpRole.review, OmpProfile.off);
    await providers.setOmpProfile(custom);
    expect(providers.ompProfile.fingerprint, custom.fingerprint);
    expect(providers.ompProfile.choice(OmpRole.advisor), 'group:extra');
    expect(
      OmpProfile.read({
        'models': {'task': 123},
      }).choice(OmpRole.task),
      OmpProfile.off,
    );
    expect(
      OmpProfile.read({
        'models': {'main': 'group:other'},
      }).choice(OmpRole.main),
      '',
    );
  });

  test('automatic mapping is opt-in and preserves model variants', () async {
    await add('a', alias: null);
    await add('b', alias: null, model: 'other/GPT-6.3-Astra-2026-12-01');
    await add('c', alias: null, model: 'gpt-6.3-astra-mini');
    expect(providers.channels.candidates(origin), hasLength(1));
    await providers.setGroupAutomatically(true);
    expect(providers.channels.candidates(origin), hasLength(2));
    expect(
      ChannelCatalog.suggest('org/claude-opus-4-6-20260102'),
      'Claude-opus-4-6',
    );
    expect(ChannelCatalog.suggest('my-custom-router'), isEmpty);
    expect(
      ChannelCatalog.suggest('deepseek-v4.1-flash'),
      'DeepSeek-v4.1-flash',
    );
    await providers.setChannelRule(origin, const ChannelRule(separate: true));
    expect(providers.channels.candidates(origin), hasLength(1));
  });

  test(
    'explicit priority, relative cost, deterministic tie-breaking and cooldown',
    () async {
      await add('a', priority: 5, cost: 1);
      await add('b', priority: 4, cost: 8);
      await add('c', priority: 4, cost: 3);
      failure('c', 429);
      final session = scope();
      expect((await ask(session)).$1, 200);
      expect(hits, ['c', 'b']);
      expect((await ask(session)).$1, 200);
      expect(hits, ['c', 'b', 'b']);
      expect(selected, ['b', 'b']);
      expect(keys.first, contains('key-c'));
      expect(keys.last, contains('key-b'));
      // Another window using the same physical model keeps its own order.
      replies.remove('c');
      expect((await ask(scope())).$1, 200);
      expect(hits.last, 'c');
      expect((await ask(session)).$1, 200);
      expect(hits.last, 'b');
    },
  );

  test(
    'preset → raw → raw uses fresh headers/model and one template per attempt',
    () async {
      await add('a', preset: true);
      await add('b');
      await add('c');
      failure('a', 429);
      failure('b', 503);
      final result = await ask(scope());
      expect(result.$1, 200);
      expect(hits, ['a', 'b', 'c']);
      expect(bodies.map((body) => body['model']), [
        'a/$_model',
        'b/$_model',
        'c/$_model',
      ]);
      expect(
        bodies.map((body) => _template.allMatches(jsonEncode(body)).length),
        [0, 1, 1],
      );
      for (final body in bodies) {
        expect(jsonEncode(body), contains('project rules'));
        expect(jsonEncode(body), contains(_secret));
      }
      expect(selected, ['c']);
    },
  );

  test('raw → preset never forwards the local template or a previous secret header', () async {
    await add('a');
    await add('b', preset: true);
    failure('a', 403, reason: 'insufficient_quota');
    expect((await ask(scope())).$1, 200);
    expect(hits, ['a', 'b']);
    expect(jsonEncode(bodies.first), contains(_template));
    expect(jsonEncode(bodies.last), isNot(contains(_template)));
    expect(keys.last, isNot(contains('key-a')));
  });

  test('no double injection for an existing system block', () async {
    await add('a');
    expect((await ask(scope(), system: _template)).$1, 200);
    expect(_template.allMatches(jsonEncode(bodies.single)), hasLength(1));
  });

  test(
    'closing a session during request setup cancels all deliveries',
    () async {
      await add('a');
      await add('b');
      final session = scope();
      await proxy.close();
      proxy = ModelProxy(
        provider: providers.provider,
        key: (id) async {
          session.close();
          return 'fixture';
        },
      );
      final result = await ask(session, count: true, fragment: true);
      expect(result.$1, 410);
      expect(session.closed, isTrue);
      expect(hits, isEmpty);
      expect(selected, isEmpty);
    },
  );

  test(
    'incremental token counts do not include the entire local file',
    () async {
      await add('a');
      replies['a'] = (response) {
        response.write(jsonEncode({'input_tokens': 7}));
      };
      final session = scope();
      expect((await ask(session, count: true, fragment: true)).$1, 200);
      expect(bodies.single.containsKey('system'), isFalse);
      expect((await ask(session, count: true)).$1, 200);
      expect(_template.allMatches(jsonEncode(bodies.last)), hasLength(1));
      expect(selected, isEmpty);
      replies.remove('a');
      expect((await ask(session, fragment: true)).$1, 200);
      expect(_template.allMatches(jsonEncode(bodies.last)), hasLength(1));
      expect(selected, isNotEmpty);
    },
  );

  test(
    'manual pin never falls back, authentication and ordinary 400s stay local',
    () async {
      await add('a');
      await add('b');
      failure('a', 400);
      expect((await ask(scope())).$1, 400);
      failure('a', 401);
      expect((await ask(scope())).$1, 401);
      failure('a', 429);
      expect((await ask(scope(pin: origin))).$1, 429);
      expect(hits, ['a', 'a', 'a']);
    },
  );

  test(
    'a role model resolves its own template only for a raw attempt',
    () async {
      await add('a');
      await add('b', alias: 'Child', preset: true);
      await add('c', alias: 'Child');
      failure('b', 429);
      final seen = <String>[];
      final current = ChannelScope(
        origin: origin,
        catalog: () => providers.channels,
        restricted: () => false,
        template: 'PRIMARY_ONLY',
        roleTemplate: (target) async {
          seen.add(target.ref);
          return 'CHILD_ONLY';
        },
      );
      addTearDown(current.close);
      expect((await ask(current, model: '@b/b/$_model')).$1, 200);
      expect(hits, ['b', 'c']);
      expect(seen, ['@c/c/$_model']);
      expect(jsonEncode(bodies), isNot(contains('PRIMARY_ONLY')));
      expect(jsonEncode(bodies.first), isNot(contains('CHILD_ONLY')));
      expect(jsonEncode(bodies.last), contains('CHILD_ONLY'));
      expect(jsonEncode(bodies.last), contains('project rules'));
    },
  );

  test('a lost channel before first output can be retried', () async {
    await add('a');
    await add('b');
    replies['a'] = (r) async {
      r.headers.contentType = ContentType('text', 'event-stream');
      r.write(': keep-alive\n\n');
      await r.flush();
      await Future<void>.delayed(const Duration(milliseconds: 420));
    };
    expect((await ask(scope(ms: 175), stream: true)).$1, 200);
    expect(hits, ['a', 'b']);
  });

  test(
    'after output, no replay even if the stream reports a quota error',
    () async {
      await add('a');
      await add('b');
      replies['a'] = (r) {
        r.headers.contentType = ContentType('text', 'event-stream');
        r.write(
          'data: {"type":"content_block_delta","text":"answer"}\n\n'
          'data: {"type":"error","error":{"type":"rate_limit_error"}}\n\n',
        );
      };
      expect((await ask(scope(), stream: true)).$2, contains('answer'));
      expect(hits, ['a']);
    },
  );

  test('restricted mode never touches a public channel, including explicit roles and pins', () async {
    await add('a');
    await add('b', trusted: true);
    await add('c', trusted: true);
    await add('d', alias: 'other');
    restricted = true;
    failure('b', 429);
    failure('c', 503);
    final result = await ask(scope());
    expect(result.$1, 503);
    expect(result.$2, contains('Restricted mode'));
    expect(hits, ['b', 'c']);
    expect((await ask(scope(pin: origin))).$1, 403);
    expect((await ask(scope(), model: '@d/d/$_model')).$1, 403);
    expect((await ask(scope(), model: '@d/not-configured')).$1, 403);
    expect(hits, ['b', 'c']);
  });

  test(
    'trust is revoked when an endpoint changes or is removed and recreated',
    () async {
      await add('a', trusted: true);
      restricted = true;
      final old = providers.provider('a')!;
      await providers.save(old.copyWith(baseUrl: '$base/changed/v1'));
      expect((await ask(scope())).$1, 403);
      await providers.remove('a');
      await providers.save(old);
      expect((await ask(scope())).$1, 403);
      expect(hits, isEmpty);
    },
  );

  test('redirect cannot leave a trusted destination', () async {
    await add('a', trusted: true);
    await add('b');
    restricted = true;
    replies['a'] = (r) {
      r.statusCode = 307;
      r.headers.set('location', '$base/b/v1/messages');
    };
    expect((await ask(scope())).$1, 403);
    expect(hits, ['a']);
  });

  test('revoking trust mid-request blocks the next candidate', () async {
    await add('a', trusted: true);
    await add('b', trusted: true);
    await add('c');
    restricted = true;
    replies['a'] = (r) async {
      await providers.setChannelRule(
        ChannelRule.providerKey('b'),
        const ChannelRule(),
      );
      r.statusCode = 429;
      r.write('limited');
    };
    expect((await ask(scope())).$1, 429);
    expect(hits, ['a']);
  });

  test('Responses keeps native protocol, Fast and prompt isolation after a pre-output SSE refusal', () async {
    await add('a', preset: true, protocol: ProviderProtocol.openaiResponses);
    await add('b');
    await add('c', protocol: ProviderProtocol.openaiResponses);
    replies['a'] = (r) {
      r.headers.contentType = ContentType('text', 'event-stream');
      r.write(
        'data: {"type":"response.created"}\n\ndata: {"type":"response.failed","response":{"error":{"code":"insufficient_quota"}}}\n\n',
      );
    };
    final result = await ask(scope(), native: true);
    expect(result.$1, 200);
    expect(result.$2, contains('response.completed'));
    expect(result.$2, isNot(contains('response.failed')));
    expect(hits, ['a', 'c']);
    expect(bodies.first['instructions'], 'engine rules');
    expect(bodies.last['instructions'], 'engine rules\n\n$_template');
    expect(bodies.last['model'], 'c/$_model');
    expect(bodies.last['service_tier'], 'priority');
  });

  test(
    'nonstream Chat and Messages can share a group across protocols',
    () async {
      await add('a', preset: true);
      await add('b', protocol: ProviderProtocol.openaiChat);
      failure('a', 502);
      replies['b'] = (r) {
        r.headers.contentType = ContentType.json;
        r.write(
          jsonEncode({
            'id': 'chat',
            'choices': [
              {
                'message': {'role': 'assistant', 'content': 'cross-protocol'},
                'finish_reason': 'stop',
              },
            ],
          }),
        );
      };
      final (status, body) = await ask(scope());
      expect(status, 200);
      expect(body, contains('cross-protocol'));
      expect(hits, ['a', 'b']);
      expect(jsonEncode(bodies.first), isNot(contains(_template)));
      expect(_template.allMatches(jsonEncode(bodies.last)), hasLength(1));
      expect(jsonEncode(bodies.last), contains('project rules'));
    },
  );

  test(
    'quota embedded in an HTTP 200 response fails over before any output',
    () async {
      await add('a');
      await add('b');
      replies['a'] = (r) {
        r.headers.contentType = ContentType.json;
        r.write('{"error":{"code":"insufficient_quota"}}');
      };
      final result = await ask(scope());
      expect(result.$1, 200);
      expect(hits, ['a', 'b']);
      expect(selected, ['b']);
    },
  );

  for (final native in [false, true]) {
    test(
      'structured quota code survives provider error translation (native=$native)',
      () async {
        await add('a', protocol: ProviderProtocol.openaiResponses);
        await add(
          'b',
          protocol: native
              ? ProviderProtocol.openaiResponses
              : ProviderProtocol.anthropic,
        );
        replies['a'] = (r) {
          r.statusCode = 403;
          r.write(
            '{"error":{"code":"insufficient_balance","message":"Contact support."}}',
          );
        };
        final result = await ask(scope(), native: native);
        expect(result.$1, 200);
        expect(hits, ['a', 'b']);
        expect(selected, ['b']);
      },
    );
  }

  test('a trickling error never resets the first response deadline', () async {
    await add('a');
    await add('b');
    replies['a'] = (r) async {
      r.statusCode = 503;
      for (var n = 0; n < 25; n++) {
        r.write('x');
        await r.flush();
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
    };
    final result = await ask(scope(ms: 300))
        .timeout(const Duration(milliseconds: 1200));
    expect(result.$1, 200);
    expect(hits, ['a', 'b']);
  });

  test('a stalled 503 error body is bounded by the channel deadline', () async {
    await add('a');
    await add('b');
    replies['a'] = (r) async {
      r.statusCode = 503;
      r.write('error');
      await r.flush();
      await Future<void>.delayed(const Duration(milliseconds: 1200));
    };
    final result = await ask(scope(ms: 250))
        .timeout(const Duration(milliseconds: 1000));
    expect(result.$1, 200);
    expect(hits, ['a', 'b']);
    expect(selected, ['b']);
  });

  test('private tool queries do not reach external search fallbacks', () async {
    await add('a', protocol: ProviderProtocol.openaiChat, trusted: true);
    restricted = true;
    final denied = await ask(scope(), webSearch: true);
    expect(denied.$1, 403);
    expect(search.queries, isEmpty);
    expect(hits, isEmpty);
    restricted = false;
    final result = await ask(scope(), webSearch: true);
    expect(result.$1, 200);
    expect(result.$2, contains('fixture offline'));
    expect(search.queries, [_secret]);
  });

  test('a late project restriction takes effect between attempts', () async {
    await add('a', trusted: true);
    await add('b');
    await add('c', trusted: true);
    replies['a'] = (r) {
      restricted = true;
      r.statusCode = 429;
    };
    expect((await ask(scope())).$1, 200);
    expect(hits, ['a', 'c']);
  });

  test('two concurrent scopes on one endpoint stay independent', () async {
    await add('a');
    await add('b', trusted: true);
    final results = await Future.wait([
      ask(scope(private: false)),
      ask(scope(private: true)),
    ]);
    expect(results.map((a) => a.$1), [200, 200]);
    expect(hits, unorderedEquals(['a', 'b']));
  });

  test(
    'local links and nested aliases use the same project restriction',
    () async {
      final dir = Directory.systemTemp.createTempSync('channel-path-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final project = Directory('${dir.path}/project')..createSync();
      final real = project.resolveSymbolicLinksSync();
      final inner = Directory('$real/inner')..createSync();
      final alias = Link('${dir.path}/alias')..createSync(real);
      final other = Link('${dir.path}/nested')..createSync(inner.path);
      await providers.setProjectRestricted(real, true);
      expect(providers.projectRestricted(alias.path), isTrue);
      expect(providers.projectRestricted(other.path), isTrue);
      expect(providers.projectRestricted('${other.path}/later'), isTrue);
      expect(providers.projectRestricted('${dir.path}/project2'), isFalse);
      expect(providers.projectRestricted('ssh://test$real'), isFalse);
      await providers.setProjectRestricted(alias.path, false);
      expect(providers.projectRestricted(real), isFalse);
      await providers.setProjectRestricted(alias.path, true);
      alias.deleteSync();
      expect(providers.projectRestricted(inner.path), isTrue);
      await providers.setProjectRestricted(real, false);
      expect(providers.projectRestricted(inner.path), isFalse);
    },
    // Creating a directory link can require Developer Mode on Windows.
    skip: Platform.isWindows,
  );

  test(
    'project paths respect component boundaries and Windows casing',
    () async {
      await providers.setProjectRestricted('/code/product', true);
      await providers.setProjectRestricted(r'C:\Projects\Private', true);
      expect(providers.projectRestricted('/code/product/lib'), isTrue);
      expect(providers.projectRestricted('/code/product-other'), isFalse);
      expect(providers.projectRestricted('/code/product/../public'), isFalse);
      expect(providers.projectRestricted('c:/projects/PRIVATE/work'), isTrue);
      await providers.setProjectRestricted(
        'ssh://build/home/user/secret/',
        true,
      );
      expect(
        providers.projectRestricted('ssh://build/home/user/tmp/../secret/src'),
        isTrue,
      );
      expect(
        providers.projectRestricted('ssh://build/home/user/secret/../app'),
        isFalse,
      );
      expect(
        providers.projectRestricted('ssh://other/home/user/secret'),
        isFalse,
      );
      await providers.setProjectRestricted(
        'ssh://build/C:/Projects/Private',
        true,
      );
      expect(
        providers.projectRestricted('ssh://build/c:/projects/pRivate/src'),
        isTrue,
      );
      expect(
        providers.projectRestricted('ssh://build/c:/projects/private2'),
        isFalse,
      );
      await providers.setProjectRestricted(r'\\files\work\Sensitive', true);
      expect(
        providers.projectRestricted(r'\\files\work\sensitive\docs'),
        isTrue,
      );
      await providers.setProjectRestricted('/code/product', false);
      expect(providers.projectRestricted('/code/product'), isFalse);
    },
  );

  test('OMP reads a role rule on the actual raw attempt and never caches a different role across turns', () async {
    restricted = true;
    await add('a', trusted: true);
    await add('r', alias: 'Work', trusted: true, priority: 1, preset: true);
    await add('s', alias: 'Work', trusted: true, priority: 3);
    await add('outside', alias: 'Work', priority: 2);
    final lookedUp = <String>[];
    var rule = 'ROLE_ONE';
    final parent = ChannelScope(
      origin: origin,
      mainOnly: true,
      catalog: () => providers.channels,
      restricted: () => restricted,
      compatible: OmpGrant.supports,
      template: 'PARENT_RULE',
      roleTemplate: (channel) async {
        lookedUp.add(channel.ref);
        return rule;
      },
    )..projectInstructions = 'PROJECT';
    addTearDown(parent.close);
    final grants = await issue(
      parent,
      profile: const OmpProfile(models: {OmpRole.task: 'group:work'}),
    );
    final worker = grants[OmpRole.task]!;
    final endpoint = await proxy.ompEndpoint('fresh', worker);
    expect(await roleRequest(endpoint, worker.wireId), 200);
    expect(
      lookedUp,
      isEmpty,
      reason: 'A preset attempt should not read the model file.',
    );
    expect(
      bodies.single['system'].toString(),
      allOf(contains('PROJECT'), isNot(contains('ROLE_'))),
    );
    failure('r', 429);
    expect(await roleRequest(endpoint, worker.wireId), 200);
    rule = 'ROLE_TWO';
    expect(await roleRequest(endpoint, worker.wireId), 200);
    expect(hits, ['r', 'r', 's', 'r', 's']);
    expect(lookedUp, ['@s/s/$_model', '@s/s/$_model']);
    expect('ROLE_ONE'.allMatches(bodies[2].toString()), hasLength(1));
    expect('ROLE_TWO'.allMatches(bodies.last.toString()), hasLength(1));
    expect(bodies.last.toString(), isNot(contains('ROLE_ONE')));
    expect(bodies.toString(), isNot(contains('PARENT_RULE')));
  });

  test('SDK credentials cannot alias Messages onto another protocol in a mixed group', () async {
    await add('a', priority: 20, protocol: ProviderProtocol.openaiChat);
    await add('b', priority: 30, protocol: ProviderProtocol.openaiResponses);
    await add('c', priority: 40, protocol: ProviderProtocol.gemini);
    await add('d', priority: 50, protocol: ProviderProtocol.openaiChat);
    final parent = ompParent();
    final grant = (await issue(parent))[OmpRole.main]!;
    expect(grant.scope.candidates(origin).map((c) => c.provider.id), [
      'a',
      'd',
    ]);
    final local = await proxy.ompEndpoint('native', grant);
    expect(await roleRequest(local, grant.wireId), 403);
    expect(hits, isEmpty);
    final chosen = ompParent(pin: '@b/b/$_model');
    final next = (await issue(chosen))[OmpRole.main]!;
    expect(
      next.scope.candidates(origin).single.protocol,
      ProviderProtocol.openaiResponses,
    );
    expect(
      await roleRequest(await proxy.ompEndpoint('after', next), next.wireId),
      403,
    );
    expect(hits, isEmpty);
    parent.close();
    chosen.close();
  });

  test(
    'identical DeepSeek blocks keep distinct parent and worker receipts',
    () async {
      const model = 'deepseek-v4.1-flash';
      const stamp = 'SHARED_FIXTURE';
      origin = modelRef('a', model);
      await add(
        'a',
        alias: null,
        model: model,
        protocol: ProviderProtocol.openaiChat,
        trusted: true,
      );
      final current = scope(private: true);
      replies['a'] = (r) {
        r.headers.contentType = ContentType.json;
        r.write(
          jsonEncode({
            'id': 'chat',
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': 'answer',
                  'reasoning_content': stamp,
                },
                'finish_reason': 'stop',
              },
            ],
          }),
        );
      };
      expect((await ask(current)).$1, 200);
      expect((await ask(current, actor: 'worker')).$1, 200);
      expect((await ask(current, previous: stamp)).$1, 200);
      expect((await ask(current, actor: 'worker', previous: stamp)).$1, 200);
      for (final body in bodies.skip(2)) {
        final message = (body['messages'] as List).whereType<Map>().singleWhere(
          (item) => item['role'] == 'assistant',
        );
        expect(message['reasoning_content'], stamp);
        expect(stamp.allMatches(jsonEncode(body)), hasLength(1));
      }
      expect((await ask(current, actor: 'other', previous: stamp)).$1, 409);
      expect(hits, hasLength(4));
      final unrelated = scope(private: true);
      expect((await ask(unrelated, previous: stamp)).$1, 200);
      expect(jsonEncode(bodies.last), isNot(contains(stamp)));
      current.close();
      unrelated.close();
    },
  );

  Future<(int, String)> nativeAsk(
    ProxyEndpoint endpoint,
    OmpGrant grant, {
    String route = 'chat',
    Map<String, Object?>? previous,
    String? requestClass,
  }) async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final req = await client.postUrl(
        Uri.parse('${endpoint.baseUrl}/v1/$route'),
      );
      req.headers.set('authorization', 'Bearer ${endpoint.token}');
      req.headers.contentType = ContentType.json;
      if (requestClass != null) {
        req.headers.set('x-claude-code-request-class', requestClass);
      }
      req.write(
        jsonEncode({
          'model': grant.wireId,
          'stream': true,
          if (route == 'responses') ...{
            'input': _secret,
            'service_tier': 'priority',
          } else
            'messages': [
              if (previous != null) {'role': 'assistant', ...previous},
              {'role': 'user', 'content': _secret},
            ],
        }),
      );
      final res = await req.close().timeout(const Duration(seconds: 6));
      return (res.statusCode, await utf8.decodeStream(res));
    } finally {
      client.close(force: true);
    }
  }

  for (final visible in [false, true]) {
    test(
      'native Chat relays after only empty assistant metadata, input already started = $visible',
      () async {
        await add(
          'a',
          priority: 10,
          protocol: ProviderProtocol.openaiChat,
          trusted: true,
        );
        await add(
          'b',
          priority: 20,
          protocol: ProviderProtocol.openaiChat,
          trusted: true,
        );
        await add('c', priority: 30, protocol: ProviderProtocol.openaiChat);
        restricted = true;
        final parent = ompParent();
        final grant = (await issue(parent))[OmpRole.main]!;
        final endpoint = await proxy.ompEndpoint('quiet', grant);
        replies['a'] = (r) {
          r.headers.contentType = ContentType('text', 'event-stream');
          r.write(
            'data: {"id":"opener","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}\n\n',
          );
          if (visible) {
            r.write(
              'data: {"choices":[{"index":0,"delta":{"reasoning_content":"BEGUN"}}]}\n\n',
            );
          }
          r.write(
            'data: {"error":{"type":"rate_limit_error","message":"rate limit"}}\n\n',
          );
        };
        replies['b'] = (r) {
          r.headers.contentType = ContentType('text', 'event-stream');
          r.write(
            'data: {"choices":[{"index":0,"delta":{"content":"second"}}]}\n\ndata: [DONE]\n\n',
          );
        };
        final (status, reply) = await nativeAsk(endpoint, grant);
        expect(status, 200);
        expect(hits, visible ? ['a'] : ['a', 'b']);
        expect(reply, contains(visible ? 'BEGUN' : 'second'));
        expect(reply, isNot(contains(visible ? 'second' : 'opener')));
        parent.close();
      },
    );
  }

  test('native Messages refuses unobserved signed state even after a real signed reply', () async {
    await add('a', trusted: true);
    final parent = ompParent();
    final grant = (await issue(parent))[OmpRole.main]!;
    final endpoint = await proxy.ompEndpoint('signed', grant);
    replies['a'] = (r) {
      r.headers.contentType = ContentType('text', 'event-stream');
      r.write(
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n',
      );
      for (final part in ['issue', 'd']) {
        r.write(
          'data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"$part"}}\n\n',
        );
      }
      r.write(
        'data: {"type":"content_block_stop","index":0}\n\ndata: {"type":"message_stop"}\n\n',
      );
    };
    Future<int> send([String? sig]) async => (await nativeAsk(
      endpoint,
      grant,
      route: 'messages',
      previous: sig == null
          ? null
          : {
              'content': [
                {
                  'type': 'thinking',
                  'thinking': 'SIGNED_FIXTURE',
                  'signature': sig,
                },
              ],
            },
    )).$1;
    expect(await send(), 200);
    expect(await send('issued'), 200);
    expect(await send('unknown'), 409);
    expect(hits, ['a', 'a']);
    parent.close();
  });

  for (final private in [true, false]) {
    test(
      'protected DeepSeek continuations stop before public and incompatible channels, private = $private',
      () async {
        const model = 'deepseek-v4.1-flash';
        origin = modelRef('a', model);
        restricted = private;
        await add(
          'a',
          priority: 10,
          model: model,
          protocol: ProviderProtocol.openaiChat,
          trusted: true,
        );
        await add(
          'public',
          priority: 15,
          model: model,
          protocol: ProviderProtocol.openaiChat,
        );
        await add(
          'different',
          priority: 17,
          model: model,
          protocol: ProviderProtocol.openaiResponses,
          trusted: true,
        );
        await add(
          'b',
          priority: 20,
          model: model,
          protocol: ProviderProtocol.openaiChat,
          trusted: true,
          preset: true,
        );
        final parent = ompParent();
        final grants = await issue(parent);
        final grant = grants[OmpRole.main]!;
        final child = grants[OmpRole.task]!;
        final endpoint = await proxy.ompEndpoint('private', grant);
        final worker = await proxy.ompEndpoint('task', child);
        replies['a'] = (r) {
          r.headers.contentType = ContentType('text', 'event-stream');
          r.write(
            'data: {"choices":[{"index":0,"delta":{"reasoning_content":"FAKE_REASON"}}]}\n\ndata: [DONE]\n\n',
          );
        };
        expect((await nativeAsk(endpoint, grant)).$1, 200);
        const old = {'content': 'prior', 'reasoning_content': 'FAKE_REASON'};
        expect((await nativeAsk(worker, child, previous: old)).$1, 409);
        expect(
          (await nativeAsk(
            endpoint,
            grant,
            previous: {...old, 'reasoning_content': 'UNOBSERVED'},
          )).$1,
          409,
        );
        expect(hits, ['a']);
        failure('a', 429);
        failure('b', 503);
        final (status, message) = await nativeAsk(
          endpoint,
          grant,
          previous: old,
        );
        expect(status, private ? 503 : 409);
        expect(message, isNot(contains('FAKE_REASON')));
        expect(hits, ['a', 'a', 'b']);
        expect(
          bodies.skip(1).every((m) => jsonEncode(m).contains('FAKE_REASON')),
          isTrue,
        );
        expect(jsonEncode(bodies[1]), contains(_template));
        expect(jsonEncode(bodies[2]), isNot(contains(_template)));
        parent.close();
      },
    );
  }

  test('OMP Responses reserves Fast and persistent mode for the explicit foreground selection', () async {
    await add(
      'a',
      trusted: true,
      protocol: ProviderProtocol.openaiResponses,
      model: _model,
    );
    origin = modelRef('a', _model);
    final parent = ompParent(selection: (effort: 'persistent', fast: true));
    final roles = await issue(parent);
    final main = roles[OmpRole.main]!, task = roles[OmpRole.task]!;
    final primary = await proxy.ompEndpoint('primary', main);
    final worker = await proxy.ompEndpoint('worker', task);
    expect((await nativeAsk(primary, main, route: 'responses')).$1, 200);
    expect(
      (await nativeAsk(
        primary,
        main,
        route: 'responses',
        requestClass: 'compaction',
      )).$1,
      200,
    );
    expect(
      (await nativeAsk(
        worker,
        task,
        route: 'responses',
        requestClass: 'main',
      )).$1,
      200,
    );
    expect(bodies, hasLength(3));
    final request = bodies.first;
    expect(request['service_tier'], 'priority');
    expect(
      request['reasoning']['experimental']['persistent']['deadline'],
      '24h',
    );
    expect(
      (request['tools'] as List).where((item) => item['type'] == 'clock'),
      hasLength(1),
    );
    for (final body in bodies.skip(1)) {
      expect(body.containsKey('service_tier'), isFalse);
      expect(body.containsKey('reasoning'), isFalse);
      expect(body.containsKey('tools'), isFalse);
      expect(body['store'], isFalse);
    }
    parent.close();
  });

  for (final stream in [true, false]) {
    test(
      'Claude Messages keeps opaque history on the issuing channel, streaming = $stream',
      () async {
        await add('a', trusted: true, priority: 10);
        await add('b', trusted: true, priority: 20);
        await add('c', priority: 30);
        final current = scope();
        const sig = 'SYNTHETIC_SIG', data = 'SYNTHETIC_REDACTED';
        replies['a'] = (r) {
          if (!stream) {
            r.headers.contentType = ContentType.json;
            r.write(
              jsonEncode({
                'type': 'message',
                'role': 'assistant',
                'content': [
                  {'type': 'thinking', 'thinking': '', 'signature': sig},
                  {'type': 'redacted_thinking', 'data': data},
                ],
              }),
            );
            return;
          }
          r.headers.contentType = ContentType('text', 'event-stream');
          void frame(String type, int index, Map<String, Object?> fields) {
            r.write(
              'event: $type\ndata: ${jsonEncode({'type': type, 'index': index, ...fields})}\n\n',
            );
          }

          frame('content_block_start', 0, {
            'content_block': {'type': 'thinking', 'thinking': ''},
          });
          for (final part in ['SYNTHETIC_', 'SIG']) {
            frame('content_block_delta', 0, {
              'delta': {'type': 'signature_delta', 'signature': part},
            });
          }
          frame('content_block_stop', 0, {});
          frame('content_block_start', 1, {
            'content_block': {'type': 'redacted_thinking', 'data': data},
          });
          frame('content_block_stop', 1, {});
          frame('message_stop', 2, {});
        };
        expect((await ask(current, stream: stream)).$1, 200);
        expect(
          (await ask(current, stream: stream, previous: '', signature: sig)).$1,
          200,
        );
        failure('a', 429);
        expect(
          (await ask(
            current,
            stream: stream,
            previous: '',
            redaction: data,
          )).$1,
          409,
        );
        expect(
          (await ask(current, stream: stream, previous: '', signature: sig)).$1,
          409,
        );
        expect(hits, ['a', 'a', 'a']);
        current.close();
      },
    );
  }
}
