import 'package:baocode/kernel/change_origin.dart';
import 'package:flutter_test/flutter_test.dart';

class _Watch implements JournalWatch {
  final evidence = <({ChangeOrigin origin, String status})>[];
  @override
  void command(ChangeOrigin source, String command, String status) {
    evidence.add((origin: source, status: status));
  }

  @override
  void nativeChanges(ChangeOrigin source, Map<String, Object?> event) {
    evidence.add((origin: source, status: 'native'));
  }

  @override
  Future<void> edit(
    ChangeOrigin source,
    String path, {
    required bool before,
    bool failed = false,
  }) async {}
  @override
  Future<void> beforeCommand(ChangeOrigin source, String command) async {}
}

void main() {
  test('parent, subagent and task capture origins across user turns in two windows', () {
    final a = _Watch(), b = _Watch();
    var current = 'first';
    final left = ChangeTracker(
      turn: () => current,
      engine: () => 'builtin',
      watch: () => a,
    );
    final right = ChangeTracker(
      turn: () => 'other',
      engine: () => 'codex',
      watch: () => b,
    );
    for (final tracker in [left, right]) {
      tracker
        ..source('agent')
        ..receive({
          'type': 'assistant',
          'parent_tool_use_id': 'agent',
          'message': {
            'content': [
              {
                'type': 'tool_use',
                'id': 'same',
                'name': 'Bash',
                'input': {'command': 'flutter test'},
              },
            ],
          },
        })
        ..receive({
          'type': 'system',
          'subtype': 'task_started',
          'task_id': 'bg',
          'tool_use_id': 'same',
          'is_backgrounded': true,
        })
        ..receive({
          'type': 'user',
          'message': {
            'content': [
              {'type': 'tool_result', 'tool_use_id': 'same', 'is_error': false},
            ],
          },
          'tool_use_result': {'backgroundTaskId': 'bg'},
        });
    }
    current = 'next';
    left
      ..closeTurn('first', interrupted: false)
      ..receive({
        'type': 'system',
        'subtype': 'task_notification',
        'task_id': 'bg',
        'status': 'completed',
      })
      ..receive({
        'type': 'system',
        'subtype': 'task_notification',
        'task_id': 'bg',
        'status': 'failed',
      });
    expect(a.evidence.map((e) => e.status), [
      'running',
      'background',
      'succeeded',
    ]);
    expect(a.evidence.last.origin.turn, 'first');
    expect(a.evidence.last.origin.task, 'bg');
    expect(a.evidence.last.origin.agent, 'agent');
    expect(a.evidence.last.origin.engine, 'builtin');
    expect(b.evidence.last.origin.turn, 'other');
    expect(b.evidence.last.status, 'background');
    left.receive({
      'type': 'system',
      'subtype': 'open_bao_changes',
      'parent_tool_use_id': 'agent',
      'tool_use_id': 'child',
      'threadId': 'native',
      'turnId': 'id',
    });
    expect(a.evidence.last.origin.turn, 'first');
    expect(a.evidence.last.origin.nativeTurn, 'id');
    expect(left.source('new')!.turn, 'next');
    right.reset();
    expect(b.evidence.last.status, 'unknown');
    expect(right.lookup('same'), isNull);
  });

  test(
    'late native results retain a running shell but never borrow a new turn',
    () {
      final watch = _Watch();
      var current = 'first';
      final tracker = ChangeTracker(
        turn: () => current,
        engine: () => 'omp',
        watch: () => watch,
      );
      tracker.receive({
        'type': 'assistant',
        'message': {
          'content': [
            {
              'type': 'tool_use',
              'name': 'Bash',
              'id': 'old',
              'input': {'command': 'echo test'},
            },
          ],
        },
      });
      tracker.receive({
        'type': 'user',
        'message': {
          'content': [
            {'type': 'tool_result', 'tool_use_id': 'old'},
          ],
        },
        'tool_use_result': {'backgroundTaskId': 'bg'},
      });
      tracker.closeTurn(current, interrupted: false);
      current = 'new';
      for (var i = 0; i < 4050; i++) {
        tracker.source('other$i');
      }
      tracker.receive({
        'type': 'system',
        'subtype': 'task_notification',
        'task_id': 'bg',
        'status': 'stopped',
      });
      const event = {
        'type': 'system',
        'subtype': 'open_bao_changes',
        'kind': 'omp_journal',
        'tool_use_id': 'old',
        'threadId': 'thread',
        'turnId': 'child-turn',
      };
      tracker.receive(event);
      expect(watch.evidence.map((e) => e.status), [
        'running',
        'background',
        'cancelled',
        'native',
      ]);
      expect(watch.evidence.last.origin.turn, 'first');
      expect(watch.evidence.last.origin.task, 'bg');
      tracker.reset();
      tracker.receive(event);
      expect(watch.evidence, hasLength(4));
    },
  );
}
