import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:icloud_storage_plus/icloud_storage.dart';
import 'package:icloud_storage_plus/icloud_storage_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_icloud_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late ICloudStoragePlatform originalPlatform;
  late FakeICloudPlatform fake;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('fl-icloud-sync-test-');
    Paths.doc = tempDir.path;
    Paths.bakName = 'srvbox_bak';
    Paths.bak = '${tempDir.path}${Platform.pathSeparator}srvbox_bak';
  });

  tearDownAll(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  setUp(() async {
    final bak = File(Paths.bak);
    if (await bak.exists()) await bak.delete();
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    FlutterSecureStorage.setMockInitialValues({
      SecureStoreProps.bakPwd.key: 'test-password',
    });
    SecureProp.resetRateLimits();
    originalPlatform = ICloudStoragePlatform.instance;
    fake = FakeICloudPlatform();
    ICloudStoragePlatform.instance = fake;
  });

  tearDown(() async {
    ICloudStoragePlatform.instance = originalPlatform;
    SyncKeyring.resetForTest();
  });

  test('ICloud.isNotFound recognizes itemNotFound and Darwin missing-path errors', () {
    expect(
      ICloud.isNotFound(
        const ICloudItemNotFoundException(
          operation: 'downloadFile',
          retryable: false,
          message: 'The file does not exist',
        ),
      ),
      isTrue,
    );
    expect(
      ICloud.isNotFound(
        const ICloudOperationException(
          category: 'unknownNative',
          operation: 'listContents',
          retryable: false,
          message: 'Native Code Error',
          nativeDomain: 'NSCocoaErrorDomain',
          nativeCode: 260,
        ),
      ),
      isTrue,
    );
    expect(
      ICloud.isNotFound(
        const ICloudOperationException(
          category: 'unknownNative',
          operation: 'listContents',
          retryable: false,
          message: 'Native Code Error',
          nativeDomain: 'NSPOSIXErrorDomain',
          nativeCode: 2,
        ),
      ),
      isTrue,
    );
    expect(
      ICloud.isNotFound(
        const ICloudContainerAccessException(
          operation: 'listContents',
          retryable: false,
          message: 'Signed out',
        ),
      ),
      isFalse,
    );
  });

  test('SERVERBOX-28L: ICloudSyncFiles.read returns null on itemNotFound even when gather is stale', () async {
    const id = 'iCloud.test.stale.read';
    final icloud = ICloud(containerId: id);
    final files = ICloudSyncFiles(icloud, 'srvbox_sync');

    fake.staleGatherOnly.add('srvbox_sync/identity.age');

    expect(await files.read('identity.age'), isNull);
  });

  test('listContents treats missing sync folder (NSCocoaErrorDomain 260) as empty', () async {
    final icloud = ICloud(containerId: 'iCloud.test.missing.dir');
    expect(await icloud.listContents(relativePath: 'srvbox_sync'), isEmpty);
  });

  test('reset + immediate exists/canCreate survive stale Spotlight gather and delete identity.age last', () async {
    const cid = 'iCloud.test.reset.stale';
    final icloud = ICloud(containerId: cid);
    final files = ICloudSyncFiles(icloud, 'srvbox_sync/');
    final keyFile = FilesKeyFile(files, 'icloud:$cid');

    fake.putDisk('srvbox_bak', utf8.encode('old-bak'));
    fake.putDisk('srvbox_sync/identity.age', utf8.encode('old-key'));
    fake.putDisk('srvbox_sync/seg-0123456789abcdef-1.age', utf8.encode('seg1'), evicted: true);
    fake.putDisk('srvbox_sync/snap-0123456789abcdef.age', utf8.encode('snap1'));
    fake.putDisk('srvbox_sync/snap-0123456789abcdef 2 2.age', utf8.encode('dup2'));
    fake.freezeGatherSnapshot();

    expect(await keyFile.canCreate(), isFalse);

    await icloud.delete('srvbox_bak');
    await files.clearFolder();

    // identity.age must be deleted after all other sync files.
    final syncDeletes = fake.deletedPaths.where((p) => p.startsWith('srvbox_sync/')).toList();
    expect(
      syncDeletes,
      containsAll([
        'srvbox_sync/seg-0123456789abcdef-1.age',
        'srvbox_sync/snap-0123456789abcdef.age',
        'srvbox_sync/snap-0123456789abcdef 2 2.age',
        'srvbox_sync/identity.age',
      ]),
    );
    expect(syncDeletes.last, 'srvbox_sync/identity.age');

    // Immediately consistent checks ignore frozen stale gather entries.
    expect(await icloud.exists('srvbox_bak'), isFalse);
    expect(await files.list(''), isEmpty);
    expect(await keyFile.canCreate(), isTrue);

    // Uploading a new backup is visible via exists() even before gather updates.
    final localBak = File(Paths.bak);
    await localBak.writeAsBytes(utf8.encode('fresh-bak'));
    await icloud.upload(relativePath: 'srvbox_bak', localPath: localBak.path);
    expect(await icloud.exists('srvbox_bak'), isTrue);

    // Writing a new identity under srvbox_sync is visible via list() too.
    await files.write('identity.age', Uint8List.fromList(utf8.encode('new-key')));
    final listed = await files.list('');
    expect(listed.map((e) => e.name), contains('identity.age'));
    expect(listed.map((e) => e.name), isNot(contains('seg-0123456789abcdef-1.age')));
  });

  test('canCreate ignores cloud conflict duplicates that SegmentSync does not recognize', () async {
    const cid = 'iCloud.test.conflict.dup';
    final icloud = ICloud(containerId: cid);
    final files = ICloudSyncFiles(icloud, 'srvbox_sync');
    final keyFile = FilesKeyFile(files, 'icloud:$cid');

    fake.putDisk('srvbox_sync/snap-0123456789abcdef 2.age', utf8.encode('dup'));
    expect(await keyFile.canCreate(), isTrue);

    fake.putDisk('srvbox_sync/seg-0123456789abcdef-1.age', utf8.encode('seg'));
    expect(await keyFile.canCreate(), isFalse);
  });

  test('ICloud.delete materializes and removes evicted .icloud placeholders and remote document promises', () async {
    const cid = 'iCloud.test.evicted.delete';
    final icloud = ICloud(containerId: cid);

    fake.putDisk('srvbox_bak', utf8.encode('evicted-bak'), evicted: true);
    fake.remotePromises['srvbox_sync/seg-0123456789abcdef-1.age'] = utf8.encode('promise');

    await icloud.delete('srvbox_bak');
    expect(fake.disk.containsKey('srvbox_bak'), isFalse);
    expect(fake.downloadedPaths, contains('srvbox_bak'));

    await icloud.delete('srvbox_sync/seg-0123456789abcdef-1.age');
    expect(fake.remotePromises, isEmpty);
    expect(fake.disk.containsKey('srvbox_sync/seg-0123456789abcdef-1.age'), isFalse);
    expect(fake.downloadedPaths, contains('srvbox_sync/seg-0123456789abcdef-1.age'));
  });

  test('concurrent delete during in-flight list() is not erased by older gather snapshot', () async {
    const cid = 'iCloud.test.concurrent.delete';
    final icloud = ICloud(containerId: cid);

    // Freeze gather WITHOUT 'other_bak' so we also verify that the older gather
    // snapshot's `!seen.contains(path)` sweep does not erase a concurrent delete.
    fake.putDisk('srvbox_bak', utf8.encode('bak'));
    fake.freezeGatherSnapshot();
    fake.putDisk('other_bak', utf8.encode('other'));

    final enteredGather = Completer<void>();
    final releaseGather = Completer<void>();
    fake.onBeforeGather = () async {
      if (!enteredGather.isCompleted) enteredGather.complete();
      await releaseGather.future;
    };

    final listFuture = icloud.list();
    await enteredGather.future;

    // Deletes happen AFTER list() started, while gather() is still in flight.
    await icloud.delete('srvbox_bak');
    await icloud.delete('other_bak');
    fake.onBeforeGather = null;
    releaseGather.complete();
    await listFuture;

    // Even if Spotlight later surfaces a stale ghost for 'other_bak', the
    // suppression recorded during the in-flight list() must still hold.
    fake.staleGatherOnly.add('other_bak');
    fake.gatherSnapshot = null;
    expect(await icloud.list(), isEmpty);
    expect(await icloud.exists('srvbox_bak'), isFalse);
    expect(await icloud.exists('other_bak'), isFalse);
  });

  test('versionTag returns null when disk has conflicts even if Spotlight reports false', () async {
    const cid = 'iCloud.test.stale.false.conflict';
    final icloud = ICloud(containerId: cid);

    fake.putDisk(
      'srvbox_bak',
      utf8.encode('live'),
      conflicts: [
        FakeICloudConflict('v1', DateTime.utc(2026, 12, 31, 3, 40), utf8.encode('losing')),
      ],
    );
    fake.staleGatherConflictFalse = true;

    expect(await icloud.hasUnresolvedConflicts('srvbox_bak'), isTrue);
    expect(await icloud.versionTag('srvbox_bak'), isNull);
  });

  test('SyncIface resolves iCloud conflicts without bird upload deadlock even when checkpoint matched', () async {
    const cid = 'iCloud.test.conflict.merge';
    final icloud = ICloud(containerId: cid);

    fake.putDisk('srvbox_bak', utf8.encode('initial'));

    final sync = _RecordingICloudSync(
      icloud,
      localTag: 'local-v1',
      lacksRemote: false,
    );
    // First conflict-free sync establishes a genuine `_remoteKey`-matched
    // checkpoint so `uploaded == true` and `!short` on the next cycle.
    await sync.sync(throttleMilli: 0);
    expect(sync.saveCheckpointCalls, 1);
    final seededCheckpoint = sync.savedCheckpoint;
    expect(seededCheckpoint, isNotNull);

    // Without conflicts, a follow-up sync is skipped via the checkpoint.
    await sync.sync(throttleMilli: 0);
    expect(sync.saveCount, 1);

    // Now inject unresolved conflict versions (keeping localTag unchanged and
    // simulating stale Spotlight conflict flag after resolution).
    sync.mergedPayloads.clear();
    fake.putDisk(
      'srvbox_bak',
      utf8.encode('live-v0'),
      modified: fake.disk['srvbox_bak']!.modified,
      conflicts: [
        FakeICloudConflict('v-newer', DateTime.utc(2026, 12, 31, 3, 45), utf8.encode('conflict-newer')),
        FakeICloudConflict('v-older', DateTime.utc(2026, 12, 31, 3, 40), utf8.encode('conflict-older')),
      ],
    );
    fake.keepStaleGatherConflict = true;

    await sync.sync(throttleMilli: 0);

    expect(sync.mergedPayloads, ['conflict-older', 'conflict-newer', 'live-v0']);
    expect(sync.lastReadPayload, 'live-v0');
    expect(sync.saveCount, 2);
    expect(fake.markedResolved, [('srvbox_bak', true)]);
    expect(await icloud.hasUnresolvedConflicts('srvbox_bak'), isFalse);
    expect(sync.saveCheckpointCalls, 2);
    expect(sync.savedCheckpoint, isNotNull);
    expect(sync.savedCheckpoint, isNot(seededCheckpoint));
    expect(await icloud.versionTag('srvbox_bak'), isNotNull);
  });

  test('new conflict arriving during merge/write is preserved and merged on retry instead of deleted', () async {
    const cid = 'iCloud.test.conflict.race';
    final icloud = ICloud(containerId: cid);

    fake.putDisk(
      'srvbox_bak',
      utf8.encode('live-v0'),
      conflicts: [
        FakeICloudConflict('v1', DateTime.utc(2026, 12, 31, 3, 40), utf8.encode('conflict-1')),
      ],
    );

    // Inject a brand-new conflict version v2 right after the first local write,
    // before onLocalWritten runs markConflictResolved.
    var injected = false;
    fake.onAfterLocalWrite = (path) {
      if (!injected && path == 'srvbox_bak') {
        injected = true;
        fake.disk[path]!.conflicts.add(
          FakeICloudConflict('v2-late', DateTime.utc(2026, 12, 31, 3, 49), utf8.encode('conflict-late')),
        );
      }
    };

    final sync = _RecordingICloudSync(icloud, localTag: 'local-v1');
    await sync.sync(throttleMilli: 0);

    // Attempt 1 cancelled the blocked upload without deleting v2-late;
    // attempt 2 merged v2-late and resolved everything cleanly.
    expect(fake.canceledUploadStreams, 1);
    expect(sync.mergedPayloads, containsAll(['conflict-1', 'conflict-late', 'live-v0']));
    expect(sync.saveCount, 2);
    expect(fake.markedResolved, [('srvbox_bak', true)]);
    expect(await icloud.hasUnresolvedConflicts('srvbox_bak'), isFalse);
  });

  test('SyncIface does not mark conflicts resolved or save checkpoint on failure or declined upload', () async {
    const cid = 'iCloud.test.conflict.guard';
    final icloud = ICloud(containerId: cid);

    fake.putDisk(
      'srvbox_bak',
      utf8.encode('live-v0'),
      conflicts: [
        FakeICloudConflict('v-bad', DateTime.utc(2026, 12, 31, 3, 40), utf8.encode('corrupt')),
      ],
    );

    // Case 1: parsing conflict version fails -> no upload, no markConflictResolved.
    final failReadSync = _RecordingICloudSync(icloud, failPayload: 'corrupt', localTag: 'l1');
    await failReadSync.sync(throttleMilli: 0);
    expect(failReadSync.saveCount, 0);
    expect(failReadSync.lastFailure.value, isA<FormatException>());
    expect(fake.markedResolved, isEmpty);
    expect(failReadSync.savedCheckpoint, isNull);
    expect(await icloud.hasUnresolvedConflicts('srvbox_bak'), isTrue);

    // Case 2: backup() declines to upload -> no markConflictResolved, no checkpoint.
    final declineUploadSync = _RecordingICloudSync(icloud, declineUpload: true, localTag: 'l1');
    await declineUploadSync.sync(throttleMilli: 0);
    expect(declineUploadSync.mergedPayloads, ['corrupt', 'live-v0']);
    expect(fake.markedResolved, isEmpty);
    expect(declineUploadSync.savedCheckpoint, isNull);
    expect(await icloud.hasUnresolvedConflicts('srvbox_bak'), isTrue);

    // Case 3: markConflictResolved throws -> upload stream cancelled (no deadlock), no checkpoint.
    fake.markResolvedError = const ICloudConflictException(
      operation: 'markConflictResolved',
      retryable: true,
      message: 'busy',
    );
    final resolveFailSync = _RecordingICloudSync(icloud, localTag: 'l1');
    await resolveFailSync.sync(throttleMilli: 0);
    expect(resolveFailSync.saveCount, 1);
    expect(fake.canceledUploadStreams, 1);
    expect(resolveFailSync.savedCheckpoint, isNull);
    expect(await icloud.hasUnresolvedConflicts('srvbox_bak'), isTrue);
  });
}

final class _RecordingICloudSync extends SyncIface<_PayloadMergeable, ICloudFile> {
  _RecordingICloudSync(
    this._icloud, {
    this.failPayload,
    this.declineUpload = false,
    this.localTag,
    this.lacksRemote = true,
  });

  final ICloud _icloud;
  final String? failPayload;
  final bool declineUpload;
  final String? localTag;
  final bool lacksRemote;
  final mergedPayloads = <String>[];
  String? lastReadPayload;
  int saveCount = 0;
  int saveCheckpointCalls = 0;
  (String, String, int)? savedCheckpoint;

  @override
  String? get localVersionTag => localTag;

  @override
  (String, String, int)? get syncCheckpoint => savedCheckpoint;

  @override
  Future<void> saveSyncCheckpoint(String remote, String local, int atMs) async {
    saveCheckpointCalls++;
    savedCheckpoint = (remote, local, atMs);
  }

  @override
  bool lacks(_PayloadMergeable downloaded) => lacksRemote;

  @override
  Future<_PayloadMergeable> fromFile(String path) async {
    final text = await File(path).readAsString();
    if (text == failPayload) throw const FormatException('cannot read conflict');
    lastReadPayload = text;
    return _PayloadMergeable(text, mergedPayloads);
  }

  @override
  Future<RemoteStorage<ICloudFile>?> get remoteStorage async => _icloud;

  @override
  Future<void> saveToFile() async {
    saveCount++;
    await File(Paths.bak).writeAsString('merged:${mergedPayloads.join('+')}');
  }

  @override
  Future<void> backup([RemoteStorage<ICloudFile>? rs]) async {
    if (declineUpload) return;
    await super.backup(rs);
  }
}

final class _PayloadMergeable implements Mergeable {
  const _PayloadMergeable(this.payload, this.sink);

  final String payload;
  final List<String> sink;

  @override
  Future<void> merge({bool force = false}) async {
    sink.add(payload);
  }
}
