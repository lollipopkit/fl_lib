import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/src/core/logger.dart';
import 'package:fl_lib/src/core/store/iface.dart';
import 'package:fl_lib/src/core/store/local_vault.dart';
import 'package:fl_lib/src/core/sync/base.dart';
import 'package:fl_lib/src/core/sync/log/groups.dart';
import 'package:fl_lib/src/core/sync/log/errors.dart';
import 'package:fl_lib/src/core/sync/log/host.dart';
import 'package:fl_lib/src/core/sync/log/keys.dart';
import 'package:fl_lib/src/core/sync/log/recorder.dart';
import 'package:fl_lib/src/rust/api/sync.dart';
import 'package:fl_lib/src/rust/api/sync_engine.dart';
import 'package:flutter/widgets.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

bool _isSafeSyncFileName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains('/') &&
    !name.contains(r'\') &&
    !name.contains('\x00') &&
    !RegExp(r'[\x00-\x1F\x7F]').hasMatch(name);

String _requireSafeSyncFileName(String name) {
  if (!_isSafeSyncFileName(name)) {
    throw ArgumentError.value(name, 'name', 'Invalid sync filename');
  }
  return name;
}

/// Segment and snapshot files recognized by `SegmentSync::Listing::of`.
/// Shared by [FilesKeyFile.canCreate] so stray/conflict copies never
/// permanently block key creation after a reset.
final _syncDataPattern = RegExp(
  r'^(seg-[0-9a-f]{16}-[0-9]+|snap-[0-9a-f]{16})\.age$',
);

final _syncArtifactPattern = RegExp(
  r'^(seg-[0-9a-f]{16}-[0-9]+|snap-[0-9a-f]{16}|op-[0-9a-f]+(?:-[0-9a-f]+)*)\.age$',
);

/// Cloud-drive conflict duplicate of a sync artifact (e.g. `snap-<hex> 2.age`,
/// `snap-<hex> 2 2.age`, `identity 2.age`), cleaned up during remote reset.
final _syncConflictCopyPattern = RegExp(
  r'^(identity|seg-[0-9a-f]{16}-[0-9]+|snap-[0-9a-f]{16}|op-[0-9a-f]+(?:-[0-9a-f]+)*)(?: [0-9]+)+\.age$',
);

bool _isSyncArtifactName(String name) =>
    name == FilesKeyFile._name ||
    _syncArtifactPattern.hasMatch(name) ||
    _syncConflictCopyPattern.hasMatch(name);

/// [run] with a path inside a dedicated temp directory, removed after.
Future<T> _withTempFile<T>(String name, Future<T> Function(String path) run) async {
  _requireSafeSyncFileName(name);
  final dir = await Directory.systemTemp.createTemp('fl-sync-');
  try {
    return await run('${dir.path}${Platform.pathSeparator}payload');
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
    final safe = _requireSafeSyncFileName(name);
    await _mkdir();
    final (client, dir) = _resolve();
    try {
      await client.write('$dir$safe', body);
    } catch (e) {
      if (_status(e) != HttpStatus.conflict) rethrow;
      // Parent collection may have been deleted remotely since `_made` ran.
      _made = null;
      await _mkdir();
      final (retryClient, retryDir) = _resolve();
      await retryClient.write('$retryDir$safe', body);
    }
  }

  @override
  Future<Uint8List?> read(String name) async {
    final safe = _requireSafeSyncFileName(name);
    try {
      final (client, dir) = _resolve();
      return await client.read('$dir$safe');
    } catch (e) {
      if (Webdav.isMissingStatus(_status(e))) return null;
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
      if (Webdav.isMissingStatus(_status(e))) return const [];
      rethrow;
    }
    return [
      for (final f in files)
        if (!f.isDir && _isSafeSyncFileName(f.name) && f.name.startsWith(prefix))
          (name: f.name, at: f.modified),
    ];
  }

  @override
  Future<void> delete(String name) async {
    final safe = _requireSafeSyncFileName(name);
    try {
      final (client, dir) = _resolve();
      await client.remove('$dir$safe');
    } catch (e) {
      if (!Webdav.isMissingStatus(_status(e))) rethrow;
    }
  }
}

/// The segment sync's folder in the app's iCloud container: `<folder>/`.
final class ICloudSyncFiles implements SyncFiles {
  ICloudSyncFiles(this._icloud, String folder)
    : _folder = _stripTrailingSlashes(folder),
      _dir = '${_stripTrailingSlashes(folder)}/';

  static String _stripTrailingSlashes(String path) {
    var s = path;
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  final ICloud _icloud;
  final String _folder;
  final String _dir;

  /// A download iCloud says nothing of for this long fails, and is tried
  /// again at the next sync: the reads are one at a time, and one iCloud
  /// never ended held every later sync behind it.
  static const _downloadIdle = Duration(minutes: 2);

  @override
  Future<void> write(String name, Uint8List body) async {
    final safe = _requireSafeSyncFileName(name);
    await _withTempFile(safe, (path) async {
      await File(path).writeAsBytes(body, flush: true);
      await _icloud.upload(relativePath: '$_dir$safe', localPath: path);
    });
  }

  @override
  Future<Uint8List?> read(String name) async {
    final safe = _requireSafeSyncFileName(name);
    return _withTempFile(safe, (path) async {
      try {
        await _icloud.download(relativePath: '$_dir$safe', localPath: path, idle: _downloadIdle);
      } on TimeoutException {
        rethrow;
      } catch (e) {
        if (ICloud.isNotFound(e)) return null;
        if (!await _icloud.exists('$_dir$safe')) return null;
        rethrow;
      }
      return File(path).readAsBytes();
    });
  }

  @override
  Future<List<({String name, DateTime? at})>> list(String prefix) async {
    final byName = <String, DateTime?>{};
    // Spotlight query (filtered for recent local deletes) for timestamps and
    // remote document promises not yet placeholder'd locally.
    for (final f in await _icloud.list()) {
      if (!f.isDirectory && f.relativePath.startsWith('$_dir$prefix')) {
        final name = f.relativePath.substring(_dir.length);
        if (_isSafeSyncFileName(name)) {
          final existing = byName[name];
          final incoming = f.contentChangeDate;
          if (!byName.containsKey(name) ||
              (incoming != null && (existing == null || incoming.isAfter(existing)))) {
            byName[name] = incoming;
          }
        }
      }
    }
    // Direct filesystem listing for immediate consistency after local writes
    // and `.name.icloud` placeholders.
    for (final item in await _icloud.listContents(relativePath: _folder)) {
      if (!item.isDirectory && item.relativePath.startsWith('$_dir$prefix')) {
        final name = item.relativePath.substring(_dir.length);
        if (_isSafeSyncFileName(name)) {
          byName.putIfAbsent(name, () => null);
        }
      }
    }
    return [for (final e in byName.entries) (name: e.key, at: e.value)];
  }

  @override
  Future<void> delete(String name) async {
    final safe = _requireSafeSyncFileName(name);
    try {
      await _icloud.delete('$_dir$safe');
    } catch (e) {
      if (!ICloud.isNotFound(e)) rethrow;
    }
  }

  /// Removes all sync artifacts in `<folder>/` (deleting non-key files first
  /// and `identity.age` last so a failed reset leaves the key intact beside
  /// any remaining data), then removes the folder itself to clear empty/stray
  /// state and suppress stale Spotlight entries.
  Future<void> clearFolder() async {
    final files = [
      for (final f in await list(''))
        if (_isSafeSyncFileName(f.name) && _isSyncArtifactName(f.name)) f,
    ];
    for (final f in files) {
      if (f.name == FilesKeyFile._name) continue;
      await delete(f.name);
    }
    if (files.any((f) => f.name == FilesKeyFile._name)) {
      await delete(FilesKeyFile._name);
    }
    await _icloud.deleteDirectory(_folder);
  }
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
      !(await _files.list('')).any((f) => _syncDataPattern.hasMatch(f.name));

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

  Future<SyncSegmentEngine>? _opening;
  final _activeRuns = <Future<void>>{};

  Future<void> _drainActiveRuns() async {
    while (_activeRuns.isNotEmpty) {
      await Future.wait(_activeRuns.toList());
    }
  }

  /// The store [_opening] is of.
  String? _openedFor;
  Timer? _soon;
  int _generation = 0;
  bool _resetting = false;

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
    if (active is Webdav && active.client != null) {
      if (_webdavId(active) != id) throw StateError('The WebDAV this sync ran on changed');
      return active;
    }
    if (requireActive) {
      throw StateError('The WebDAV this sync ran on was removed');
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
  Future<SyncKeyHandle> keyOf(RemoteStorage<Object?> rs) {
    final active = on() ? remote() : null;
    final requireActive =
        rs is Webdav && active is Webdav && active.client != null && _webdavId(rs) == _webdavId(active);
    final store = _storeOf(rs, requireActive: requireActive);
    if (store == null) throw StateError('Not a store of segments: ${rs.runtimeType}');
    return _keyOfStore(store);
  }

  var _pendingGroupReset = false;
  Future<void>? _groupResetInFlight;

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
          await SyncSegmentEngine.forget(host: SyncHost().call);
          _pendingGroupReset = false;
          shouldResync = resync && on();
        } catch (e, s) {
          if (LocalVault.isLocked) {
            _pendingGroupReset = true;
          } else {
            Loggers.app.warning('File log sync: group reset', e, s);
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
          await SyncSegmentEngine.forget(host: SyncHost().call);
          _opening = null;
          _pendingGroupReset = false;
          shouldResync = resync && on();
        } catch (e2, s2) {
          if (LocalVault.isLocked) {
            _pendingGroupReset = true;
          } else {
            Loggers.app.warning('File log sync: group reset fallback', e2, s2);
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
      if (_resetting || !on()) return;
      _soon?.cancel();
      _soon = Timer(_debounce, () => unawaited(sync()));
    });
    // A category carried or not: every device is read again from its start,
    // and everything here sent, so neither side misses what was left out.
    SyncGroups.changes.addListener(() => unawaited(_applyGroupReset()));
    // Replay any deferred group reset once Mode 1A unlocks.
    LocalVault.status.addListener(() {
      if (_resetting || LocalVault.isLocked || !_pendingGroupReset) return;
      unawaited(_applyGroupReset());
    });
    for (final c in changes) {
      c.addListener(() {
        if (!_resetting) unawaited(sync());
      });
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

  /// Reads what other devices wrote, then writes what this one has.
  Future<void> sync() => _run((e, _) => e.run());

  /// Replaces [rs]'s sync key with a fresh hybrid PQ key, pushes pending
  /// changes, and writes a snapshot under the new key.
  Future<void> rotateKey(RemoteStorage<Object?> rs) async {
    if (_resetting || !SqliteDb.isOpen) throw StateError('Sync unavailable for key rotation');
    final store = _storeOf(rs, requireActive: true);
    if (store == null) throw StateError('Not a store of segments: ${rs.runtimeType}');
    final active = on() ? _storeOf(remote(), requireActive: true) : null;
    if (active == null || store.id != active.id) {
      throw StateError('Not the active store: ${rs.runtimeType}');
    }
    var rotated = false;
    await _run((engine, runningStore) async {
      if (runningStore.id != store.id) {
        throw StateError('Not the active store: ${rs.runtimeType}');
      }
      final k = await _keyOfStore(runningStore);
      await engine.rotate(key: k);
      rotated = true;
    }, rethrowError: true);
    if (!rotated) throw StateError('Key rotation was aborted');
  }

  /// Syncs and immediately writes this device's snapshot so any segment
  /// numbering gap left after a remote reset is closed for joining devices.
  /// When [rs] is provided during activation (before [on] flips true), compacts
  /// against [rs] directly without disturbing another active store.
  Future<void> syncAndCompact({RemoteStorage<Object?>? rs}) async {
    if (LocalVault.isLocked) {
      throw const LocalVaultException(
        LocalVaultErrorKind.vaultLocked,
        'Local passphrase vault is locked',
      );
    }
    if (_resetting || !SqliteDb.isOpen) return;
    if (rs != null && (!on() || _storeOf(remote(), requireActive: true)?.id != _storeOf(rs)?.id)) {
      if (_groupResetInFlight case final active?) await active;
      if (_pendingGroupReset) {
        await _applyGroupReset(resync: false);
        if (_pendingGroupReset) {
          throw const LocalVaultException(
            LocalVaultErrorKind.vaultLocked,
            'Local passphrase vault is locked',
          );
        }
      }
      final store = _storeOf(rs);
      if (store == null) throw StateError('Not a store of segments: ${rs.runtimeType}');
      final engine = await _open(store);
      if (LocalVault.isLocked) {
        throw const LocalVaultException(
          LocalVaultErrorKind.vaultLocked,
          'Local passphrase vault is locked',
        );
      }
      await syncCall(engine.compact);
      return;
    }
    await _run((e, _) => e.compact());
  }

  Future<void> _run(
    Future<void> Function(SyncSegmentEngine, ({String id, SyncFiles files})) action, {
    bool rethrowError = false,
  }) async {
    if (_resetting || !SqliteDb.isOpen || LocalVault.isLocked) return;
    var gen = _generation;
    final rs = on() ? remote() : null;
    final store = _storeOf(rs, requireActive: true);
    if (store?.id != _openedFor) {
      // Bump generation so any in-flight sync for the previous remote ignores
      // its aborted outcome rather than recording a stale error.
      gen = ++_generation;
      running.value = false;
      tooNew.value = false;
      lastFailure.value = null;
      // Off: read again when on. Another store in its place: this one is
      // gone from this device.
      if (_openedFor case final was?) {
        store == null ? SyncKeyring.release(was) : await SyncKeyring.forget(was);
      }
      if (_generation != gen || _resetting) return;
      _opening = null;
      _openedFor = store?.id;
    }
    if (rs == null || store == null) return;
    bool isStillCurrent() =>
        !_resetting && _generation == gen && on() && _storeOf(remote(), requireActive: true)?.id == store.id;
    final future = () async {
      if (_groupResetInFlight case final active?) await active;
      if (_pendingGroupReset) {
        await _applyGroupReset(resync: false);
        if (_pendingGroupReset || !isStillCurrent() || LocalVault.isLocked) {
          return;
        }
      }
      final SyncSegmentEngine engine;
      final opening = _opening ??= _open(store);
      try {
        engine = await opening;
        // The password still opens the key: nothing syncs while it does not.
        await _keyOfStore(store);
      } catch (e, s) {
        // Only this one: another may have taken its place meanwhile.
        if (identical(_opening, opening)) _opening = null;
        if (isStillCurrent() && !LocalVault.isLocked) {
          lastFailure.value = e;
          if (e is! SyncPasswordMismatch && e is! SyncPasswordMissing) {
            Loggers.app.warning('File log sync: opening', e, s);
          }
        }
        if (rethrowError) rethrow;
        return;
      }
      if (!isStillCurrent() || LocalVault.isLocked) return;
      running.value = true;
      try {
        await SyncKeyring.syncMismatch(() => action(engine, store));
        if (isStillCurrent() && !LocalVault.isLocked) {
          lastFailure.value = null;
          lastSyncAt.value = DateTime.now();
        }
      } catch (e, s) {
        if (isStillCurrent() && !LocalVault.isLocked) {
          lastFailure.value = e;
          if (!(e is SyncError && e.kind == SyncEngineErrorKind.remote)) Loggers.app.warning('File log sync', e, s);
        }
        if (rethrowError) rethrow;
      } finally {
        if (isStillCurrent()) {
          if (!LocalVault.isLocked) tooNew.value = engine.tooNew();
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

  Future<SyncSegmentEngine> _open(({String id, SyncFiles files}) store) async {
    final key = await _keyOfStore(store);
    final host = SyncHost(files: store.files);
    await syncCall(() => SyncSegmentEngine.bind(store: store.id, host: host.call));
    return SyncSegmentEngine(key: key, host: host.call);
  }

  /// The key or the store changed: opened again for the next sync, and any
  /// in-flight run's outcome is ignored once it finishes.
  void reset() {
    _generation++;
    _soon?.cancel();
    _opening = null;
    running.value = false;
    tooNew.value = false;
    lastFailure.value = null;
  }

  /// Resets cached state and forgets persisted keyring metadata for [id] (plus
  /// any store previously opened here) when a remote is replaced or removed.
  Future<void> forgetRemote({String? id}) async {
    reset();
    final ids = <String>{?_openedFor, ?id};
    _openedFor = null;
    for (final oldId in ids) {
      await SyncKeyring.forget(oldId);
    }
  }

  /// Clears local segment sync state and releases the cached sync key without
  /// modifying remote files; the next sync reads everything anew.
  Future<void> resetLocal({RemoteStorage<Object?>? rs}) async {
    _resetting = true;
    try {
      _generation++;
      _soon?.cancel();
      running.value = false;
      await _drainActiveRuns();
      final id = _openedFor ?? _storeOf(rs ?? (on() ? remote() : null))?.id;
      _opening = null;
      _openedFor = null;
      tooNew.value = false;
      lastFailure.value = null;
      if (id != null) SyncKeyring.release(id);
      if (SqliteDb.isOpen) {
        await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
        _pendingGroupReset = false;
      }
    } finally {
      _resetting = false;
    }
  }

  /// Deletes all files in [folder] on [rs] (including `identity.age`), wipes
  /// local segment state and kept keys, and prepares for a fresh upload from
  /// this device. When [rs] is not the currently active store, leaves the
  /// active store's local segment state untouched.
  Future<void> resetRemote(RemoteStorage<Object?> rs) async {
    final store = _storeOf(rs);
    if (store == null) throw StateError('Not a store of segments: ${rs.runtimeType}');
    final affectsActive = _openedFor == null || _openedFor == store.id;
    _resetting = true;
    try {
      if (affectsActive) {
        _generation++;
        _soon?.cancel();
        running.value = false;
        await _drainActiveRuns();
      }
      if (store.files case final ICloudSyncFiles icFiles) {
        await icFiles.clearFolder();
      } else {
        final files = [
          for (final f in await store.files.list(''))
            if (_isSafeSyncFileName(f.name) && _isSyncArtifactName(f.name)) f,
        ];
        // Delete non-key files first and identity.age last so a mid-reset network
        // failure leaves identity.age intact and preserves local cursor state.
        for (final f in files) {
          if (f.name == FilesKeyFile._name) continue;
          await store.files.delete(f.name);
        }
        if (files.any((f) => f.name == FilesKeyFile._name)) {
          await store.files.delete(FilesKeyFile._name);
        }
      }
      await SyncKeyring.wipe(store.id);
      if (affectsActive) {
        _opening = null;
        _openedFor = null;
        tooNew.value = false;
        lastFailure.value = null;
        if (SqliteDb.isOpen) {
          await syncCall(() => SyncSegmentEngine.forget(host: SyncHost().call));
        }
      }
    } finally {
      _resetting = false;
    }
  }
}
