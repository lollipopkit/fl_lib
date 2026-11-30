import 'dart:async';
import 'dart:math';

import 'package:fl_lib/src/core/lkc/client.dart';
import 'package:fl_lib/src/core/logger.dart';
import 'package:fl_lib/src/core/store/iface.dart';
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

  Future<_Opened>? _opening;
  Timer? _soon;

  /// Binds the host's log state to an account, one opening at a time.
  Future<void> _binding = Future.value();

  /// What goes on with an engine on the host's log state: waited for before
  /// another opening binds it.
  final _inFlight = <Future<void>>{};

  /// The account whose key was read last.
  String? _account;

  /// Whether the last read stopped at a newer build's batch.
  final tooNew = ValueNotifier(false);

  /// What the last run ended with, null when it went through: shown as the
  /// sync's failure.
  final lastFailure = ValueNotifier<Object?>(null);

  /// A run is going on.
  final running = ValueNotifier(false);
  var _activeRuns = 0;

  /// When a run last went through.
  final lastSyncAt = ValueNotifier<DateTime?>(null);

  bool get _wanted => client.signedIn && client.user.value != null && enabled.value;

  final _host = SyncHost();

  void init() {
    SyncRecorder.onLocal.add(() {
      if (!_wanted) return;
      _soon?.cancel();
      _soon = Timer(_debounce, () => unawaited(sync()));
    });
    // A category carried or not: the log is read again from its start, and
    // everything here sent, so neither side misses what was left out.
    SyncGroups.changes.addListener(() {
      if (SqliteDb.isOpen) _carriedChanged();
    });
    // Signed out, or in as someone else: the next run opens anew, and what
    // this device knew of the account before goes.
    // Read again (a refresh) as the same account: nothing changed.
    var user = client.user.value?.id;
    client.user.addListener(() {
      final now = client.user.value?.id;
      if (now == user) return;
      user = now;
      SyncKeyring.syncLkcAccount(now);
      final was = _account;
      if (was != null && was != now) unawaited(SyncKeyring.forget(was));
      reset();
      unawaited(sync());
    });
    // Not only on the event stream connecting: a device whose network keeps
    // it from listening still sends what was edited while sync was off.
    enabled.addListener(() {
      if (!enabled.value) reset();
      unawaited(sync());
    });
    unawaited(sync());
  }

  /// What is carried changed: the log read again from its start, by the
  /// opening there is now. One replaced meanwhile (another account) leaves
  /// it to its replacement, whose state is not its own to clear.
  void _carriedChanged() {
    final opening = _opening;
    if (opening == null) {
      unawaited(_forget());
      return;
    }
    unawaited(
      // Admitted as a bind is: never once another opening took the state.
      opening.then((o) => _exclusive(() async {
        if (!identical(_opening, opening)) throw StateError('Opening superseded');
        await _tracked(o.engine.reset);
      })).then(
        (_) => sync(),
        onError: (Object _) {
          if (identical(_opening, opening) || _opening == null) return _forget();
          _carriedChanged();
        },
      ),
    );
  }

  /// Reads what other devices sent, then sends what this one has.
  Future<void> sync() => _run((s) => s.run());

  /// Reads what other devices sent, when the log at [seq] has any not read
  /// here (this device's own append is announced too).
  Future<void> pull(int seq) => _run((s) async {
    if (await s.behind(seq: seq)) await s.pull();
  });

  /// Another device wrote the account's key file: checked again now.
  Future<void> keyChanged() async {
    if (!_wanted) return;
    try {
      await syncCall(() async => (await key()).check(force: true));
    } catch (e, s) {
      if (e is! SyncPasswordMismatch) Loggers.app.warning('LK Cloud sync key', e, s);
      return;
    }
    await sync();
  }

  /// The opening in use, begun if there is none.
  Future<_Opened> _current() {
    if (_opening case final opening?) return opening;
    late final Future<_Opened> opening;
    opening = _open(current: () => identical(_opening, opening));
    return _opening = opening;
  }

  /// Signed in again (as the same account) since [opened] was.
  static bool _stale(_Opened opened) => opened.sync.sessionIdentity() != opened.session;

  /// [f], waited for by an opening binding the host's state meanwhile.
  Future<T> _tracked<T>(Future<T> Function() f) {
    final run = f();
    final done = run.then((_) {}, onError: (_) {});
    _inFlight.add(done);
    unawaited(done.whenComplete(() => _inFlight.remove(done)));
    return run;
  }

  Future<void> _run(Future<void> Function(SyncLogEngine) run) async {
    if (!_wanted) return;
    final SyncLogEngine engine;
    final opening = _current();
    try {
      final opened = await opening;
      if (!identical(_opening, opening)) return;
      // Signed in again as the same account: what the session before
      // opened goes, and the run opens anew under this one.
      if (_stale(opened)) {
        _opening = null;
        return await _run(run);
      }
      engine = opened.engine;
      // The password still opens the key: nothing syncs while it does not.
      final k = await key(on: opened.sync);
      _ensureAccount(opened.account, actual: k.id(), releaseOnMismatch: true);
    } catch (e, s) {
      // Opened again next time: the key, the password or the network may be
      // there by then. Only this one: another may have taken its place meanwhile.
      if (!identical(_opening, opening)) return;
      _opening = null;
      // Switching accounts while opening: the next run opens the new one's.
      if (e is LkcException && e.reason == 'account_changed') return;
      lastFailure.value = e;
      if (e is! SyncPasswordMismatch && e is! SyncPasswordMissing && e is! SyncSecretKeyMissing) {
        Loggers.app.warning('LK Cloud log sync: opening', e, s);
      }
      return;
    }
    if (!identical(_opening, opening)) return;
    _activeRuns++;
    // Tracked before anyone is told: a listener opening anew waits for it.
    final done = _tracked(() => syncCall(() => run(engine)));
    running.value = true;
    try {
      await done;
      if (identical(_opening, opening)) {
        lastFailure.value = null;
        lastSyncAt.value = DateTime.now();
      }
    } catch (e, s) {
      if (identical(_opening, opening)) {
        lastFailure.value = e;
        if (e is! SyncRefused && !(e is SyncError && e.kind == SyncEngineErrorKind.remote)) {
          Loggers.app.warning('LK Cloud log sync', e, s);
        }
      }
    } finally {
      if (identical(_opening, opening)) {
        tooNew.value = engine.tooNew();
      }
      _activeRuns--;
      if (_activeRuns == 0) running.value = false;
    }
  }

  void _ensureAccount(String uid, {String? actual, bool releaseOnMismatch = false}) {
    if ((actual != null && actual != uid) || client.user.value?.id != uid) {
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
    if (session == null) throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    return (sync.pinned(identity: session), session);
  }

  /// Opens an engine while [current] says this opening is the one in use.
  Future<_Opened> _open({required bool Function() current}) async {
    final user = client.user.value;
    if (user == null) throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    final uid = user.id;
    // The engine and its key on one session: requests go under it, none
    // under a later one.
    final (sync, session) = await _pinned(uid);
    final k = await key(on: sync);
    _ensureAccount(uid, actual: k.id(), releaseOnMismatch: true);
    await _bind(uid, current);
    _ensureAccount(uid, releaseOnMismatch: true);
    final engine = await syncCall(() async => SyncLogEngine(lkc: sync, key: k, host: _host.call));
    return (account: uid, session: session, sync: sync, engine: engine);
  }

  /// [f] on the host's log state with no engine on it: once what went on
  /// with it before is over, one at a time.
  Future<void> _exclusive(Future<void> Function() f) {
    final run = _binding.then((_) async {
      await Future.wait(_inFlight.toList());
      await f();
    });
    _binding = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// The host's log state bound to [uid] while [current]: never after
  /// another opening bound it.
  Future<void> _bind(String uid, bool Function() current) => _exclusive(() async {
    if (!current()) {
      throw const LkcException(code: LkcCode.perm, reason: 'account_changed', message: 'Opening superseded');
    }
    await syncCall(() => SyncLogEngine.bind(account: uid, host: _host.call));
  });

  /// The log forgotten with no engine open: read from its start by the next.
  Future<void> _forget() => _exclusive(() => syncCall(() => SyncLogEngine.forget(host: _host.call)));

  @visibleForTesting
  Future<void> debugBind(String uid, {required bool Function() current}) => _bind(uid, current);

  @visibleForTesting
  Future<T> debugTracked<T>(Future<T> Function() f) => _tracked(f);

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
  Future<void> rotateKey() async {
    if (!_wanted) throw StateError('LK Cloud sync is off');
    final opening = _current();
    final opened = await opening;
    // As in [_run]: a stale opening is never rotated on.
    if (identical(_opening, opening) && _stale(opened)) {
      _opening = null;
      return rotateKey();
    }
    final k = await key(on: opened.sync);
    // Turned off or opened anew meanwhile: this engine is not the one in use.
    if (!_wanted || !identical(_opening, opening)) throw StateError('LK Cloud sync changed during key rotation');
    _ensureAccount(opened.account, actual: k.id(), releaseOnMismatch: true);
    await _tracked(() => syncCall(() => opened.engine.rotate(key: k)));
  }

  /// Off, signed out or in as someone else: opened again for the next.
  void reset() {
    _soon?.cancel();
    _opening = null;
    lastFailure.value = null;
    if (_account case final id?) SyncKeyring.release(id);
    _account = null;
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
        onRemoteChange: onRemoteChange,
        bakFileName: bakFileName,
        onLog: (seq) => unawaited(seq == null ? log.sync() : log.pull(seq)),
        onKey: () => unawaited(log.keyChanged()),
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
