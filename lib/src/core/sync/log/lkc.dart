import 'dart:async';
import 'dart:math';

import 'package:fl_lib/src/core/lkc/client.dart';
import 'package:fl_lib/src/core/logger.dart';
import 'package:fl_lib/src/core/store/iface.dart';
import 'package:fl_lib/src/core/sync/base.dart';
import 'package:fl_lib/src/core/sync/log/groups.dart';
import 'package:fl_lib/src/core/sync/log/errors.dart';
import 'package:fl_lib/src/core/sync/log/host.dart';
import 'package:fl_lib/src/core/sync/log/keys.dart';
import 'package:fl_lib/src/core/sync/log/queue.dart';
import 'package:fl_lib/src/core/sync/log/recorder.dart';
import 'package:fl_lib/src/rust/api/lkc.dart';
import 'package:fl_lib/src/rust/api/sync_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The key file's name beside the log.
const lkcKeyFileName = 'identity.age';

/// An engine opened for [account] on [sync], pinned to [session].
typedef _Opened = ({String account, BigInt session, LkcSync sync, SyncLogEngine engine});

/// The operation-log sync on an app's LK Cloud log while [enabled]: on this
/// device's edits (after [_debounce]), on another device's batch
/// ([LkcSyncWatch]), and on every (re)connection, which may have missed some.
final class LkcLogSync {
  LkcLogSync({required this.client, required this.app, required this.enabled});

  final LkcClient client;

  /// Homebase's name for the app (`serverbox`, `llmbox`); permanent.
  final String app;

  /// Whether the app syncs to LK Cloud on this device.
  final ValueListenable<bool> enabled;

  static const _debounce = Duration(milliseconds: 500);

  late final _queue = SyncSerialQueue(
    onResetsDrained: () {
      if (_wanted) unawaited(_syncFromConfig());
    },
  );
  _Opened? _opened;
  Timer? _soon;

  /// Whether a local or remote reset is currently queued or in progress.
  bool get resetting => _queue.isResetting;
  bool get _resetting => _queue.isResetting;

  /// The account whose key was read last.
  String? _account;

  /// Monotonic carried-group change generation and last replayed generation.
  /// Advanced only to the generation captured before `engine.reset()` or
  /// `SyncLogEngine.forget()` succeeds, so concurrent group changes during
  /// an in-flight reset are never lost.
  var _groupsGen = 0;
  var _groupsReplayedGen = 0;
  bool get _groupsReplayPending => _groupsReplayedGen < _groupsGen;

  void _markGroupsReplayed(int targetGen) {
    if (_groupsReplayedGen < targetGen) _groupsReplayedGen = targetGen;
  }

  /// Whether the last read stopped at a newer build's batch.
  final tooNew = ValueNotifier(false);

  /// What the last run ended with, null when it went through: shown as the
  /// sync's failure.
  final lastFailure = ValueNotifier<Object?>(null);

  /// A run is going on.
  final running = ValueNotifier(false);

  /// When a run last went through.
  final lastSyncAt = ValueNotifier<DateTime?>(null);

  bool get _wanted {
    final uid = client.user.value?.id;
    return client.signedIn && uid != null && client.isBoundUser(uid) && enabled.value;
  }

  final _host = SyncHost();

  void init() {
    SyncRecorder.onLocal.add(() {
      if (_resetting || !_wanted) return;
      _soon?.cancel();
      _soon = Timer(_debounce, () => unawaited(sync()));
    });
    // A category carried or not: the log is read again from its start, and
    // everything here sent, so neither side misses what was left out.
    SyncGroups.changes.addListener(() {
      _groupsGen++;
      _carriedChanged();
    });
    // Signed out, or in as someone else: the next run opens anew, and what
    // this device knew of the account before goes.
    // Read again (a refresh) as the same account: nothing changed.
    var user = client.user.value?.id;
    client.user.addListener(() {
      final now = client.user.value?.id;
      if (now == user) return;
      final prevUser = user;
      user = now;
      SyncKeyring.syncLkcAccount(now);
      final was = _account ?? prevUser;
      if (was != null && was != now) unawaited(SyncKeyring.forget(was));
      reset();
      // Enqueue even if a reset is currently running: the serial queue runs
      // this coalesced sync right after all resets drain so the new account
      // never drops its initial sync.
      if (now != null) unawaited(_syncFromConfig());
    });
    // Not only on the event stream connecting: a device whose network keeps
    // it from listening still sends what was edited while sync was off.
    enabled.addListener(() {
      if (!enabled.value) {
        reset();
        return;
      }
      // Enqueue even while a reset is running so enabling sync takes effect
      // right after all resets drain rather than being dropped.
      unawaited(_syncFromConfig());
    });
    unawaited(sync());
  }

  /// What is carried changed: the log read again from its start on the serial
  /// queue so no other opening or engine run overlaps it.
  void _carriedChanged() {
    unawaited(
      _queue.enqueue((token) async {
        if (!_groupsReplayPending || !token.isCurrent || _resetting || !SqliteDb.isOpen) return;
        try {
          if (!await _applyPendingGroupReplay(token)) return;
          if (token.isCurrent && !_resetting) {
            await _runDirect((s) => s.run(), token);
          }
        } catch (e, s) {
          Loggers.app.warning('LK Cloud log sync: groups changed', e, s);
        }
      }),
    );
  }

  /// Applies a pending carried-group cursor reset, advancing [_groupsReplayedGen]
  /// only after `engine.reset()` or `SyncLogEngine.forget()` succeeds.
  Future<bool> _applyPendingGroupReplay(SyncToken token) async {
    if (!_groupsReplayPending) return true;
    if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return false;
    final targetGen = _groupsGen;
    final opened = _opened;
    if (opened == null) {
      await syncCall(() => SyncLogEngine.forget(host: _host.call));
      _markGroupsReplayed(targetGen);
      return true;
    }
    try {
      await syncCall(opened.engine.reset);
      _markGroupsReplayed(targetGen);
      return true;
    } on Object {
      if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return false;
      await syncCall(() => SyncLogEngine.forget(host: _host.call));
      _opened = null;
      _markGroupsReplayed(targetGen);
      return true;
    }
  }

  /// Reads what other devices sent, then sends what this one has.
  Future<void> sync() => _queue.enqueueCoalesced((token) => _runDirect((s) => s.run(), token));

  Future<void> _syncFromConfig() =>
      _queue.enqueueCoalesced((token) => _runDirect((s) => s.run(), token), surviveReset: true);

  /// Reads what other devices sent, when the log at [seq] has any not read
  /// here (this device's own append is announced too).
  Future<void> pull(int seq) => _queue.enqueue(
    (token) => _runDirect((s) async {
      if (await s.behind(seq: seq)) await s.pull();
    }, token),
  );

  /// Another device wrote the account's key file: checked again now, bypassing
  /// any cached mismatch so a newly resealed file recovers immediately.
  /// Returns true when the key opened and sync ran.
  Future<bool> keyChanged() => _queue.enqueue((token) async {
    if (!token.isCurrent || _resetting || !_wanted) return false;
    final uid = client.user.value?.id;
    if (uid == null) return false;
    try {
      // Drop the cached engine along with the released SyncKey handle so the
      // subsequent `_runDirect` builds a new engine holding the fresh Arc<SyncKey>.
      _opened = null;
      SyncKeyring.release(uid);
      if (!token.isCurrent || _resetting || !_wanted) return false;
      await key();
    } catch (e, s) {
      if (e is! SyncPasswordMismatch && e is! SyncPasswordMissing && e is! SyncSecretKeyMissing) {
        Loggers.app.warning('LK Cloud sync key', e, s);
      }
      return false;
    }
    if (!token.isCurrent || _resetting || !_wanted) return false;
    if (lastFailure.value is SyncPasswordMismatch || lastFailure.value is SyncSecretKeyMissing) {
      lastFailure.value = null;
    }
    return await _runDirect((s) => s.run(), token);
  });

  /// Signed in again (as the same account) since [opened] was.
  static bool _stale(_Opened opened) => opened.sync.sessionIdentity() != opened.session;

  Future<_Opened?> _ensureOpened(
    SyncToken token, {
    void Function(LkcSync sync, BigInt session)? onPinned,
  }) async {
    final existing = _opened;
    if (existing != null && !_stale(existing)) {
      onPinned?.call(existing.sync, existing.session);
      return existing;
    }
    _opened = null;
    final opened = await _openDirect(token, onPinned: onPinned);
    if (!token.isCurrent) return null;
    return _opened = opened;
  }

  Future<bool> _runDirect(
    Future<void> Function(SyncLogEngine) run,
    SyncToken token, {
    bool force = false,
  }) async {
    (LkcSync, BigInt)? pinnedSession;
    bool sessionStale() => pinnedSession != null && pinnedSession!.$1.sessionIdentity() != pinnedSession!.$2;
    bool allowed() => !_resetting && (force ? (client.signedIn && client.user.value != null) : _wanted);
    bool isStillCurrent() => token.isCurrent && allowed() && !sessionStale();
    if (!isStillCurrent()) return false;
    _Opened pinned;
    SyncLogEngine engine;
    try {
      final opened = await _ensureOpened(
        token,
        onPinned: (sync, session) => pinnedSession = (sync, session),
      );
      if (opened == null) {
        if (force && !_wanted && token.isCurrent) _opened = null;
        return false;
      }
      pinned = opened;
      pinnedSession = (opened.sync, opened.session);
      if (!isStillCurrent()) {
        if (_stale(opened) && identical(_opened, opened)) _opened = null;
        if (force && !_wanted && token.isCurrent) _opened = null;
        return false;
      }
      engine = opened.engine;
      // The password still opens the key: nothing syncs while it does not.
      final k = await key(on: opened.sync);
      _ensureAccount(opened.account, actual: k.id(), releaseOnMismatch: true);
    } catch (e, s) {
      if (token.isCurrent) _opened = null;
      if (!isStillCurrent()) return false;
      // Switching accounts while opening: the next run opens the new one's.
      if (e is LkcException && e.reason == 'account_changed') return false;
      lastFailure.value = e;
      if (e is! SyncPasswordMismatch && e is! SyncPasswordMissing && e is! SyncSecretKeyMissing) {
        Loggers.app.warning('LK Cloud log sync: opening', e, s);
      }
      return false;
    }
    if (!isStillCurrent()) {
      if (_stale(pinned) && identical(_opened, pinned)) _opened = null;
      if (force && !_wanted && token.isCurrent) _opened = null;
      return false;
    }
    running.value = true;
    var succeeded = false;
    try {
      if (_groupsReplayPending) {
        final targetGen = _groupsGen;
        try {
          await syncCall(engine.reset);
          _markGroupsReplayed(targetGen);
        } on Object {
          if (!isStillCurrent() || !SqliteDb.isOpen) rethrow;
          await syncCall(() => SyncLogEngine.forget(host: _host.call));
          _opened = null;
          _markGroupsReplayed(targetGen);
          if (!isStillCurrent() || !SqliteDb.isOpen) return false;
          final reopened = await _ensureOpened(token);
          if (reopened == null ||
              reopened.account != pinned.account ||
              reopened.session != pinned.session ||
              !isStillCurrent()) {
            if (reopened != null && _stale(reopened) && identical(_opened, reopened)) {
              _opened = null;
            }
            return false;
          }
          pinned = reopened;
          engine = reopened.engine;
        }
      }
      if (!isStillCurrent()) return false;
      await syncCall(() => run(engine));
      if (isStillCurrent()) {
        lastFailure.value = null;
        lastSyncAt.value = DateTime.now();
        succeeded = true;
      }
    } catch (e, s) {
      if (isStillCurrent()) {
        if (e is LkcException && e.reason == 'account_changed') return false;
        lastFailure.value = e;
        if (e is! SyncRefused && !(e is SyncError && e.kind == SyncEngineErrorKind.remote)) {
          Loggers.app.warning('LK Cloud log sync', e, s);
        }
      }
    } finally {
      if (isStillCurrent()) {
        tooNew.value = engine.tooNew();
      } else if (_stale(pinned) && identical(_opened, pinned)) {
        _opened = null;
      }
      if (force && !_wanted && token.isCurrent) {
        _opened = null;
      }
      running.value = false;
    }
    return succeeded;
  }

  void _ensureAccount(String uid, {String? actual, bool releaseOnMismatch = false}) {
    if ((actual != null && actual != uid) || !client.isBoundUser(uid)) {
      if (releaseOnMismatch) SyncKeyring.release(uid);
      throw const LkcException(
        code: LkcCode.perm,
        reason: 'account_changed',
        message: 'Signed-in account changed while opening sync key',
      );
    }
  }

  /// [app]'s sync pinned to the session [uid] is signed in under now, and
  /// that session.
  Future<(LkcSync, BigInt)> _pinned(String uid) async {
    final sync = await client.sync(app);
    _ensureAccount(uid);
    final session = sync.sessionIdentity();
    if (session == null || client.userSessionIdentity != session) {
      throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    }
    return (sync.pinned(identity: session), session);
  }

  /// Opens an engine while [token] says this opening is still current.
  Future<_Opened> _openDirect(
    SyncToken token, {
    void Function(LkcSync sync, BigInt session)? onPinned,
  }) async {
    final user = client.user.value;
    if (user == null) throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    final uid = user.id;
    // The engine and its key on one session: requests go under it, none
    // under a later one.
    final (sync, session) = await _pinned(uid);
    onPinned?.call(sync, session);
    final k = await key(on: sync);
    _ensureAccount(uid, actual: k.id(), releaseOnMismatch: true);
    await _bindDirect(uid, () => token.isCurrent);
    _ensureAccount(uid, releaseOnMismatch: true);
    final engine = await syncCall(() async => SyncLogEngine(lkc: sync, key: k, host: _host.call));
    return (account: uid, session: session, sync: sync, engine: engine);
  }

  /// The host's log state bound to [uid] while [current]: called inside the
  /// serial queue so no engine run overlaps it.
  Future<void> _bindDirect(String uid, bool Function() current) async {
    if (!current()) {
      throw const LkcException(code: LkcCode.perm, reason: 'account_changed', message: 'Opening superseded');
    }
    await syncCall(() => SyncLogEngine.bind(account: uid, host: _host.call));
    if (!current()) {
      throw const LkcException(code: LkcCode.perm, reason: 'account_changed', message: 'Opening superseded');
    }
    _account = uid;
  }

  @visibleForTesting
  Future<void> debugBind(String uid, {required bool Function() current}) =>
      _queue.enqueue((_) => _bindDirect(uid, current));

  @visibleForTesting
  Future<T> debugTracked<T>(Future<T> Function() f) => _queue.enqueue((_) => f());

  /// The account's sync key, opened with the password here: what the log,
  /// the backup and any blobs are sealed with. Without [create], none is made
  /// where there is none. On the session [on] is pinned to, else the one
  /// signed in now.
  Future<SyncKeyHandle> key({bool create = true, LkcSync? on}) async {
    final user = client.user.value;
    if (user == null) throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    final uid = user.id;
    _account = uid;
    final sync = on ?? (await _pinned(uid)).$1;
    // Signing first: the key file is never written unsigned.
    if (!await client.ensurePersonalAuth(app)) {
      _ensureAccount(uid);
      throw await client.personalAuthUnavailable();
    }
    _ensureAccount(uid);
    final k = await SyncKeyring.ofLkc(sync, uid, create: create);
    _ensureAccount(uid, releaseOnMismatch: true);
    return k;
  }

  /// Replaces the account's sync key (a device that held it is gone): what
  /// is written from now on is sealed to a new one.
  Future<void> rotateKey() => _queue.enqueue((token) async {
    if (!token.isCurrent || _resetting || !_wanted) throw StateError('LK Cloud sync is off');
    final opened = await _ensureOpened(token);
    if (opened == null) throw StateError('LK Cloud sync changed during key rotation');
    final k = await key(on: opened.sync);
    // Turned off or reset meanwhile: this engine is not the one in use.
    if (!token.isCurrent || _resetting || !_wanted) {
      if (token.isCurrent) _opened = null;
      throw StateError('LK Cloud sync changed during key rotation');
    }
    try {
      _ensureAccount(opened.account, actual: k.id(), releaseOnMismatch: true);
    } catch (_) {
      if (token.isCurrent) _opened = null;
      rethrow;
    }
    await SyncKeyring.syncMismatch(() => opened.engine.rotate(key: k));
  });

  /// Off, signed out or in as someone else: opened again for the next.
  void reset() {
    _queue.invalidate();
    _soon?.cancel();
    _opened = null;
    running.value = false;
    tooNew.value = false;
    lastFailure.value = null;
    if (_account case final id?) SyncKeyring.release(id);
    _account = null;
  }

  String? _sqliteBoundAccount() {
    if (!SqliteDb.isOpen) return null;
    return SqliteDb.instance.select("SELECT v FROM sync_state WHERE k = 'log.account';").firstOrNull?['v'] as String?;
  }

  /// Clears local log cursor/state and releases the cached sync key without
  /// modifying remote data; the next sync reads from the beginning.
  Future<void> resetLocal() {
    final targetId = _account ?? client.user.value?.id;
    _soon?.cancel();
    _opened = null;
    running.value = false;
    return _queue.enqueueReset((_) async {
      final boundUid = _sqliteBoundAccount();
      final currentUid = client.user.value?.id;
      final effectiveTarget = targetId ?? boundUid;
      final canForgetLocal = effectiveTarget == null ||
          boundUid == effectiveTarget ||
          (boundUid == null && (currentUid == null || currentUid == effectiveTarget));
      if (targetId != null) {
        SyncKeyring.release(targetId);
      } else if (canForgetLocal && effectiveTarget != null) {
        SyncKeyring.release(effectiveTarget);
      }
      if (canForgetLocal) {
        _opened = null;
        if (_account == null || _account == effectiveTarget) _account = null;
        running.value = false;
        tooNew.value = false;
        lastFailure.value = null;
        if (SqliteDb.isOpen) {
          final targetGen = _groupsGen;
          await syncCall(() => SyncLogEngine.forget(host: _host.call));
          _markGroupsReplayed(targetGen);
        }
      }
    });
  }

  /// Deletes all remote sync files for [app] on LK Cloud (including
  /// `identity.age`), wipes local sync state and kept keys, and prepares
  /// for a fresh upload from this device.
  Future<void> resetRemote() {
    final user = client.user.value;
    final requestSession = client.sessionIdentity;
    if (!client.signedIn || user == null || requestSession == null || client.userSessionIdentity != requestSession) {
      return Future.error(const LkcException(code: LkcCode.perm, reason: 'signed_out'));
    }
    _soon?.cancel();
    _opened = null;
    running.value = false;
    return _queue.enqueueReset((_) async {
      final (sync, session) = await _pinned(user.id);
      if (session != requestSession || client.userSessionIdentity != requestSession) {
        throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
      }
      try {
        final files = await sync.list();
        // Delete non-key files first and identity.age last so a mid-reset network
        // failure leaves identity.age intact and preserves local cursor state.
        for (final f in files) {
          if (f.name == lkcKeyFileName) continue;
          await sync.delete(name: f.name, ifMatch: null);
        }
        if (files.any((f) => f.name == lkcKeyFileName)) {
          await sync.delete(name: lkcKeyFileName, ifMatch: null);
        }
      } on LkcSyncError catch (e) {
        throw e.exception;
      }
      await SyncKeyring.wipe(user.id);
      final boundUid = _sqliteBoundAccount();
      final currentUid = client.user.value?.id;
      if (boundUid == user.id || (boundUid == null && (currentUid == null || currentUid == user.id))) {
        _opened = null;
        if (_account == null || _account == user.id) _account = null;
        running.value = false;
        tooNew.value = false;
        lastFailure.value = null;
        if (SqliteDb.isOpen) {
          final targetGen = _groupsGen;
          await syncCall(() => SyncLogEngine.forget(host: _host.call));
          _markGroupsReplayed(targetGen);
        }
      }
    });
  }

  /// Syncs local records and writes a fresh snapshot under the current key so
  /// any older unreadable log history is superseded immediately.
  /// Pass [force] when compacting during channel activation before [enabled]
  /// has flipped to true.
  Future<void> syncAndCompact({bool force = false}) =>
      _queue.enqueue((token) => _runDirect((s) => s.compact(), token, force: force));
}

/// While LK Cloud is the sync destination and the app is in the foreground
/// (on a desktop, running), listens for other devices' writes and syncs on
/// each, and on every (re)connection, which may have missed some.
final class LkcSyncWatch {
  LkcSyncWatch({
    required this._user,
    required this._signedIn,
    required this._open,
    required this._toggle,
    required this._onRemoteChange,
    this.bakFileName,
    this._onLog,
    this._onKey,
    this._retryAfter = const Duration(seconds: 30),
    this._inBackground = false,
  });

  /// The [log]'s watch: its batches pulled, its key checked, [onRemoteChange]
  /// told of the whole backup ([bakFileName]) written elsewhere.
  factory LkcSyncWatch.of(LkcLogSync log, {required VoidCallback onRemoteChange, String? bakFileName, bool inBackground = false}) =>
      LkcSyncWatch(
        user: log.client.user,
        // The user too: signing out clears it before the session is.
        signedIn: () => log.client.signedIn && log.client.user.value != null,
        open: () => log.client.sync(log.app),
        toggle: log.enabled,
        onRemoteChange: () {
          if (!log.resetting) onRemoteChange();
        },
        bakFileName: bakFileName,
        onLog: (seq) {
          if (!log.resetting) unawaited(seq == null ? log.sync() : log.pull(seq));
        },
        onKey: () {
          if (log.resetting) return;
          unawaited(
            log.keyChanged().then((ok) {
              if (ok && !log.resetting) onRemoteChange();
            }),
          );
        },
        inBackground: inBackground,
      );

  final Listenable _user;
  final bool Function() _signedIn;
  final Future<LkcSync> Function() _open;
  final ValueListenable<bool> _toggle;

  /// Another device wrote the whole backup ([bakFileName]), or listening
  /// began again: the app decides whether that is a sync to start.
  final VoidCallback _onRemoteChange;

  /// The whole backup's file name beside the log, if the app keeps one.
  final String? bakFileName;

  /// The log reached a seq, or (null) listening began again.
  final void Function(int? seq)? _onLog;

  /// Another device wrote the account's key file.
  final VoidCallback? _onKey;

  /// After listening could not start, or ended while still signed in; twice
  /// as long after each failure in a row, up to 32 times, until connected.
  final Duration _retryAfter;
  Timer? _retry;
  var _failures = 0;

  /// Listening whatever the window: a desktop app runs on behind other
  /// windows and in the tray. A phone's system ends the connection in the
  /// background anyway.
  final bool _inBackground;

  StreamSubscription<LkcSyncEvent>? _sub;
  LkcSync? _sync;
  var _starting = false;
  AppLifecycleListener? _lifecycle;

  void start() {
    if (_lifecycle != null) return;
    _lifecycle = AppLifecycleListener(onStateChange: (_) => _update());
    _user.addListener(_update);
    _toggle.addListener(_update);
    _update();
  }

  Future<void> dispose() async {
    _lifecycle?.dispose();
    _lifecycle = null;
    _user.removeListener(_update);
    _toggle.removeListener(_update);
    await _stop();
  }

  bool get _wanted {
    final state = WidgetsBinding.instance.lifecycleState;
    // Inactive too: a desktop window out of focus is still in front of the
    // user, and on a phone it is a moment's overlay.
    final foreground =
        _inBackground || state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    return _lifecycle != null && foreground && _toggle.value && _signedIn();
  }

  Future<void> _stop() async {
    _retry?.cancel();
    _retry = null;
    final sub = _sub;
    _sub = null;
    _sync?.stopListening();
    await sub?.cancel();
  }

  Future<void> _update() async {
    if (!_wanted) return _stop();
    if (_sub != null || _starting) return;
    _starting = true;
    try {
      final sync = _sync ??= await _open();
      if (!_wanted) return;
      late final StreamSubscription<LkcSyncEvent> sub;
      sub = _sub = sync.listen().listen(
        _onEvent,
        onError: (Object e, StackTrace s) => Loggers.app.warning('LK Cloud sync events', e, s),
        onDone: () {
          if (!identical(_sub, sub)) return;
          _sub = null;
          // Ended by homebase refusing the session: a later sign-in starts
          // listening from there.
          if (!_signedIn()) return;
          _retryLater();
        },
      );
    } catch (e, s) {
      Loggers.app.warning('LK Cloud sync events', e, s);
      _retryLater();
    } finally {
      _starting = false;
    }
  }

  void _retryLater() {
    _retry?.cancel();
    final wait = _retryAfter * (1 << min(_failures, 5));
    _failures++;
    _retry = Timer(wait, () {
      _retry = null;
      unawaited(_update());
    });
  }

  void _onEvent(LkcSyncEvent event) {
    if (event.lost case final why?) {
      Loggers.app.info('LK Cloud sync events: $why');
      return;
    }
    if (event.connected) _failures = 0;
    if (event.connected || (bakFileName != null && event.name == bakFileName)) _onRemoteChange();
    if (event.connected) _onLog?.call(null);
    if (event.name == lkcKeyFileName) _onKey?.call();
    if (event.logSeq case final seq?) _onLog?.call(seq);
  }
}
