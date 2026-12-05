/// The check that lets a sync do nothing.
///
/// A sync runs on every launch and most launches changed nothing, so the cost
/// that matters is the one paid when there is no work: it used to be a full
/// download, decrypt, merge, re-encrypt and full upload, and it is now one
/// request. What has to hold is the other direction — every way of *not* being
/// sure has to fall through to the full cycle, because a needless sync costs a
/// round trip and a skipped one costs the user an edit.
library;

import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';

/// Answers whatever the test tells it to, and counts what it was asked.
final class _FakeRemote extends RemoteStorage<String> {
  _FakeRemote({this.identity = 'one'});

  /// Which configuration of this backend it is, as a real one answers with
  /// its URL, gist id or container.
  @override
  String identity;

  var configGen = 0;

  @override
  Object get configToken => (configGen, identity);

  void Function()? onExists;

  String? tag;
  var versionTagCalls = 0;
  var existsCalls = 0;

  /// Syncs asking for the version at once, and the most there were.
  var _asking = 0;
  var mostAsking = 0;
  var uploadCalls = 0;

  /// Whether there is a backup there to download and merge.
  var hasFile = false;

  /// Moved by [upload], so a cycle that really uploaded is distinguishable
  /// from one that returned without doing anything.
  /// Set by a test that models the same file behind a second configuration.
  var _uploads = 0;

  /// Optional gate to pause [versionTag] so tests can verify listener joins
  /// wait for the active drain to finish.
  Completer<void>? blockVersionTag;

  @override
  Future<String?> versionTag(String relativePath) async {
    versionTagCalls++;
    _asking++;
    if (_asking > mostAsking) mostAsking = _asking;
    if (blockVersionTag case final gate?) {
      await gate.future;
    } else {
      await Future<void>.delayed(Duration.zero);
    }
    _asking--;
    final base = tag;
    return base == null ? null : '$base/$_uploads';
  }

  /// Reached only when the skip did not happen, which is what the tests below
  /// actually assert on: everything past this point is the full cycle.
  @override
  Future<bool> exists(String relativePath) async {
    existsCalls++;
    onExists?.call();
    return hasFile;
  }

  @override
  Future<void> upload({required String relativePath, String? localPath}) async {
    uploadCalls++;
    _uploads++;
  }

  @override
  Future<void> download({
    required String relativePath,
    String? localPath,
  }) async {}

  @override
  Future<void> delete(String relativePath) async {}

  @override
  Future<List<String>> list() async => const [];
}

/// Writes conditionally: refuses the first [conflicts] uploads as beaten by
/// another device, and answers the version each upload made.
final class _CasRemote extends _FakeRemote implements ConditionalStorage {
  var conflicts = 0;
  String? _written;

  /// Called on each refused upload, before it throws.
  void Function()? onConflict;

  @override
  Future<void> upload({required String relativePath, String? localPath}) async {
    uploadCalls++;
    if (conflicts > 0) {
      conflicts--;
      onConflict?.call();
      throw RemoteChangedException(relativePath);
    }
    _uploads++;
    _written = 'written-$_uploads';
  }

  @override
  String? writtenTag(String relativePath) => _written;
}

final class _NoopMergeable implements Mergeable {
  _NoopMergeable([this.onMerge]);

  final void Function()? onMerge;

  @override
  Future<void> merge({bool force = false}) async => onMerge?.call();
}

final class _FakeSyncer extends SyncIface<_NoopMergeable, String> {
  _FakeSyncer(this.remote);

  final _FakeRemote remote;

  String? localTag = 'local-1';
  (String, String, int)? checkpoint;
  var saveToFileCalls = 0;

  /// Makes [backup] decline by returning, the way `BakSyncer`'s override does
  /// when the remote turned out to be newer than this build can read.
  var refuseUpload = false;

  @override
  Future<void> backup([RemoteStorage<String>? rs]) async {
    if (refuseUpload) return;
    return super.backup(rs);
  }

  @override
  RemoteStorage<String> get remoteStorage => remote;

  @override
  String? get localVersionTag => localTag;

  @override
  (String, String, int)? get syncCheckpoint => checkpoint;

  @override
  void saveSyncCheckpoint(String remote, String local, int atMs) {
    checkpoint = (remote, local, atMs);
  }

  /// What [lacks] answers.
  var short = false;

  @override
  bool lacks(_NoopMergeable downloaded) => short;

  /// Run by the merge: an edit made while it runs.
  void Function()? onMerge;

  @override
  _NoopMergeable fromFile(String path) => _NoopMergeable(onMerge);

  @override
  void saveToFile() => saveToFileCalls++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late _FakeRemote remote;
  late _FakeSyncer syncer;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('fl-sync-skip-');
    Paths.doc = tempDir.path;
    Paths.bakName = 'bak.json';
    Paths.bak = tempDir.path.joinPath('bak.json');
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() {
    remote = _FakeRemote();
    syncer = _FakeSyncer(remote);
  });

  // `throttleMilli: 0` runs the cycle now instead of behind the debounce.
  Future<void> runSync() => syncer.sync(throttleMilli: 0);

  test('a sync asked for by what the starting one tells its listeners joins it', () async {
    remote.tag = 'etag-1';
    final gate = Completer<void>();
    remote.blockVersionTag = gate;
    final joined = <Future<void>>[];
    var joinedDone = false;
    void listener() {
      if (joined.isEmpty) {
        final f = syncer.sync(throttleMilli: 0, rs: remote).then((_) => joinedDone = true);
        joined.add(f);
      }
    }
    syncer.lastFailure.value = 'before';
    syncer.lastFailure.addListener(listener);
    addTearDown(() => syncer.lastFailure.removeListener(listener));
    final first = syncer.sync(throttleMilli: 0, rs: remote);
    await pumpEventQueue();
    expect(joined, hasLength(1));
    expect(joinedDone, isFalse, reason: 'listener sync waits for active drain');
    gate.complete();
    await first;
    await Future.wait(joined);
    expect(joinedDone, isTrue);
    expect(remote.mostAsking, 1, reason: 'one drain at a time');
  });

  test('the first sync has no checkpoint and does the full cycle', () async {
    remote.tag = 'etag-1';
    await runSync();

    expect(remote.existsCalls, 1, reason: 'it got past the skip');
    expect(remote.uploadCalls, 1);
    expect(syncer.checkpoint, isNotNull);
  });

  test('a second sync with nothing changed does nothing', () async {
    remote.tag = 'etag-1';
    await runSync();
    final after = syncer.checkpoint;

    await runSync();

    expect(remote.existsCalls, 1, reason: 'the second one skipped');
    expect(remote.uploadCalls, 1);
    expect(syncer.checkpoint, after, reason: 'and left the checkpoint alone');
  });

  test('another device\'s write is merged, not written back', () async {
    remote.tag = 'etag-1';
    await runSync();
    expect(remote.uploadCalls, 1);

    // What a device hears when another one writes.
    remote
      ..tag = 'etag-2'
      ..hasFile = true;
    await runSync();
    expect(remote.existsCalls, 2, reason: 'merged');
    expect(remote.uploadCalls, 1, reason: 'or two listening devices answer each other forever');
    expect(syncer.checkpoint?.$1, endsWith(':etag-2/1'), reason: 'the version it read');

    await runSync();
    expect(remote.existsCalls, 2, reason: 'the next one skips');

    // An edit here still goes up.
    syncer.localTag = 'local-2';
    await runSync();
    expect(remote.uploadCalls, 2);
  });

  test('a remote written over with less is written back', () async {
    remote.tag = 'etag-1';
    await runSync();
    remote
      ..tag = 'etag-2'
      ..hasFile = true;
    syncer.short = true;
    await runSync();
    expect(remote.uploadCalls, 2);
  });

  test('an edit during the merge is not taken for uploaded', () async {
    remote.tag = 'etag-1';
    await runSync();
    remote
      ..tag = 'etag-2'
      ..hasFile = true;
    syncer.onMerge = () => syncer.localTag = 'local-2';
    await runSync();
    expect(remote.uploadCalls, 1);
    expect(syncer.checkpoint?.$2, 'local-1', reason: 'as read before the merge');

    syncer.onMerge = null;
    await runSync();
    expect(remote.uploadCalls, 2, reason: 'the edit goes up');
  });

  test('without a checkpoint for this backend, a merge is written back', () async {
    remote
      ..tag = 'etag-1'
      ..hasFile = true;
    await runSync();
    expect(remote.uploadCalls, 1);
  });

  test('a local edit ends the skip', () async {
    remote.tag = 'etag-1';
    await runSync();

    syncer.localTag = 'local-2';
    await runSync();

    expect(remote.existsCalls, 2);
    expect(remote.uploadCalls, 2);
  });

  test('a remote change ends the skip', () async {
    remote.tag = 'etag-1';
    await runSync();

    remote.tag = 'etag-2';
    await runSync();

    expect(remote.existsCalls, 2);
    expect(remote.uploadCalls, 2);
  });

  /// Every way of not being sure takes the same branch. A backend with no
  /// answer is the common one — `versionTag` defaults to null on the base
  /// class, so anything that has not implemented it lands here.
  test('a backend that cannot answer never skips', () async {
    remote.tag = null;
    await runSync();
    await runSync();
    await runSync();

    expect(remote.existsCalls, 3);
    expect(remote.uploadCalls, 3);
  });

  test('a device that has never edited anything never skips', () async {
    remote.tag = 'etag-1';
    syncer.localTag = null;
    await runSync();
    await runSync();

    expect(remote.existsCalls, 2);
    // Nothing to record either: a checkpoint with no local half could never
    // match, and writing one would only make the next read look meaningful.
    expect(syncer.checkpoint, isNull);
  });

  /// The tag carries the backend's identity, so moving a user from one remote
  /// to another cannot match a checkpoint describing a file on the old one.
  test('the checkpoint names the backend it came from', () async {
    remote.tag = 'etag-1';
    await runSync();

    expect(syncer.checkpoint?.$1, contains('_FakeRemote'));
    expect(syncer.checkpoint?.$1, contains('etag-1'));
    expect(syncer.checkpoint?.$2, 'local-1');
  });

  /// The runtime type alone is not enough: two WebDAV servers, or two gists,
  /// are the same class. Without the configuration in the key, switching
  /// between them compares a checkpoint from one against a tag from the other
  /// -- and equal tags skip the first sync against the new remote, which is
  /// the one with everything to do.
  group('two configurations of the same backend', () {
    test('do not share a checkpoint even when their tags match', () async {
      remote.tag = 'etag-1';
      await runSync();
      expect(remote.uploadCalls, 1);

      // The same class, the same tag, a different server. `_uploads` is part
      // of the fake's tag, so carrying it over is what makes the two answer
      // the same string.
      final other = _FakeRemote(identity: 'two')
        ..tag = 'etag-1'
        .._uploads = remote._uploads;
      final moved = _FakeSyncer(other)
        ..checkpoint = syncer.checkpoint
        ..localTag = syncer.localTag;

      await moved.sync(throttleMilli: 0);

      expect(other.existsCalls, 1, reason: 'it did not skip');
      expect(other.uploadCalls, 1);
    });

    test('the same configuration still skips', () async {
      remote.tag = 'etag-1';
      await runSync();

      final same = _FakeRemote(identity: 'one')
        ..tag = 'etag-1'
        .._uploads = remote._uploads;
      final again = _FakeSyncer(same)
        ..checkpoint = syncer.checkpoint
        ..localTag = syncer.localTag;

      await again.sync(throttleMilli: 0);

      expect(same.existsCalls, 0, reason: 'it skipped');
      expect(same.uploadCalls, 0);
    });

    test('the identity is hashed, not written out', () async {
      remote.identity = 'https://dav.example.com/private/';
      remote.tag = 'etag-1';
      await runSync();

      expect(syncer.checkpoint?.$1, isNot(contains('dav.example.com')));
    });
  });

  /// The remote tag read after an upload is not provably the upload's -- see
  /// `syncCheckpointTtl`. Nothing here can close that window, so the
  /// checkpoint ages out and a divergence heals on its own.
  group('a checkpoint that has aged out', () {
    test('is not believed', () async {
      remote.tag = 'etag-1';
      await runSync();

      final stale = syncer.checkpoint!;
      syncer.checkpoint = (
        stale.$1,
        stale.$2,
        stale.$3 -
            syncer.syncCheckpointTtl.inMilliseconds -
            const Duration(minutes: 1).inMilliseconds,
      );

      await runSync();
      expect(remote.existsCalls, 2, reason: 'it did not skip');
    });

    test('one recorded in the future is not believed either', () async {
      remote.tag = 'etag-1';
      await runSync();

      final ahead = syncer.checkpoint!;
      syncer.checkpoint = (
        ahead.$1,
        ahead.$2,
        ahead.$3 + const Duration(days: 1).inMilliseconds,
      );

      await runSync();
      expect(remote.existsCalls, 2, reason: 'a clock that moved backwards');
    });

    test('one inside the window still skips', () async {
      remote.tag = 'etag-1';
      await runSync();

      final fresh = syncer.checkpoint!;
      syncer.checkpoint = (
        fresh.$1,
        fresh.$2,
        fresh.$3 - const Duration(hours: 1).inMilliseconds,
      );

      await runSync();
      expect(remote.existsCalls, 1, reason: 'it skipped');
    });
  });

  /// `backup` is overridable and an override may decline by *returning*
  /// rather than throwing -- ServerBox's refuses when the remote turned out to
  /// be newer than it can read. Recording that as a completed cycle would
  /// describe a file this device never wrote, and every later launch would
  /// match it and skip: the sync stops for good, and says nothing.
  group('an upload that did not happen', () {
    test('is not recorded as a completed cycle', () async {
      remote.tag = 'etag-1';
      syncer.refuseUpload = true;

      await runSync();

      expect(remote.uploadCalls, 0);
      expect(syncer.checkpoint, isNull);
    });

    test('leaves the next launch to try again', () async {
      remote.tag = 'etag-1';
      syncer.refuseUpload = true;
      await runSync();
      await runSync();
      expect(remote.existsCalls, 2, reason: 'neither one skipped');

      // And once the refusal is over, the cycle completes and records.
      syncer.refuseUpload = false;
      await runSync();
      expect(remote.uploadCalls, 1);
      expect(syncer.checkpoint, isNotNull);
      await runSync();
      expect(remote.uploadCalls, 1, reason: 'now it skips');
    });

    /// The guard is "the remote moved", so a checkpoint recorded before a
    /// refusal must not be widened into one that covers it.
    test('does not overwrite the checkpoint of the one before it', () async {
      remote.tag = 'etag-1';
      await runSync();
      final good = syncer.checkpoint;

      syncer.localTag = 'local-2';
      syncer.refuseUpload = true;
      await runSync();

      expect(syncer.checkpoint, good);
    });
  });

  /// A backend whose writes are conditional says which version its upload
  /// made, so the checkpoint names exactly what this device wrote.
  group('a conditional backend', () {
    late _CasRemote cas;

    setUp(() {
      cas = _CasRemote()..tag = 'etag-1';
      syncer = _FakeSyncer(cas);
    });

    test('records the version its upload made, without reading it back', () async {
      await runSync();

      expect(cas.uploadCalls, 1);
      expect(cas.versionTagCalls, 1, reason: 'only the check before');
      expect(syncer.checkpoint?.$1, endsWith(':written-1'));
    });

    test('starts over when another device wrote meanwhile', () async {
      cas.conflicts = 2;
      await runSync();

      expect(cas.existsCalls, 3, reason: 'read again each time');
      expect(cas.uploadCalls, 3);
      expect(syncer.checkpoint?.$1, endsWith(':written-1'));
    });

    test('gives up after three, recording nothing', () async {
      cas.conflicts = 3;
      await expectLater(runSync(), throwsA(isA<RemoteChangedException>()));

      expect(cas.uploadCalls, 3);
      expect(syncer.checkpoint, isNull);
    });

    /// A retry has no tag from before: the remote read again after it would
    /// have moved, by another device's write this one never merged.
    test('records nothing when a retry declined to upload', () async {
      cas.conflicts = 1;
      cas.onConflict = () {
        syncer.refuseUpload = true;
        cas.tag = 'etag-2';
      };
      await runSync();

      expect(cas.uploadCalls, 1);
      expect(syncer.checkpoint, isNull);
    });

    test('records nothing when the upload was declined', () async {
      await runSync();
      final good = syncer.checkpoint;

      syncer.localTag = 'local-2';
      syncer.refuseUpload = true;
      await runSync();

      expect(syncer.checkpoint, good);
    });
  });

  test('aborts cycle on A -> B -> A reconfiguration during exists check', () async {
    remote.tag = 'etag-1';
    remote.onExists = () {
      // Simulate reconfiguring away to another endpoint and back to the same identity.
      remote.identity = 'two';
      remote.configGen++;
      remote.identity = 'one';
      remote.configGen++;
    };
    await runSync();

    expect(remote.existsCalls, 1);
    expect(remote.uploadCalls, 0);
    expect(syncer.checkpoint, isNull);
  });
}
