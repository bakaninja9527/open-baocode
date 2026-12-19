import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:flutter_test/flutter_test.dart';

import '../kernel_test.dart' show FakeCli, claude;

class _Process extends FakeCli implements SessionProcess {}

void main() {
  test(
    'interrupted queue keeps order and retries only on explicit request',
    () async {
      final cli = FakeCli();
      final (:kernel, :transcript, events: _) = claude(cli);
      addTearDown(kernel.dispose);
      kernel
        ..send(const KernelTurn(id: 'a', text: 'working'))
        ..send(const KernelTurn(id: 'b', text: 'waiting'))
        ..send(const KernelTurn(id: 'c', text: 'held'));
      await pumpEventQueue();
      cli.push(ClaudeExit.message(1, 'disconnected'));
      await pumpEventQueue();
      expect(transcript.queued.map((q) => q.$1), ['b', 'c']);
      expect(transcript.queued.every((q) => q.$2.retryOnly), isTrue);
      expect(await kernel.cancelQueued('c'), isTrue);
      expect(kernel.retryMessage('b', 'again'), isTrue);
      expect(kernel.retryMessage('b', 'duplicate'), isFalse);
      await pumpEventQueue();
      expect(transcript.queued, isEmpty);
      expect(cli.written.where((m) => m['uuid'] == 'again'), hasLength(1));
    },
  );

  test(
    'stalled ACP keeps a separate manual retry without replaying work',
    () async {
      final cli = FakeCli();
      final (:kernel, :transcript, events: _) = claude(cli);
      addTearDown(kernel.dispose);
      kernel.send(const KernelTurn(id: 'a', text: 'original'));
      await pumpEventQueue();
      cli.push({
        'type': 'result',
        'subtype': 'error_during_execution',
        'is_error': true,
        'result': 'timeout',
        'retry_interrupted': true,
      });
      await pumpEventQueue();
      expect(transcript.queued.single.$2.text, 'original');
      expect(transcript.queued.single.$2.retryOnly, isTrue);
      expect(cli.written.where((m) => m['type'] == 'user'), hasLength(1));
    },
  );

  test('failed request reclaims only messages cancelled by the CLI', () async {
    final cli = FakeCli(
      answers: {
        'cancel_async_message': {'cancelled': true},
      },
    );
    final (:kernel, :transcript, events: _) = claude(cli);
    addTearDown(kernel.dispose);
    kernel
      ..send(const KernelTurn(id: 'a', text: 'working'))
      ..send(const KernelTurn(id: 'b', text: 'waiting'));
    await pumpEventQueue();
    cli.push({
      'type': 'result',
      'subtype': 'error_during_execution',
      'is_error': true,
      'result': '429',
    });
    await pumpEventQueue();
    expect(transcript.queued.single.$2.retryOnly, isTrue);
    expect(transcript.queued.single.$2.text, 'waiting');
  });

  test(
    'only three warm CLI processes are kept, busy turns are protected',
    () async {
      final processes = List.generate(5, (_) => _Process());
      for (final cli in processes) {
        final kernel = claude(cli).kernel;
        addTearDown(kernel.dispose);
        if (cli == processes.first) {
          kernel.send(const KernelTurn(id: 'work', text: 'running'));
        } else {
          kernel.prepare();
        }
        await pumpEventQueue();
      }
      expect(processes.map((cli) => cli.closed), [
        false,
        true,
        false,
        false,
        false,
      ]);
    },
  );

  test('unexpected CLI cancellation preserves the pending message', () async {
    final cli = FakeCli();
    final (:kernel, :transcript, events: _) = claude(cli);
    addTearDown(kernel.dispose);
    kernel
      ..send(const KernelTurn(id: 'one', text: 'active'))
      ..send(const KernelTurn(id: 'two', text: 'next'));
    await pumpEventQueue();
    cli.push({
      'type': 'command_lifecycle',
      'state': 'cancelled',
      'command_uuid': 'two',
    });
    await pumpEventQueue();
    expect(transcript.queued.single.$2.retryOnly, isTrue);
    expect(transcript.queued.single.$2.text, 'next');
    expect(await kernel.cancelQueued('two'), isTrue);
    await pumpEventQueue();
    expect(transcript.queued, isEmpty);
  });

  testWidgets('only an idle process expires and refocusing renews its lease', (
    tester,
  ) async {
    final cli = _Process();
    final kernel = claude(cli).kernel;
    addTearDown(kernel.dispose);
    kernel.prepare();
    await tester.pump();
    await tester.pump(const Duration(minutes: 29));
    expect(cli.closed, isFalse);
    kernel.prepare();
    await tester.pump(const Duration(minutes: 29));
    expect(cli.closed, isFalse);
    await tester.pump(const Duration(minutes: 1));
    expect(cli.closed, isTrue);
  });

  testWidgets('an active process never expires on the idle timer', (
    tester,
  ) async {
    final cli = _Process();
    final kernel = claude(cli).kernel;
    addTearDown(kernel.dispose);
    kernel.prepare();
    await tester.pump();
    kernel.send(const KernelTurn(id: 'long', text: 'running'));
    await tester.pump();
    await tester.pump(const Duration(minutes: 61));
    expect(cli.closed, isFalse);
  });
}
