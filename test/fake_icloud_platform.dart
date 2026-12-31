import 'dart:async';
import 'dart:io';

import 'package:icloud_storage_plus/icloud_storage.dart';
import 'package:icloud_storage_plus/icloud_storage_platform_interface.dart';

final class FakeICloudConflict {
  FakeICloudConflict(this.id, this.modified, this.bytes);

  final String id;
  final DateTime? modified;
  final List<int> bytes;
}

final class FakeICloudEntry {
  FakeICloudEntry(
    this.bytes, {
    this.evicted = false,
    List<FakeICloudConflict>? conflicts,
    DateTime? modified,
  }) : conflicts = conflicts ?? <FakeICloudConflict>[],
       modified = modified ?? DateTime.utc(2026, 12, 31, 3, 48);

  List<int> bytes;
  bool evicted;
  final List<FakeICloudConflict> conflicts;
  DateTime modified;
}

/// Reusable in-memory [ICloudStoragePlatform] for sync tests.
///
/// Models real Darwin CloudDocs semantics:
/// - Spotlight `gather()` can be frozen to simulate stale metadata lag.
/// - `listContents()` reflects live disk + `.icloud` placeholders immediately
///   and throws `NSCocoaErrorDomain 260` on missing directories.
/// - `delete()` rejects evicted `.icloud` placeholders and remote promises with
///   `ICloudItemNotFoundException` until materialized via `downloadFile()`.
/// - `uploadFile()` holds its progress stream open while unresolved conflicts
///   exist (matching Apple's `bird` daemon) until `markConflictResolved()`
///   completes or the progress subscription is cancelled.
final class FakeICloudPlatform extends ICloudStoragePlatform {
  final disk = <String, FakeICloudEntry>{};

  /// Remote document promises visible in `gather()` and downloadable via
  /// `startDownloadingUbiquitousItem`, but not yet materialized in `listContents`.
  final remotePromises = <String, List<int>>{};

  /// Stale Spotlight ghost paths absent from both disk and remote.
  final staleGatherOnly = <String>{};

  final downloadedPaths = <String>[];
  final deletedPaths = <String>[];
  final markedResolved = <(String, bool)>[];
  final _blockedUploads = <String, List<StreamController<ICloudTransferProgress>>>{};
  int canceledUploadStreams = 0;

  List<ICloudFile>? gatherSnapshot;
  bool keepStaleGatherConflict = false;
  bool staleGatherConflictFalse = false;
  bool holdUploadWhileConflicted = true;
  Object? markResolvedError;
  Object? deleteError;
  Future<void> Function()? onBeforeGather;
  void Function(String relativePath)? onAfterLocalWrite;

  void putDisk(
    String relativePath,
    List<int> bytes, {
    bool evicted = false,
    List<FakeICloudConflict>? conflicts,
    DateTime? modified,
  }) {
    disk[relativePath] = FakeICloudEntry(
      bytes,
      evicted: evicted,
      conflicts: conflicts,
      modified: modified,
    );
  }

  void freezeGatherSnapshot() {
    gatherSnapshot = _buildLiveGatherFiles();
  }

  List<ICloudFile> _buildLiveGatherFiles() => [
    for (final e in disk.entries)
      ICloudFile.fromMap({
        'relativePath': e.key,
        'isDirectory': false,
        'sizeInBytes': e.value.bytes.length,
        'creationDate': e.value.modified.millisecondsSinceEpoch / 1000,
        'contentChangeDate': e.value.modified.millisecondsSinceEpoch / 1000,
        'hasUnresolvedConflicts': staleGatherConflictFalse
            ? false
            : (e.value.conflicts.isNotEmpty || (keepStaleGatherConflict && e.key == 'srvbox_bak')),
        'downloadStatus': e.value.evicted ? 'notDownloaded' : 'current',
        'isDownloading': false,
        'isUploaded': true,
        'isUploading': false,
      }),
    for (final e in remotePromises.entries)
      ICloudFile.fromMap({
        'relativePath': e.key,
        'isDirectory': false,
        'sizeInBytes': e.value.length,
        'creationDate': 1700000000.0,
        'contentChangeDate': 1700000000.0,
        'hasUnresolvedConflicts': false,
        'downloadStatus': 'notDownloaded',
        'isDownloading': false,
        'isUploaded': true,
        'isUploading': false,
      }),
    for (final path in staleGatherOnly)
      ICloudFile.fromMap({
        'relativePath': path,
        'isDirectory': false,
        'sizeInBytes': 10,
        'creationDate': 1700000000.0,
        'contentChangeDate': 1700000000.0,
        'hasUnresolvedConflicts': false,
        'downloadStatus': 'current',
        'isDownloading': false,
        'isUploaded': true,
        'isUploading': false,
      }),
  ];

  @override
  Future<GatherResult> gather({
    required String containerId,
    StreamHandler<GatherResult>? onUpdate,
  }) async {
    await onBeforeGather?.call();
    return GatherResult(files: gatherSnapshot ?? _buildLiveGatherFiles());
  }

  @override
  Future<List<ContainerItem>> listContents({
    required String containerId,
    String? relativePath,
  }) async {
    final prefix = relativePath == null || relativePath.isEmpty ? '' : '$relativePath/';
    if (prefix.isNotEmpty && !disk.keys.any((k) => k.startsWith(prefix))) {
      throw const ICloudOperationException(
        category: 'unknownNative',
        operation: 'listContents',
        retryable: false,
        message: 'Native Code Error',
        nativeDomain: 'NSCocoaErrorDomain',
        nativeCode: 260,
      );
    }
    final dirs = <String>{};
    final items = <ContainerItem>[];
    for (final e in disk.entries) {
      if (!e.key.startsWith(prefix)) continue;
      final rest = e.key.substring(prefix.length);
      final slash = rest.indexOf('/');
      if (slash != -1) {
        final dirPath = '$prefix${rest.substring(0, slash)}';
        if (dirs.add(dirPath)) {
          items.add(
            ContainerItem.fromMap({
              'relativePath': dirPath,
              'isDirectory': true,
              'downloadStatus': 'current',
              'isDownloading': false,
              'isUploaded': true,
              'isUploading': false,
              'hasUnresolvedConflicts': false,
            }),
          );
        }
        continue;
      }
      items.add(
        ContainerItem.fromMap({
          'relativePath': e.key,
          'isDirectory': false,
          'downloadStatus': e.value.evicted ? 'notDownloaded' : 'current',
          'isDownloading': false,
          'isUploaded': true,
          'isUploading': false,
          'hasUnresolvedConflicts': e.value.conflicts.isNotEmpty,
        }),
      );
    }
    return items;
  }

  @override
  Future<void> uploadFile({
    required String containerId,
    required String localPath,
    required String relativePath,
    StreamHandler<ICloudTransferProgress>? onProgress,
  }) async {
    final bytes = await File(localPath).readAsBytes();
    final existing = disk[relativePath];
    final nextModified = existing == null
        ? DateTime.utc(2026, 12, 31, 3, 55)
        : existing.modified.add(const Duration(seconds: 1));
    final entry = FakeICloudEntry(
      bytes,
      conflicts: existing?.conflicts,
      modified: nextModified,
    );
    disk[relativePath] = entry;
    onAfterLocalWrite?.call(relativePath);
    if (onProgress == null) return;
    if (holdUploadWhileConflicted && entry.conflicts.isNotEmpty) {
      late final StreamController<ICloudTransferProgress> ctrl;
      ctrl = StreamController<ICloudTransferProgress>(
        onCancel: () {
          if (!ctrl.isClosed) canceledUploadStreams++;
          _blockedUploads[relativePath]?.remove(ctrl);
        },
      );
      _blockedUploads.putIfAbsent(relativePath, () => []).add(ctrl);
      onProgress(ctrl.stream);
      return;
    }
    onProgress(const Stream.empty());
  }

  @override
  Future<void> downloadFile({
    required String containerId,
    required String relativePath,
    required String localPath,
    StreamHandler<ICloudTransferProgress>? onProgress,
  }) async {
    var entry = disk[relativePath];
    if (entry == null) {
      final promise = remotePromises.remove(relativePath);
      if (promise != null) {
        entry = FakeICloudEntry(promise);
        disk[relativePath] = entry;
      }
    }
    if (entry == null) {
      throw ICloudItemNotFoundException(
        operation: 'downloadFile',
        retryable: false,
        message: 'The file does not exist',
        relativePath: relativePath,
      );
    }
    entry.evicted = false;
    downloadedPaths.add(relativePath);
    await File(localPath).writeAsBytes(entry.bytes, flush: true);
    onProgress?.call(const Stream.empty());
  }

  @override
  Future<void> delete({
    required String containerId,
    required String relativePath,
  }) async {
    if (deleteError case final err?) throw err;
    final norm = relativePath.endsWith('/')
        ? relativePath.substring(0, relativePath.length - 1)
        : relativePath;
    final dirKeys = [for (final k in disk.keys) if (k.startsWith('$norm/')) k];
    if (dirKeys.isNotEmpty) {
      for (final k in dirKeys) {
        disk.remove(k);
      }
      deletedPaths.add('$norm/');
      return;
    }
    final entry = disk[norm];
    if (entry == null || entry.evicted) {
      throw ICloudItemNotFoundException(
        operation: 'delete',
        retryable: false,
        message: 'The file does not exist',
        relativePath: relativePath,
      );
    }
    disk.remove(norm);
    deletedPaths.add(norm);
  }

  @override
  Future<List<ICloudVersion>> enumerateUnresolvedConflictVersions({
    required String containerId,
    required String relativePath,
  }) async {
    final entry = disk[relativePath];
    if (entry == null) return const [];
    return [
      for (final c in entry.conflicts)
        ICloudVersion(identifier: c.id, modificationDate: c.modified),
    ];
  }

  @override
  Future<void> copyConflictVersion({
    required String containerId,
    required String relativePath,
    required String versionIdentifier,
    required String destinationPath,
  }) async {
    final entry = disk[relativePath];
    final conflict = entry?.conflicts.where((c) => c.id == versionIdentifier).firstOrNull;
    if (conflict == null) {
      throw const ICloudConflictException(
        operation: 'copyConflictVersion',
        retryable: false,
        message: 'No matching conflict version',
      );
    }
    await File(destinationPath).writeAsBytes(conflict.bytes, flush: true);
  }

  @override
  Future<void> markConflictResolved({
    required String containerId,
    required String relativePath,
    bool removeOtherVersions = false,
  }) async {
    if (markResolvedError case final err?) throw err;
    markedResolved.add((relativePath, removeOtherVersions));
    final entry = disk[relativePath];
    if (entry != null && removeOtherVersions) {
      entry.conflicts.clear();
    }
    // Unblock Apple `bird` upload progress streams waiting for resolution.
    final waiting = _blockedUploads.remove(relativePath);
    if (waiting != null) {
      for (final ctrl in waiting) {
        if (!ctrl.isClosed) await ctrl.close();
      }
    }
  }
}
