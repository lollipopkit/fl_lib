import 'dart:async';
import 'dart:math';

import 'package:fl_lib/src/core/lkc/client.dart';
import 'package:fl_lib/src/core/logger.dart';
import 'package:fl_lib/src/core/store/iface.dart';
import 'package:fl_lib/src/core/store/local_vault.dart';
import 'package:fl_lib/src/core/sync/log/groups.dart';
import 'package:fl_lib/src/core/sync/log/errors.dart';
import 'package:fl_lib/src/core/sync/log/host.dart';
import 'package:fl_lib/src/core/sync/log/keys.dart';
import 'package:fl_lib/src/core/sync/log/recorder.dart';
import 'package:fl_lib/src/rust/api/lkc.dart';
import 'package:fl_lib/src/rust/api/sync_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The key file's name beside the log.
const lkcKeyFileName = 'identity.age';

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

  Future<SyncLogEngine>? _opening;
  final _activeRuns = <Future<void>>{};

  Future<void> _drainActiveRuns() async {
    while (_activeRuns.isNotEmpty) {
      await Future.wait(_activeRuns.toList());
    }
  }
  Timer? _soon;
  var _generation = 0;
  var _resetting = false;

  /// Whether a local or remote reset is currently in progress.
  bool get resetting => _resetting;

  /// The account whose key was read last.
  String? _account;

  /// Whether the last read stopped at a newer build's batch.
  final tooNew = ValueNotifier(false);

  /// What the last run ended with, null when it went through: shown as the
  /// sync's failure.
  final lastFailure = ValueNotifier<Object?>(null);

  /// A run is going on.
  final running = ValueNotifier(false);

  /// When a run last went through.
  final lastSyncAt = ValueNotifier<DateTime?>(null);

  bool get _wanted => client.signedIn && client.user.value != null && enabled.value;

  final _host = SyncHost();
  final _pendingForgets = <String>{};
  var _pendingGroupReset = false;
  Future<void>? _groupResetInFlight;

  Future<void> _forgetAccount(String id) async {
    if (LocalVault.isLocked) {
      _pendingForgets.add(id);
      return;
    }
    try {
      await SyncKeyring.forget(id);
      _pendingForgets.remove(id);
    } catch (e, s) {
      if (LocalVault.isLocked) {
        _pendingForgets.add(id);
      } else {
        Loggers.app.warning('LK Cloud log sync: forget account "$id"', e, s);
      }
    }
  }

  Future<void> _flushPendingForgets({String? activeUserId}) async {
    if (LocalVault.isLocked || _pendingForgets.isEmpty) return;
    for (final id in _pendingForgets.toList()) {
      if (id == activeUserId) {
        _pendingForgets.remove(id);
        continue;
      }
      await _forgetAccount(id);
    }
  }

  Future<void> _applyGroupReset({bool resync = true}) async {
    if (_resetting || !SqliteDb.isOpen) return;
    if (LocalVault.isLocked) {
      _pendingGroupReset = true;
      return;
    }
    if (_groupResetInFlight case final active?) {
      await active;
      if (!_pendingGroupReset) return;
    }
    final done = Completer<void>();
    _groupResetInFlight = done.future;
    var shouldResync = false;
    try {
      final opening = _opening;
      if (opening == null) {
        try {
          await SyncLogEngine.forget(host: _host.call);
          _pendingGroupReset = false;
          shouldResync = resync && _wanted;
        } catch (e, s) {
          if (LocalVault.isLocked) {
            _pendingGroupReset = true;
          } else {
            Loggers.app.warning('LK Cloud log sync: group reset', e, s);
          }
        }
        return;
      }
      try {
        final s = await opening;
        await s.reset();
        _pendingGroupReset = false;
        shouldResync = resync;
      } catch (_) {
        if (LocalVault.isLocked) {
          _pendingGroupReset = true;
          return;
        }
        try {
          await SyncLogEngine.forget(host: _host.call);
          _opening = null;
          _pendingGroupReset = false;
          shouldResync = resync && _wanted;
        } catch (e2, s2) {
          if (LocalVault.isLocked) {
            _pendingGroupReset = true;
          } else {
            Loggers.app.warning('LK Cloud log sync: group reset fallback', e2, s2);
          }
        }
      }
    } finally {
      if (identical(_groupResetInFlight, done.future)) {
        _groupResetInFlight = null;
      }
      done.complete();
    }
    if (shouldResync && !LocalVault.isLocked) await sync();
  }

  void init() {
    SyncRecorder.onLocal.add(() {
      if (_resetting || !_wanted) return;
      _soon?.cancel();
      _soon = Timer(_debounce, () => unawaited(sync()));
    });
    // A category carried or not: the log is read again from its start, and
    // everything here sent, so neither side misses what was left out.
    SyncGroups.changes.addListener(() => unawaited(_applyGroupReset()));
    // Signed out, or in as someone else: the next run opens anew, and what
    // this device knew of the account before goes.
    // Read again (a refresh) as the same account: nothing changed.
    var user = client.user.value?.id;
    client.user.addListener(() {
      final now = client.user.value?.id;
      if (now == user) return;
      final prevUser = user;
      user = now;
      if (now != null) _pendingForgets.remove(now);
      final was = _account ?? prevUser;
      if (was != null && was != now) unawaited(_forgetAccount(was));
      reset();
      unawaited(sync());
    });
    // Replay deferred account cleanups and group resets once Mode 1A unlocks.
    LocalVault.status.addListener(() {
      if (_resetting || LocalVault.isLocked) return;
      if (_pendingForgets.isNotEmpty) {
        unawaited(_flushPendingForgets(activeUserId: client.user.value?.id));
      }
      if (_pendingGroupReset) {
        unawaited(_applyGroupReset());
      }
    });
    // Not only on the event stream connecting: a device whose network keeps
    // it from listening still sends what was edited while sync was off.
    enabled.addListener(() {
      if (_resetting) return;
      if (!enabled.value) reset();
      unawaited(sync());
    });
    unawaited(sync());
  }

  /// Reads what other devices sent, then sends what this one has.
  Future<void> sync() => _run((s) => s.run());

  /// Reads what other devices sent, when the log at [seq] has any not read
  /// here (this device's own append is announced too).
  Future<void> pull(int seq) => _run((s) async {
    if (await s.behind(seq: seq)) await s.pull();
  });

  /// Another device wrote the account's key file: checked again now, bypassing
  /// any cached mismatch so a newly resealed file recovers immediately.
  /// Returns true when the key opened and sync ran.
  Future<bool> keyChanged() async {
    if (_resetting || !_wanted || LocalVault.isLocked) return false;
    try {
      await SyncKeyring.recheck();
      if (_resetting || !_wanted || LocalVault.isLocked) return false;
      final k = await key();
      await SyncKeyring.syncMismatch(() => k.check(force: true));
    } catch (e, s) {
      if (e is! SyncPasswordMismatch) Loggers.app.warning('LK Cloud sync key', e, s);
      return false;
    }
    if (_resetting || !_wanted || LocalVault.isLocked) return false;
    if (lastFailure.value is SyncPasswordMismatch) lastFailure.value = null;
    await sync();
    return true;
  }

  Future<void> _run(
    Future<void> Function(SyncLogEngine) run, {
    bool force = false,
    bool rethrowError = false,
  }) async {
    final gen = _generation;
    bool isStillOwned() =>
        !_resetting &&
        _generation == gen &&
        (force ? (client.signedIn && client.user.value != null) : _wanted);
    if (!isStillOwned() || LocalVault.isLocked) return;
    bool isStillCurrent() => isStillOwned() && !LocalVault.isLocked;
    final future = () async {
      await _flushPendingForgets(activeUserId: client.user.value?.id);
      if (_groupResetInFlight case final active?) await active;
      if (_pendingGroupReset) {
        await _applyGroupReset(resync: false);
        if (_pendingGroupReset) return;
      }
      if (!isStillCurrent()) return;
      final SyncLogEngine engine;
      final opening = _opening ??= _open();
      try {
        engine = await opening;
        // The password still opens the key: nothing syncs while it does not.
        await key();
      } catch (e, s) {
        // Opened again next time: the key, the password or the network may be
        // there by then. Only this one: another may have taken its place meanwhile.
        if (identical(_opening, opening)) _opening = null;
        if (isStillCurrent()) {
          lastFailure.value = e;
          if (e is! SyncPasswordMismatch && e is! SyncPasswordMissing) {
            Loggers.app.warning('LK Cloud log sync: opening', e, s);
          }
        }
        if (rethrowError) rethrow;
        return;
      }
      if (!isStillCurrent()) return;
      running.value = true;
      try {
        await SyncKeyring.syncMismatch(() => run(engine));
        if (isStillCurrent()) {
          lastFailure.value = null;
          lastSyncAt.value = DateTime.now();
        }
      } catch (e, s) {
        if (isStillCurrent()) {
          lastFailure.value = e;
          if (e is! SyncRefused && !(e is SyncError && e.kind == SyncEngineErrorKind.remote)) {
            Loggers.app.warning('LK Cloud log sync', e, s);
          }
        }
        if (rethrowError) rethrow;
      } finally {
        if (isStillOwned()) {
          if (isStillCurrent()) tooNew.value = engine.tooNew();
          running.value = false;
        }
      }
    }();
    final tracked = future.catchError((Object _) {});
    _activeRuns.add(tracked);
    try {
      await future;
    } finally {
      _activeRuns.remove(tracked);
    }
  }

  Future<SyncLogEngine> _open() async {
    final user = client.user.value;
    if (user == null) throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    final sync = await client.sync(app);
    final k = await key();
    await syncCall(() => SyncLogEngine.bind(account: user.id, host: _host.call));
    return SyncLogEngine(lkc: sync, key: k, host: _host.call);
  }

  /// The account's sync key, opened with the password here: what the log,
  /// the backup and any blobs are sealed with. Without [create], none is made
  /// where there is none.
  Future<SyncKeyHandle> key({bool create = true}) async {
    final user = client.user.value;
    if (user == null) throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    _account = user.id;
    return SyncKeyring.ofLkc(await client.sync(app), user.id, create: create);
  }

  /// Replaces the account's sync key with a fresh hybrid PQ key: what is
  /// written from now on is sealed to the new one.
  Future<void> rotateKey() async {
    if (!_wanted) throw StateError('LK Cloud sync is off');
    if (_resetting || !SqliteDb.isOpen) throw StateError('Sync unavailable for key rotation');
    var rotated = false;
    await _run((engine) async {
      final k = await key();
      await engine.rotate(key: k);
      rotated = true;
    }, rethrowError: true);
    if (!rotated) throw StateError('Key rotation was aborted');
  }

  /// Off, signed out or in as someone else: opened again for the next.
  void reset() {
    _generation++;
    _soon?.cancel();
    _opening = null;
    running.value = false;
    tooNew.value = false;
    lastFailure.value = null;
    if (_account case final id?) SyncKeyring.release(id);
    _account = null;
  }

  /// Clears local log cursor/state and releases the cached sync key without
  /// modifying remote data; the next sync reads from the beginning.
  Future<void> resetLocal() async {
    _resetting = true;
    try {
      _generation++;
      _soon?.cancel();
      running.value = false;
      await _drainActiveRuns();
      _opening = null;
      tooNew.value = false;
      lastFailure.value = null;
      final id = _account ?? client.user.value?.id;
      _account = null;
      if (id != null) SyncKeyring.release(id);
      if (SqliteDb.isOpen) {
        await syncCall(() => SyncLogEngine.forget(host: _host.call));
        _pendingGroupReset = false;
      }
    } finally {
      _resetting = false;
    }
  }

  /// Deletes all remote sync files for [app] on LK Cloud (including
  /// `identity.age`), wipes local sync state and kept keys, and prepares
  /// for a fresh upload from this device.
  Future<void> resetRemote() async {
    final user = client.user.value;
    if (!client.signedIn || user == null) {
      throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    }
    _resetting = true;
    try {
      _generation++;
      _soon?.cancel();
      running.value = false;
      await _drainActiveRuns();
      final sync = await client.sync(app);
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
      _opening = null;
      _account = null;
      tooNew.value = false;
      lastFailure.value = null;
      await SyncKeyring.wipe(user.id);
      if (SqliteDb.isOpen) {
        await syncCall(() => SyncLogEngine.forget(host: _host.call));
        _pendingGroupReset = false;
      }
    } finally {
      _resetting = false;
    }
  }

  /// Syncs local records and writes a fresh snapshot under the current key so
  /// any older unreadable log history is superseded immediately.
  /// Pass [force] when compacting during channel activation before [enabled]
  /// has flipped to true.
  Future<void> syncAndCompact({bool force = false}) async {
    if (LocalVault.isLocked) {
      throw const LocalVaultException(
        LocalVaultErrorKind.vaultLocked,
        'Local passphrase vault is locked',
      );
    }
    await _run((s) => s.compact(), force: force);
  }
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
