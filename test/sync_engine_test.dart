import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:icloud_storage_plus/icloud_storage.dart';
import 'package:icloud_storage_plus/icloud_storage_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

import 'fake_icloud_platform.dart';
import 'rust_lib.dart';

/// A folder in memory, as WebDAV keeps one.
final class _Folder implements SyncFiles {
  final files = <String, (Uint8List, DateTime)>{};

  @override
  Future<void> write(String name, Uint8List body) async {
    files[name] = (body, DateTime.now());
  }

  @override
  Future<Uint8List?> read(String name) async => files[name]?.$1;

  @override
  Future<List<({String name, DateTime? at})>> list(String prefix) async => [
    for (final MapEntry(key: name, value: (_, at)) in files.entries)
      if (name.startsWith(prefix)) (name: name, at: at),
  ];

  @override
  Future<void> delete(String name) async {
    files.remove(name);
  }
}

/// A folder out of reach.
final class _Unreachable extends _Folder {
  var reachable = true;

  @override
  Future<List<({String name, DateTime? at})>> list(String prefix) {
    if (!reachable) throw const SocketException('no route');
    return super.list(prefix);
  }
}

/// A log that takes no batch: always full.
final class _FullLog extends _Log {
  @override
  Future<({String log, int seq, bool compact})> append(String key, Uint8List body) => throw const SyncLogFull();
}

/// A server-ordered log in memory, as LK Cloud keeps one.
final class _Log extends _Folder implements SyncLogStore {
  final batches = <(int, String, Uint8List)>[];
  (int, Uint8List)? snap;

  @override
  Future<({String log, int seq, bool compact})> append(String key, Uint8List body) async {
    for (final (seq, k, _) in batches) {
      if (k == key) return (log: 'l', seq: seq, compact: false);
    }
    final seq = (batches.lastOrNull?.$1 ?? 0) + 1;
    batches.add((seq, key, body));
    return (log: 'l', seq: seq, compact: batches.length % 3 == 0);
  }

  @override
  Future<SyncLogPage> readLog(int after, String? log) async => SyncLogPage(
    log: 'l',
    batches: [for (final (seq, _, body) in batches) if (seq > after) (seq, body)],
    more: false,
  );

  @override
  Future<bool> putSnapshot(int seq, Uint8List body) async {
    if ((snap?.$1 ?? 0) >= seq) return false;
    snap = (seq, body);
    return true;
  }

  @override
  Future<({String log, int seq, Uint8List body})?> snapshot() async =>
      snap == null ? null : (log: 'l', seq: snap!.$1, body: snap!.$2);
}

/// The key file on a log: writes ordered.
final class _LogKeyFile implements SyncKeyFile {
  ({Uint8List body, String version})? file;
  var _v = 0;

  @override
  String get id => 'account';

  @override
  Future<({Uint8List body, String version})?> read() async => file;

  @override
  Future<String?> write(Uint8List body, {required String? ifVersion}) async {
    if (file?.version != ifVersion) return null;
    file = (body: body, version: 'v${++_v}');
    return file!.version;
  }

  @override
  Future<bool> canCreate() async => true;
}

/// This install as another device: a fresh database, another device id.
Future<SqliteStore> _freshDevice() async {
  await SqliteDb.close();
  SqliteDb.openInMemory();
  SyncTables.ensure();
  SyncRecorder.resetForTest();
  final store = SqliteStore('settings');
  SyncRecorder.install([store]);
  return store;
}

Future<SyncSegmentEngine> _engine(_Folder folder) async {
  final key = await SyncKeyring.ofFiles(FilesKeyFile(folder, 'folder'));
  final host = SyncHost(files: folder);
  await syncCall(() => SyncSegmentEngine.bind(store: 'folder', host: host.call));
  return SyncSegmentEngine(key: key, host: host.call);
}

void main() {
  setUpAll(loadFlRustForTest);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    FlutterSecureStorage.setMockInitialValues({'bakPwd': 'pw'});
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
  });

  tearDown(SqliteDb.close);

  test('what one device edits, another reads from the folder', () async {
    final folder = _Folder();
    var store = await _freshDevice();
    store.set('theme', 'dark');
    store.set('font', {'size': 14});
    await syncCall((await _engine(folder)).run);
    expect(folder.files.keys.where((n) => n.startsWith('seg-')), isNotEmpty);
    expect(folder.files.keys, contains('identity.age'));

    // Another device, the same password: its keychain brought the keys.
    store = await _freshDevice();
    expect(store.get<String>('theme'), isNull);
    await syncCall((await _engine(folder)).run);
    expect(store.get<String>('theme'), 'dark');
    expect(store.get<Map<String, dynamic>>('font'), {'size': 14});
    // Taken as the other device's: nothing of it waits to be sent back.
    expect(SyncRecorder.pending(''), isEmpty);
  });

  test('a delete reaches the other device, and a later edit there wins', () async {
    final folder = _Folder();
    var store = await _freshDevice();
    store.set('theme', 'dark');
    await syncCall((await _engine(folder)).run);
    store.remove('theme');
    await syncCall((await _engine(folder)).run);
    // A value no edit here stamped (an old backup's): the delete wins.
    store = await _freshDevice();
    store.set('theme', 'stale', updateLastUpdateTsOnSet: false);
    final engine = await _engine(folder);
    await syncCall(engine.run);
    expect(store.get<String>('theme'), isNull);
    // Edited here after it: this one stays.
    store.set('theme', 'light');
    await syncCall(engine.run);
    expect(store.get<String>('theme'), 'light');
  });

  test('another password syncs nothing, and says so', () async {
    final folder = _Folder();
    final store = await _freshDevice();
    store.set('theme', 'dark');
    await syncCall((await _engine(folder)).run);
    await _freshDevice();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    FlutterSecureStorage.setMockInitialValues({'bakPwd': 'other'});
    await expectLater(_engine(folder), throwsA(isA<SyncPasswordMismatch>()));
    expect(SyncKeyring.passwordMismatch.value, {'folder'});
  });

  test('a log Dart keeps carries the edits, and its snapshot covers them', () async {
    final log = _Log();
    final file = _LogKeyFile();
    Future<SyncLogEngine> engine() async {
      final key = await SyncKeyring.ofFiles(file);
      final host = SyncHost(log: log);
      await syncCall(() => SyncLogEngine.bind(account: 'account', host: host.call));
      return SyncLogEngine.onDart(key: key, host: host.call);
    }

    var store = await _freshDevice();
    final a = await engine();
    for (var i = 0; i < 4; i++) {
      store.set('k$i', i);
      await syncCall(a.run);
    }
    expect(log.batches, hasLength(4));
    expect(log.snap, isNotNull);
    store = await _freshDevice();
    await syncCall((await engine()).run);
    expect([for (var i = 0; i < 4; i++) store.get<int>('k$i')], [0, 1, 2, 3]);
  });

  test('a folder out of reach is the remote\'s failure', () async {
    final folder = _Unreachable();
    await _freshDevice();
    final engine = await _engine(folder);
    folder.reachable = false;
    await expectLater(syncCall(engine.run), throwsA(isA<SyncError>().having((e) => e.kind, 'kind', SyncEngineErrorKind.remote)));
  });

  test('a full log with no snapshot to make reaches the caller as such', () async {
    final log = _FullLog();
    final store = await _freshDevice();
    final key = await SyncKeyring.ofFiles(_LogKeyFile());
    final host = SyncHost(log: log);
    store.set('k', 1);
    // Nothing read yet: no snapshot can cover the log.
    await expectLater(
      syncCall(SyncLogEngine.onDart(key: key, host: host.call).run),
      throwsA(isA<SyncError>().having((e) => e.kind, 'kind', SyncEngineErrorKind.logFull)),
    );
  });

  test('a key seals and opens what the whole backup is', () async {
    final folder = _Folder();
    await _freshDevice();
    final key = await SyncKeyring.ofFiles(FilesKeyFile(folder, 'folder'));
    final sealed = await key.seal(plain: Uint8List.fromList([1, 2, 3]));
    expect(SyncKeyring.sealedToKey(sealed), isTrue);
    expect(await SyncKeyring.openAny(sealed), [1, 2, 3]);
  });

  group('SyncRecords sentinels', () {
    tearDown(() => SyncRecords.kinds.clear());

    test('unread and silent are distinct objects and encode distinctly in SyncHost', () async {
      await _freshDevice();
      expect(identical(SyncRecords.unread, SyncRecords.silent), isFalse);
      expect(SyncRecords.unread, isNot(SyncRecords.silent));

      SyncRecords.kinds['kind'] = SyncKind(
        read: (id) => switch (id) {
          'u' => SyncRecords.unread,
          's' => SyncRecords.silent,
          'g' => null,
          _ => {'id': id},
        },
        install: (_) {},
      );

      final reply = await SyncHost().call(
        'read',
        jsonEncode([
          ['kind', 'u'],
          ['kind', 's'],
          ['kind', 'g'],
          ['kind', 'v'],
        ]),
        null,
      );
      expect(reply.error, isNull);
      expect(jsonDecode(reply.json), [
        {'unread': true},
        {'silent': true},
        {'gone': true},
        {
          'v': {'id': 'v'},
        },
      ]);
    });

    test('silent record does not block log or segment key rotation, while unread names only the collection in error', () async {
      final log = _Log();
      final keyFile = _LogKeyFile();
      final store = await _freshDevice();
      var unread = false;
      SyncRecords.kinds['theme'] = SyncKind(
        read: (id) => unread ? SyncRecords.unread : SyncRecords.silent,
        install: (_) {},
      );
      SyncRecorder.record('theme', 'removed');
      store.set('k', 'ok');

      final key = await SyncKeyring.ofFiles(keyFile);
      final host = SyncHost(log: log);
      await syncCall(() => SyncLogEngine.bind(account: 'account', host: host.call));
      final engine = SyncLogEngine.onDart(key: key, host: host.call);

      // Silent record must not hold back subsequent records or prevent snapshot/rotate.
      await syncCall(() => engine.rotate(key: key));
      expect(log.snap, isNotNull);

      // Verify a genuinely unread record fails rotation naming the collection without leaking record id.
      unread = true;
      await expectLater(
        syncCall(() => engine.rotate(key: key)),
        throwsA(
          isA<SyncError>()
              .having((e) => e.kind, 'kind', SyncEngineErrorKind.host)
              .having((e) => e.detail, 'detail', contains('theme record could not be read'))
              .having((e) => e.detail, 'detail', isNot(contains('removed'))),
        ),
      );

      // Verify a second device syncing from the rotated log snapshot receives 'k'.
      unread = false;
      final peerStore = await _freshDevice();
      final peerKey = await SyncKeyring.ofFiles(keyFile);
      final peerHost = SyncHost(log: log);
      await syncCall(() => SyncLogEngine.bind(account: 'account', host: peerHost.call));
      await syncCall(SyncLogEngine.onDart(key: peerKey, host: peerHost.call).run);
      expect(peerStore.get<String>('k'), 'ok');

      // Same for SegmentSync.
      final folder = _Folder();
      final segStore = await _freshDevice();
      SyncRecorder.record('theme', 'removed');
      segStore.set('k', 'ok');
      final segKey = await SyncKeyring.ofFiles(FilesKeyFile(folder, 'folder'));
      final segHost = SyncHost(files: folder);
      await syncCall(() => SyncSegmentEngine.bind(store: 'folder', host: segHost.call));
      final segEngine = SyncSegmentEngine(key: segKey, host: segHost.call);
      await syncCall(() => segEngine.rotate(key: segKey));
      expect(folder.files.keys.where((n) => n.startsWith('snap-')), isNotEmpty);

      unread = true;
      await expectLater(
        syncCall(() => segEngine.rotate(key: segKey)),
        throwsA(
          isA<SyncError>()
              .having((e) => e.kind, 'kind', SyncEngineErrorKind.host)
              .having((e) => e.detail, 'detail', contains('theme record could not be read'))
              .having((e) => e.detail, 'detail', isNot(contains('removed'))),
        ),
      );

      unread = false;
      final segPeerStore = await _freshDevice();
      await syncCall((await _engine(folder)).run);
      expect(segPeerStore.get<String>('k'), 'ok');
    });
  });

  group('FileLogSync WebDAV binding', () {
    late HttpServer server;
    final requests = <({String method, String path, String? auth})>[];

    setUp(() async {
      requests.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        requests.add((
          method: request.method,
          path: request.uri.path,
          auth: request.headers.value(HttpHeaders.authorizationHeader),
        ));
        await request.drain<void>();
        request.response.statusCode = HttpStatus.created;
        await request.response.close();
      });
    });

    tearDown(() => server.close(force: true));

    Webdav makeWebdav({String path = '/dav/', String user = 'alice', String pwd = 'p1'}) => Webdav(
      client: WebdavClient.basicAuth(
        url: 'http://127.0.0.1:${server.port}$path',
        user: user,
        pwd: pwd,
      ),
    );

    String basicAuth(String user, String pwd) => 'Basic ${base64.encode(utf8.encode('$user:$pwd'))}';

    test('writes while active remote matches and follows credential updates', () async {
      RemoteStorage<Object?>? current = makeWebdav(pwd: 'p1');
      final sync = FileLogSync(
        remote: () => current,
        folder: 'srvbox_sync',
        on: () => true,
        webdavAccount: () => 'alice',
      );

      final files = sync.boundFilesForTest(current, requireActive: true)!;
      await files.write('seg-1.age', Uint8List.fromList([1, 2, 3]));
      expect(
        requests.where((r) => r.method == 'PUT' && r.path == '/dav/lpkt-apps/srvbox_sync/seg-1.age').single.auth,
        basicAuth('alice', 'p1'),
      );

      // Rotating password yields a new Webdav instance with the same store id and updated credentials.
      requests.clear();
      current = makeWebdav(pwd: 'p2');
      await files.write('seg-2.age', Uint8List.fromList([4, 5, 6]));
      expect(
        requests.where((r) => r.method == 'PUT' && r.path == '/dav/lpkt-apps/srvbox_sync/seg-2.age').single.auth,
        basicAuth('alice', 'p2'),
      );
    });

    test('aborts writes without hitting stale server when active remote is removed or disabled', () async {
      var active = true;
      RemoteStorage<Object?>? current = makeWebdav();
      final sync = FileLogSync(
        remote: () => current,
        folder: 'srvbox_sync',
        on: () => active,
        webdavAccount: () => 'alice',
      );

      final files = sync.boundFilesForTest(current, requireActive: true)!;
      // Warm _made with an initial write.
      await files.write('seg-1.age', Uint8List.fromList([1]));
      requests.clear();

      // Removing active remote (remote() == null) aborts writes instead of falling back.
      current = null;
      await expectLater(files.write('seg-2.age', Uint8List.fromList([2])), throwsStateError);
      expect(requests, isEmpty);

      // Clearing client (Webdav(client: null)) also aborts writes.
      current = Webdav(client: null);
      await expectLater(files.write('seg-3.age', Uint8List.fromList([3])), throwsStateError);
      expect(requests, isEmpty);

      // Switching active remote to iCloud also aborts WebDAV writes.
      current = ICloud(containerId: 'iCloud.test');
      await expectLater(files.write('seg-4.age', Uint8List.fromList([4])), throwsStateError);
      expect(requests, isEmpty);

      // Turning sync off (on() == false) while remote() still returns Webdav also aborts.
      current = makeWebdav();
      active = false;
      await expectLater(files.write('seg-5.age', Uint8List.fromList([5])), throwsStateError);
      expect(requests, isEmpty);
    });

    test('aborts writes when active remote switches to another endpoint or account', () async {
      RemoteStorage<Object?>? current = makeWebdav(path: '/dav/');
      var account = 'alice';
      final sync = FileLogSync(
        remote: () => current,
        folder: 'srvbox_sync',
        on: () => true,
        webdavAccount: () => account,
      );

      final files = sync.boundFilesForTest(current, requireActive: true)!;
      current = makeWebdav(path: '/other/');
      await expectLater(files.write('seg-1.age', Uint8List.fromList([1])), throwsStateError);
      expect(requests, isEmpty);

      current = makeWebdav(path: '/dav/');
      account = 'bob';
      await expectLater(files.write('seg-2.age', Uint8List.fromList([2])), throwsStateError);
      expect(requests, isEmpty);
    });

    test('non-active binding (pre-enable keyOf) still writes when sync is off', () async {
      final candidate = makeWebdav();
      final sync = FileLogSync(
        remote: () => null,
        folder: 'srvbox_sync',
        on: () => false,
        webdavAccount: () => 'alice',
      );

      final files = sync.boundFilesForTest(candidate, requireActive: false)!;
      await files.write('identity.age', Uint8List.fromList([9]));
      expect(
        requests.any((r) => r.method == 'PUT' && r.path == '/dav/lpkt-apps/srvbox_sync/identity.age'),
        isTrue,
      );
    });

    test('resetRemote on WebDAV deletes conflict duplicates before identity.age', () async {
      final deleted = <String>[];
      final davServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => davServer.close(force: true));
      davServer.listen((request) async {
        await request.drain<void>();
        if (request.method == 'PROPFIND') {
          request.response.statusCode = HttpStatus.multiStatus;
          request.response.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
          request.response.write('''<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/identity.age</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/identity%202.age</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/snap-0123456789abcdef.age</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/snap-0123456789abcdef%202.age</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/unrelated.txt</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
</d:multistatus>''');
          await request.response.close();
          return;
        }
        if (request.method == 'DELETE') {
          deleted.add(Uri.decodeFull(request.uri.path).split('/').last);
          request.response.statusCode = HttpStatus.noContent;
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
      });

      SharedPreferences.setMockInitialValues({});
      await PrefStore.shared.init();
      FlutterSecureStorage.setMockInitialValues({SecureStoreProps.bakPwd.key: 'pwd'});
      SecureProp.resetRateLimits();
      SyncKeyring.resetForTest();
      SyncKeyring.init(label: 'test sync key');

      final webdav = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${davServer.port}/dav/',
          user: 'alice',
          pwd: 'p1',
        ),
      );
      final sync = FileLogSync(
        remote: () => webdav,
        folder: 'srvbox_sync',
        on: () => true,
        webdavAccount: () => 'alice',
      );

      await sync.resetRemote(webdav);

      expect(
        deleted,
        containsAll([
          'identity 2.age',
          'snap-0123456789abcdef.age',
          'snap-0123456789abcdef 2.age',
          'identity.age',
        ]),
      );
      expect(deleted, isNot(contains('unrelated.txt')));
      expect(deleted.last, 'identity.age');
    });

    test('resetRemote on WebDAV aborts without deleting identity.age when segment DELETE returns 409 on existing file', () async {
      final deleted = <String>[];
      final davServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => davServer.close(force: true));
      davServer.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        if (request.method == 'PROPFIND' && request.uri.path.endsWith('/srvbox_sync/')) {
          res.statusCode = HttpStatus.multiStatus;
          res.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
          res.write('''<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/identity.age</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/seg-0123456789abcdef-1.age</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
</d:multistatus>''');
        } else if (request.method == 'PROPFIND' && request.uri.path.endsWith('seg-0123456789abcdef-1.age')) {
          res.statusCode = HttpStatus.multiStatus;
          res.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
          res.write('''<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response><d:href>/dav/lpkt-apps/srvbox_sync/seg-0123456789abcdef-1.age</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>10</d:getcontentlength></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
</d:multistatus>''');
        } else if (request.method == 'DELETE') {
          final name = Uri.decodeFull(request.uri.path).split('/').last;
          if (name == 'seg-0123456789abcdef-1.age') {
            res.statusCode = HttpStatus.conflict;
          } else {
            deleted.add(name);
            res.statusCode = HttpStatus.noContent;
          }
        } else {
          res.statusCode = HttpStatus.ok;
        }
        await res.close();
      });

      SharedPreferences.setMockInitialValues({});
      await PrefStore.shared.init();
      FlutterSecureStorage.setMockInitialValues({SecureStoreProps.bakPwd.key: 'pwd'});
      SecureProp.resetRateLimits();
      SyncKeyring.resetForTest();
      SyncKeyring.init(label: 'test sync key');

      final webdav = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${davServer.port}/dav/',
          user: 'alice',
          pwd: 'p1',
        ),
      );
      final sync = FileLogSync(
        remote: () => webdav,
        folder: 'srvbox_sync',
        on: () => true,
        webdavAccount: () => 'alice',
      );

      await expectLater(
        sync.resetRemote(webdav),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );
      expect(deleted, isNot(contains('identity.age')));
    });
  });

  test('FileLogSync.resetRemote on iCloud lets keyOf recreate key immediately despite stale gather', () async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    FlutterSecureStorage.setMockInitialValues({SecureStoreProps.bakPwd.key: 'pwd'});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'test sync key');

    final original = ICloudStoragePlatform.instance;
    final fake = FakeICloudPlatform();
    ICloudStoragePlatform.instance = fake;
    addTearDown(() {
      ICloudStoragePlatform.instance = original;
      SyncKeyring.resetForTest();
    });

    final icloud = ICloud(containerId: 'iCloud.test.reset.e2e');
    final sync = FileLogSync(
      remote: () => icloud,
      folder: 'srvbox_sync',
      on: () => false,
    );

    // Seed initial key, evicted segment, snapshot, and conflict duplicate.
    await sync.keyOf(icloud);
    fake.putDisk('srvbox_sync/seg-0123456789abcdef-1.age', utf8.encode('seg'), evicted: true);
    fake.putDisk('srvbox_sync/snap-0123456789abcdef.age', utf8.encode('snap'));
    fake.putDisk('srvbox_sync/snap-0123456789abcdef 2.age', utf8.encode('dup'));
    fake.freezeGatherSnapshot();
    final oldIdentity = List<int>.from(fake.disk['srvbox_sync/identity.age']!.bytes);

    await sync.resetRemote(icloud);
    expect(fake.deletedPaths.where((p) => p.startsWith('srvbox_sync/')).last, 'srvbox_sync/identity.age');

    final recreated = await sync.keyOf(icloud);
    expect(recreated, isNotNull);
    expect(fake.disk.keys, ['srvbox_sync/identity.age']);
    expect(fake.disk['srvbox_sync/identity.age']!.bytes, isNot(oldIdentity));
  });

  test('FileLogSync.resetRemote on iCloud preserves identity.age and keyring when delete fails', () async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    FlutterSecureStorage.setMockInitialValues({SecureStoreProps.bakPwd.key: 'pwd'});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'test sync key');

    final original = ICloudStoragePlatform.instance;
    final fake = FakeICloudPlatform();
    ICloudStoragePlatform.instance = fake;
    addTearDown(() {
      ICloudStoragePlatform.instance = original;
      SyncKeyring.resetForTest();
    });

    final icloud = ICloud(containerId: 'iCloud.test.reset.err');
    final sync = FileLogSync(
      remote: () => icloud,
      folder: 'srvbox_sync',
      on: () => false,
    );

    await sync.keyOf(icloud);
    fake.putDisk('srvbox_sync/seg-0123456789abcdef-1.age', utf8.encode('seg'));
    fake.deleteError = const ICloudContainerAccessException(
      operation: 'delete',
      retryable: false,
      message: 'Signed out',
    );

    await expectLater(
      sync.resetRemote(icloud),
      throwsA(isA<ICloudContainerAccessException>()),
    );
    expect(fake.disk.containsKey('srvbox_sync/identity.age'), isTrue);
  });
}
