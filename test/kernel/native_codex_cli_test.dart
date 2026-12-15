import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/claude_code/control_channel.dart';
import 'package:baocode/kernel/codex/codex_session.dart';
import 'package:baocode/kernel/codex/native_codex_io.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/launch_environment.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:baocode/usage/usage_ledger.dart';
import 'package:flutter_test/flutter_test.dart';

import '../models/proxy/model_proxy_test.dart' show FakeUpstream, post;

typedef _Json = Map<String, Object?>;

const NativeCodexTarget _target = (
  providerId: 'relay',
  modelId: 'gpt-6.3-astra',
  effort: 'high',
  fast: true,
);

List<String> _events({bool tool = false}) {
  final item = tool
      ? {
          'id': 'fc_1',
          'type': 'function_call',
          'name': 'session_wait',
          'call_id': 'call_1',
          'arguments': '{"session":"fake-child"}',
          'status': 'completed',
        }
      : {
          'id': 'msg_test',
          'type': 'message',
          'role': 'assistant',
          'status': 'completed',
          'content': [
            {'type': 'output_text', 'text': 'NATIVE_OK'},
          ],
        };
  final id = tool ? 'r1' : 'r2';
  return [
    for (final event in [
      {
        'type': 'response.created',
        'response': {'id': id, 'status': 'in_progress'},
      },
      {
        'type': 'response.output_item.added',
        'output_index': 0,
        'item': tool ? {...item, 'arguments': ''} : {...item, 'content': []},
      },
      if (!tool)
        {
          'type': 'response.output_text.delta',
          'item_id': 'msg_test',
          'output_index': 0,
          'content_index': 0,
          'delta': 'NATIVE_OK',
        },
      {'type': 'response.output_item.done', 'output_index': 0, 'item': item},
      {
        'type': 'response.completed',
        'response': {
          'id': id,
          'status': 'completed',
          'service_tier': 'default',
          'output': [item],
          'usage': {
            'input_tokens': 23,
            'output_tokens': 4,
            'total_tokens': 27,
            'input_tokens_details': {'cached_tokens': 10},
          },
        },
      },
    ]) ...['data: ${jsonEncode(event)}', ''],
  ];
}

void main() {
  late ModelProxy proxy;
  late FakeUpstream upstream;
  late UsageLedger ledger;
  late NativeCodexEndpoint endpoint;
  setUp(() async {
    // The Flutter test binding otherwise replaces even loopback HTTP.
    HttpOverrides.global = null;
    upstream = await FakeUpstream.start();
    ledger = UsageLedger(MemoryUsageStorage());
    final provider = ModelProvider(
      id: 'relay',
      name: 'Relay',
      baseUrl: upstream.base,
      protocol: ProviderProtocol.openaiResponses,
      models: [const ProviderModel(id: 'gpt-6.3-astra')],
    );
    proxy = ModelProxy(
      provider: (id) => id == 'relay' ? provider : null,
      key: (_) async => 'upstream-test-only',
      usage: () => ledger,
    );
    endpoint = await proxy.openCodexEndpoint(_target, 'suite');
    upstream.reply = (_) => (200, _events());
  });
  tearDown(() async {
    endpoint.close();
    await proxy.close();
    await upstream.close();
    ledger.dispose();
  });

  test('native Responses connection is scoped, counted and revoked', () async {
    final url = Uri.parse('${endpoint.baseUrl}/responses');
    final headers = {'authorization': 'Bearer ${endpoint.token}'};
    final payload = {'model': _target.modelId, 'stream': true, 'input': 'test'};
    expect((await post(url, payload)).status, 401);
    expect(
      (await post(url, {
        ...payload,
        'model': 'different',
      }, headers: headers)).status,
      400,
    );
    expect(
      (await post(
        url.replace(path: '/p/other/v1/responses'),
        payload,
        headers: headers,
      )).status,
      403,
    );
    expect(
      (await post(
        url.replace(path: '/p/relay/v1/messages'),
        payload,
        headers: headers,
      )).status,
      401,
    );
    final result = await post(url, payload, headers: headers);
    expect(result.status, 200);
    expect(result.text, contains('NATIVE_OK'));
    expect(
      upstream.requests.single.headers['authorization'],
      'Bearer upstream-test-only',
    );
    final body = upstream.requests.single.body as Map;
    expect(body['service_tier'], 'priority');
    expect(body['reasoning'], {'effort': 'high'});
    expect(body, isNot(contains('messages')));
    endpoint.close();
    expect((await post(url, payload, headers: headers)).status, 401);
    expect(upstream.requests, hasLength(1));
    final call = (await ledger.ofSession('suite')).single;
    expect((call.input, call.cacheRead, call.output), (13, 10, 4));
    expect((call.fast, call.serviceTier), (true, 'default'));
  });

  final cli = Platform.environment['OPEN_BAOCODE_CODEX_SMOKE'];
  for (final (file, pooled) in [
    ('AGENTS.md', false),
    ('CLAUDE.md', false),
    ('AGENTS.md', true),
  ]) {
    test(
      'real app-server drives two loopback Responses calls and a session tool ($file, failover=$pooled)',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'open-baocode-codex-',
        );
        addTearDown(() async => dir.delete(recursive: true));
        final cwd = await Directory('${dir.path}/project').create();
        final home = await Directory('${dir.path}/home').create();
        await Directory('${cwd.path}/.git').create();
        await File('${cwd.path}/$file').writeAsString('PROJECT_RULE_MARKER');
        await File('${home.path}/AGENTS.md').writeAsString('OTHER_HOME_MARKER');
        final hits = <String>[];
        FakeUpstream? preset;
        FakeUpstream? public;
        ChannelScope? scope;
        if (pooled) {
          public = await FakeUpstream.start();
          preset = await FakeUpstream.start();
          addTearDown(public.close);
          addTearDown(preset.close);
          preset.reply = (_) => (429, ['{"error":{"message":"rate limit"}}']);
          final providers = [
            for (final (id, gateway) in [
              ('public', public),
              ('relay', preset),
              ('raw', upstream),
            ])
              ModelProvider(
                id: id,
                name: id,
                baseUrl: gateway.base,
                protocol: ProviderProtocol.openaiResponses,
                models: [
                  ProviderModel(
                    id: id == 'raw'
                        ? 'vendor/${_target.modelId}-20261101'
                        : _target.modelId,
                  ),
                ],
              ),
          ];
          final catalog = ChannelCatalog(providers, {
            'automatic': true,
            'rules': {
              for (final p in providers.skip(1))
                ChannelRule.providerKey(p.id): {
                  'trust': ChannelRule.fingerprint(p),
                  'preset': p.id == 'relay',
                },
            },
          });
          scope = ChannelScope(
            origin: modelRef('relay', _target.modelId),
            catalog: () => catalog,
            restricted: () => true,
            template: 'GLOBAL_RULE_MARKER',
            onSelected: (c) => hits.add(c.provider.id),
          );
          endpoint.close();
          endpoint = await proxy.openCodexEndpoint(
            _target,
            'suite',
            scope: scope,
          );
        }
        var calls = 0;
        ClaudeSdkTools.register(
          ClaudeSdkTool(
            name: 'session_wait',
            description: 'Read child session result',
            inputSchema: const {
              'type': 'object',
              'properties': {
                'session': {'type': 'string'},
              },
            },
            run: (input, call) async {
              calls++;
              return 'child finished ${input['session']} for ${call.sessionId}';
            },
          ),
        );
        addTearDown(() => ClaudeSdkTools.unregister('session_wait'));
        upstream.reply = (_) =>
            (200, _events(tool: upstream.requests.length == 1));
        final server = await CodexProcess.start(
          executable: cli!,
          cwd: cwd.path,
          home: '${home.path}/isolated-codex',
          environment: {
            'HOME': home.path,
            if (Platform.isWindows) ...{
              for (final name in [
                'SYSTEMROOT',
                'WINDIR',
                'COMSPEC',
                'PATHEXT',
                'TEMP',
                'TMP',
              ])
                name: ?Platform.environment[name],
              'USERPROFILE': home.path,
              'LOCALAPPDATA': home.path,
              'APPDATA': home.path,
            },
            'PATH': Platform.environment['PATH'] ?? '',
            'HTTP_PROXY': 'http://127.0.0.1:1',
            'HTTPS_PROXY': 'http://127.0.0.1:1',
          },
        );
        final store = SessionStore(sessionId: 'suite', cwd: cwd.path);
        final session = CodexSession(
          launch: ClaudeLaunch(
            cwd: cwd.path,
            codex: _target,
            model: _target.modelId,
            sdkServers: const [ClaudeSdkTools.server],
            channelScope: scope,
            instructions: pooled ? null : 'GLOBAL_RULE_MARKER',
            autocompact: 128000,
          ),
          store: store,
          server: server,
          endpoint: endpoint,
        );
        addTearDown(() async {
          session.close();
          await session.exited.timeout(const Duration(seconds: 8));
        });
        final control = ControlChannel(session.write);
        final done = Completer<_Json>();
        session.messages.listen((e) async {
          if (control.receive(e)) return;
          if (e['type'] == 'control_request') {
            final request = e['request'] as Map;
            expect(request['subtype'], 'mcp_message');
            final answer = await ClaudeSdkTools.handle(
              request['message'] as _Json,
              ClaudeSdkCall(cwd: cwd.path, sessionId: 'suite'),
            );
            control.respond(e['request_id'] as String, {
              'mcp_response': answer,
            });
          }
          if ((e['type'] == 'result' || e['type'] == ClaudeExit.type) &&
              !done.isCompleted) {
            done.complete(e);
          }
        });
        await control.request('initialize', {}, const Duration(seconds: 15));
        session.write({
          'type': 'user',
          'uuid': 'first',
          'message': {'content': 'demo'},
        });
        final result = await done.future.timeout(const Duration(seconds: 30));
        expect(result['subtype'], 'success', reason: '$result');
        expect(calls, 1);
        expect(upstream.requests, hasLength(2));
        final first = upstream.requests.first.body as Map;
        if (pooled) {
          expect(public!.requests, isEmpty);
          expect(preset!.requests, hasLength(1));
          expect(
            jsonEncode(preset.requests.single.body),
            contains('PROJECT_RULE_MARKER'),
          );
          expect(
            jsonEncode(preset.requests.single.body),
            isNot(contains('GLOBAL_RULE_MARKER')),
          );
          expect(hits, ['raw', 'raw']);
          for (final request in upstream.requests) {
            expect(
              'GLOBAL_RULE_MARKER'.allMatches(jsonEncode(request.body)),
              hasLength(1),
            );
          }
        }
        expect(
          first['model'],
          pooled ? 'vendor/${_target.modelId}-20261101' : _target.modelId,
        );
        expect(first['service_tier'], 'priority');
        expect((first['reasoning'] as Map)['effort'], 'high');
        expect(jsonEncode(first), contains('PROJECT_RULE_MARKER'));
        expect(jsonEncode(first), contains('GLOBAL_RULE_MARKER'));
        expect(jsonEncode(first), isNot(contains('OTHER_HOME_MARKER')));
        expect(jsonEncode(first), isNot(contains(endpoint.token)));
        expect(
          jsonEncode(upstream.requests.last.body),
          contains('child finished fake-child for suite'),
        );
        expect(jsonEncode(store.chain), contains('NATIVE_OK'));
        expect(jsonEncode(store.chain), isNot(contains('GLOBAL_RULE_MARKER')));
      },
      skip: cli == null
          ? 'Set OPEN_BAOCODE_CODEX_SMOKE to a Codex executable.'
          : false,
    );
  }
}
