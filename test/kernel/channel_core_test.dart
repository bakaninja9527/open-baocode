@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/claude_code/control_channel.dart';
import 'package:baocode/kernel/claude_code/dart_core_transport_io.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/launch_environment.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:baocode/network/network_proxy_io.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  for (final mode in [
    CoreSystemPromptMode.append,
    CoreSystemPromptMode.replace,
  ]) {
    test(
      'real embedded engine: preset to raw keeps project, isolates custom core ($mode)',
      () async {
        final previous = HttpOverrides.current;
        final original = CoreSystemPrompt.current;
        HttpOverrides.global = null;
        final tmp = await Directory.systemTemp.createTemp('open-core-');
        final home = tmp.resolveSymbolicLinksSync();
        final cwd = Directory(p.join(home, 'project'))..createSync();
        final config = Directory(p.join(home, '.claude'))..createSync();
        File(p.join(config.path, 'CLAUDE.md'))
            .writeAsStringSync('WRONG_HOME_RULE');
        File(p.join(cwd.path, 'CLAUDE.md'))
            .writeAsStringSync('KEEP_PROJECT_RULE');
        final settings = ValueNotifier(0);
        addTearDown(() async {
          HttpOverrides.global = previous;
          ClaudeEnvironment.use(null);
          CoreSystemPrompt.current = original;
          settings.dispose();
          await tmp.delete(recursive: true);
        });
        NetworkProxy.instance.follow(
          settings,
          (key) => key == ProxyMode.settingKey ? ProxyMode.off.value : null,
        );
        ClaudeEnvironment.use({
          'HOME': home,
          'PATH': '/usr/bin:/bin',
          ClaudeEnvironment.dataPathVariable: config.path,
        });
        CoreSystemPrompt.current = () =>
            CoreSystemPrompt(mode: mode, text: 'LOCAL_CORE');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final bodies = <String, String>{};
        server.listen((req) async {
          final channel = req.uri.pathSegments.first;
          bodies[channel] = await utf8.decodeStream(req);
          final out = req.response;
          if (channel == 'preset') {
            out.statusCode = 429;
            out.write('{"error":{"message":"quota exceeded"}}');
          } else {
            out.headers.contentType = ContentType('text', 'event-stream');
            for (final data in [
              '{"type":"message_start","message":{"id":"m","type":"message","role":"assistant","model":"claude-opus","content":[],"usage":{"input_tokens":4,"output_tokens":0}}}',
              '{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
              '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"OK"}}',
              '{"type":"content_block_stop","index":0}',
              '{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}',
              '{"type":"message_stop"}',
            ]) {
              out.write('event: ${jsonDecode(data)['type']}\ndata: $data\n\n');
            }
          }
          await out.close();
        });

        final providers = ModelProviders.memory(
          providers: [
            for (final id in ['public', 'preset', 'raw'])
              ModelProvider(
                id: id,
                name: id,
                baseUrl: 'http://127.0.0.1:${server.port}/$id/v1',
                protocol: ProviderProtocol.anthropic,
                models: const [ProviderModel(id: 'claude-opus')],
              ),
          ],
        );
        addTearDown(providers.dispose);
        await providers.setGroupAutomatically(true);
        for (final id in ['preset', 'raw']) {
          await providers.setChannelRule(
            'provider:$id',
            ChannelRule(
              trust: ChannelRule.fingerprint(providers.provider(id)!),
              preset: id == 'preset',
            ),
          );
        }
        final proxy = ModelProxy(
          provider: providers.provider,
          key: (_) async => 'fixture',
        );
        addTearDown(proxy.close);
        final scope = ChannelScope(
          origin: '@preset/claude-opus',
          catalog: () => providers.channels,
          restricted: () => true,
          template: [
            if (mode == CoreSystemPromptMode.append) 'LOCAL_CORE',
            'MODEL_RULE',
          ].join('\n\n'),
        );
        addTearDown(scope.close);
        final env = launchEnvironment(
          provider: providers.provider('preset')!,
          model: 'claude-opus',
          proxy: await proxy.channelEndpoint('preset', scope),
          managed: true,
        );
        final transport = await DartCoreTransport.start(
          ClaudeLaunch(
            cwd: cwd.path,
            channelScope: scope,
            env: env,
            model: 'claude-opus',
            persist: false,
            ruleExcludes: [p.join(config.path, 'CLAUDE.md')],
            instructions: 'SESSION_RULE',
          ),
        );
        addTearDown(() async {
          transport.close();
          await transport.exited.timeout(const Duration(seconds: 8));
        });
        final control = ControlChannel(transport.write);
        final done = Completer<Map<String, Object?>>();
        transport.messages.listen((event) {
          if (control.receive(event)) return;
          if (!done.isCompleted &&
              (event['type'] == 'result' || event['type'] == ClaudeExit.type)) {
            done.complete(event);
          }
        });
        await control.request('initialize', {}, const Duration(seconds: 10));
        transport.write({
          'type': 'user',
          'uuid': 'task',
          'message': {'role': 'user', 'content': 'hello'},
        });
        final result = await done.future.timeout(const Duration(seconds: 12));
        expect(result['subtype'], 'success', reason: '$result');
        expect(bodies.keys, orderedEquals(['preset', 'raw']));
        for (final body in bodies.values) {
          expect(body, contains('KEEP_PROJECT_RULE'));
          expect(body, contains('SESSION_RULE'));
          expect(body, isNot(contains('WRONG_HOME_RULE')));
        }
        for (final key in ['MODEL_RULE', 'LOCAL_CORE']) {
          expect(bodies['preset'], isNot(contains(key)));
          expect(key.allMatches(bodies['raw']!), hasLength(1));
        }
        expect(
          bodies['preset'],
          contains('coding agent built into Open-BaoCode'),
        );
        if (mode == CoreSystemPromptMode.replace) {
          expect(
            bodies['raw'],
            isNot(contains('coding agent built into Open-BaoCode')),
          );
        }
      },
    );
  }
}
