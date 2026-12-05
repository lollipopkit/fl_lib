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

    test('overlapping resets preserve config-triggered sync via onResetsDrained with fresh config/token', () async {
      final order = <String>[];
      var latestConfig = 'v1';
      late final SyncSerialQueue queue;
      Future<void>? drainedSync;
      queue = SyncSerialQueue(
        onResetsDrained: () {
          order.add('drained:$latestConfig');
          drainedSync = queue.enqueueCoalesced((token) async {
            expect(queue.isResetting, isFalse);
            expect(token.isCurrent, isTrue);
            order.add('sync:$latestConfig');
          });
        },
      );

      final r1Gate = Completer<void>();
      final r2Gate = Completer<void>();
      var oldCallbackRan = false;

      final r1 = queue.enqueueReset((_) async {
        order.add('r1:start');
        await r1Gate.future;
        order.add('r1:end');
      });
      // Ordinary sync followed by a config-triggered sync coalesces and promotes
      // `surviveReset` so it is not dropped when `r2` overlaps `r1`.
      final normalSync = queue.enqueueCoalesced((_) async {
        oldCallbackRan = true;
      });
      final configSync = queue.enqueueCoalesced(
        (_) async {
          oldCallbackRan = true;
        },
        surviveReset: true,
      );
      latestConfig = 'v2';
      final r2 = queue.enqueueReset((_) async {
        order.add('r2:start');
        await r2Gate.future;
        order.add('r2:end');
      });

      await Future.wait([normalSync, configSync]);
      expect(oldCallbackRan, isFalse);

      r1Gate.complete();
      await r1;
      // Not drained yet while r2 is still active.
      expect(drainedSync, isNull);
      expect(queue.isResetting, isTrue);

      latestConfig = 'v3';
      r2Gate.complete();
      await r2;
      expect(queue.isResetting, isFalse);
      expect(drainedSync, isNotNull);
      await drainedSync;
      expect(oldCallbackRan, isFalse);
      expect(order, ['r1:start', 'r1:end', 'r2:start', 'r2:end', 'drained:v3', 'sync:v3']);
    });

    test('explicit invalidate clears pending post-reset resync and in-flight surviveReset triggers resync on reset', () async {
      var drainedCount = 0;
      final queue = SyncSerialQueue(onResetsDrained: () => drainedCount++);

      // 1. Explicit invalidate (e.g. logout) suppresses post-reset resync.
      final r1Gate = Completer<void>();
      final r2Gate = Completer<void>();
      final r1 = queue.enqueueReset((_) => r1Gate.future);
      final cfg = queue.enqueueCoalesced((_) async {}, surviveReset: true);
      final r2 = queue.enqueueReset((_) => r2Gate.future);
      await cfg;
      queue.invalidate();
      r1Gate.complete();
      r2Gate.complete();
      await Future.wait([r1, r2]);
      expect(drainedCount, 0);

      // 2. An in-flight surviveReset sync interrupted by enqueueReset still
      //    triggers onResetsDrained once the reset finishes.
      final syncStarted = Completer<void>();
      final releaseSync = Completer<void>();
      var sawStale = false;
      final inFlight = queue.enqueueCoalesced(
        (token) async {
          syncStarted.complete();
          await releaseSync.future;
          sawStale = !token.isCurrent;
        },
        surviveReset: true,
      );
      await syncStarted.future;
      final r3 = queue.enqueueReset((_) async {});
      releaseSync.complete();
      await Future.wait([inFlight, r3]);
      expect(sawStale, isTrue);
      expect(drainedCount, 1);
    });

    test('throwing onResetsDrained decrements reset counter once and preserves future reset accounting', () async {
      var shouldThrow = true;
      var drainedCalls = 0;
      final order = <String>[];
      final uncaught = <Object>[];

      await runZonedGuarded(() async {
        final queue = SyncSerialQueue(
          onResetsDrained: () {
            drainedCalls++;
            if (shouldThrow) throw StateError('drain boom');
            order.add('drained:$drainedCalls');
          },
        );

        // 1. Successful reset whose onResetsDrained throws must complete the
        //    reset future normally, report the callback error separately, and
        //    NOT decrement _resetPending twice or break subsequent queued tasks.
        final r1Gate = Completer<void>();
        final r1 = queue.enqueueReset((_) => r1Gate.future);
        final cfg1 = queue.enqueueCoalesced((_) async {}, surviveReset: true);
        final r2 = queue.enqueueReset((_) async {});
        final afterDrainThrow = queue.enqueue((_) async {
          order.add('after-r2');
        });
        await cfg1;
        r1Gate.complete();
        await r1;
        await r2;
        expect(queue.isResetting, isFalse);
        expect(drainedCalls, 1);
        expect(uncaught, [isA<StateError>()]);
        await afterDrainThrow;
        expect(order, ['after-r2']);

        // 2. Failing reset whose onResetsDrained also throws preserves the reset
        //    action error and still keeps _resetPending at 0.
        final r3Gate = Completer<void>();
        final r3 = queue.enqueueReset((_) => r3Gate.future);
        final cfg2 = queue.enqueueCoalesced((_) async {}, surviveReset: true);
        final r4 = queue.enqueueReset((_) async {
          throw ArgumentError('reset action failed');
        });
        await cfg2;
        r3Gate.complete();
        await r3;
        await expectLater(r4, throwsArgumentError);
        expect(queue.isResetting, isFalse);
        expect(drainedCalls, 2);
        expect(uncaught.length, 2);

        // 3. Subsequent reset still reports isResetting == true while active and
        //    fires onResetsDrained normally once it drains.
        shouldThrow = false;
        final r5Gate = Completer<void>();
        final r5 = queue.enqueueReset((_) => r5Gate.future);
        expect(queue.isResetting, isTrue);
        final cfg3 = queue.enqueueCoalesced((_) async {}, surviveReset: true);
        final r6 = queue.enqueueReset((_) async {});
        await cfg3;
        r5Gate.complete();
        await Future.wait([r5, r6]);
        expect(queue.isResetting, isFalse);
        expect(drainedCalls, 3);
        expect(order, ['after-r2', 'drained:3']);
      }, (e, _) => uncaught.add(e));
    });

    test('surviveReset resync scheduled in onResetsDrained survives a 3rd reset R3', () async {
      final order = <String>[];
      late final SyncSerialQueue queue;
      Completer<void>? syncGate;
      Completer<void>? syncStarted;
      Future<void>? latestDrainedSync;
      var drainCount = 0;

      queue = SyncSerialQueue(
        onResetsDrained: () {
          final n = ++drainCount;
          order.add('drained:$n');
          latestDrainedSync = queue.enqueueCoalesced(
            (token) async {
              order.add('sync$n:start');
              if (n == 1) {
                syncStarted?.complete();
                await syncGate?.future;
              }
              if (!token.isCurrent) {
                order.add('sync$n:stale');
                return;
              }
              order.add('sync$n:done');
            },
            surviveReset: true,
          );
        },
      );

      // R1 + config sync + R2 -> R2 drains and schedules drained sync #1 (with surviveReset: true).
      final r1Gate = Completer<void>();
      final r1 = queue.enqueueReset((_) => r1Gate.future);
      final cfg = queue.enqueueCoalesced((_) async {}, surviveReset: true);
      final r2 = queue.enqueueReset((_) async {});
      await cfg;
      syncStarted = Completer<void>();
      syncGate = Completer<void>();
      r1Gate.complete();
      await Future.wait([r1, r2]);
      expect(drainCount, 1);

      // While drained sync #1 is in flight, R3 arrives and supersedes it.
      await syncStarted.future;
      final r3 = queue.enqueueReset((_) async {
        order.add('r3');
      });
      syncGate.complete();
      await r3;
      expect(drainCount, 2);
      await latestDrainedSync;
      expect(order, ['drained:1', 'sync1:start', 'sync1:stale', 'r3', 'drained:2', 'sync2:start', 'sync2:done']);
    });
  });
}
