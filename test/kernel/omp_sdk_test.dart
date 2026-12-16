@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/change_origin.dart';
import 'package:baocode/kernel/local_cli_sessions.dart';
import 'package:baocode/models/omp_policy.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'agent_fixture.dart';
import 'omp_fixture.dart';

class _Watch implements EditWatch, JournalWatch {
  final edits =
      <({ChangeOrigin source, String path, bool before, bool failed})>[];
  final native = <ChangeOrigin>[];

  @override
  Future<void> beforeEdit(String path) async => fail('Missing journal origin');
  @override
  Future<void> afterEdit(String path) async => fail('Missing journal origin');
  @override
  Future<void> edit(
    ChangeOrigin source,
    String path, {
    required bool before,
    bool failed = false,
  }) async {
    edits.add((source: source, path: path, before: before, failed: failed));
  }

  @override
  Future<void> beforeCommand(ChangeOrigin source, String command) async {}
  @override
  void command(ChangeOrigin source, String command, String status) {}
  @override
  void nativeChanges(ChangeOrigin source, Map<String, Object?> event) =>
      native.add(source);
}

Map<String, Object?> _task(String next, String worker) => {
  'context': 'Isolated test assignment',
  'tasks': [
    {'name': worker, 'task': next, 'solutionSpace': 'One local fixture'},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final exe = Platform.environment['OPEN_BAOCODE_OMP_SMOKE'];
  final skip = exe == null
      ? 'Set OPEN_BAOCODE_OMP_SMOKE to a supported OMP install.'
      : false;
  tearDownAll(LocalCliSessions.desktop.stopAll);
  verifyOmpIsolation(exe, compatibility: false);

  test(
    'same project, two SDK windows, nested workers, isolated desktop decisions and rule-aware relay',
    () async {
      final (:a, :b, :cwd, :server, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
      );
      final left = _Watch(), right = _Watch();
      a.kernel.editWatch = left;
      b.kernel.editWatch = right;
      a.approve = b.approve = true;
      a.blocked.add('Write');
      final attempts = <String>[];
      final stages = <String>{};
      final received = <String>{};
      server.listen((req) async {
        try {
          final wire = await utf8.decodeStream(req);
          final id = req.uri.pathSegments.first;
          final body = jsonDecode(wire) as Map;
          final first = (body['messages'] as List).first.toString();
          final who = first.contains('_LEFT') ? 'LEFT' : 'RIGHT';
          final other = who == 'LEFT' ? 'RIGHT' : 'LEFT';
          final actor = first.contains('NESTED_')
              ? 'NESTED'
              : first.contains('CHILD_')
              ? 'CHILD'
              : 'MAIN';
          final stage = '${actor}_$who';
          attempts.add('$id:$stage');
          final model = who == 'LEFT' ? ompFixtureModel : ompOtherModel;
          expect(id, who == 'RIGHT' ? 'right' : anyOf('first', 'preset'));
          expect(req.headers.value('x-api-key'), 'fixture-$id');
          expect(body['model'], model);
          expect(wire, isNot(contains(other)));
          expect(wire, isNot(contains('fixture-$id')));
          // The native tool descriptions can name a virtual model. Never
          // send any of the local capabilities with that description.
          final sdk = (who == 'LEFT' ? a : b).sessions.single.runtime!;
          expect(wire.contains(sdk.gate), isFalse);
          expect(
            sdk.roles.any((r) => wire.contains(r.endpoint.token)),
            isFalse,
          );
          expect('BOTH_PROJECT_RULE'.allMatches(wire).length, 1);
          expect('PROJECT_$who'.allMatches(wire).length, 1);
          final template = who == 'LEFT'
              ? 'ONLY_DEEP_FILE'
              : 'ONLY_CLAUDE_FILE';
          expect(template.allMatches(wire).length, id == 'preset' ? 0 : 1);
          expect(
            wire,
            isNot(
              contains(who == 'LEFT' ? 'ONLY_CLAUDE_FILE' : 'ONLY_DEEP_FILE'),
            ),
          );
          final tools = (body['tools'] as List).map((t) => t['name']).toList();
          expect(tools, isNot(contains('bash')));
          if (actor != 'MAIN') {
            expect(
              tools.where((n) => n.toString().startsWith('session_')),
              isEmpty,
            );
          }
          if (actor == 'NESTED') expect(tools, isNot(contains('task')));
          if (stage == 'CHILD_LEFT' &&
              id == 'first' &&
              attempts.where((e) => e.endsWith(stage)).length == 1) {
            req.response.statusCode = 429;
            req.response.write('quota');
            return await req.response.close();
          }
          if (stages.add(stage)) {
            if (actor == 'NESTED') {
              return await writeOmpFixture(
                req.response,
                model,
                'worker-$who.txt',
              );
            }
            expect(tools, contains('task'));
            return await respondOmpTool(
              req.response,
              model,
              'task',
              _task(
                actor == 'MAIN' ? 'CHILD_$who' : 'NESTED_$who',
                actor == 'MAIN' ? 'Worker' : 'Inner',
              ),
            );
          }
          if (wire.contains('Background job')) received.add(stage);
          await answerMessages(
            req.response,
            model,
            actor == 'MAIN' ? 'OK_MAIN_$who' : 'DONE_$stage',
          );
        } on Object {
          await req.response.close();
          rethrow;
        }
      });
      await Future.wait([a.send('MAIN_LEFT'), b.send('MAIN_RIGHT')]);
      expect(
        stages,
        containsAll([
          'MAIN_LEFT',
          'MAIN_RIGHT',
          'CHILD_LEFT',
          'CHILD_RIGHT',
          'NESTED_LEFT',
          'NESTED_RIGHT',
        ]),
        reason: '$attempts',
      );
      expect(attempts, contains('preset:CHILD_LEFT'));
      expect(a.kernel.channels.actualChannel, '@first/$ompFixtureModel');
      expect(b.kernel.channels.actualChannel, '@right/$ompOtherModel');
      expect(a.prompted, ['task', 'task', 'Write'], reason: '$attempts');
      expect(b.prompted, ['task', 'task', 'Write']);
      expect(File(p.join(cwd.path, 'worker-LEFT.txt')).existsSync(), isFalse);
      expect(
        File(p.join(cwd.path, 'worker-RIGHT.txt')).readAsStringSync(),
        'approved fixture',
      );
      expect(left.edits, isEmpty);
      expect(right.edits.map((e) => e.before), [true, false]);
      expect(right.edits.first.source.tool, right.edits.last.source.tool);
      expect(right.edits.first.source.agent, isNotNull);
      expect(right.edits.first.source.turn, isNotEmpty);
      expect(a.observed, hasLength(2));
      expect(b.observed, hasLength(2));
      expect(
        a.observed.keys.toSet().intersection(b.observed.keys.toSet()),
        isEmpty,
      );
      expect(
        received,
        containsAll(['MAIN_LEFT', 'CHILD_LEFT', 'MAIN_RIGHT', 'CHILD_RIGHT']),
      );
      for (final entry in fixtures.entries) {
        expect(entry.key.readAsStringSync(), entry.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'steer and stop same-name helpers only in the addressed window',
    () async {
      final setup = await openOmpWindows(exe, const OmpProfile());
      final a = setup.a, b = setup.b;
      final providers = ModelProviders.current;
      final group = providers.channels.members['@right/$ompOtherModel']!.group;
      await providers.setOmpProfile(OmpProfile(models: {OmpRole.task: group}));
      a.approve = b.approve = true;
      final running = <String>{};
      final started = Completer<void>();
      final release = Completer<void>();
      final seen = <String>{};
      final notified = <String>[];
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      setup.server.listen((req) async {
        final wire = await utf8.decodeStream(req);
        final id = req.uri.pathSegments.first;
        final body = jsonDecode(wire) as Map;
        final first = (body['messages'] as List).first.toString();
        final who = first.contains('LEFT') ? 'LEFT' : 'RIGHT';
        final child = first.contains('CHILD');
        final marker = child ? 'CHILD_$who' : 'MAIN_$who';
        final model = child || who == 'RIGHT' ? ompOtherModel : ompFixtureModel;
        try {
          expect(body['model'], model);
          expect(id, model == ompOtherModel ? 'right' : 'first');
          expect(wire.contains('ONLY_CLAUDE_FILE'), model == ompOtherModel);
          expect(wire.contains('ONLY_DEEP_FILE'), model == ompFixtureModel);
          expect(wire.contains('PROJECT_$who'), isTrue);
          expect(wire.contains('DO_NOT_DELIVER'), isFalse);
          if (wire.contains('CHANGE_DIRECTION')) notified.add(marker);
          if (seen.add(marker)) {
            if (!child) {
              return await respondOmpTool(
                req.response,
                model,
                'task',
                _task('CHILD_$who', 'Worker'),
              );
            }
            running.add(who);
            if (running.length == 2) started.complete();
            await release.future;
          }
          await answerMessages(req.response, model, 'OK_$marker');
        } on IOException {
          // Cancelling the left worker can close its upstream while we await.
        } finally {
          await req.response.close().catchError((_) => req.response);
        }
      });
      final both = Future.wait([a.send('MAIN_LEFT'), b.send('MAIN_RIGHT')]);
      await started.future.timeout(const Duration(seconds: 30));
      final left = a.observed.values.single, right = b.observed.values.single;
      expect(left.description, right.description);
      expect(left.id, isNot(right.id));
      expect(await a.kernel.steerTask(right.id, 'DO_NOT_DELIVER'), isFalse);
      a.kernel.stopTask(left.id);
      final steering = b.kernel.steerTask(right.id, 'CHANGE_DIRECTION');
      await Future<void>.delayed(const Duration(milliseconds: 350));
      release.complete();
      final ok = await steering;
      await both;
      expect(ok, isTrue);
      expect(notified, isNotEmpty);
      expect(notified.toSet(), {'CHILD_RIGHT'});
      expect(a.observed.values.single.status.name, 'failed');
      expect(b.observed.values.single.status.name, 'succeeded');
      expect(await b.kernel.steerTask(right.id, 'DO_NOT_DELIVER'), isFalse);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
