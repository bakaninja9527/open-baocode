@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/local_cli_sessions.dart';
import 'package:baocode/models/channel_routing.dart';
import 'package:baocode/models/engine_route.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/omp_policy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'agent_fixture.dart';
import 'omp_fixture.dart';

const source = '@first/$ompFixtureModel';
const preset = '@preset/$ompFixtureModel';
const other = '@right/$ompOtherModel';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final exe = Platform.environment['OPEN_BAOCODE_OMP_SMOKE'];
  final skip = exe == null
      ? 'Set OPEN_BAOCODE_OMP_SMOKE to a supported OMP install.'
      : false;
  tearDownAll(LocalCliSessions.desktop.stopAll);

  test(
    'switching channels or models, revoking trust and restarting one OMP window leaves a concurrent stream untouched',
    () async {
      final (:a, :b, :server, :fixtures, :cwd) = await openOmpWindows(
        exe,
        const OmpProfile(),
      );
      final store = ModelProviders.current;
      final ready = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final hits = <String>[];
      final logical = RegExp(r'CASE_(?:LEFT|RIGHT)_[A-Z]+');
      server.listen((req) async {
        final wire = await utf8.decodeStream(req);
        final body = jsonDecode(wire) as Map;
        final stage = logical
            .allMatches(jsonEncode(body['messages']))
            .last
            .group(0)!;
        final who = stage.contains('LEFT') ? 'LEFT' : 'RIGHT';
        final id = req.uri.pathSegments.first;
        final model = body['model'] as String;
        hits.add('$id $stage');
        final expected = switch (stage) {
          'CASE_LEFT_PRESET' => 'preset',
          'CASE_LEFT_SWITCH' || 'CASE_LEFT_REOPEN' => 'right',
          _ => who == 'LEFT' ? 'first' : 'right',
        };
        expect(id, expected);
        expect(req.headers.value('x-api-key'), 'fixture-$id');
        expect(model, id == 'right' ? ompOtherModel : ompFixtureModel);
        expect('BOTH_PROJECT_RULE'.allMatches(wire), hasLength(1));
        expect('PROJECT_$who'.allMatches(wire), hasLength(1));
        expect(
          wire.contains(who == 'LEFT' ? 'CASE_RIGHT' : 'CASE_LEFT'),
          isFalse,
        );
        expect(
          'ONLY_CLAUDE_FILE'.allMatches(wire),
          hasLength(id == 'right' ? 1 : 0),
        );
        expect(
          'ONLY_DEEP_FILE'.allMatches(wire),
          hasLength(id == 'first' && stage != 'CASE_LEFT_OFF' ? 1 : 0),
        );
        expect(wire.contains('fixture-$id'), isFalse);
        if (stage == 'CASE_RIGHT_WAIT') {
          ready.complete();
          await release.future;
        }
        if (stage == 'CASE_LEFT_REVOKE') {
          // The retry list existed before the 429 arrived. Revoke its only
          // eligible alternative while the first request is still in flight.
          await store.setChannelRule(
            'provider:preset',
            const ChannelRule(priority: 150, preset: true),
          );
          req.response.statusCode = 429;
          req.response.write('Quota exhausted.');
          await req.response.close();
          return;
        }
        if (stage == 'CASE_LEFT_REOPEN') {
          expect(wire.contains('CASE_LEFT_SWITCH'), isTrue);
        }
        await answerMessages(req.response, model, 'OK_$stage');
      });
      // The stream spans several cold OMP starts on hosted Windows runners.
      final otherTurn = b.send(
        'CASE_RIGHT_WAIT',
        timeout: const Duration(seconds: 95),
      );
      await ready.future.timeout(const Duration(seconds: 30));
      final held = b.sessions.single;
      final rightId = b.histories.single.id;
      final rightEndpoint = b.sessions.single.runtime!.primary;
      try {
        a.kernel.channels.setChannel(source);
        await a.send('CASE_LEFT_RAW');
        final first = a.histories.last.id;
        final home = a.profiles.last;
        expect(first, isNot(rightId));
        expect(
          a.sessions.last.runtime!.primary.token == rightEndpoint.token,
          isFalse,
        );
        a.kernel.channels.setChannel(preset);
        await a.send('CASE_LEFT_PRESET');
        expect(a.kernel.channels.actualChannel, preset);
        expect(a.histories.last.resumed, isTrue);
        expect(a.histories.last.id, first);
        expect(a.profiles.last.path, isNot(home.path));
        a.kernel.channels.setChannel(source);
        a.kernel.channels.setExtension(false);
        await a.send('CASE_LEFT_OFF');
        a.kernel.channels.setExtension(true);
        a.kernel.channels.setChannel(null);
        await a.send('CASE_LEFT_REVOKE', success: false);
        expect(hits.where((h) => h.endsWith('CASE_LEFT_REVOKE')), [
          'first CASE_LEFT_REVOKE',
        ]);
        a.kernel.model.select(other);
        await a.send('CASE_LEFT_SWITCH');
        expect(a.kernel.effectiveEngine, ModelEngine.omp);
        expect(a.kernel.channels.actualChannel, other);
        final now = a.histories.last.id;
        expect(now, isNot(first));
        expect(now, isNot(rightId));
        a.kernel.restart();
        await a.send('CASE_LEFT_REOPEN');
        expect(a.histories.last.resumed, isTrue);
        expect(a.histories.last.id, now);
        expect(b.sessions.single, same(held));
        expect(b.profiles.single.existsSync(), isTrue);
        expect(b.histories.single.id, rightId);
        expect(b.sessions.single.runtime!.primary == rightEndpoint, isTrue);
      } finally {
        release.complete();
        await otherTurn;
      }
      await b.send('CASE_RIGHT_CONTINUE');
      expect(b.sessions.single, same(held));
      expect(hits, [
        'right CASE_RIGHT_WAIT',
        'first CASE_LEFT_RAW',
        'preset CASE_LEFT_PRESET',
        'first CASE_LEFT_OFF',
        'first CASE_LEFT_REVOKE',
        'right CASE_LEFT_SWITCH',
        'right CASE_LEFT_REOPEN',
        'right CASE_RIGHT_CONTINUE',
      ]);
      for (final f in fixtures.entries) {
        expect(f.key.readAsStringSync(), f.value);
      }
      expect(cwd.existsSync(), isTrue);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'native workers use the selected model file on each turn and have no alternate route after revocation',
    () async {
      final (:a, :b, :cwd, :server, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
      );
      a.approve = true;
      final store = ModelProviders.current;
      final group = store.channels.members[other]!.group;
      await store.setOmpProfile(OmpProfile(models: {OmpRole.task: group}));
      final updated = File('${cwd.parent.path}/worker rules.md')
        ..writeAsStringSync('NEW_TASK_RULE');
      final greeted = <String>{};
      final tasks = <String>[];
      final returned = <String>{};
      final rounds = RegExp(r'(?:HOST|WORK)_(ALPHA|BETA|GAMMA)');
      server.listen((req) async {
        try {
          final wire = await utf8.decodeStream(req);
          final body = jsonDecode(wire) as Map;
          final id = req.uri.pathSegments.first;
          final model = body['model'] as String;
          final content = jsonEncode(body['messages']);
          final matches = rounds.allMatches(content);
          final child = model == ompOtherModel;
          expect(matches, isNotEmpty);
          final stage = matches.last[1]!;
          expect(req.headers.value('x-api-key'), 'fixture-$id');
          expect(wire.contains('PROJECT_RIGHT'), isFalse);
          expect(wire.contains('PROJECT_LEFT'), isTrue);
          expect('BOTH_PROJECT_RULE'.allMatches(wire), hasLength(1));
          if (child) {
            tasks.add(stage);
            expect(stage, isNot('GAMMA'));
            expect(id, 'right');
            expect(content.contains('HOST_'), isFalse);
            expect(wire.contains('ONLY_DEEP_FILE'), isFalse);
            expect(
              'ONLY_CLAUDE_FILE'.allMatches(wire),
              hasLength(stage == 'ALPHA' ? 1 : 0),
            );
            expect(
              'NEW_TASK_RULE'.allMatches(wire),
              hasLength(stage == 'BETA' ? 1 : 0),
            );
            return await answerMessages(
              req.response,
              model,
              'DONE_CHILD_$stage',
            );
          }
          expect(id, 'first');
          expect(model, ompFixtureModel);
          expect('ONLY_DEEP_FILE'.allMatches(wire), hasLength(1));
          expect(wire.contains('ONLY_CLAUDE_FILE'), isFalse);
          expect(wire.contains('NEW_TASK_RULE'), isFalse);
          if (greeted.add(stage)) {
            return await respondOmpTool(req.response, model, 'task', {
              'context': 'One independent fixture',
              'tasks': [
                {
                  'name': 'Worker$stage',
                  'task': 'WORK_$stage',
                  'solutionSpace': 'Only the specified fixture',
                },
              ],
            }, callId: 'batch-$stage');
          }
          if (content.contains('DONE_CHILD_$stage')) returned.add(stage);
          await answerMessages(req.response, model, 'OK_HOST_$stage');
        } on Object {
          await req.response.close();
          rethrow;
        }
      });
      await a.send('HOST_ALPHA');
      await store.setModelChoice(store.planFor(other).key, rules: updated.path);
      await a.send('HOST_BETA');
      expect(tasks, ['ALPHA', 'BETA']);
      expect(returned, containsAll(['ALPHA', 'BETA']));
      expect(a.sessions, hasLength(1));
      await store.setChannelRule('provider:right', const ChannelRule());
      await a.send('HOST_GAMMA');
      expect(tasks, ['ALPHA', 'BETA']);
      expect(returned.contains('GAMMA'), isFalse);
      expect(a.observed.values.last.status.name, 'failed');
      expect(a.sessions, hasLength(1));
      expect(b.sessions, isEmpty);
      expect(updated.readAsStringSync(), 'NEW_TASK_RULE');
      for (final f in fixtures.entries) {
        expect(f.key.readAsStringSync(), f.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
