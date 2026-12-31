import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, HttpStatus, Platform;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;

import 'package:crypto/crypto.dart';
import 'package:icloud_storage_plus/icloud_storage.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

part 'webdav.dart';
part 'icloud.dart';
part 'iface.dart';
part 'lkc.dart';

/// Impl this interface to provide a backup service.
abstract class SyncIface<T extends Mergeable, I> {
  SyncIface();

  /// Why the last sync stopped without an upload: a download that failed, or
  /// a remote backup this device could not read (another password, a newer
  /// build's). Null once a sync gets past them. For the app to say so in
  /// words; the log has it either way.
  final lastFailure = ValueNotifier<Object?>(null);

  /// Whether a sync is running: [lastFailure] is of the one before until it
  /// reaches the remote, and cleared then; what it says is the last one's
  /// once this is false.
  final running = ValueNotifier(false);

  Timer? _syncTimer;
  Completer<void>? _scheduledSync;
  RemoteStorage<I>? _scheduledStorage;
  Future<void>? _syncInFlight;
  RemoteStorage<I>? _pendingStorage;
  bool _syncDirty = false;
  int _pauseDepth = 0;
  bool get _paused => _pauseDepth > 0;

  static final _conflictResolverZoneKey = Object();

  /// Init
  FutureOr<void> init() {}

  /// Load backup from file
  ///
  /// Called on the isolate running the sync, so it may read stores, prefs and
  /// its own fields. It used to run inside `compute`, where each of those is a
  /// fresh copy: `PrefStore` there is uninitialized and answers every prop's
  /// default, and a field written there never reaches this isolate. An
  /// implementer that wants its parsing off this isolate moves only the pure
  /// part, passing it plain values read here.
  FutureOr<T> fromFile(String path);

  /// Save backup to file
  FutureOr<void> saveToFile();

  /// {@macro remote_storage}
  FutureOr<RemoteStorage<I>?> get remoteStorage;

  /// A cheap fingerprint of what [saveToFile] would write.
  ///
  /// Cheap is the requirement: this is read on every sync, and a sync runs on
  /// every launch. Hashing the produced file is not an option — the payload is
  /// encrypted with a fresh nonce each time, so identical data gives a
  /// different file every time.
  ///
  /// Null disables [_skippable], which is what an implementer with no cheap
  /// answer should return.
  FutureOr<String?> get localVersionTag => null;

  /// Asked once a sync is due, past [runPaused], the delay, the throttle and
  /// the queue, before anything is read from [rs]: false ends the sync there.
  /// An implementer sets [lastFailure] itself when the reason is one to show.
  FutureOr<bool> prepare(RemoteStorage<I> rs) => true;

  /// The remote of the sync running now, null between syncs. What [fromFile]
  /// and [backup] read with, rather than [remoteStorage]: a sync may be given
  /// another remote than the configured one (one being switched to).
  RemoteStorage<I>? get cycleRemote => _cycleRemote;
  RemoteStorage<I>? _cycleRemote;

  /// Whether [downloaded], just merged, lacks something this device holds —
  /// written over by a device that synced less (an older build, settings not
  /// synced, a restore). Then a device with nothing edited since its last
  /// sync uploads anyway, rather than leave the remote short of it. Only what
  /// converges belongs in the answer: a difference no merge settles would
  /// have two devices write to each other forever.
  ///
  /// True unless overridden: every sync uploads, as it always did. An
  /// implementer that can tell opts into merging without writing back.
  FutureOr<bool> lacks(T downloaded) => true;

  /// The `(remote, local, recordedAtMs)` the last *completed* sync ended on.
  ///
  /// Device-local bookkeeping, and it must not be part of what gets synced —
  /// it describes this device's position, not the user's data.
  FutureOr<(String, String, int)?> get syncCheckpoint => null;

  /// Records a new [syncCheckpoint]. Called only after a full cycle succeeded.
  FutureOr<void> saveSyncCheckpoint(String remote, String local, int atMs) {}

  /// How long a checkpoint is believed.
  ///
  /// **The remote tag read after an upload is not provably the upload's.**
  /// Between this device's write and its read of the new tag, another device
  /// can write; the tag then names content this one has never merged, and the
  /// pair is recorded as though it had been. Every later launch matches it and
  /// skips, so the two diverge until something edits data locally.
  ///
  /// A backend with conditional writes closes it: it answers
  /// [ConditionalStorage.writtenTag], the revision its upload created. WebDAV's
  /// client exposes no conditional write and iCloud has no notion of one.
  ///
  /// Elsewhere this bounds it: a checkpoint older than this is not believed, so
  /// a divergence heals on its own within a day rather than lasting until the
  /// next local edit. It bounds every other way the checkpoint could be wrong
  /// too, which is the right property for what is ultimately a cache.
  Duration get syncCheckpointTtl => const Duration(hours: 12);

  /// Whether both sides are still exactly where the last sync left them.
  ///
  /// The tags are compared for equality only, never for order: an ETag has no
  /// order, and a clock that went backwards would make one wrong anyway.
  ///
  /// Either tag being null means "cannot tell", and that always syncs. So does
  /// having no checkpoint, which is the first sync on this device and the one
  /// that must not be skipped.
  Future<bool> _skippable(
    RemoteStorage<I> rs,
    String? localTag,
    String? remoteTag,
  ) async {
    if (localTag == null || remoteTag == null) return false;
    final last = await _believedCheckpoint();
    if (last == null) return false;
    return last.$1 == _remoteKey(rs, remoteTag) && last.$2 == localTag;
  }

  /// [syncCheckpoint], unless it has aged out — see [syncCheckpointTtl]. Also
  /// covers a clock that moved backwards, where the age reads negative and the
  /// checkpoint is dropped: believing one recorded in the future would be the
  /// longer mistake.
  Future<(String, String, int)?> _believedCheckpoint() async {
    final last = await syncCheckpoint;
    if (last == null) return null;
    final age = DateTime.now().millisecondsSinceEpoch - last.$3;
    if (age < 0 || age > syncCheckpointTtl.inMilliseconds) return null;
    return last;
  }

  /// Whether everything this device holds was already on [rs] at the last
  /// sync: nothing edited here since, whatever the remote did.
  ///
  /// Then a sync merges and does not write back. Two devices that each sync
  /// on hearing the other's write would otherwise answer every upload with one
  /// of their own for as long as both run — and comparing what they hold does
  /// not settle it, since some of it never converges (a theme one device
  /// cannot install). A remote that writes conditionally only grows past what
  /// was synced; one that does not is believed for [syncCheckpointTtl], as
  /// [_skippable] believes it.
  Future<bool> _uploaded(RemoteStorage<I> rs, String? localTag) async {
    if (localTag == null) return false;
    final last = await _believedCheckpoint();
    if (last == null || last.$2 != localTag) return false;
    return last.$1.startsWith(_remoteKey(rs, ''));
  }

  /// The backend's identity travels with its tag.
  ///
  /// Both halves: the class, and *which configuration of it* — see
  /// [RemoteStorage.identity]. Without the second, two WebDAV servers or two
  /// gists are the same key, and switching between them compares a checkpoint
  /// from one against a tag from the other.
  ///
  /// The identity is hashed rather than stored, so a URL naming someone's
  /// server does not end up in a second preference key. Truncated because this
  /// is a discriminator, not a commitment: 12 hex characters is 48 bits, and a
  /// collision costs one skipped sync rather than a wrong one.
  String _remoteKey(RemoteStorage<I> rs, String tag) {
    final identity = rs.identity;
    if (identity.isEmpty) return '${rs.runtimeType}:$tag';
    final digest = sha256.convert(utf8.encode(identity)).toString();
    return '${rs.runtimeType}@${digest.substring(0, 12)}:$tag';
  }

  /// Backup data to remote storage.
  FutureOr<void> backup([RemoteStorage<I>? rs]) async {
    rs ??= await remoteStorage;
    if (rs == null) {
      Loggers.app.warning('No remote storage available');
      return;
    }

    await saveToFile();
    final scoped = Zone.current[_conflictResolverZoneKey];
    if (scoped case (final RemoteStorage<I> target, final Future<bool> Function() onLocalWritten)
        when identical(target, rs)) {
      if (rs case final ICloud ic) {
        await ic.upload(
          relativePath: Paths.bakName,
          onLocalWritten: onLocalWritten,
        );
        return;
      }
    }
    await rs.upload(relativePath: Paths.bakName);
  }

  /// Cancels any scheduled sync, waits for any in-flight sync to settle, and
  /// suppresses new [sync] calls while [action] runs (e.g. during a reset).
  Future<R> runPaused<R>(Future<R> Function() action) async {
    _pauseDepth++;
    try {
      _syncTimer?.cancel();
      _syncTimer = null;
      _scheduledStorage = null;
      final scheduled = _scheduledSync;
      _scheduledSync = null;
      if (scheduled != null && !scheduled.isCompleted) scheduled.complete();
      _syncDirty = false;
      _pendingStorage = null;
      final inFlight = _syncInFlight;
      if (inFlight != null) {
        try {
          await inFlight;
        } catch (_) {}
      }
      return await action();
    } finally {
      _pauseDepth--;
    }
  }

  /// Sync data with remote storage.
  Future<void> sync({
    int throttleMilli = 5000,
    RemoteStorage<I>? rs,
    int milliDelay = 0,
  }) async {
    if (_paused) return;
    if (milliDelay > 0) {
      await Future.delayed(Duration(milliseconds: milliDelay));
      if (_paused) return;
    }
    if (throttleMilli == 0) return _enqueueSync(rs);

    _scheduledStorage = rs ?? _scheduledStorage;
    _syncTimer?.cancel();
    final completer = _scheduledSync ??= Completer<void>();
    _syncTimer = Timer(Duration(milliseconds: throttleMilli), () async {
      final storage = _scheduledStorage;
      _scheduledStorage = null;
      _syncTimer = null;
      _scheduledSync = null;
      try {
        await _enqueueSync(storage);
        if (!completer.isCompleted) completer.complete();
      } catch (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      }
    });
    return completer.future;
  }

  Future<void> _enqueueSync(RemoteStorage<I>? rs) {
    _pendingStorage = rs ?? _pendingStorage;
    _syncDirty = true;

    final running = _syncInFlight;
    if (running != null) return running;

    final future = _drainSyncQueue();
    _syncInFlight = future;
    // After: a listener that syncs on it joins this one.
    this.running.value = true;
    return future;
  }

  Future<void> _drainSyncQueue() async {
    Object? firstError;
    StackTrace? firstStackTrace;
    try {
      while (_syncDirty) {
        _syncDirty = false;
        final storage = _pendingStorage;
        _pendingStorage = null;
        try {
          await _sync(storage);
        } catch (error, stackTrace) {
          firstError ??= error;
          firstStackTrace ??= stackTrace;
        }
      }
      if (firstError != null) {
        Error.throwWithStackTrace(firstError, firstStackTrace!);
      }
    } finally {
      _syncInFlight = null;
      running.value = false;
    }
  }

  FutureOr<void> _sync([RemoteStorage<I>? rs]) async {
    rs ??= await remoteStorage;
    if (rs == null) {
      Loggers.app.warning('No remote storage available');
      return;
    }
    // Before [lastFailure] is cleared: a sync that does not start leaves the
    // last one's reason standing.
    if (!await prepare(rs)) return;
    lastFailure.value = null;
    _cycleRemote = rs;
    try {
      await _syncWith(rs);
    } finally {
      _cycleRemote = null;
    }
  }

  Future<void> _syncWith(RemoteStorage<I> rs) async {
    // The common case, and the reason this check comes first: a sync runs on
    // every launch, and most launches changed nothing on either side. What
    // used to happen then was a full download, a decrypt, a merge that wrote
    // nothing, a re-encrypt and a full upload. This is one request.
    final localTag = await localVersionTag;
    final beforeRemote = localTag == null
        ? null
        : await rs.versionTag(Paths.bakName);
    if (await _skippable(rs, localTag, beforeRemote)) return;

    for (var attempt = 1; ; attempt++) {
      try {
        return await _cycle(rs, attempt == 1 ? beforeRemote : null);
      } on RemoteChangedException {
        if (attempt == _attempts) rethrow;
        Loggers.app.info('Sync: the remote changed meanwhile, merging again');
      } on _ConflictRacedException {
        if (attempt == _attempts) {
          Loggers.app.warning(
            'Sync: iCloud conflict changed during merge, deferring resolution',
          );
          return;
        }
        Loggers.app.info('Sync: new iCloud conflict arrived during merge, retrying');
      }
    }
  }

  static String? _writtenTag(Object rs) =>
      rs is ConditionalStorage ? rs.writtenTag(Paths.bakName) : null;

  /// How many times a sync starts over when its upload finds another device
  /// wrote meanwhile ([RemoteChangedException]).
  static const _attempts = 3;

  /// Download, merge, upload, record. [beforeRemote] is the remote's tag as
  /// read before, null when not read.
  Future<void> _cycle(RemoteStorage<I> rs, String? beforeRemote) async {
    var hadConflicts = false;
    var mergedConflictIds = const <String>{};
    final localBefore = await localVersionTag;
    final uploaded = await _uploaded(rs, localBefore);
    final bool remoteExists;
    try {
      remoteExists = await rs.exists(Paths.bakName);
    } catch (e, s) {
      // Not known to be absent: what this device has must not replace it.
      Loggers.app.warning('Look for the remote backup', e, s);
      lastFailure.value = e;
      return;
    }

    // Only try to merge if the remote backup file exists
    if (remoteExists) {
      try {
        await rs.download(relativePath: Paths.bakName);
      } catch (e, s) {
        Loggers.app.warning('Download backup', e, s);
        lastFailure.value = e;
        return;
      }

      final T dlBak;
      try {
        if (rs case final ICloud ic) {
          final conflicts = await ic.conflictVersions(Paths.bakName);
          if (conflicts.isNotEmpty) {
            hadConflicts = true;
            // Merge losing versions oldest-first before the live file so
            // subclass hooks that inspect the last-read remote (e.g. carried
            // categories) still end up reflecting the live file.
            final sorted = [...conflicts]
              ..sort((a, b) {
                final ad = a.modificationDate;
                final bd = b.modificationDate;
                if (ad == null && bd == null) return 0;
                if (ad == null) return -1;
                if (bd == null) return 1;
                return ad.compareTo(bd);
              });
            mergedConflictIds = {for (final c in sorted) c.identifier};
            final tmpDir = await Directory.systemTemp.createTemp('fl-icloud-conflict-');
            try {
              for (var i = 0; i < sorted.length; i++) {
                final conflictPath = '${tmpDir.path}${Platform.pathSeparator}conflict-$i';
                await ic.copyConflictVersion(
                  relativePath: Paths.bakName,
                  versionIdentifier: sorted[i].identifier,
                  destinationPath: conflictPath,
                );
                final conflictBak = await fromFile(conflictPath);
                await conflictBak.merge();
              }
            } finally {
              try {
                await tmpDir.delete(recursive: true);
              } catch (_) {}
            }
          }
        }
        dlBak = await fromFile(Paths.bak);
        await dlBak.merge();
      } catch (e, s) {
        Loggers.app.warning('Merge backup', e, s);
        lastFailure.value = e;
        return;
      }

      bool short;
      try {
        short = uploaded && await lacks(dlBak);
      } catch (e, s) {
        Loggers.app.warning('Compare with the remote backup', e, s);
        short = true;
      }
      if (!hadConflicts && uploaded && !short) {
        // Both tags as read before: if the remote moved since, the next sync
        // finds it moved and merges again; if this device was edited during
        // the merge, the next one finds that and uploads it. Read after, the
        // first could name a write never merged and the second an edit never
        // uploaded. A merge that changed this device costs one upload then,
        // which the other side, edited by nobody, does not answer.
        if (beforeRemote != null && localBefore != null) {
          await saveSyncCheckpoint(
            _remoteKey(rs, beforeRemote),
            localBefore,
            DateTime.now().millisecondsSinceEpoch,
          );
        }
        return;
      }
    }

    // Upload merged or new backup. When resolving iCloud conflicts, run
    // `markConflictResolved` right after the merged file is written into the
    // container and BEFORE awaiting Apple's `bird` upload progress (since
    // `bird` stalls upstream upload while unresolved conflicts remain).
    await Future.delayed(const Duration(milliseconds: 77));
    final writtenBefore = _writtenTag(rs);
    var conflictsResolved = false;
    var conflictRaced = false;
    if (hadConflicts) {
      if (rs case final ICloud ic) {
        var resolvedOnce = false;
        Future<bool> resolveOnLocalWritten() async {
          if (resolvedOnce) return true;
          resolvedOnce = true;
          final current = await ic.conflictVersions(Paths.bakName);
          if (current.any((v) => !mergedConflictIds.contains(v.identifier))) {
            conflictRaced = true;
            return false;
          }
          try {
            await ic.markConflictResolved(
              Paths.bakName,
              removeOtherVersions: true,
            );
            conflictsResolved = true;
          } catch (e, s) {
            Loggers.app.warning('Resolve iCloud backup conflict', e, s);
            return false;
          }
          return true;
        }

        await runZoned(
          () => backup(rs),
          zoneValues: {_conflictResolverZoneKey: (rs, resolveOnLocalWritten)},
        );
      } else {
        await backup(rs);
      }
    } else {
      await backup(rs);
    }
    if (conflictRaced) throw const _ConflictRacedException();
    if (hadConflicts && !conflictsResolved) return;

    // Only here, and only on the path that got this far. Every early return
    // above leaves the checkpoint alone, so a failed download or an unreadable
    // remote is retried on the next launch rather than recorded as done.
    //
    // Both tags are re-read: the merge may have changed local data, and the
    // upload should have changed the remote.
    final afterLocal = await localVersionTag;
    if (afterLocal == null) return;

    // A conditional write names the version it made: that is what this
    // device wrote, with no window for another's write to slip in. Unchanged
    // means [backup] declined to upload. Never the re-read below for such a
    // backend: a retry has no tag from before to compare with.
    if (rs is ConditionalStorage) {
      final written = _writtenTag(rs);
      if (written == null || written == writtenBefore) {
        Loggers.app.info('Sync checkpoint skipped: nothing was uploaded');
        return;
      }
      await saveSyncCheckpoint(
        _remoteKey(rs, written),
        afterLocal,
        DateTime.now().millisecondsSinceEpoch,
      );
      return;
    }

    final afterRemote = await rs.versionTag(Paths.bakName);
    if (afterRemote == null) return;

    // **The remote has to have actually moved.** [backup] is overridable and
    // an override may decline to upload by *returning* rather than throwing —
    // this app's refuses when the remote turned out to be newer than it can
    // read, and `_inheritLegacyRemote` can leave that flag set on a path where
    // nothing clears it. Recording a checkpoint then describes a file this
    // device never wrote, and every later launch matches it and skips: the
    // sync stops for good, silently, which is the one outcome worse than
    // syncing too often.
    //
    // Safe when a backend answers the same tag for a real upload as well: the
    // cycle simply is not recorded, and the next launch does it again. Getting
    // here at all means one of the two sides had changed, so an upload that
    // did happen wrote different bytes.
    if (afterRemote == beforeRemote) {
      Loggers.app.info('Sync checkpoint skipped: the remote did not change');
      return;
    }
    await saveSyncCheckpoint(
      _remoteKey(rs, afterRemote),
      afterLocal,
      DateTime.now().millisecondsSinceEpoch,
    );
  }
}

final class _ConflictRacedException implements Exception {
  const _ConflictRacedException();
}
