import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/src/core/logger.dart';
import 'package:fl_lib/src/core/store/iface.dart';
import 'package:fl_lib/src/core/sync/base.dart';
import 'package:fl_lib/src/core/sync/log/groups.dart';
import 'package:fl_lib/src/core/sync/log/errors.dart';
import 'package:fl_lib/src/core/sync/log/host.dart';
import 'package:fl_lib/src/core/sync/log/keys.dart';
import 'package:fl_lib/src/core/sync/log/queue.dart';
import 'package:fl_lib/src/core/sync/log/recorder.dart';
import 'package:fl_lib/src/rust/api/sync.dart';
import 'package:fl_lib/src/rust/api/sync_engine.dart';
import 'package:flutter/widgets.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

/// [run] with a path named [name] in a directory of its own, removed after.
Future<T> _withTempFile<T>(String name, Future<T> Function(String path) run) async {
  final dir = await Directory.systemTemp.createTemp('fl-sync-');
  try {
    return await run('${dir.path}/$name');
  } finally {
    await dir.delete(recursive: true);
  }
}

/// The segment sync's folder on WebDAV: `<prefix><folder>/`.
final class WebdavSyncFiles implements SyncFiles {
  WebdavSyncFiles(this._webdav, this.folder);

  /// Read on each call: a new one is made when the settings change, and what
  /// is kept of this one must not hold the old.
  final Webdav Function() _webdav;

  final String folder;

  (WebdavClient, String) _resolve() {
    final w = _webdav();
    final client = w.client;
    if (client == null) throw StateError('WebDAV is not set up');
    return (client, '${w.prefix}$folder/');
  }

  /// The folder made, for the client it was made with.
  (WebdavClient, Future<void>)? _made;

  Future<void> _mkdir() {
    final (client, dir) = _resolve();
    if (_made case (final c, final made) when identical(c, client)) return made;
    final made = client.mkdirAll(dir).catchError((Object e, StackTrace s) {
      _made = null;
      Error.throwWithStackTrace(e, s);
    });
    _made = (client, made);
    return made;
  }

  static int? _status(Object e) => switch (e) {
    WebdavException(:final statusCode) => statusCode,
    DioException(:final response) => response?.statusCode,
    _ => null,
  };

  @override
  Future<void> write(String name, Uint8List body) async {
    await _mkdir();
    final (client, dir) = _resolve();
    await client.write('$dir$name', body);
  }

  @override
  Future<Uint8List?> read(String name) async {
    try {
      final (client, dir) = _resolve();
      return await client.read('$dir$name');
    } catch (e) {
      if (_status(e) == 404) return null;
      rethrow;
    }
  }

  @override
  Future<List<({String name, DateTime? at})>> list(String prefix) async {
    final List<WebdavFile> files;
    try {
      final (client, dir) = _resolve();
      files = await client.readDir(dir);
    } catch (e) {
      if (_status(e) == 404) return const [];
      rethrow;
    }
    return [
      for (final f in files)
        if (!f.isDir && f.name.startsWith(prefix)) (name: f.name, at: f.modified),
    ];
  }

  @override
  Future<void> delete(String name) async {
    try {
      final (client, dir) = _resolve();
      await client.remove('$dir$name');
    } catch (e) {
      if (_status(e) != 404) rethrow;
    }
  }
}

/// The segment sync's folder in the app's iCloud container: `<folder>/`.
final class ICloudSyncFiles implements SyncFiles {
  ICloudSyncFiles(this._icloud, String folder) : _dir = '$folder/';

  final ICloud _icloud;
  final String _dir;

  /// A download iCloud says nothing of for this long fails, and is tried
  /// again at the next sync: the reads are one at a time, and one iCloud
  /// never ended held every later sync behind it.
  static const _downloadIdle = Duration(minutes: 2);

  @override
  Future<void> write(String name, Uint8List body) => _withTempFile(name, (path) async {
    await File(path).writeAsBytes(body, flush: true);
    await _icloud.upload(relativePath: '$_dir$name', localPath: path);
  });

  @override
  Future<Uint8List?> read(String name) => _withTempFile(name, (path) async {
    try {
      await _icloud.download(relativePath: '$_dir$name', localPath: path, idle: _downloadIdle);
    } on TimeoutException {
      rethrow;
    } catch (_) {
      if (!await _icloud.exists('$_dir$name')) return null;
      rethrow;
    }
    return File(path).readAsBytes();
  });

  @override
  Future<List<({String name, DateTime? at})>> list(String prefix) async => [
    for (final f in await _icloud.list())
      if (!f.isDirectory && f.relativePath.startsWith('$_dir$prefix'))
        (name: f.relativePath.substring(_dir.length), at: f.contentChangeDate),
  ];

  @override
  Future<void> delete(String name) => _icloud.delete('$_dir$name');
}

/// The sync key's file beside the segments: `identity.age`. The store does
/// not order writes: a write checks the file just before, and two devices
/// that make a key at the same moment each write theirs, which the next
/// check merges.
final class FilesKeyFile implements SyncKeyFile {
  FilesKeyFile(this._files, this.id);

  final SyncFiles _files;

  static const _name = 'identity.age';

  /// The store's: another store's keys are not taken to it.
  @override
  final String id;

  /// The file itself: a few hundred bytes.
  static String _versionOf(Uint8List body) => base64.encode(body);

  @override
  Future<({Uint8List body, String version})?> read() async {
    final body = await _files.read(_name);
    return body == null ? null : (body: body, version: _versionOf(body));
  }

  /// Only beside nothing synced (no segment, no snapshot): with one there,
  /// its key may not have arrived yet.
  @override
  Future<bool> canCreate() async =>
      !(await _files.list('')).any((f) => f.name.startsWith('seg-') || f.name.startsWith('snap-'));

  @override
  Future<String?> write(Uint8List body, {required String? ifVersion}) async {
    final now = await read();
    if (now?.version != ifVersion) return null;
    await _files.write(_name, body);
    return _versionOf(body);
  }
}

/// The segment sync while the app syncs to WebDAV or iCloud: on this device's
/// edits (after [_debounce]), at launch, on resume, and every [_every] in the
/// foreground, as neither tells of another device's write.
final class FileLogSync {
  /// [remote] is where the app syncs now (null: neither); [folder] the folder
  /// beside its backup (`srvbox_sync`); [webdavAccount] what tells two WebDAV
  /// accounts on one server apart.
  FileLogSync({required this.remote, required this.folder, required this.on, this.webdavAccount, this.changes = const []});

  final RemoteStorage<Object?>? Function() remote;
  final String folder;

  /// Whether WebDAV or iCloud sync is on.
  final bool Function() on;

  final String? Function()? webdavAccount;

  /// What turns [on] or [remote] around, to sync on.
  final List<Listenable> changes;

  static const _debounce = Duration(seconds: 2);
  static const _every = Duration(minutes: 5);

  late final _queue = SyncSerialQueue(onResetsDrained: () => unawaited(_syncFromConfig()));
  SyncSegmentEngine? _engine;

  /// The store [_engine] is bound to.
  String? _openedFor;
  Timer? _soon;

  /// Monotonic carried-group change generation and last replayed generation.
  /// Advanced only to the generation captured before `engine.reset()` or
  /// `SyncSegmentEngine.forget()` succeeds, so concurrent group changes during
  /// an in-flight reset are never lost.
  var _groupsGen = 0;
  var _groupsReplayedGen = 0;
  bool get _groupsReplayPending => _groupsReplayedGen < _groupsGen;

  void _markGroupsReplayed(int targetGen) {
    if (_groupsReplayedGen < targetGen) _groupsReplayedGen = targetGen;
  }

  /// Whether a local or remote reset is currently queued or in progress.
  bool get resetting => _queue.isResetting;
  bool get _resetting => _queue.isResetting;

  final tooNew = ValueNotifier(false);
  final lastFailure = ValueNotifier<Object?>(null);

  /// A run is going on.
  final running = ValueNotifier(false);

  /// When a run last went through.
  final lastSyncAt = ValueNotifier<DateTime?>(null);

  ({String id, SyncFiles files})? _storeOf(RemoteStorage<Object?>? rs, {bool requireActive = false}) => switch (rs) {
    final ICloud icloud => (id: 'icloud:${icloud.containerId}', files: ICloudSyncFiles(icloud, folder)),
    final Webdav webdav when webdav.client != null => (
      id: _webdavId(webdav),
      files: _boundTo(_webdavId(webdav), webdav, requireActive: requireActive),
    ),
    _ => null,
  };

  /// Named by a keyed hash: no endpoint written to device-local state.
  String _webdavId(Webdav webdav) =>
      'webdav:${syncBlobName(secret: folder, data: utf8.encode('${webdav.identity}|${webdavAccount?.call() ?? ''}'))}';

  /// The folder on [id]'s server for good: the WebDAV now while it is that
  /// one (new credentials taken), and a run stopped once it is removed or
  /// replaced, so nothing sealed for one server is written after removal or to
  /// the next.
  SyncFiles _boundTo(String id, Webdav webdav, {required bool requireActive}) => WebdavSyncFiles(() {
    final active = on() ? remote() : null;
    if (active is Webdav && active.client != null && _webdavId(active) == id) {
      return active;
    }
    if (requireActive) {
      throw StateError(
        active is Webdav && active.client != null
            ? 'The WebDAV this sync ran on changed'
            : 'The WebDAV this sync ran on was removed',
      );
    }
    if (_webdavId(webdav) != id) throw StateError('The WebDAV this sync ran on changed');
    return webdav;
  }, folder);

  /// The store key id for [rs] under the current account configuration, or null
  /// when [rs] is not a usable file-backed sync store.
  String? storeIdOf(RemoteStorage<Object?>? rs) => _storeOf(rs)?.id;

  @visibleForTesting
  SyncFiles? boundFilesForTest(RemoteStorage<Object?>? rs, {bool requireActive = true}) =>
      _storeOf(rs, requireActive: requireActive)?.files;

  Future<SyncKeyHandle> _keyOfStore(({String id, SyncFiles files}) store) =>
      SyncKeyring.ofFiles(FilesKeyFile(store.files, store.id));

  /// [rs]'s sync key, opened with the password here: what its segments and
  /// the backup are sealed with.
  Future<SyncKeyHandle> keyOf(RemoteStorage<Object?> rs) async {
    final active = on() ? remote() : null;
    final requireActive =
        rs is Webdav && active is Webdav && active.client != null && _webdavId(rs) == _webdavId(active);
    final store = _storeOf(rs, requireActive: requireActive);
    if (store == null) throw StateError('Not a store of segments: ${rs.runtimeType}');
    return _keyOfStore(store);
  }

  String? _activeStoreId() => on() ? _storeOf(remote())?.id : null;

  String? _sqliteBoundStoreId() {
    if (!SqliteDb.isOpen) return null;
    return SqliteDb.instance.select("SELECT v FROM sync_state WHERE k = 'seg.store';").firstOrNull?['v'] as String?;
  }

  void init() {
    SyncRecorder.onLocal.add(() {
      if (_resetting || !on()) return;
      _soon?.cancel();
      _soon = Timer(_debounce, () => unawaited(sync()));
    });
    // A category carried or not: every device is read again from its start,
    // and everything here sent, so neither side misses what was left out.
    SyncGroups.changes.addListener(() {
      _groupsGen++;
      unawaited(
        _queue.enqueue((token) async {
          if (!_groupsReplayPending || !token.isCurrent || _resetting || !SqliteDb.isOpen) return;
          try {
            if (!await _applyPendingGroupReplay(token)) return;
            if (token.isCurrent && !_resetting) {
              await _runDirect((e) => e.run(), token);
            }
          } catch (e, s) {
            Loggers.app.warning('File log sync: groups changed', e, s);
          }
        }),
      );
    });
    for (final c in changes) {
      // Enqueue even while a reset is running so config/enable changes take
      // effect right after all resets drain instead of being dropped.
      c.addListener(() => unawaited(_syncFromConfig()));
    }
    AppLifecycleListener(onResume: () {
      if (!_resetting) unawaited(sync());
    });
    Timer.periodic(_every, (_) {
      if (_resetting) return;
      final state = WidgetsBinding.instance.lifecycleState;
      if (state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive) {
        unawaited(sync());
      }
    });
    unawaited(sync());
  }

  /// Applies a pending carried-group cursor reset, advancing [_groupsReplayedGen]
  /// only after `engine.reset()` or `SyncSegmentEngine.forget()` succeeds.
  Future<bool> _applyPendingGroupReplay(SyncToken token) async {
    if (!_groupsReplayPending) return true;
    if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return false;
    final targetGen = _groupsGen;
    final engine = _engine;
    if (engine == null) {
      await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
      _markGroupsReplayed(targetGen);
      return true;
    }
    try {
      await syncCall(engine.reset);
      _markGroupsReplayed(targetGen);
      return true;
    } on Object {
      if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return false;
      await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
      _engine = null;
      _markGroupsReplayed(targetGen);
      return true;
    }
  }

  /// Reads what other devices wrote, then writes what this one has.
  Future<void> sync() => _queue.enqueueCoalesced((token) => _runDirect((e) => e.run(), token));

  Future<void> _syncFromConfig() =>
      _queue.enqueueCoalesced((token) => _runDirect((e) => e.run(), token), surviveReset: true);

  /// Syncs and immediately writes this device's snapshot so any segment
  /// numbering gap left after a remote reset is closed for joining devices.
  /// When [rs] is provided during activation (before [on] flips true),
  /// serializes on the sync queue before binding and compacting against [rs].
  Future<void> syncAndCompact({RemoteStorage<Object?>? rs}) async {
    if (rs != null && _storeOf(rs) == null) {
      throw StateError('Not a store of segments: ${rs.runtimeType}');
    }
    await _queue.enqueue((token) async {
      if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return;
      final activeId = _activeStoreId();
      final target = rs != null ? _storeOf(rs) : null;
      if (rs != null && target == null) {
        throw StateError('Not a store of segments: ${rs.runtimeType}');
      }
      if (target != null && activeId != target.id) {
        _soon?.cancel();
        if (_openedFor case final was? when was != target.id) {
          SyncKeyring.release(was);
        }
        _engine = null;
        _openedFor = null;
        if (_groupsReplayPending) {
          final targetGen = _groupsGen;
          await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
          _markGroupsReplayed(targetGen);
        }
        if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return;
        final engine = await _open(target);
        // SQLite `seg.store` is now bound to `target.id`; keep `_openedFor` in
        // sync so a later sync on another store knows to rebind.
        _openedFor = target.id;
        if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return;
        await syncCall(engine.compact);
        return;
      }
      await _runDirect((e) => e.compact(), token);
    });
  }

  Future<void> _runDirect(Future<void> Function(SyncSegmentEngine) action, SyncToken token) async {
    if (!token.isCurrent || _resetting || !SqliteDb.isOpen) return;
    final rs = on() ? remote() : null;
    final store = _storeOf(rs, requireActive: true);
    if (store?.id != _openedFor) {
      running.value = false;
      tooNew.value = false;
      lastFailure.value = null;
      final was = _openedFor;
      _engine = null;
      _openedFor = null;
      // Off: read again when on. Another store in its place: this one is
      // gone from this device.
      if (was != null) {
        if (store == null) {
          SyncKeyring.release(was);
        } else {
          try {
            await SyncKeyring.forget(was);
          } catch (e, s) {
            Loggers.app.warning('File log sync: forgetting previous store', e, s);
          }
        }
      }
      if (!token.isCurrent || _resetting) return;
      _openedFor = store?.id;
    }
    if (rs == null || store == null) return;
    bool isStillCurrent() =>
        token.isCurrent && !_resetting && on() && _storeOf(remote(), requireActive: true)?.id == store.id;
    SyncSegmentEngine engine;
    try {
      if (_engine case final existing?) {
        engine = existing;
      } else {
        final opened = await _open(store);
        if (!isStillCurrent()) return;
        engine = _engine = opened;
      }
      // The password still opens the key: nothing syncs while it does not.
      await _keyOfStore(store);
    } catch (e, s) {
      if (token.isCurrent) _engine = null;
      if (isStillCurrent()) {
        lastFailure.value = e;
        if (e is! SyncPasswordMismatch && e is! SyncPasswordMissing && e is! SyncSecretKeyMissing) {
          Loggers.app.warning('File log sync: opening', e, s);
        }
      }
      return;
    }
    if (!isStillCurrent()) return;
    running.value = true;
    try {
      if (_groupsReplayPending) {
        final targetGen = _groupsGen;
        try {
          await syncCall(engine.reset);
          _markGroupsReplayed(targetGen);
        } on Object {
          if (!isStillCurrent() || !SqliteDb.isOpen) rethrow;
          await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
          _engine = null;
          _markGroupsReplayed(targetGen);
          if (!isStillCurrent() || !SqliteDb.isOpen) return;
          final reopened = await _open(store);
          if (!isStillCurrent() || !SqliteDb.isOpen) return;
          engine = _engine = reopened;
        }
      }
      if (!isStillCurrent()) return;
      await syncCall(() => action(engine));
      if (isStillCurrent()) {
        lastFailure.value = null;
        lastSyncAt.value = DateTime.now();
      }
    } catch (e, s) {
      if (isStillCurrent()) {
        lastFailure.value = e;
        if (!(e is SyncError && e.kind == SyncEngineErrorKind.remote)) Loggers.app.warning('File log sync', e, s);
      }
    } finally {
      if (isStillCurrent()) {
        tooNew.value = engine.tooNew();
      }
      running.value = false;
    }
  }

  Future<SyncSegmentEngine> _open(({String id, SyncFiles files}) store) async {
    final key = await _keyOfStore(store);
    final host = SyncHost(files: store.files);
    await syncCall(() => SyncSegmentEngine.bind(store: store.id, host: host.call));
    return SyncSegmentEngine(key: key, host: host.call);
  }

  /// The key or the store changed: opened again for the next sync, and any
  /// in-flight run's outcome is ignored once it finishes.
  void reset() {
    _queue.invalidate();
    _soon?.cancel();
    _engine = null;
    running.value = false;
    tooNew.value = false;
    lastFailure.value = null;
  }

  /// Resets cached state and forgets persisted keyring metadata for [id] (plus
  /// any store previously opened here when [id] is omitted or matches active)
  /// when a remote is replaced or removed.
  Future<void> forgetRemote({String? id}) async {
    final affectsActive = id == null || _openedFor == id || _activeStoreId() == id;
    if (!affectsActive) {
      return _queue.enqueue((_) => SyncKeyring.forget(id));
    }
    _soon?.cancel();
    _engine = null;
    running.value = false;
    tooNew.value = false;
    lastFailure.value = null;
    return _queue.enqueueReset((_) async {
      final ids = <String>{?_openedFor, ?id};
      _engine = null;
      _openedFor = null;
      for (final oldId in ids) {
        await SyncKeyring.forget(oldId);
      }
    });
  }

  /// Clears local segment sync state and releases the cached sync key without
  /// modifying remote files; the next sync reads everything anew.
  Future<void> resetLocal({RemoteStorage<Object?>? rs}) {
    _soon?.cancel();
    _engine = null;
    running.value = false;
    return _queue.enqueueReset((_) async {
      final id = _openedFor ?? _storeOf(rs ?? (on() ? remote() : null))?.id;
      _engine = null;
      _openedFor = null;
      running.value = false;
      tooNew.value = false;
      lastFailure.value = null;
      if (id != null) SyncKeyring.release(id);
      if (SqliteDb.isOpen) {
        final targetGen = _groupsGen;
        await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
        _markGroupsReplayed(targetGen);
      }
    });
  }

  /// Deletes all files in [folder] on [rs] (including `identity.age`), wipes
  /// local segment state and kept keys, and prepares for a fresh upload from
  /// this device. When [rs] is not the currently active or locally bound store,
  /// leaves the active store's local segment state untouched.
  Future<void> resetRemote(RemoteStorage<Object?> rs) async {
    final store = _storeOf(rs);
    if (store == null) throw StateError('Not a store of segments: ${rs.runtimeType}');
    final affectsActive = _openedFor == store.id || _activeStoreId() == store.id;
    Future<void> perform(SyncToken _) async {
      final matchesLocal =
          _openedFor == store.id || _activeStoreId() == store.id || _sqliteBoundStoreId() == store.id;
      final files = await store.files.list('');
      // Delete non-key files first and identity.age last so a mid-reset network
      // failure leaves identity.age intact and preserves local cursor state.
      for (final f in files) {
        if (f.name == FilesKeyFile._name) continue;
        await store.files.delete(f.name);
      }
      if (files.any((f) => f.name == FilesKeyFile._name)) {
        await store.files.delete(FilesKeyFile._name);
      }
      await SyncKeyring.wipe(store.id);
      if (matchesLocal) {
        _engine = null;
        _openedFor = null;
        running.value = false;
        tooNew.value = false;
        lastFailure.value = null;
        if (SqliteDb.isOpen) {
          final targetGen = _groupsGen;
          await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
          _markGroupsReplayed(targetGen);
        }
      }
    }

    if (affectsActive) {
      _soon?.cancel();
      _engine = null;
      running.value = false;
      return _queue.enqueueReset(perform);
    }
    return _queue.enqueue(perform);
  }
}
