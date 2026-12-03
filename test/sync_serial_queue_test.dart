import 'dart:async';

import 'package:fl_lib/src/core/sync/log/queue.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SyncSerialQueue', () {
    test('runs exclusive tasks strictly one at a time in FIFO order even after errors', () async {
      final queue = SyncSerialQueue();
      final order = <String>[];
      var active = 0;
      var maxActive = 0;

      final firstGate = Completer<void>();
      final t1 = queue.enqueue((_) async {
        active++;
        if (active > maxActive) maxActive = active;
        order.add('t1:start');
        await firstGate.future;
        order.add('t1:end');
        active--;
        throw StateError('boom');
      });
      final t2 = queue.enqueue((_) async {
        active++;
        if (active > maxActive) maxActive = active;
        order.add('t2');
        active--;
        return 42;
      });

      await pumpEventQueue();
      expect(order, ['t1:start']);

      firstGate.complete();
      await expectLater(t1, throwsStateError);
      expect(await t2, 42);
      expect(maxActive, 1);
      expect(order, ['t1:start', 't1:end', 't2']);
    });

    test('coalesces waiting sync calls into a single follow-up execution and does not merge across exclusive barriers', () async {
      final queue = SyncSerialQueue();
      final gate = Completer<void>();
      final order = <String>[];

      final f1 = queue.enqueueCoalesced((_) async {
        order.add('s1');
        await gate.future;
      });
      // Coalesced batch before exclusive barrier.
      final preWaiters = [
        for (var i = 0; i < 3; i++)
          queue.enqueueCoalesced((_) async {
            order.add('pre');
          }),
      ];
      final barrier = queue.enqueue((_) async {
        order.add('barrier');
      });
      // Coalesced batch after exclusive barrier must NOT merge into `pre`.
      final postWaiters = [
        for (var i = 0; i < 3; i++)
          queue.enqueueCoalesced((_) async {
            order.add('post');
          }),
      ];

      await pumpEventQueue();
      expect(order, ['s1']);
      gate.complete();
      await f1;
      await Future.wait(preWaiters);
      await barrier;
      await Future.wait(postWaiters);
      expect(order, ['s1', 'pre', 'barrier', 'post']);
    });

    test('invalidate marks both in-flight and previously queued exclusive tokens stale and drops coalesced syncs', () async {
      final queue = SyncSerialQueue();
      final gate = Completer<void>();
      var inFlightCurrentAtEnd = true;
      var coalescedRan = false;
      bool? queuedExclusiveWasCurrent;

      final f1 = queue.enqueueCoalesced((token) async {
        await gate.future;
        inFlightCurrentAtEnd = token.isCurrent;
      });
      final dropped = queue.enqueueCoalesced((_) async {
        coalescedRan = true;
      });
      final exclusive = queue.enqueue((token) async {
        queuedExclusiveWasCurrent = token.isCurrent;
      });

      await pumpEventQueue();
      queue.invalidate();
      await dropped;
      expect(coalescedRan, isFalse);

      gate.complete();
      await f1;
      await exclusive;
      expect(inFlightCurrentAtEnd, isFalse);
      expect(queuedExclusiveWasCurrent, isFalse);
    });

    test('overlapping resets keep isResetting true until the last finishes, clear before completion, and recover on error', () async {
      final queue = SyncSerialQueue();
      final r1Gate = Completer<void>();
      final r2Gate = Completer<void>();
      final order = <String>[];

      final r1 = queue.enqueueReset((_) async {
        order.add('r1:start');
        await r1Gate.future;
        order.add('r1:end');
        throw StateError('r1 failed');
      });
      final r2 = queue.enqueueReset((_) async {
        order.add('r2:start');
        await r2Gate.future;
        order.add('r2:end');
      });
      // Simulates an account switch queuing a sync behind an active reset.
      final postResetSync = queue.enqueueCoalesced((token) async {
        expect(queue.isResetting, isFalse);
        expect(token.isCurrent, isTrue);
        order.add('post-sync');
      });

      await pumpEventQueue();
      expect(queue.isResetting, isTrue);
      expect(order, ['r1:start']);

      r1Gate.complete();
      await expectLater(r1, throwsStateError);
      // r2 is still active so isResetting must remain true.
      expect(queue.isResetting, isTrue);
      await pumpEventQueue();
      expect(order, ['r1:start', 'r1:end', 'r2:start']);

      r2Gate.complete();
      await r2;
      // Must already be false immediately upon awaiting the final reset, before
      // any subsequent queued task executes.
      expect(queue.isResetting, isFalse);
      await postResetSync;
      expect(order, ['r1:start', 'r1:end', 'r2:start', 'r2:end', 'post-sync']);
    });
  });
}
