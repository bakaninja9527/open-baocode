@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/local_cli_sessions.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/omp_policy.dart';
import 'package:flutter_test/flutter_test.dart';

import '../kernel_test.dart' show shown;
import 'agent_fixture.dart';
import 'omp_fixture.dart';

const _chat = {
  'first': ProviderProtocol.openaiChat,
  'preset': ProviderProtocol.openaiChat,
  'public': ProviderProtocol.openaiChat,
};

void _event(HttpResponse out, Map<String, Object?> row) {
  out.write('data: ${jsonEncode(row)}\n\n');
}

Future<void> _chatReply(
  HttpResponse out,
  String model,
  String answer, {
  String? tool,
  String? thought,
  Map<String, Object?> args = const {},
  String call = 'call_keep',
  String? stop,
}) async {
  out.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
  void chunk(Map<String, Object?> delta, [String? reason]) => _event(out, {
    'id': 'chatcmpl-sample',
    'model': model,
    'object': 'chat.completion.chunk',
    'created': 1780123456,
    'choices': [
      {'index': 0, 'delta': delta, 'finish_reason': reason},
    ],
    if (reason != null)
      'usage': {
        'prompt_tokens': 56,
        'completion_tokens': 9,
        'total_tokens': 65,
      },
  });
  chunk({'role': 'assistant', 'content': ''});
  if (thought != null) {
    final i = thought.length ~/ 2;
    chunk({'reasoning_content': thought.substring(0, i)});
    chunk({'reasoning_content': thought.substring(i)});
  }
  if (tool != null) {
    chunk({
      'tool_calls': [
        {
          'index': 0,
          'id': call,
          'type': 'function',
          'function': {'name': tool, 'arguments': jsonEncode(args)},
        },
      ],
    });
  } else {
    chunk({'content': answer});
  }
  chunk({}, stop ?? (tool != null ? 'tool_calls' : 'stop'));
  out.write('data: [DONE]\n\n');
  await out.close();
}

Future<void> _limit(HttpResponse response, [int status = 429]) async {
  response.statusCode = status;
  response.write('Temporary rate limit');
  await response.close();
}

const _gemModel = 'gemini-3.1-pro-preview';
const _gptModel = 'gpt-5.4';
const _googleSignature = 'U1lOVEhFVElDX0dFTUlOSV9TSUc=';
const _gptSeal = 'synthetic-ciphertext-gpt';
const _nativeFunction = 'call_wire_0123';

void _start(HttpResponse out) {
  out.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
}

Future<void> _geminiReply(HttpResponse out, String? message) async {
  _start(out);
  _event(out, {
    'candidates': [
      {
        'index': 0,
        'content': {
          'role': 'model',
          'parts': [
            if (message == null)
              {
                'functionCall': {
                  'name': 'read',
                  'args': {'path': 'source.txt'},
                  'id': 'g-call',
                },
                'thoughtSignature': _googleSignature,
              }
            else
              {'text': message},
          ],
        },
        'finishReason': 'STOP',
      },
    ],
    'modelVersion': _gemModel,
    'usageMetadata': {
      'promptTokenCount': 25,
      'candidatesTokenCount': 6,
      'thoughtsTokenCount': 2,
      'totalTokenCount': 33,
    },
  });
  await out.close();
}

Future<void> _gptReply(HttpResponse out, String? message) async {
  _start(out);
  final key = message == null ? 'one' : 'two';
  final response = {
    'id': 'resp_$key',
    'object': 'response',
    'model': _gptModel,
    'status': 'in_progress',
  };
  var seq = 0;
  void send(String type, Map<String, Object?> fields) {
    out.write('event: $type\n');
    _event(out, {'type': type, 'sequence_number': seq++, ...fields});
  }

  send('response.created', {'response': response});
  final output = <Map<String, Object?>>[];
  void item(Map<String, Object?> value) {
    final index = output.length;
    output.add(value);
    send('response.output_item.added', {
      'output_index': index,
      'item': {
        ...value,
        if (value['type'] == 'message') 'content': [],
        if (value['type'] == 'function_call') 'arguments': '',
      },
    });
    if (value['type'] == 'message') {
      send('response.output_text.delta', {
        'item_id': value['id'],
        'output_index': index,
        'content_index': 0,
        'delta': message,
      });
    }
    if (value['type'] == 'function_call') {
      send('response.function_call_arguments.delta', {
        'item_id': value['id'],
        'output_index': index,
        'delta': value['arguments'],
      });
    }
    send('response.output_item.done', {'output_index': index, 'item': value});
  }

  if (message == null) {
    item({
      'id': 'rs_opaque',
      'type': 'reasoning',
      'encrypted_content': _gptSeal,
      'summary': [],
    });
    item({
      'type': 'function_call',
      'id': 'fc_wire',
      'status': 'completed',
      'call_id': _nativeFunction,
      'name': 'read',
      'arguments': jsonEncode({'path': 'source.txt'}),
    });
  } else {
    item({
      'type': 'message',
      'id': 'msg_$key',
      'status': 'completed',
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': message, 'annotations': []},
      ],
    });
  }
  send('response.completed', {
    'response': {
      ...response,
      'status': 'completed',
      'output': output,
      'usage': {'input_tokens': 44, 'output_tokens': 11, 'total_tokens': 55},
    },
  });
  await out.close();
}

Future<void> _messagesRead(
  HttpResponse out,
  String model,
  String value, {
  String? signature,
  String? redacted,
  String? claudeFile,
}) async {
  _start(out);
  void send(String type, Map<String, Object?> data) {
    out.write('event: $type\n');
    _event(out, {'type': type, ...data});
  }

  send('message_start', {
    'message': {
      'type': 'message',
      'id': 'msg_closed',
      'role': 'assistant',
      'model': model,
      'content': [],
      'usage': {'input_tokens': 30, 'output_tokens': 0},
    },
  });
  void start(int index, Map<String, Object?> block) =>
      send('content_block_start', {'index': index, 'content_block': block});
  void delta(int index, Map<String, Object?> update) =>
      send('content_block_delta', {'index': index, 'delta': update});
  void end(int index) => send('content_block_stop', {'index': index});
  start(0, {'type': 'thinking', 'thinking': ''});
  if (value.isNotEmpty) delta(0, {'type': 'thinking_delta', 'thinking': value});
  if (signature != null) {
    delta(0, {'type': 'signature_delta', 'signature': signature});
  }
  end(0);
  if (redacted != null) {
    start(1, {'type': 'redacted_thinking', 'data': redacted});
    end(1);
  }
  final index = redacted == null ? 1 : 2;
  start(index, {
    'type': 'tool_use',
    'name': claudeFile == null ? 'read' : 'Read',
    'id': 'toolu_key',
    'input': {},
  });
  delta(index, {
    'type': 'input_json_delta',
    'partial_json': jsonEncode(
      claudeFile == null ? {'path': 'source.txt'} : {'file_path': claudeFile},
    ),
  });
  end(index);
  send('message_delta', {
    'delta': {'stop_reason': 'tool_use', 'stop_sequence': null},
    'usage': {'output_tokens': 12},
  });
  send('message_stop', {});
  return await out.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final exe = Platform.environment['OPEN_BAOCODE_OMP_SMOKE'];
  final skip = exe == null
      ? 'Set OPEN_BAOCODE_OMP_SMOKE to a supported OMP install.'
      : false;
  tearDownAll(LocalCliSessions.desktop.stopAll);
  test(
    'DeepSeek Chat round trips the original reasoning with real tool results, a trusted retry and a native resume',
    () async {
      final (:a, :server, :cwd, :fixtures, :b) = await openOmpWindows(
        exe,
        const OmpProfile(),
        protocols: _chat,
      );
      File('${cwd.path}/source.txt').writeAsStringSync('SOURCE_MARKER');
      a.approve = true;
      final calls = <String>[];
      const first = 'SYNTHETIC_DEEP_A_甲';
      const second = 'SYNTHETIC_DEEP_B_乙';
      server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        final body = jsonDecode(raw) as Map;
        final provider = req.uri.pathSegments.first;
        calls.add(provider);
        final out = req.response;
        try {
          expect(req.uri.path, '/$provider/v1/chat/completions');
          expect(provider, isNot('public'));
          expect(
            req.headers.value('authorization'),
            'Bearer fixture-$provider',
          );
          expect(body['model'], ompFixtureModel);
          expect(body['stream'], isTrue);
          expect(body.containsKey('system'), isFalse);
          expect('BOTH_PROJECT_RULE'.allMatches(raw), hasLength(1));
          expect(
            'ONLY_DEEP_FILE'.allMatches(raw),
            hasLength(provider == 'preset' ? 0 : 1),
          );
          expect(raw.contains('fixture-'), isFalse);
          final messages = body['messages'] as List;
          final previous = messages
              .whereType<Map>()
              .where((m) => m['role'] == 'assistant')
              .toList();
          if (calls.length == 1) {
            expect(provider, 'first');
            return await _chatReply(
              out,
              ompFixtureModel,
              '',
              thought: first,
              tool: 'read',
              args: {'path': 'source.txt'},
            );
          }
          expect(previous.first['reasoning_content'], first);
          expect(
            (previous.first['tool_calls'] as List).single['id'],
            'call_keep',
          );
          expect(previous.first['content'].toString(), isNot(contains(first)));
          expect(
            messages.whereType<Map>().singleWhere(
              (m) => m['role'] == 'tool',
            )['tool_call_id'],
            'call_keep',
          );
          expect(raw, contains('SOURCE_MARKER'));
          expect(first.allMatches(raw), hasLength(1));
          if (calls.length == 2) return await _limit(out);
          if (calls.length == 3) {
            return await _chatReply(
              out,
              ompFixtureModel,
              'OK_TURN_ONE',
              thought: second,
            );
          }
          expect(previous.last['reasoning_content'], second);
          expect(previous.last['content'], contains('OK_TURN_ONE'));
          expect(second.allMatches(raw), hasLength(1));
          return await _chatReply(out, ompFixtureModel, 'OK_TURN_TWO');
        } catch (_) {
          try {
            await _limit(out, 400);
          } on StateError {
            await out.close();
          }
          rethrow;
        }
      });
      await a.send('TURN_ONE');
      expect(calls, ['first', 'first', 'preset']);
      expect(a.kernel.channels.actualChannel, '@preset/$ompFixtureModel');
      expect(a.prompted, hasLength(1));
      final id = a.histories.single.id;
      a.kernel.restart();
      await a.send('TURN_TWO');
      expect(a.histories.last.id, id);
      expect(a.histories.last.resumed, isTrue);
      expect(a.prompted, hasLength(1));
      expect(calls, ['first', 'first', 'preset', 'first']);
      expect(b.sessions, isEmpty);
      for (final e in fixtures.entries) {
        expect(e.key.readAsStringSync(), e.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'Gemini and Responses keep native opaque parts through parallel tool calls, resume and safe refusal',
    () async {
      final (:a, :b, :cwd, :server, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
        leftModel: _gemModel,
        rightModel: _gptModel,
        protocols: const {
          'first': ProviderProtocol.gemini,
          'preset': ProviderProtocol.gemini,
          'public': ProviderProtocol.gemini,
          'right': ProviderProtocol.openaiResponses,
        },
      );
      a.approve = b.approve = true;
      File('${cwd.path}/source.txt').writeAsStringSync('BOTH_AGENT_INPUT');
      final hits = <String>[];
      var failed = false;
      server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        final body = jsonDecode(raw) as Map;
        final provider = req.uri.pathSegments.first;
        final google = provider == 'first';
        hits.add(provider);
        final count = hits.where((id) => id == provider).length;
        final out = req.response;
        try {
          expect(provider, anyOf('first', 'right'));
          expect('BOTH_PROJECT_RULE'.allMatches(raw), hasLength(1));
          expect('ONLY_DEEP_FILE'.allMatches(raw), hasLength(google ? 1 : 0));
          expect('ONLY_CLAUDE_FILE'.allMatches(raw), hasLength(google ? 0 : 1));
          expect(
            raw.contains(google ? 'PRIVATE_GPT' : 'PRIVATE_GOOGLE'),
            isFalse,
          );
          expect(raw.contains(google ? _gptSeal : _googleSignature), isFalse);
          expect(req.headers.value('x-baocode-session'), isNull);
          if (google) {
            expect(
              req.uri.path,
              '/first/models/$_gemModel:streamGenerateContent',
            );
            expect(req.uri.queryParameters['alt'], 'sse');
            expect(req.headers.value('x-goog-api-key'), 'fixture-first');
            expect(body.containsKey('model'), isFalse);
            expect(body['systemInstruction'], isA<Map>());
            expect(body['contents'], isA<List>());
          } else {
            expect(req.uri.path, '/right/v1/responses');
            expect(req.headers.value('authorization'), 'Bearer fixture-right');
            expect(body['model'], _gptModel);
            expect(body['store'], isFalse);
            expect(body.containsKey('previous_response_id'), isFalse);
            expect(body['include'], contains('reasoning.encrypted_content'));
            expect(body['input'], isA<List>());
            expect(body['instructions'], isA<String>());
          }
          if (count > 1) {
            expect(raw.contains('BOTH_AGENT_INPUT'), isTrue);
            if (google) {
              final parts = [
                for (final row in body['contents'] as List)
                  ...(row['parts'] as List).whereType<Map>(),
              ];
              expect(
                parts.singleWhere(
                  (p) => p.containsKey('functionCall'),
                )['thoughtSignature'],
                _googleSignature,
              );
              expect(
                parts.where((p) => p.containsKey('functionResponse')),
                hasLength(1),
              );
            } else {
              final items = (body['input'] as List).whereType<Map>();
              final rs = items.singleWhere(
                (item) => item['type'] == 'reasoning',
              );
              expect(rs['encrypted_content'], _gptSeal);
              expect(
                items.singleWhere(
                  (m) => m['type'] == 'function_call',
                )['call_id'],
                _nativeFunction,
              );
              expect(
                items.singleWhere(
                  (m) => m['type'] == 'function_call_output',
                )['call_id'],
                _nativeFunction,
              );
            }
          }
          if (count >= 4 && google) {
            failed = true;
            return await _limit(out);
          }
          final msg = count == 1
              ? null
              : 'OK_PRIVATE_${google ? 'GOOGLE' : 'GPT'}_${count - 1}';
          if (google) return await _geminiReply(out, msg);
          return await _gptReply(out, msg);
        } catch (_) {
          try {
            await _limit(out, 400);
          } on StateError {
            await out.close();
          }
          rethrow;
        }
      });
      await Future.wait([a.send('PRIVATE_GOOGLE_1'), b.send('PRIVATE_GPT_1')]);
      expect(a.approvals, 1);
      expect(b.approvals, 1);
      a.kernel.restart();
      b.kernel.restart();
      await Future.wait([a.send('PRIVATE_GOOGLE_2'), b.send('PRIVATE_GPT_2')]);
      expect(a.histories.last.resumed, isTrue);
      expect(b.histories.last.resumed, isTrue);
      await a.send('RETRY_PROTECTED', success: false);
      expect(failed, isTrue);
      expect(
        shown(a.transcript).join(' '),
        contains('different channel or account'),
      );
      await ModelProviders.current.setKey('right', 'changed-fixture');
      await b.send('AFTER_ACCOUNT_CHANGE', success: false);
      expect(
        shown(b.transcript).join(' '),
        contains('different channel or account'),
      );
      expect(hits.where((p) => p == 'first'), hasLength(4));
      expect(hits.where((p) => p == 'right'), hasLength(3));
      expect(hits.toSet(), {'first', 'right'});
      for (final e in fixtures.entries) {
        expect(e.key.readAsStringSync(), e.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  final claude = Platform.environment['OPEN_BAOCODE_CLAUDE_SMOKE'];
  test(
    'automatic DeepSeek keeps Claude Code and replays only its own structured tool reasoning',
    () async {
      final (:a, :b, :cwd, :server, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
        protocols: _chat,
        claude: claude,
        automaticLeft: true,
      );
      const thought = 'SYNTHETIC_ONLY_FOR_DEEP_TOOL';
      final file = File('${cwd.path}/source.txt')..writeAsStringSync('READ_OK');
      a.approve = true;
      final requests = <Map>[];
      a.kernel.channels.setChannel('@first/$ompFixtureModel');
      server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        final body = jsonDecode(raw) as Map;
        final out = req.response;
        try {
          expect(req.uri.path, '/first/v1/chat/completions');
          expect(raw.contains('ONLY_CLAUDE_FILE'), isFalse);
          if (!raw.contains('CLI_DEFAULT') ||
              (body['tools'] as List? ?? const []).isEmpty) {
            expect(raw.contains(thought), isFalse);
            return await _chatReply(out, ompFixtureModel, 'A title');
          }
          requests.add(body);
          final messages = (body['messages'] as List).whereType<Map>();
          if (requests.length == 1) {
            expect(
              (body['tools'] as List).any(
                (t) => t['function']['name'] == 'Read',
              ),
              isTrue,
            );
            return await _chatReply(
              out,
              ompFixtureModel,
              '',
              tool: 'Read',
              args: {'file_path': file.path},
              thought: thought,
            );
          }
          expect(
            messages.any(
              (m) => m['role'] == 'tool' && m['tool_call_id'] == 'call_keep',
            ),
            isTrue,
          );
          return await _chatReply(
            out,
            ompFixtureModel,
            requests.length == 2 ? 'OK_CLI_DEFAULT' : 'OK_CLI_NEXT',
          );
        } catch (_) {
          await out.close();
          rethrow;
        }
      });
      await a.send('CLI_DEFAULT');
      expect(a.kernel.effectiveEngine, ModelEngine.claude);
      expect(requests.first['thinking'], {'type': 'enabled'});
      expect(requests.first['reasoning_effort'], 'high');
      a.kernel.effort.select('@first/$ompFixtureModel', 'none');
      a.kernel.restart();
      await a.send('CLI_NEXT');
      expect(requests, hasLength(3));
      expect(requests.last['thinking'], {'type': 'disabled'});
      expect(requests.last.containsKey('reasoning_effort'), isFalse);
      for (final entry in requests.skip(1)) {
        final prior = (entry['messages'] as List)
            .whereType<Map>()
            .where(
              (msg) => msg['role'] == 'assistant' && msg['tool_calls'] != null,
            )
            .single;
        expect(prior['reasoning_content'], thought);
        expect(prior['content'].toString().contains(thought), isFalse);
        expect(thought.allMatches(jsonEncode(entry)), hasLength(1));
      }
      expect(b.sessions, isEmpty);
      for (final rule in fixtures.entries) {
        expect(rule.key.readAsStringSync(), rule.value);
      }
    },
    skip: claude == null ? 'Set OPEN_BAOCODE_CLAUDE_SMOKE.' : skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'native Chat parent, Messages child and parallel main stay on their own protocol and role',
    () async {
      final (:server, :a, :b, :cwd, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
        protocols: _chat,
      );
      final store = ModelProviders.current;
      final child = store.channels.members['@right/$ompOtherModel']!.group;
      await store.setOmpProfile(OmpProfile(models: {OmpRole.task: child}));
      a.approve = true;
      var attempts = 0, workers = 0, right = 0;
      final waiting = Completer<void>();
      final resume = Completer<void>();
      addTearDown(() {
        if (!resume.isCompleted) resume.complete();
      });
      server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        final out = req.response;
        final body = jsonDecode(raw) as Map;
        final provider = req.uri.pathSegments.first;
        try {
          expect('BOTH_PROJECT_RULE'.allMatches(raw), hasLength(1));
          if (provider == 'right') {
            expect(req.uri.path, '/right/v1/messages');
            expect(req.headers.value('x-api-key'), 'fixture-right');
            expect(body['model'], ompOtherModel);
            expect('ONLY_CLAUDE_FILE'.allMatches(raw), hasLength(1));
            expect(raw.contains('ONLY_DEEP_FILE'), isFalse);
            expect(raw.contains('MAIN_WIRE_TOKEN'), isFalse);
            expect(raw.contains('PARENT_PRIVATE'), isFalse);
            if (raw.contains('CHILD_CHECK')) {
              workers++;
              expect(raw.contains('WINDOW_PRIVATE'), isFalse);
              return await answerMessages(out, ompOtherModel, 'AGENT_VERIFIED');
            }
            right++;
            expect(raw.contains('WINDOW_PRIVATE'), isTrue);
            waiting.complete();
            await resume.future;
            return await answerMessages(
              out,
              ompOtherModel,
              'OK_WINDOW_PRIVATE',
            );
          }
          expect(provider, 'first');
          expect(req.uri.path, '/first/v1/chat/completions');
          expect(body['model'], ompFixtureModel);
          expect('ONLY_DEEP_FILE'.allMatches(raw), hasLength(1));
          expect(raw.contains('ONLY_CLAUDE_FILE'), isFalse);
          expect(raw.contains('WINDOW_PRIVATE'), isFalse);
          if (attempts++ == 0) {
            return await _chatReply(
              out,
              ompFixtureModel,
              '',
              tool: 'task',
              thought: 'MAIN_WIRE_TOKEN',
              args: {
                'context': 'Do one independent check',
                'tasks': [
                  {
                    'name': 'Specialist',
                    'task': 'CHILD_CHECK',
                    'solutionSpace': 'Assigned fixture only',
                  },
                ],
              },
            );
          }
          // OMP can return a spawn receipt before its async delivery.
          if (!raw.contains('AGENT_VERIFIED')) {
            expect(raw.contains('Spawned agent'), isTrue);
            expect(attempts, lessThan(4));
            return await _chatReply(out, ompFixtureModel, 'WORKER_ACTIVE');
          }
          expect('MAIN_WIRE_TOKEN'.allMatches(raw), hasLength(1));
          return await _chatReply(out, ompFixtureModel, 'OK_PARENT_PRIVATE');
        } catch (_) {
          await out.close();
          rethrow;
        }
      });
      final other = b.send('WINDOW_PRIVATE');
      await waiting.future.timeout(const Duration(seconds: 30));
      try {
        await a.send('PARENT_PRIVATE');
      } finally {
        resume.complete();
        await other;
      }
      expect(attempts, inInclusiveRange(2, 3));
      expect([workers, right], [1, 1]);
      expect(a.observed.values.single.status.name, 'succeeded');
      expect(b.observed, isEmpty);
      expect(b.sessions, hasLength(1));
      expect(cwd.existsSync(), isTrue);
      for (final rule in fixtures.entries) {
        expect(rule.key.readAsStringSync(), rule.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'DeepSeek compaction uses the active native protocol and resumes without replaying its input',
    () async {
      final setup = await openOmpWindows(
        exe,
        const OmpProfile(),
        protocols: _chat,
      );
      final a = setup.a;
      var summaries = 0;
      var followup = false;
      a.kernel.channels.setChannel('@first/$ompFixtureModel');
      setup.server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        final body = jsonDecode(raw) as Map;
        final out = req.response;
        try {
          expect(req.uri.path, '/first/v1/chat/completions');
          expect(body['model'], ompFixtureModel);
          expect('ONLY_DEEP_FILE'.allMatches(raw), hasLength(1));
          expect('BOTH_PROJECT_RULE'.allMatches(raw), hasLength(1));
          if ((body['tools'] as List? ?? const []).isEmpty) {
            summaries++;
            expect(raw.contains('HIDDEN_SENTINEL_TEST'), isFalse);
            return await _chatReply(out, ompFixtureModel, 'LOCAL_COMPACT_OK');
          }
          if (followup) {
            expect(raw.contains('LOCAL_COMPACT_OK'), isTrue);
            expect('NATIVE_START'.allMatches(raw).length, lessThanOrEqualTo(1));
            return await _chatReply(out, ompFixtureModel, 'OK_AFTER_SUMMARY');
          }
          return await _chatReply(
            out,
            ompFixtureModel,
            'SAVED',
            thought: 'HIDDEN_SENTINEL_TEST',
          );
        } catch (_) {
          await out.close();
          rethrow;
        }
      });
      await a.send(
        'NATIVE_START ${'sample 12345 entry ' * 8400}',
        success: false,
      );
      await a.send('LAST', success: false);
      await a.send('/compact', success: false);
      expect(summaries, greaterThan(0));
      followup = true;
      a.kernel.restart();
      await a.send('AFTER_SUMMARY');
      expect(a.histories.last.resumed, isTrue);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  for (final empty in [true, false]) {
    test(
      'signed and redacted Anthropic blocks stay intact and cannot follow a manual account change, empty = $empty',
      () async {
        const signature = 'EgxTeW50aGV0aWNTaWc=';
        const redacted = 'cmVkYWN0ZWQtZml4dHVyZQ==';
        final value = empty ? '' : 'SIMULATED_SIGNED_BLOCK';
        final setup = await openOmpWindows(
          exe,
          const OmpProfile(),
          leftModel: ompOtherModel,
          rightModel: ompFixtureModel,
        );
        final a = setup.a;
        a.approve = true;
        final input = File('${setup.cwd.path}/source.txt')
          ..writeAsStringSync('ONLY_FOR_SIGNED');
        var calls = 0;
        setup.server.listen((req) async {
          final raw = await utf8.decodeStream(req);
          final body = jsonDecode(raw) as Map;
          final out = req.response;
          try {
            expect(req.uri.path, '/first/v1/messages');
            expect(req.headers.value('x-api-key'), 'fixture-first');
            expect(req.headers.value('anthropic-version'), isNotEmpty);
            if (calls++ == 0) {
              return await _messagesRead(
                out,
                ompOtherModel,
                value,
                signature: signature,
                redacted: redacted,
              );
            }
            final messages = body['messages'] as List;
            final previous =
                messages.firstWhere((m) => m['role'] == 'assistant') as Map;
            final blocks = (previous['content'] as List)
                .whereType<Map>()
                .toList();
            expect(blocks.map((b) => b['type']), [
              'thinking',
              'redacted_thinking',
              'tool_use',
            ]);
            expect(blocks.first['signature'], signature);
            expect(blocks.first['thinking'], value);
            expect(blocks[1]['data'], redacted);
            expect(blocks.last['id'], 'toolu_key');
            expect(raw.contains('ONLY_FOR_SIGNED'), isTrue);
            expect(raw, isNot(contains('openBaoOpaque')));
            expect(redacted.allMatches(raw), hasLength(1));
            return await answerMessages(
              out,
              ompOtherModel,
              calls == 2 ? 'OK_SIGNED' : 'OK_AFTER_SIGNED',
            );
          } catch (_) {
            await out.close();
            rethrow;
          }
        });
        await a.send('SIGNED');
        expect(calls, 2);
        a.kernel.restart();
        await a.send('AFTER_SIGNED');
        expect(a.histories.last.resumed, isTrue);
        expect(calls, 3);
        expect(shown(a.transcript).join(' '), isNot(contains(redacted)));
        a.kernel.channels.setChannel('@preset/$ompOtherModel');
        await a.send('NEW_ACCOUNT', success: false);
        expect(calls, 3);
        expect(
          shown(a.transcript).join(' '),
          contains('different channel or account'),
        );
        expect(input.readAsStringSync(), 'ONLY_FOR_SIGNED');
      },
      skip: skip,
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  for (final revoke in [true, false]) {
    test(
      'DeepSeek revalidates every issuer after a trusted retry and ${revoke ? 'trust removal' : 'account replacement'} while a peer is active',
      () async {
        final (:a, :b, :server, :cwd, :fixtures) = await openOmpWindows(
          exe,
          const OmpProfile(),
          protocols: _chat,
        );
        final store = ModelProviders.current;
        a.approve = true;
        final file = File('${cwd.path}/source.txt')
          ..writeAsStringSync('TRUSTED_TOOL_OUTPUT');
        final peerReady = Completer<void>(), release = Completer<void>();
        final calls = <String>[];
        var peerCalls = 0;
        server.listen((req) async {
          final raw = await utf8.decodeStream(req);
          final provider = req.uri.pathSegments.first;
          final out = req.response;
          if (provider == 'right') {
            expect(raw, isNot(contains('FIRST_CONTINUATION')));
            expect(raw, isNot(contains('TRUSTED_TOOL_OUTPUT')));
            expect(raw, contains('PROJECT_RIGHT'));
            if (++peerCalls == 1) {
              peerReady.complete();
              await release.future;
            }
            return answerMessages(
              out,
              ompOtherModel,
              peerCalls == 1 ? 'OK_PEER' : 'OK_PEER_AGAIN',
            );
          }
          calls.add(provider);
          if (calls.length > 3 || provider == 'public') return _limit(out, 403);
          expect(raw, isNot(contains('PROJECT_RIGHT')));
          if (calls.length == 1) {
            return _chatReply(
              out,
              ompFixtureModel,
              '',
              thought: 'FIRST_CONTINUATION',
              tool: 'read',
              args: {'path': 'source.txt'},
            );
          }
          expect(raw, contains('FIRST_CONTINUATION'));
          expect(raw, contains('TRUSTED_TOOL_OUTPUT'));
          if (calls.length == 2) return _limit(out);
          return _chatReply(
            out,
            ompFixtureModel,
            'OK_AUTH_ONE',
            thought: 'SECOND_CONTINUATION',
          );
        });
        final pending = b.send('PEER', timeout: const Duration(seconds: 95));
        try {
          await peerReady.future.timeout(const Duration(seconds: 35));
          await a.send('AUTH_ONE');
          expect(calls, ['first', 'first', 'preset']);
          a.kernel.restart();
          if (revoke) {
            await store.setChannelRule(
              'provider:first',
              const ChannelRule(priority: 50),
            );
          } else {
            await store.setKey('first', 'fixture-rotated');
          }
          await a.send('AUTH_CHECK', success: false);
          expect(calls, ['first', 'first', 'preset']);
          expect(
            shown(a.transcript).join(' '),
            contains('different channel or account'),
          );
          expect(a.prompted, hasLength(1));
          expect(file.readAsStringSync(), 'TRUSTED_TOOL_OUTPUT');
        } finally {
          release.complete();
          await pending;
        }
        await b.send('PEER_AGAIN');
        expect(peerCalls, 2);
        expect(b.sessions, hasLength(1));
        for (final fixture in fixtures.entries) {
          expect(fixture.key.readAsStringSync(), fixture.value);
        }
      },
      skip: skip,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }

  test(
    'OMP DeepSeek effort and Fast Responses change independently in an active project',
    () async {
      final (:a, :b, :server, :cwd, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
        rightModel: _gptModel,
        protocols: const {..._chat, 'right': ProviderProtocol.openaiResponses},
      );
      const deep = '@first/$ompFixtureModel', gpt = '@right/$_gptModel';
      final chat = <List<Object?>>[], responses = <List<Object?>>[];
      server.listen((request) async {
        final raw = await utf8.decodeStream(request);
        final body = jsonDecode(raw) as Map;
        final id = request.uri.pathSegments.first;
        if (id == 'first') {
          expect(body['model'], ompFixtureModel);
          expect(raw, isNot(contains('PROJECT_RIGHT')));
          chat.add([
            body['thinking'] is Map ? body['thinking']['type'] : null,
            body['reasoning_effort'],
            body['service_tier'],
          ]);
          return _chatReply(
            request.response,
            ompFixtureModel,
            'OK_CHAT_${chat.length}',
          );
        } else {
          expect(id, 'right');
          expect(body['model'], _gptModel);
          expect(body['store'], isFalse);
          expect(raw, isNot(contains('PROJECT_LEFT')));
          responses.add([
            body['reasoning'] is Map ? body['reasoning']['effort'] : null,
            body['service_tier'],
          ]);
          return _gptReply(request.response, 'OK_RESPONSE_${responses.length}');
        }
      });
      for (final (index, effort) in ['none', 'low', 'max'].indexed) {
        a.kernel.effort.select(deep, effort);
        if (index < 2) {
          b.kernel.effort.select(gpt, index == 0 ? 'high' : 'low');
          b.kernel.fast.select(gpt, 'fast');
        }
        expect(a.kernel.effort.selected, effort);
        await Future.wait([
          a.send('CHAT_${index + 1}'),
          if (index < 2) b.send('RESPONSE_${index + 1}'),
        ]);
      }
      expect(
        [chat, responses],
        [
          [
            ['disabled', null, null],
            ['enabled', 'low', null],
            ['enabled', 'max', null],
          ],
          [
            ['high', 'priority'],
            ['low', null],
          ],
        ],
      );
      expect(a.histories.map((m) => m.id).toSet(), hasLength(1));
      expect(b.histories.map((m) => m.id).toSet(), hasLength(1));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'portable OMP RPC applies the explicit DeepSeek off setting to Chat',
    () async {
      final setup = await openOmpWindows(
        exe,
        const OmpProfile(compatibility: true),
        protocols: _chat,
      );
      final calls = <Map>[];
      setup.server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        calls.add(jsonDecode(raw) as Map);
        await _chatReply(req.response, ompFixtureModel, 'OK_DISABLED');
      });
      setup.a.kernel.effort.select('@first/$ompFixtureModel', 'none');
      await setup.a.send('DISABLED');
      final body = calls.single;
      expect(body['thinking'], {'type': 'disabled'});
      expect(body.containsKey('reasoning_effort'), isFalse);
      expect(body.containsKey('service_tier'), isFalse);
      expect(setup.a.sessions.single.runtime, isNull);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'DeepSeek native Messages on automatic Claude Code and manual OMP retain independent thinking blocks',
    () async {
      const other = 'deepseek-v4-pro';
      final (:a, :b, :server, :cwd, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
        claude: claude,
        automaticLeft: true,
        rightModel: other,
      );
      a.approve = b.approve = true;
      final file = File('${cwd.path}/source.txt')
        ..writeAsStringSync('SHARED_READ_ONLY');
      a.kernel.effort.select('@first/$ompFixtureModel', 'low');
      b.kernel.effort.select('@right/$other', 'max');
      final calls = <String, List<Map>>{'first': [], 'right': []};
      server.listen((req) async {
        final raw = await utf8.decodeStream(req);
        final body = jsonDecode(raw) as Map;
        final id = req.uri.pathSegments.first;
        final out = req.response;
        if (req.uri.path.endsWith('count_tokens')) {
          out.headers.contentType = ContentType.json;
          out.write('{"input_tokens":34}');
          return out.close();
        }
        final cli = id == 'first';
        final model = cli ? ompFixtureModel : other;
        if ((body['tools'] as List? ?? const []).isEmpty) {
          return answerMessages(out, model, 'A title');
        }
        expect(calls, contains(id));
        expect(
          raw,
          isNot(contains(cli ? 'RIGHT_SYNTHETIC' : 'LEFT_SYNTHETIC')),
        );
        expect(body['model'], model);
        final entries = calls[id]!..add(body);
        if (entries.length == 1) {
          return _messagesRead(
            out,
            model,
            cli ? 'LEFT_SYNTHETIC' : 'RIGHT_SYNTHETIC',
            claudeFile: cli ? file.path : null,
          );
        }
        return answerMessages(
          out,
          model,
          cli
              ? 'OK_CHECK_LEFT'
              : entries.length == 2
              ? 'OK_CHECK_RIGHT'
              : 'OK_CHECK_OFF',
        );
      });
      await Future.wait([a.send('CHECK_LEFT'), b.send('CHECK_RIGHT')]);
      expect(a.kernel.effectiveEngine, ModelEngine.claude);
      expect(b.kernel.effectiveEngine, ModelEngine.omp);
      for (final item in calls.entries) {
        final cli = item.key == 'first';
        final marker = cli ? 'LEFT_SYNTHETIC' : 'RIGHT_SYNTHETIC';
        expect(item.value, hasLength(2));
        final last = item.value.last;
        final messages = last['messages'] as List;
        final previous = messages.firstWhere((m) => m['role'] == 'assistant');
        final blocks = previous['content'] as List;
        final types = blocks.map((b) => b['type']).toList();
        expect(
          types,
          containsAllInOrder(['thinking', 'tool_use']),
          reason: item.key,
        );
        expect(
          blocks.singleWhere((b) => b['type'] == 'thinking')['thinking'],
          marker,
        );
        expect(marker.allMatches(jsonEncode(last)), hasLength(1));
        expect(jsonEncode(last), contains('SHARED_READ_ONLY'));
        expect(
          last['thinking']?['type'],
          anyOf('enabled', 'adaptive'),
          reason: item.key,
        );
        expect(
          last['output_config']?['effort'],
          cli ? 'low' : 'max',
          reason: item.key,
        );
        expect(last.containsKey('reasoning_effort'), isFalse);
      }
      b.kernel.effort.select('@right/$other', 'none');
      await b.send('CHECK_OFF');
      expect(calls['right']!.last['thinking'], {'type': 'disabled'});
      expect(calls['right']!.last['output_config']?['effort'], isNull);
    },
    skip: claude == null ? 'Set OPEN_BAOCODE_CLAUDE_SMOKE.' : skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
