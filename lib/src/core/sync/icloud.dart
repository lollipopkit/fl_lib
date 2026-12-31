part of 'base.dart';

final class ICloud implements RemoteStorage<ICloudFile> {
  final String containerId;

  ICloud({required this.containerId});

  /// How long a local delete suppresses stale Spotlight (`gather`) entries for
  /// that path unless `listContents` confirms the item exists on disk again.
  static const _deleteSuppressionTtl = Duration(seconds: 60);

  /// Idle timeout for iCloud upload progress so a stalled `bird` transfer does
  /// not block `_syncInFlight` indefinitely.
  static const _defaultUploadIdle = Duration(minutes: 2);

  int _deleteSeq = 0;
  final _deletedPaths = <String, ({int seq, DateTime at})>{};
  final _deletedPrefixes = <String, ({int seq, DateTime at})>{};

  static String _normalizePath(String path) {
    var s = path;
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  static String? _parentDirOf(String normalizedPath) {
    final idx = normalizedPath.lastIndexOf('/');
    return idx <= 0 ? null : normalizedPath.substring(0, idx);
  }

  void _prunePendingDeletes() {
    final cutoff = DateTime.now().subtract(_deleteSuppressionTtl);
    _deletedPaths.removeWhere((_, entry) => entry.at.isBefore(cutoff));
    _deletedPrefixes.removeWhere((_, entry) => entry.at.isBefore(cutoff));
  }

  ({int seq, DateTime at}) _nextDeleteMark() => (seq: ++_deleteSeq, at: DateTime.now());

  bool _isPendingDelete(String normalizedPath) {
    if (_deletedPaths.containsKey(normalizedPath)) return true;
    for (final prefix in _deletedPrefixes.keys) {
      if (normalizedPath.startsWith(prefix)) return true;
    }
    return false;
  }

  /// Whether [error] indicates that the target iCloud path does not exist on
  /// disk.
  ///
  /// `icloud_storage_plus` maps `listContents` on a missing directory via
  /// `nativeCodeError` (`NSCocoaErrorDomain` 260 `NSFileReadNoSuchFileError`
  /// or 4 `NSFileNoSuchFileError`, or `NSPOSIXErrorDomain` 2 `ENOENT`) rather
  /// than [ICloudItemNotFoundException].
  static bool isNotFound(Object error) {
    if (error is ICloudItemNotFoundException) return true;
    if (error is! ICloudOperationException) return false;
    return (error.nativeDomain == 'NSCocoaErrorDomain' &&
            (error.nativeCode == 4 || error.nativeCode == 260)) ||
        (error.nativeDomain == 'NSPOSIXErrorDomain' && error.nativeCode == 2);
  }

  /// Lists entries directly from the container filesystem
  /// (`FileManager.contentsOfDirectory`), resolving `.name.icloud` placeholders.
  /// Immediately consistent after local mutations, unlike [list] (`gather`).
  /// Returns an empty list when [relativePath] does not exist.
  Future<List<ContainerItem>> listContents({String? relativePath}) async {
    try {
      return await ICloudStorage.listContents(
        containerId: containerId,
        relativePath: relativePath,
      );
    } catch (e) {
      if (isNotFound(e)) return const [];
      rethrow;
    }
  }

  @override
  Future<void> upload({
    required String relativePath,
    String? localPath,
    Duration? idle = _defaultUploadIdle,
    Future<bool> Function()? onLocalWritten,
  }) async {
    final completer = Completer<void>();
    // Prevent an unhandled zone error if `uploadFile` fails or `onLocalWritten`
    // bails out before `completer.future` is awaited.
    unawaited(completer.future.catchError((Object _) {}));
    StreamSubscription<Object?>? sub;
    try {
      await ICloudStorage.uploadFile(
        containerId: containerId,
        localPath: localPath ?? Paths.doc.joinPath(relativePath),
        relativePath: relativePath,
        onProgress: (stream) {
          sub = settleOnProgress(stream, completer, idle: idle);
        },
      );
    } catch (_) {
      await sub?.cancel();
      if (!completer.isCompleted) completer.complete();
      rethrow;
    }
    var waitForUpload = true;
    if (onLocalWritten != null) {
      try {
        waitForUpload = await onLocalWritten();
      } catch (_) {
        await sub?.cancel();
        if (!completer.isCompleted) completer.complete();
        rethrow;
      }
      if (!waitForUpload) {
        await sub?.cancel();
        if (!completer.isCompleted) completer.complete();
      }
    }
    if (waitForUpload) {
      await completer.future;
    }
    final norm = _normalizePath(relativePath);
    if (norm.isNotEmpty) _deletedPaths.remove(norm);
  }

  @override
  Future<List<ICloudFile>> list() async {
    final startSeq = _deleteSeq;
    final result = await ICloudStorage.gather(containerId: containerId);
    _prunePendingDeletes();
    if (_deletedPaths.isEmpty && _deletedPrefixes.isEmpty) {
      return result.files;
    }
    final liveByDir = <String?, Set<String>>{};
    Future<Set<String>> liveIn(String? dir) async {
      final cached = liveByDir[dir];
      if (cached != null) return cached;
      final items = await listContents(relativePath: dir);
      return liveByDir[dir] = {
        for (final item in items) _normalizePath(item.relativePath),
      };
    }

    final filtered = <ICloudFile>[];
    final seen = <String>{};
    for (final file in result.files) {
      final norm = _normalizePath(file.relativePath);
      seen.add(norm);
      if (!_isPendingDelete(norm)) {
        filtered.add(file);
        continue;
      }
      final live = await liveIn(_parentDirOf(norm));
      if (live.contains(norm)) {
        final deleted = _deletedPaths[norm];
        if (deleted != null && deleted.seq > startSeq) continue;
        _deletedPaths.remove(norm);
        filtered.add(file);
      }
    }
    // Only drop suppression entries recorded before this gather started so a
    // concurrent `delete()` during the await is never erased.
    _deletedPaths.removeWhere(
      (path, entry) => entry.seq <= startSeq && !seen.contains(path),
    );
    _deletedPrefixes.removeWhere(
      (prefix, entry) => entry.seq <= startSeq && !seen.any((p) => p.startsWith(prefix)),
    );
    return filtered;
  }

  @override
  Future<void> delete(String relativePath) async {
    final norm = _normalizePath(relativePath);
    final isDirHint = relativePath.endsWith('/');
    var deletedOnDisk = true;
    try {
      await ICloudStorage.delete(
        containerId: containerId,
        relativePath: relativePath,
      );
    } catch (e) {
      if (!isNotFound(e)) rethrow;
      deletedOnDisk = false;
      // `icloud_storage_plus` checks `FileManager.fileExists` on the
      // materialized path, so evicted `.name.icloud` placeholders and remote
      // document promises report `itemNotFound`. Materialize once via
      // `download` (which returns `isNotFound` immediately if truly absent)
      // before retrying deletion.
      if (!isDirHint && norm.isNotEmpty) {
        var materialized = false;
        final dir = await Directory.systemTemp.createTemp('fl-icloud-del-');
        try {
          await download(
            relativePath: norm,
            localPath: '${dir.path}${Platform.pathSeparator}payload',
            idle: const Duration(seconds: 30),
          );
          materialized = true;
        } catch (dlErr) {
          if (!isNotFound(dlErr)) rethrow;
        } finally {
          try {
            await dir.delete(recursive: true);
          } catch (_) {}
        }
        if (materialized) {
          try {
            await ICloudStorage.delete(
              containerId: containerId,
              relativePath: norm,
            );
            deletedOnDisk = true;
          } catch (retryErr) {
            if (!isNotFound(retryErr)) rethrow;
          }
        }
      }
    }
    if (norm.isNotEmpty) {
      final mark = _nextDeleteMark();
      _deletedPaths[norm] = mark;
      if (isDirHint && deletedOnDisk) _deletedPrefixes['$norm/'] = mark;
    }
  }

  /// Removes a directory and its contents (including evicted `.icloud`
  /// placeholders and conflict duplicates) via a single coordinated
  /// `FileManager.removeItem` call. Note that recursive removal does not
  /// guarantee child deletion order; callers that require `identity.age` to be
  /// removed last should delete sync artifacts first. Returns true if the
  /// directory existed on disk and was removed, or false when already absent.
  Future<bool> deleteDirectory(String relativePath) async {
    final norm = _normalizePath(relativePath);
    if (norm.isEmpty) return false;
    try {
      await ICloudStorage.delete(
        containerId: containerId,
        relativePath: norm,
      );
    } catch (e) {
      if (isNotFound(e)) return false;
      rethrow;
    }
    final mark = _nextDeleteMark();
    _deletedPaths[norm] = mark;
    _deletedPrefixes['$norm/'] = mark;
    return true;
  }

  /// [idle]: fails with a [TimeoutException] once iCloud has said nothing
  /// of the download for this long, rather than waiting on one it never
  /// ends; a slow one that keeps going is waited for.
  @override
  Future<void> download({
    required String relativePath,
    String? localPath,
    Duration? idle,
  }) async {
    final completer = Completer<void>();
    // Not awaited first: a download that stalls never returns, and [idle]
    // is what gives up on it then.
    final native = ICloudStorage.downloadFile(
      containerId: containerId,
      relativePath: relativePath,
      localPath: localPath ?? Paths.doc.joinPath(relativePath),
      onProgress: (stream) {
        settleOnProgress(stream, completer, idle: idle);
      },
    );
    unawaited(native.then<void>((_) {}, onError: (Object e, StackTrace s) {
      if (!completer.isCompleted) completer.completeError(e, s);
    }));
    await completer.future;
    // Settled: the copy to [localPath] is the native call's to finish. One
    // given up on may still finish later, into the path it was given.
    await native;
  }

  @override
  Future<bool> exists(String relativePath) async {
    final norm = _normalizePath(relativePath);
    if (norm.isEmpty) return false;
    _prunePendingDeletes();
    final startSeq = _deleteSeq;
    final items = await listContents(relativePath: _parentDirOf(norm));
    if (items.any((item) => !item.isDirectory && _normalizePath(item.relativePath) == norm)) {
      final deleted = _deletedPaths[norm];
      if (deleted != null && deleted.seq > startSeq) return false;
      _deletedPaths.remove(norm);
      return true;
    }
    if (_isPendingDelete(norm)) return false;
    final files = await list();
    return files.any((file) => !file.isDirectory && _normalizePath(file.relativePath) == norm);
  }

  /// Unresolved `NSFileVersion` conflict versions for [relativePath].
  /// Returns an empty list when none exist or the item is missing.
  Future<List<ICloudVersion>> conflictVersions(String relativePath) async {
    try {
      return await ICloudStorage.enumerateUnresolvedConflictVersions(
        containerId: containerId,
        relativePath: relativePath,
      );
    } catch (e) {
      if (isNotFound(e)) return const [];
      rethrow;
    }
  }

  /// Copies a specific losing conflict version's bytes to [destinationPath]
  /// without touching the live iCloud file.
  Future<void> copyConflictVersion({
    required String relativePath,
    required String versionIdentifier,
    required String destinationPath,
  }) => ICloudStorage.copyConflictVersion(
    containerId: containerId,
    relativePath: relativePath,
    versionIdentifier: versionIdentifier,
    destinationPath: destinationPath,
  );

  /// Marks unresolved conflict versions for [relativePath] resolved and, when
  /// [removeOtherVersions] is true, removes the losing versions.
  Future<void> markConflictResolved(
    String relativePath, {
    bool removeOtherVersions = true,
  }) async {
    try {
      await ICloudStorage.markConflictResolved(
        containerId: containerId,
        relativePath: relativePath,
        removeOtherVersions: removeOtherVersions,
      );
    } catch (e) {
      if (isNotFound(e)) return;
      rethrow;
    }
  }

  /// Whether [relativePath] currently has unresolved conflict versions on disk.
  /// Queries `NSFileVersion` and direct filesystem resource values rather than
  /// waiting for Spotlight (`gather`) to refresh.
  Future<bool> hasUnresolvedConflicts(String relativePath) async {
    final norm = _normalizePath(relativePath);
    if (norm.isEmpty) return false;
    if ((await conflictVersions(norm)).isNotEmpty) return true;
    final items = await listContents(relativePath: _parentDirOf(norm));
    return items.any(
      (item) =>
          !item.isDirectory &&
          _normalizePath(item.relativePath) == norm &&
          item.hasUnresolvedConflicts,
    );
  }

  @override
  String get identity => containerId;

  /// Kept on `contentChangeDate` and size, unlike WebDAV.
  ///
  /// There is no revision token to move to — `ICloudFile` carries no version,
  /// generation or etag — so the choice is this or nothing, and nothing means
  /// no device on the platform where iCloud is the default ever takes the
  /// shortcut. It is also the strongest of the three timestamps: an `NSDate`
  /// with sub-second precision, against WebDAV's one-second HTTP date, so the
  /// collision that made the WebDAV fallback unsafe needs two writes inside
  /// the same millisecond at the same length.
  @override
  Future<String?> versionTag(String relativePath) async {
    try {
      ICloudFile? newest;
      for (final file in await list()) {
        if (file.relativePath != relativePath) continue;
        // Answers null mid-transfer, deliberately. `contentChangeDate` is
        // already the new one while the bytes are still arriving, so a tag
        // taken now would describe a file this device cannot yet read — and
        // recording it would skip the download that was about to bring it.
        if (file.isDownloading || file.isUploading) return null;

        final date = file.contentChangeDate;
        if (date == null) continue;
        // The container can hold more than one record for a path while a
        // conflict is unresolved. Newest wins, matching what a reader gets.
        final best = newest?.contentChangeDate;
        if (best == null || date.isAfter(best)) newest = file;
      }

      final changed = newest?.contentChangeDate;
      if (changed == null) return null;
      // Always verify live disk conflict state before returning a
      // checkpoint-eligible tag: catches newly arrived conflicts even when
      // Spotlight still reports `hasUnresolvedConflicts == false`, and accepts
      // a stale Spotlight `true` once live conflicts are resolved.
      if (await hasUnresolvedConflicts(relativePath)) return null;
      // Size joins the date because the date's resolution is a second on some
      // filesystems, and two writes inside one are not that rare during a
      // restore.
      return '${changed.millisecondsSinceEpoch}/${newest?.sizeInBytes ?? -1}';
    } catch (e) {
      Loggers.app.warning('iCloud version tag', e);
      return null;
    }
  }

  /// Settles [completer] once, when the progress stream ends or fails.
  ///
  /// `cancelOnError`, because a stream that errors still delivers `onDone`
  /// afterwards when it is left subscribed, and completing an already failed
  /// completer throws `Bad state: Future already completed` from a callback
  /// no caller can catch.
  @visibleForTesting
  static StreamSubscription<Object?> settleOnProgress(
    Stream<Object?> stream,
    Completer<void> completer, {
    Duration? idle,
  }) {
    if (idle != null) {
      stream = stream.timeout(idle, onTimeout: (sink) {
        sink.addError(TimeoutException('iCloud said nothing of the transfer', idle));
        sink.close();
      });
    }
    return stream.listen(
      null,
      onDone: () {
        if (!completer.isCompleted) completer.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
      },
      cancelOnError: true,
    );
  }
}
