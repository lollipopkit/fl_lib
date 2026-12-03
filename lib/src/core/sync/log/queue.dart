import 'dart:async';
import 'dart:collection';

/// Generation token captured when an operation is enqueued.
///
/// Becomes stale as soon as [SyncSerialQueue.invalidate] or
/// [SyncSerialQueue.enqueueReset] advances the queue's generation, letting
/// queued or in-flight operations skip work or discard UI state once superseded.
final class SyncToken {
  SyncToken._(this._queue, this.generation);

  final SyncSerialQueue _queue;
  final int generation;

  /// Whether no invalidation or reset has superseded this operation.
  bool get isCurrent => _queue.generation == generation;
}

/// Single-writer serial command queue with generation tokens and coalescing.
///
/// All state-mutating sync operations (sync, compact, key rotation, carried
/// group reset, local/remote reset) run strictly one at a time through this
/// queue, eliminating overlapping mutations and manual future-set draining.
final class SyncSerialQueue {
  int _generation = 0;
  int _resetPending = 0;
  bool _draining = false;
  final Queue<_QueueEntry> _pending = Queue<_QueueEntry>();
  _CoalescedEntry? _coalesced;

  /// Monotonic generation advanced by [invalidate] and [enqueueReset].
  int get generation => _generation;

  /// Whether a reset operation is queued or currently executing.
  bool get isResetting => _resetPending > 0;

  /// Invalidates any queued or in-flight operation's [SyncToken] and drops all
  /// waiting coalesced syncs queued before this point.
  void invalidate() {
    _generation++;
    _coalesced = null;
    if (_pending.isEmpty) return;
    final dropped = <_CoalescedEntry>[];
    _pending.removeWhere((entry) {
      if (entry is _CoalescedEntry) {
        dropped.add(entry);
        return true;
      }
      return false;
    });
    for (final entry in dropped) {
      entry.completeSkipped();
    }
  }

  /// Enqueues an ordinary sync action, coalescing multiple waiting callers into
  /// a single execution behind any currently running or queued operations.
  /// Never merges across a subsequent exclusive barrier.
  Future<void> enqueueCoalesced(Future<void> Function(SyncToken token) action) {
    final existing = _coalesced;
    if (existing != null) {
      return existing.completer.future;
    }
    final entry = _CoalescedEntry(action, generation: _generation);
    _coalesced = entry;
    _pending.addLast(entry);
    _pump();
    return entry.completer.future;
  }

  /// Enqueues an exclusive operation in FIFO order.
  Future<T> enqueue<T>(Future<T> Function(SyncToken token) action) {
    // Seal any trailing coalesced entry so syncs requested after this barrier
    // run after it rather than merging ahead of it.
    _coalesced = null;
    final entry = _TaskEntry<T>(action, generation: _generation);
    _pending.addLast(entry);
    _pump();
    return entry.completer.future;
  }

  /// Invalidates in-flight and coalesced work, marks [isResetting] true until
  /// this operation finishes, and runs [action] exclusively in FIFO order.
  Future<T> enqueueReset<T>(Future<T> Function(SyncToken token) action) {
    invalidate();
    _resetPending++;
    final entry = _TaskEntry<T>(action, generation: _generation, isReset: true);
    _pending.addLast(entry);
    _pump();
    return entry.completer.future;
  }

  void _pump() {
    if (_draining) return;
    _draining = true;
    unawaited(_drainLoop());
  }

  Future<void> _drainLoop() async {
    try {
      while (_pending.isNotEmpty) {
        final entry = _pending.removeFirst();
        if (identical(_coalesced, entry)) {
          _coalesced = null;
        }
        await entry.run(
          SyncToken._(this, entry.generation),
          onDone: entry.isReset ? () => _resetPending-- : null,
        );
      }
    } finally {
      _draining = false;
      if (_pending.isNotEmpty) {
        _pump();
      }
    }
  }
}

sealed class _QueueEntry {
  const _QueueEntry({required this.generation, this.isReset = false});

  final int generation;
  final bool isReset;

  Future<void> run(SyncToken token, {void Function()? onDone});
}

final class _CoalescedEntry extends _QueueEntry {
  _CoalescedEntry(this._action, {required super.generation});

  final Future<void> Function(SyncToken token) _action;
  final Completer<void> completer = Completer<void>();

  void completeSkipped() {
    if (!completer.isCompleted) completer.complete();
  }

  @override
  Future<void> run(SyncToken token, {void Function()? onDone}) async {
    try {
      await _action(token);
      onDone?.call();
      if (!completer.isCompleted) completer.complete();
    } catch (e, s) {
      onDone?.call();
      if (!completer.isCompleted) completer.completeError(e, s);
    }
  }
}

final class _TaskEntry<T> extends _QueueEntry {
  _TaskEntry(this._action, {required super.generation, super.isReset});

  final Future<T> Function(SyncToken token) _action;
  final Completer<T> completer = Completer<T>();

  @override
  Future<void> run(SyncToken token, {void Function()? onDone}) async {
    try {
      final result = await _action(token);
      onDone?.call();
      if (!completer.isCompleted) completer.complete(result);
    } catch (e, s) {
      onDone?.call();
      if (!completer.isCompleted) completer.completeError(e, s);
    }
  }
}
