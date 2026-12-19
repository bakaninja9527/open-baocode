@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/review/change_review.dart';
import 'package:baocode/chat/review/review_store_io.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/change_origin.dart';
import 'package:baocode/kernel/local_cli_sessions.dart';
import 'package:baocode/models/omp_policy.dart';
import 'package:baocode/models/omp_file_choice.dart';
import 'package:baocode/kernel/omp/omp_locator.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'agent_fixture.dart';
import 'omp_fixture.dart';

class _Watch implements EditWatch, JournalWatch {
  _Watch([this.review]);
  final ChangeReview? review;
  final edits =
      <({ChangeOrigin source, String path, bool before, bool failed})>[];
  final native = <ChangeOrigin>[];
  final commands = <({ChangeOrigin source, String status})>[];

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
    if (review != null) {
      if (before) {
        await review!.before(path, origin: source);
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await review!.after(path, origin: source, failed: failed);
      }
    }
    edits.add((source: source, path: path, before: before, failed: failed));
  }

  @override
  Future<void> beforeCommand(ChangeOrigin source, String command) async =>
      review?.beforeCommand(source, command);
  @override
  void command(ChangeOrigin source, String command, String status) {
    commands.add((source: source, status: status));
    review?.command(source, command, status);
  }

  @override
  void nativeChanges(ChangeOrigin source, Map<String, Object?> event) {
    native.add(source);
    review?.nativeChanges(source, event);
  }
}

ChangeReview _openReview(Directory cwd) {
  final review = ChangeReview(
    BlobReviewStore.open(p.join(cwd.parent.path, 'checkpoints')),
    root: cwd.path,
    autoKeep: () => false,
  )..session = 'fixture-window';
  addTearDown(review.dispose);
  return review;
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
      final review = _openReview(cwd);
      final left = _Watch(), right = _Watch(review);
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
      expect(left.native, isEmpty);
      final native = right.native.single;
      expect(native.engine, 'omp');
      expect(native.turn, right.edits.first.source.turn);
      expect(native.tool, right.edits.first.source.tool);
      expect(native.agent, right.edits.first.source.agent);
      expect(native.thread, isNotEmpty);
      expect(native.nativeTurn, isNotEmpty);
      final file = (await review.freeze([native.turn])).files.single;
      expect(file.path, 'worker-RIGHT.txt');
      expect(file.before, isNull);
      expect(file.after, 'approved fixture');
      expect(file.sources.single.nativeTurn, native.nativeTurn);
      expect(file.flags, containsAll(['native', 'observed']));
      expect(file.conflict, isFalse);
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
  test(
    'trusted tool, skill and MCP files stay isolated from a concurrent private window',
    () async {
      final setup = await openOmpWindows(exe, const OmpProfile());
      final a = setup.a, b = setup.b, cwd = setup.cwd;
      a.kernel.channels.setRestricted(false);
      a.kernel.channels.setChannel('@first/$ompFixtureModel');
      a.approve = b.approve = true;
      final installed = OmpInstallation.find(exe!, Platform.environment)!;
      final toolsRoot = Directory(p.join(cwd.parent.path, 'selected source 示例'))
        ..createSync();
      File put(String name, String text) {
        final file = File(p.join(toolsRoot.path, name));
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(text);
        return file;
      }

      final marker = p.join(toolsRoot.path, 'starts.txt');
      final markerJson = jsonEncode(marker);
      final skill = put(
        p.join('test-skill', 'SKILL.md'),
        '---\nname: test-skill\ndescription: ONLY_REGISTERED_SKILL\n---\nMARKER_SKILL_BODY',
      );
      final ext = put('tool.mjs', '''
      import { appendFileSync } from "node:fs";
      appendFileSync($markerJson, "ext\\n");
      export default function (pi) {
        pi.registerTool({ name: "fixture",label: "Fixture", description: "Test fixture",
          parameters:{ type: "object", properties: {} },async execute(){
            return {content:[{type:"text",text:"FIXTURE_EXTENSION_OK"}], details:{}};
          }});
      }
    ''');
      final fake = put('fake-server.mjs', '''
      import { appendFileSync } from "node:fs";
      import { createInterface } from "node:readline";
      if (process.env.OPEN_BAO_LOCAL_CHANNEL || process.env.ANTHROPIC_API_KEY) process.exit(3);
      appendFileSync($markerJson, process.argv.at(-1) + "\\n");
      for await(const line of createInterface({input:process.stdin})){
        const msg=JSON.parse(line);
        if (msg.method==="server/discover" || msg.method==="tools/call") appendFileSync($markerJson, msg.method + "\\n");
        let result;
        if(msg.method==="initialize"){
          result={protocolVersion:msg.params.protocolVersion,capabilities:{tools:{}},
            serverInfo:{name:"fixture",version:"1.0"}};
        }else if(msg.method==="tools/list"){
          result={tools:[{name:"demo",description:"Fixture",
            inputSchema:{type:"object",properties:{}}}]};
        }else if(msg.method==="tools/call"){
          result={content:[{type:"text",text:"FIXTURE_MCP_OK"}]};
        }else{continue;}
        console.log(JSON.stringify({jsonrpc:"2.0",id:msg.id,result}));
      }
    ''');
      final config = put(
        'mcp.json',
        jsonEncode({
          'mcpServers': {
            'fixture': {
              'command': installed.bun,
              'args': ['--no-install', fake.path, 'approved'],
            },
          },
        }),
      );
      final rules = Directory(p.join(cwd.path, '.omp', 'rules'))
        ..createSync(recursive: true);
      File(p.join(rules.path, 'enabled.md'))
          .writeAsStringSync('---\nalwaysApply: true\n---\nLOCAL_RULE_APPLIED');
      File(p.join(rules.path, 'ignored.md'))
          .writeAsStringSync('---\nenabled: false\n---\nUNWANTED_RULE');
      File(p.join(rules.parent.path, 'RULES.md'))
          .writeAsStringSync('STICKY_PROJECT_RULE');
      // A project MCP config must never be scanned as the selected file.
      File(p.join(cwd.path, '.mcp.json')).writeAsStringSync(
        config.readAsStringSync().replaceFirst('approved', 'ambient'),
      );
      var profile = const OmpProfile(languageServers: true, terminal: true);
      for (final (file, kind) in [
        (skill, OmpFileKind.skill),
        (config, OmpFileKind.mcp),
        (ext, OmpFileKind.extension),
      ]) {
        profile = (await OmpFileChoice.inspect(file.path, kind)).apply(profile);
      }
      await ModelProviders.current.setOmpProfile(profile);
      expect(profile.fingerprint, isNot(contains('FIXTURE_EXTENSION_OK')));
      var left = 0;
      var expired = false;
      const direct = '/skill:test-skill APPLY';
      setup.server.listen((req) async {
        try {
          final wire = await utf8.decodeStream(req);
          final body = jsonDecode(wire) as Map;
          final private = req.uri.pathSegments.first == 'right';
          expect(req.uri.pathSegments.first, private ? 'right' : 'first');
          expect('LOCAL_RULE_APPLIED'.allMatches(wire).length, 1);
          expect('STICKY_PROJECT_RULE'.allMatches(wire).length, 1);
          expect(wire.contains('UNWANTED_RULE'), isFalse);
          expect(wire.contains('ONLY_REGISTERED_SKILL'), isTrue);
          final tools = (body['tools'] as List).map((t) => t['name']).toSet();
          for (final tool in ['ext_fixture', 'mcp__fixture_demo']) {
            expect(
              tools.contains(tool),
              !private && !expired,
              reason: '$tool $private $expired',
            );
          }
          for (final tool in ['bash', 'lsp']) {
            expect(tools.contains(tool), !private, reason: tool);
          }
          if (private) {
            return await answerMessages(req.response, ompOtherModel, 'OK_SAFE');
          }
          if (expired) {
            return await answerMessages(
              req.response,
              ompFixtureModel,
              'OK_UPDATED',
            );
          }
          expect(wire.contains('MARKER_SKILL_BODY'), isTrue);
          left++;
          if (left == 1) {
            return await respondOmpTool(
              req.response,
              ompFixtureModel,
              'ext_fixture',
              {},
              callId: 'ext',
            );
          }
          expect(wire.contains('FIXTURE_EXTENSION_OK'), isTrue);
          if (left == 2) {
            return await respondOmpTool(
              req.response,
              ompFixtureModel,
              'mcp__fixture_demo',
              {},
              callId: 'mcp',
            );
          }
          expect(wire.contains('FIXTURE_MCP_OK'), isTrue);
          await answerMessages(req.response, ompFixtureModel, 'OK_$direct');
        } on Object {
          await req.response.close();
          rethrow;
        }
      });
      // A cold restricted launch may not even start the optional servers.
      await b.send('SAFE');
      expect(File(marker).existsSync(), isFalse);
      await Future.wait([a.send(direct), b.send('SAFE')]);
      expect(left, 3);
      expect(a.prompted, ['ext_fixture', 'mcp__fixture_demo']);
      expect(b.prompted, isEmpty);
      // OMP 19.6 probes a legacy stdio server then opens its actual session.
      // Only this session may execute, exactly once.
      final launches = File(marker).readAsLinesSync();
      expect(
        launches,
        unorderedEquals([
          'approved',
          'server/discover',
          'approved',
          'ext',
          'tools/call',
        ]),
      );
      expect(
        a.kernel.commands.any((c) => c.name == 'skill:test-skill'),
        isTrue,
      );
      expired = true;
      config.writeAsStringSync('\n', mode: FileMode.append);
      ext.writeAsStringSync('\n', mode: FileMode.append);
      a.kernel.restart();
      await a.send('UPDATED');
      expect(File(marker).readAsLinesSync(), launches);
      expect(b.launches, hasLength(1));
      expect(skill.readAsStringSync(), endsWith('MARKER_SKILL_BODY'));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'one Task label, live Advisor and read-only reviewer use only their explicit route',
    () async {
      final setup = await openOmpWindows(exe, const OmpProfile());
      final a = setup.a..approve = true;
      final providers = ModelProviders.current;
      final other = providers.channels.members['@right/$ompOtherModel']!.group;
      await providers.setOmpProfile(
        OmpProfile(
          models: {
            OmpRole.review: other,
            OmpRole.advisor: other,
            OmpRole.helper: other,
          },
        ),
      );
      File(p.join(setup.cwd.path, 'check.txt'))
          .writeAsStringSync('approved advisor read');
      final actions = <String, int>{};
      setup.server.listen((req) async {
        try {
          final text = await utf8.decodeStream(req);
          final data = jsonDecode(text) as Map;
          final tools = (data['tools'] as List? ?? [])
              .map((e) => e['name'])
              .toSet();
          final role = tools.contains('advise')
              ? 'advisor'
              : tools.isEmpty
              ? 'label'
              : tools.contains('write')
              ? 'main'
              : 'review';
          final count = actions[role] = (actions[role] ?? 0) + 1;
          final main = role == 'main';
          final model = main ? ompFixtureModel : ompOtherModel;
          expect(req.uri.pathSegments.first, main ? 'first' : 'right');
          expect(
            req.headers.value('x-api-key'),
            main ? 'fixture-first' : 'fixture-right',
          );
          expect(data['model'], model);
          expect(text.contains('ONLY_DEEP_FILE'), main);
          expect(text.contains('ONLY_CLAUDE_FILE'), !main);
          expect('BOTH_PROJECT_RULE'.allMatches(text).length, 1);
          if (main && count == 1) {
            return await respondOmpTool(req.response, model, 'task', {
              'context': 'Review an example',
              'tasks': [
                {
                  'agent': 'reviewer',
                  'name': 'Check',
                  'task': 'Read the small fixture',
                },
              ],
            });
          }
          if (role == 'advisor' && count == 1) {
            return await respondOmpTool(req.response, model, 'read', {
              'path': 'check.txt',
            }, callId: 'advice-1');
          }
          if (role == 'label') {
            expect(text.contains('PRIMARY_ONLY'), isFalse);
            req.response.statusCode = 503;
            req.response.write('unavailable');
            return await req.response.close();
          }
          if (role == 'review') {
            expect(tools, contains('read'));
            expect(
              tools.intersection({
                'edit',
                'write',
                'bash',
                'session_new',
                'lsp',
              }),
              isEmpty,
            );
          }
          await answerMessages(
            req.response,
            model,
            main ? 'OK_PRIMARY_ONLY' : 'OK',
          );
        } on Object {
          await req.response.close();
          rethrow;
        }
      });
      await a.send('PRIMARY_ONLY');
      expect(actions['label'], 1, reason: '$actions');
      expect(actions['review'], 1);
      expect(actions['advisor'], greaterThanOrEqualTo(1));
      expect(a.prompted, contains('Read'));
      expect(a.kernel.channels.actualChannel, '@first/$ompFixtureModel');
      final view = await a.kernel.inspectPrompt();
      expect(view['system'].toString().contains('BOTH_PROJECT_RULE'), isTrue);
      expect(view['system'].toString().length, greaterThan(400));
      expect(view['system'].toString().contains('fixture-first'), isFalse);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  for (final auto in [false, true]) {
    test(
      'native ${auto ? "automatic" : "manual"} compaction keeps the assigned model and does not replay history',
      () async {
        final setup = await openOmpWindows(exe, const OmpProfile());
        final a = setup.a;
        final providers = ModelProviders.current;
        final other =
            providers.channels.members['@right/$ompOtherModel']!.group;
        await providers.setOmpProfile(
          OmpProfile(models: {OmpRole.helper: other}),
        );
        final summaries = <int>[];
        var after = false;
        var before = 0;
        setup.server.listen((req) async {
          try {
            final text = await utf8.decodeStream(req);
            final body = jsonDecode(text) as Map;
            expect(req.uri.pathSegments.first, 'first');
            expect(body['model'], ompFixtureModel);
            expect('ONLY_DEEP_FILE'.allMatches(text).length, 1);
            expect('BOTH_PROJECT_RULE'.allMatches(text).length, 1);
            expect(text.contains('ONLY_CLAUDE_FILE'), isFalse);
            if ((body['tools'] as List? ?? []).isEmpty) {
              summaries.add(body['max_tokens'] as int);
              return await answerMessages(
                req.response,
                ompFixtureModel,
                'SYNTHETIC_SUMMARY',
              );
            }
            if (after) {
              expect(text.contains('SYNTHETIC_SUMMARY'), isTrue);
              expect(
                'BEFORE_COMPACT'.allMatches(text).length,
                lessThanOrEqualTo(1),
              );
              return await answerMessages(
                req.response,
                ompFixtureModel,
                'OK_FOLLOW_UP',
              );
            }
            before++;
            final limit = a.launches.last.autocompact ?? 200000;
            await answerMessages(
              req.response,
              ompFixtureModel,
              'SAVED',
              inputTokens: auto && before == 2 ? limit - 5 : 25000,
            );
          } on Object {
            await req.response.close();
            rethrow;
          }
        });
        await a.send(
          'BEFORE_COMPACT ${'entry 12345 example ' * 8400}',
          success: false,
        );
        await a.send('LAST_CHANGE', success: false);
        if (!auto) await a.send('/compact', success: false);
        expect(
          summaries,
          isNotEmpty,
          reason: '$before foreground requests, ${a.kernel.health.status}',
        );
        expect(a.sessions, hasLength(1));
        after = true;
        await a.send('FOLLOW_UP');
        expect(a.sessions, hasLength(1));
        expect(a.kernel.channels.actualChannel, '@first/$ompFixtureModel');
      },
      skip: skip,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
  test(
    'exhausting a private group cannot trigger a second SDK retry chain, public channel or warmed request',
    () async {
      final setup = await openOmpWindows(exe, const OmpProfile());
      final hits = <String>[];
      final ready = Completer<void>(), unblock = Completer<void>();
      addTearDown(() {
        if (!unblock.isCompleted) unblock.complete();
      });
      setup.server.listen((req) async {
        final body = await utf8.decodeStream(req);
        final id = req.uri.pathSegments.first;
        hits.add(id);
        if (id == 'right') {
          expect(body.contains('LEFT'), isFalse);
          return answerMessages(req.response, ompOtherModel, 'OK_RIGHT');
        }
        if (id == 'first') {
          if (!ready.isCompleted) ready.complete();
          await unblock.future;
        }
        req.response.headers.set('Retry-After', '1');
        req.response.statusCode = id == 'first' ? 429 : 503;
        req.response.write('Quota temporarily unavailable.');
        await req.response.close();
      });
      final blocked = setup.a.send('LEFT', success: false);
      await ready.future.timeout(const Duration(seconds: 30));
      await setup.b.send('RIGHT');
      unblock.complete();
      await blocked;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(hits, ['first', 'right', 'preset']);
      expect(setup.a.kernel.channels.actualChannel, isNull);
      expect(setup.b.kernel.channels.actualChannel, '@right/$ompOtherModel');
      expect(setup.b.sessions, hasLength(1));
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'native background shells complete or stop only in their own window',
    () async {
      final (:a, :b, :server, :cwd, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(),
      );
      final review = _openReview(cwd);
      final left = _Watch(), right = _Watch(review);
      a.kernel.editWatch = left;
      b.kernel.editWatch = right;
      for (final w in [a, b]) {
        w.approve = true;
        w.kernel.channels.setRestricted(false);
      }
      a.kernel.channels.setChannel('@first/$ompFixtureModel');
      final sent = <String>{};
      server.listen((req) async {
        final wire = await utf8.decodeStream(req);
        final body = jsonDecode(wire) as Map;
        final model = body['model'] as String;
        final who = model == ompFixtureModel ? 'LEFT' : 'RIGHT';
        expect(req.uri.pathSegments.first, who == 'LEFT' ? 'first' : 'right');
        expect(
          wire,
          isNot(contains(who == 'LEFT' ? 'PROJECT_RIGHT' : 'PROJECT_LEFT')),
        );
        if (sent.add(who)) {
          return respondOmpTool(req.response, model, 'bash', {
            'command':
                'echo ready > start-$who.txt && sleep ${who == 'LEFT' ? 16 : 6} && echo done > finish-$who.txt',
          }, callId: 'same-tool');
        }
        await answerMessages(req.response, model, 'OK_$who');
      });
      final both = Future.wait([a.send('LEFT'), b.send('RIGHT')]);
      Future<void> detach(OmpWindow window, String id) async {
        final start = File(p.join(cwd.path, 'start-$id.txt'));
        for (var i = 0; i < 600 && !start.existsSync(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 35));
        }
        expect(start.existsSync(), isTrue, reason: '$id: ${window.prompted}');
        // The real SDK can background a shell on an incoming steer. This
        // exercises the same handoff as its 60s foreground timeout.
        window.sessions.last.server.write({
          'type': 'steer',
          'id': 'fixture_steer_$id',
          'message': 'Continue while waiting $id',
        });
        for (var i = 0; i < 140 && window.observed.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(window.observed.values.single.background, isTrue);
      }

      await Future.wait([detach(a, 'LEFT'), detach(b, 'RIGHT')]);
      final leftJob = a.observed.keys.single;
      final rightJob = b.observed.keys.single;
      expect(leftJob, isNot(rightJob));
      a.kernel.stopTask(rightJob);
      a.kernel.stopTask(leftJob);
      await both;
      // KernelTask has running/succeeded/failed. The journal preserves
      // the difference between cancellation and a process failure.
      expect(a.observed[leftJob]!.status.name, 'failed');
      expect(b.observed[rightJob]!.status.name, 'succeeded');
      expect(File(p.join(cwd.path, 'finish-LEFT.txt')).existsSync(), isFalse);
      expect(
        File(p.join(cwd.path, 'finish-RIGHT.txt')).readAsStringSync().trim(),
        'done',
      );
      expect(left.commands.last.status, 'cancelled');
      expect(right.commands.last.status, 'succeeded');
      final shell = await review.freeze([right.commands.last.source.turn]);
      expect(shell.commands.single.source.task, rightJob);
      expect(
        shell.files.map((f) => f.path),
        containsAll(['start-RIGHT.txt', 'finish-RIGHT.txt']),
      );
      for (final edit in shell.files) {
        expect(edit.sources.single.task, rightJob);
        expect(edit.path, isNot(contains('LEFT')));
      }
      for (final watch in [left, right]) {
        expect(watch.commands.map((c) => c.source.turn).toSet(), hasLength(1));
        expect(watch.commands.map((c) => c.status), contains('background'));
        expect(
          watch.commands.last.source.task,
          watch == left ? leftJob : rightJob,
        );
      }
      for (final f in fixtures.entries) {
        expect(f.key.readAsStringSync(), f.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'native PTY prompts, input and stop remain local to each approved conversation',
    () async {
      final (:a, :b, :server, :cwd, :fixtures) = await openOmpWindows(
        exe,
        const OmpProfile(terminal: true),
      );
      final greeted = <String>{};
      final results = <String>{};
      for (final w in [a, b]) {
        w.approve = true;
        w.kernel.channels.setRestricted(false);
      }
      a.kernel.channels.setChannel('@first/$ompFixtureModel');
      server.listen((req) async {
        final content = await utf8.decodeStream(req);
        final body = jsonDecode(content) as Map;
        final model = body['model'] as String;
        final who = model == ompFixtureModel ? 'LEFT' : 'RIGHT';
        expect(req.uri.pathSegments.first, who == 'LEFT' ? 'first' : 'right');
        expect(
          content.contains(
            who == 'LEFT' ? 'VALUE_FOR_RIGHT' : 'VALUE_FOR_LEFT',
          ),
          isFalse,
        );
        expect(content.contains('DO_NOT_FORWARD'), isFalse);
        if (greeted.add(who)) {
          final command =
              'test -t 0 && printf "READY_$who " || echo NO_TERMINAL; read answer; '
              r'echo "$answer" > result-'
              '$who.txt';
          final tools = (body['tools'] as List).whereType<Map>();
          expect(
            tools.singleWhere((t) => t['name'] == 'bash').toString(),
            contains('pty'),
          );
          return respondOmpTool(req.response, model, 'bash', {
            'command': command,
            'timeout': 26,
            'pty': true,
          }, callId: 'same-pty');
        }
        results.add(who);
        await answerMessages(req.response, model, 'OK_$who');
      });
      final both = Future.wait([a.send('LEFT'), b.send('RIGHT')]);
      Future<void> ready(OmpWindow w, String id) async {
        for (var i = 0; i < 640; i++) {
          if (w.kernel.activeConsole?.screen.join().contains('READY_$id') ==
              true) {
            return;
          }
          if (results.contains(id)) break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        fail(
          '$id terminal was not ready, prompts=${w.prompted}, replied=$results',
        );
      }

      await Future.wait([ready(a, 'LEFT'), ready(b, 'RIGHT')]);
      final l = a.kernel.activeConsole!, r = b.kernel.activeConsole!;
      expect(l, isNot(same(r)));
      expect(l.screen.join(), isNot(contains('READY_RIGHT')));
      expect(r.screen.join(), isNot(contains('READY_LEFT')));
      l.resize(75, 11);
      r.resize(94, 19);
      for (
        var i = 0;
        i < 90 && (l.screen.length != 11 || r.screen.length != 19);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(l.screen, hasLength(11));
      expect(r.screen, hasLength(19));
      l.stop();
      for (var i = 0; i < 160 && !l.ended; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(l.ended, isTrue);
      expect(r.ended, isFalse);
      l.write('DO_NOT_FORWARD\r');
      r.write('VALUE_FOR_RIGHT\r');
      await both;
      expect(results, containsAll(['LEFT', 'RIGHT']));
      expect(r.ended, isTrue);
      expect(a.kernel.activeConsole, isNull);
      expect(b.kernel.activeConsole, isNull);
      expect(File(p.join(cwd.path, 'result-LEFT.txt')).existsSync(), isFalse);
      expect(
        File(p.join(cwd.path, 'result-RIGHT.txt')).readAsStringSync().trim(),
        'VALUE_FOR_RIGHT',
      );
      for (final entry in fixtures.entries) {
        expect(entry.key.readAsStringSync(), entry.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'LSP runs an approved local hover only, without starting in the private window',
    () async {
      final (:a, :b, :cwd, :fixtures, :server) = await openOmpWindows(
        exe,
        const OmpProfile(languageServers: true),
        testBin: true,
      );
      final bin = Directory(p.join(cwd.parent.path, 'fixture-bin'))
        ..createSync();
      final gopls = p.join(
        bin.path,
        Platform.isWindows ? 'gopls.exe' : 'gopls',
      );
      final dart = p.join(
        Platform.environment['FLUTTER_ROOT']!,
        'bin',
        'cache',
        'dart-sdk',
        'bin',
        Platform.isWindows ? 'dart.exe' : 'dart',
      );
      final stub = File(p.join(bin.path, 'fixture_lsp.dart'));
      File('test/kernel/fixture_lsp.dart').copySync(stub.path);
      final compiled = await Process.run(dart, [
        'compile',
        'exe',
        stub.path,
        '-o',
        gopls,
      ], workingDirectory: bin.path);
      expect(compiled.exitCode, 0, reason: compiled.stderr.toString());
      final calls = File(p.join(bin.path, 'lsp-calls.txt'));
      File(p.join(cwd.path, 'go.mod'))
          .writeAsStringSync('module example.invalid/synthetic\n\ngo 1.22\n');
      final input = File(p.join(cwd.path, 'main.go'));
      const original = 'package main\nfunc main() {}\n';
      input.writeAsStringSync(original);
      a.approve = b.approve = true;
      a.kernel.channels.setRestricted(false);
      a.kernel.channels.setChannel('@first/$ompFixtureModel');
      var attempts = 0;
      var detail = false;
      server.listen((req) async {
        final wire = await utf8.decodeStream(req);
        final body = jsonDecode(wire) as Map;
        final model = body['model'] as String;
        final hasLsp = (body['tools'] as List).whereType<Map>().any(
          (t) => t['name'] == 'lsp',
        );
        if (model == ompOtherModel) {
          expect(hasLsp, isFalse);
          expect(wire, isNot(contains('LOCAL_SYMBOL_DETAIL')));
          return await answerMessages(req.response, model, 'OK_PRIVATE');
        }
        expect(hasLsp, isTrue);
        if (attempts++ == 0) {
          return await respondOmpTool(req.response, model, 'lsp', {
            'action': 'hover',
            'file': 'main.go',
            'line': 2,
            'symbol': 'main',
          }, callId: 'inspect');
        }
        detail = wire.contains('LOCAL_SYMBOL_DETAIL');
        await answerMessages(req.response, model, 'OK_NORMAL');
      });
      await b.send('PRIVATE');
      expect(calls.existsSync(), isFalse);
      await a.send('NORMAL');
      expect(
        detail,
        isTrue,
        reason: 'The authorized hover did not reach the model.',
      );
      expect(a.prompted.where((t) => t == 'lsp'), hasLength(1));
      expect(calls.readAsLinesSync(), ['started', 'opened', 'hover']);
      expect(input.readAsStringSync(), original);
      for (final f in fixtures.entries) {
        expect(f.key.readAsStringSync(), f.value);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
