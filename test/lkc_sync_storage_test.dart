/// [LkcRemoteStorage] through fl_lkc, against a homebase on loopback.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/src/core/lkc/account_key.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'rust_lib.dart';

/// Homebase's sync for one app, its files kept in memory.
final class _Homebase {
  late final HttpServer _server;
  final files = <String, (String, List<int>)>{};
  var _version = 0;

  /// Answered once to the next write: another device's 412, or a 403 reason.
  String? refuseNext;
  int skewMs = 0;

  Uri get base => Uri.parse('http://127.0.0.1:${_server.port}');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_answer);
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _answer(HttpRequest r) async {
    final res = r.response
      ..headers.set(
        'X-Server-Time',
        DateTime.now().millisecondsSinceEpoch + skewMs,
      );
    final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
    final name = r.uri.pathSegments.length == 4 ? r.uri.pathSegments[3] : null;
    final file = files[name];
    String quoted(String etag) => '"$etag"';

    switch ((r.method, name)) {
      case ('GET', null):
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode({
          'data': [
            for (final MapEntry(:key, :value) in files.entries)
              {'name': key, 'etag': value.$1, 'size': value.$2.length, 'updated_at': ''},
          ],
        }));
      case ('HEAD' || 'GET', _) when file == null:
        res.statusCode = 404;
      case ('HEAD', _):
        res.headers.set('ETag', quoted(file!.$1));
      case ('GET', _):
        res.headers.set('ETag', quoted(file!.$1));
        res.add(file.$2);
      case ('PUT', final name?):
        final refused = refuseNext;
        refuseNext = null;
        final ifMatch = r.headers.value('if-match');
        final absent = r.headers.value('if-none-match') == '*';
        if (refused == 'changed' ||
            (absent && file != null) ||
            (ifMatch != null && ifMatch != quoted(file?.$1 ?? ''))) {
          res.statusCode = 412;
        } else if (refused != null) {
          res.statusCode = 403;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'code': 2, 'msg': 'No', 'reason': refused, 'data': ''}));
        } else {
          final etag = 'v${++_version}';
          files[name] = (etag, body);
          res
            ..statusCode = 204
            ..headers.set('ETag', quoted(etag));
        }
      default:
        res.statusCode = 404;
    }
    await res.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    await loadFlRustForTest();
    dir = await Directory.systemTemp.createTemp('fl-lkc-sync-');
    Paths.doc = dir.path;
  });
  tearDownAll(() => dir.delete(recursive: true));

  late _Homebase homebase;
  late LkcRemoteStorage storage;

  setUp(() async {
    homebase = _Homebase();
    await homebase.start();
    await for (final f in dir.list()) {
      await f.delete();
    }
    SyncClock.offsetMs = 0;
    // The store the keyring reads, empty for each case alike.
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    await PrefStore.shared.clear();
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': jsonEncode({
        'access': 'a1',
        'refresh': 'r1',
        'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      }),
    });
    SecureProp.resetRateLimits();
    final client = LkcClient(
      oidc: LkcOidc(
        clientId: 'test',
        redirectUrl: 'test://auth/callback',
        issuer: homebase.base.resolve('/auth/v1/'),
      ),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    );
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    client.user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);
    storage = LkcRemoteStorage(client, 'test');
  });

  tearDown(() => homebase.close());

  Future<void> write(String text) =>
      File('${dir.path}/bak.age').writeAsString(text);

  test('writes on the version it read, and says which it made', () async {
    await write('one');
    await storage.upload(relativePath: 'bak.age');
    expect(storage.writtenTag('bak.age'), 'v1');

    await write('two');
    await storage.upload(relativePath: 'bak.age');
    expect(storage.writtenTag('bak.age'), 'v2');
    expect(utf8.decode(homebase.files['bak.age']!.$2), 'two');
    expect(await storage.list(), ['bak.age']);
  });

  test('a write another device beat is a RemoteChangedException', () async {
    await write('mine');
    expect(await storage.exists('bak.age'), isFalse);
    homebase.files['bak.age'] = ('theirs', utf8.encode('theirs'));

    await expectLater(
      storage.upload(relativePath: 'bak.age'),
      throwsA(isA<RemoteChangedException>()),
    );
    expect(utf8.decode(homebase.files['bak.age']!.$2), 'theirs');

    // Read again, the write goes through on what was read.
    await storage.download(relativePath: 'bak.age', localPath: '${dir.path}/got');
    await storage.upload(relativePath: 'bak.age');
    expect(utf8.decode(homebase.files['bak.age']!.$2), 'mine');
  });

  test('a plan without sync is its reason', () async {
    await write('x');
    homebase.refuseNext = 'sync_unavailable';
    await expectLater(
      storage.upload(relativePath: 'bak.age'),
      throwsA(isA<LkcException>().having((e) => e.reason, 'reason', 'sync_unavailable')),
    );
  });

  test('downloads, and a missing file throws', () async {
    homebase.files['bak.age'] = ('v9', utf8.encode('remote'));
    await storage.download(relativePath: 'bak.age');
    expect(await File('${dir.path}/bak.age').readAsString(), 'remote');
    expect(await storage.versionTag('bak.age'), 'v9');

    await expectLater(
      storage.download(relativePath: 'none.age'),
      throwsA(isA<LkcException>()),
    );
  });

  test("the sync clock follows homebase's", () async {
    homebase.skewMs = 60000;
    await storage.versionTag('bak.age');
    expect(SyncClock.offsetMs, closeTo(60000, 2000));
  });

  test('refuses to dispatch while session is active but account profile has not loaded', () async {
    final unloadedClient = LkcClient(
      oidc: LkcOidc(
        clientId: 'test',
        redirectUrl: 'test://auth/callback',
        issuer: homebase.base.resolve('/auth/v1/'),
      ),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    );
    await unloadedClient.sync('test');
    expect(unloadedClient.signedIn, isTrue);
    expect(unloadedClient.user.value, isNull);
    final unloadedStorage = LkcRemoteStorage(unloadedClient, 'test');
    await expectLater(
      unloadedStorage.list(),
      throwsA(isA<LkcException>().having((e) => e.reason, 'reason', 'signed_out')),
    );
  });

  test('signed app refuses unsigned access when credentials are missing', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': jsonEncode({
        'access': 'a1',
        'refresh': 'r1',
        'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      }),
      'lkcPersonalVersions.u1': jsonEncode({
        'v': 1,
        'files': {'test/bak.age': 2},
        'signed_apps': ['test'],
      }),
    });
    SecureProp.resetRateLimits();
    final signedClient = LkcClient(
      oidc: LkcOidc(
        clientId: 'test',
        redirectUrl: 'test://auth/callback',
        issuer: homebase.base.resolve('/auth/v1/'),
      ),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    );
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    signedClient.user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);
    final signedStorage = LkcRemoteStorage(signedClient, 'test');

    // Missing backup password -> SyncPasswordMissing instead of unsigned access.
    await expectLater(
      signedStorage.list(),
      throwsA(isA<SyncPasswordMissing>()),
    );

    // With password present but secret key missing -> SyncSecretKeyMissing.
    await SecureStoreProps.bakPwd.write('pw', limited: false);
    await expectLater(
      signedStorage.list(),
      throwsA(isA<SyncSecretKeyMissing>()),
    );
  });

  test('corrupt personal versions JSON maps to FormatException', () async {
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': jsonEncode({
        'access': 'a1',
        'refresh': 'r1',
        'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      }),
      'lkcPersonalVersions.u1': '{not-valid-json',
    });
    SecureProp.resetRateLimits();
    final badClient = LkcClient(
      oidc: LkcOidc(
        clientId: 'test',
        redirectUrl: 'test://auth/callback',
        issuer: homebase.base.resolve('/auth/v1/'),
      ),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    );
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    badClient.user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);
    final badStorage = LkcRemoteStorage(badClient, 'test');

    await expectLater(
      badStorage.list(),
      throwsA(isA<FormatException>()),
    );
  });

  test('bootstrap recovers staged secret key from sealed account key and rejects unconfirmed 2FA upgrade', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);

    // Server separating sync files per app and serving /v2/keys.
    final files = <String, (String, List<int>)>{};
    Map<String, dynamic> userKey = {'next_seq': 1};
    var version = 0;
    var failNextLkcPut = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      final res = r.response;
      final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
      final path = r.uri.path;
      if (path == '/v2/keys') {
        if (r.method == 'GET') {
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'data': userKey}));
        } else if (r.method == 'PUT') {
          final parsed = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
          userKey = {
            'recipient': parsed['recipient'],
            'signing_key': parsed['signing_key'],
            'prev_signing_key': parsed['signing_key'],
            'next_seq': (parsed['seq'] as int) + 1,
          };
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'data': null}));
        }
        await res.close();
        return;
      }
      if (r.uri.pathSegments.length == 4 && r.uri.pathSegments[0] == 'v2' && r.uri.pathSegments[1] == 'sync') {
        final key = '${r.uri.pathSegments[2]}/${r.uri.pathSegments[3]}';
        final entry = files[key];
        switch (r.method) {
          case 'GET':
            if (entry == null) {
              res.statusCode = 404;
            } else {
              res.headers.set('ETag', '"${entry.$1}"');
              res.add(entry.$2);
            }
          case 'PUT':
            if (failNextLkcPut && key == 'lkc/identity.age') {
              failNextLkcPut = false;
              res.statusCode = 500;
            } else {
              final ifMatch = r.headers.value('if-match');
              final absent = r.headers.value('if-none-match') == '*';
              if ((absent && entry != null) || (ifMatch != null && ifMatch != '"${entry?.$1 ?? ''}"')) {
                res.statusCode = 412;
              } else {
                final etag = 'e${++version}';
                files[key] = (etag, body);
                res
                  ..statusCode = 204
                  ..headers.set('ETag', '"$etag"');
              }
            }
          default:
            res.statusCode = 404;
        }
        await res.close();
        return;
      }
      res.statusCode = 404;
      await res.close();
    });

    final base = Uri.parse('http://127.0.0.1:${server.port}');
    final tokenJson = jsonEncode({
      'access': 'a1',
      'refresh': 'r1',
      'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    });
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    LkcClient newClient() {
      final c = LkcClient(
        oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: base.resolve('/auth/v1/')),
        baseUrl: base,
        cache: LkcMemoryCache(),
      );
      c.user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);
      return c;
    }

    // 1. Seed a legacy passphrase-only account key on the server.
    FlutterSecureStorage.setMockInitialValues({'lkcToken': tokenJson, 'bakPwd': 'pw'});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    final seedClient = newClient();
    final seedTeams = await seedClient.teams();
    await seedTeams.accountKey(passphrase: 'pw', allowLegacy: true);
    expect(files.containsKey('lkc/identity.age'), isTrue);

    // 2. When 2FA upgrade PUT fails, accountKey throws (unconfirmed 2FA),
    //    candidate stays pending (NOT committed), and account key is NOT cached;
    //    best-effort fetchAccountKey still returns the legacy key.
    failNextLkcPut = true;
    final upgrading = newClient();
    await expectLater(upgrading.ensurePersonalAuth('test'), throwsA(isA<LkcException>()));
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), isNull);
    final staged = await SyncKeyring.pendingSecretKey();
    expect(staged, isNotNull);
    expect(await const SecureProp('lkcAccountKey.u1', storage: SecureStore.synced, legacy: SecureStore.storage).read(limited: false), isNull);

    // While `staged` has an unconfirmed external commit, a conflicting import
    // must be rejected so `staged` remains recoverable.
    final conflicting = SyncKeyring.generateSecretKey();
    await expectLater(_storeOverHeld(conflicting), throwsA(anything));
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), isNull);
    expect(await SyncKeyring.pendingSecretKey(), staged);

    // Best-effort fetchAccountKey can still open the legacy key even if upgrade PUT fails.
    failNextLkcPut = true;
    final legacyOpened = await (await upgrading.teams()).fetchAccountKey(
      passphrase: 'pw',
      secretKey: staged,
      allowLegacy: true,
    );
    expect(legacyOpened, isNotNull);
    expect(legacyOpened!.twoFactor(), isFalse);

    // 3. Upgrade succeeds on server with `staged`, then simulate crash before
    //    commitSecretKey: `syncSecretKey` is still null while `syncSecretKeyPending`
    //    holds `staged`. Next bootstrap recovers `staged` instead of prompting import.
    final committed = await (await upgrading.teams()).accountKey(
      passphrase: 'pw',
      secretKey: staged,
      allowLegacy: true,
    );
    expect(committed.twoFactor(), isTrue);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), isNull);

    // Simulate cold restart: reset and reinitialize SyncKeyring without
    // clearing durable storage so recovery cannot rely on in-memory stages.
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    final recovering = newClient();
    expect(await recovering.ensurePersonalAuth('test'), isTrue);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), staged);
    expect(await SyncKeyring.pendingSecretKey(), isNull);
    final pendingRawAfterRecovery = await const SecureProp('syncKeyPending').read(limited: false);
    final pendingAfterRecovery = pendingRawAfterRecovery == null
        ? const <String, dynamic>{}
        : jsonDecode(pendingRawAfterRecovery) as Map<String, dynamic>;
    expect(pendingAfterRecovery.containsKey('ext-intent:lkc-account-key'), isFalse);
    expect(SyncKeyring.secretKeyMissing.value, isFalse);

    // 4. On a fresh device without staged candidate, a sealed account key returns
    //    false and sets secretKeyMissing (scoped to u1).
    FlutterSecureStorage.setMockInitialValues({'lkcToken': tokenJson, 'bakPwd': 'pw'});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    final otherDevice = newClient();
    expect(await otherDevice.ensurePersonalAuth('test'), isFalse);
    expect(SyncKeyring.secretKeyMissing.value, isTrue);
    // Nothing of the account goes unsigned from it, though it saw nothing signed.
    final before = Map.of(files);
    final unsigned = LkcRemoteStorage(otherDevice, 'test');
    final local = File('${dir.path}/unsigned-bak')..writeAsStringSync('x');
    await expectLater(unsigned.upload(relativePath: 'bak', localPath: local.path), throwsA(isA<SyncSecretKeyMissing>()));
    await expectLater(unsigned.delete('bak'), throwsA(isA<SyncSecretKeyMissing>()));
    expect(files, before);
  });

  test('LkcLogSync suppresses stale opening failures and publishes current opening failures', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);

    final firstReqArrived = Completer<void>();
    final releaseFirstReq = Completer<void>();
    var reqCount = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      await r.drain<void>();
      final n = ++reqCount;
      if (n == 1) {
        if (!firstReqArrived.isCompleted) firstReqArrived.complete();
        await releaseFirstReq.future;
      }
      r.response.statusCode = 500;
      await r.response.close();
    });

    final base = Uri.parse('http://127.0.0.1:${server.port}');
    final tokenJson = jsonEncode({
      'access': 'a1',
      'refresh': 'r1',
      'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    });
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': tokenJson,
      'bakPwd': 'pw',
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');

    final client = LkcClient(
      oidc: LkcOidc(
        clientId: 'test',
        redirectUrl: 'test://auth/callback',
        issuer: base.resolve('/auth/v1/'),
      ),
      baseUrl: base,
      cache: LkcMemoryCache(),
    );
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    client.user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);
    // Initialize the session so client.signedIn is true.
    await client.sync('test');
    expect(client.signedIn, isTrue);

    final enabled = ValueNotifier(true);
    addTearDown(enabled.dispose);
    final logSync = LkcLogSync(client: client, app: 'test', enabled: enabled);

    // 1. Start opening #1, wait until it reaches the server, then reset() so
    //    opening #1 is no longer the current opening.
    addTearDown(() {
      if (!releaseFirstReq.isCompleted) releaseFirstReq.complete();
    });
    final staleRun = logSync.sync();
    await _reach('opening #1 at the server', firstReqArrived.future, staleRun);
    logSync.reset();
    releaseFirstReq.complete();
    await staleRun;

    // Stale opening failure must NOT be published to lastFailure.
    expect(logSync.lastFailure.value, isNull);

    // 2. Start opening #2 as the current opening: its failure MUST be published.
    await logSync.sync();
    expect(logSync.lastFailure.value, isNotNull);
  });

  test('aborting or failing a later external stage on the same client preserves an earlier unresolved stage', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);

    final files = <String, (String, List<int>)>{};
    Map<String, dynamic> userKey = {'next_seq': 1};
    var version = 0;
    var mode = 'seed'; // 'seed' | 'fail500' | 'raceWrongPwd' | 'abortBeforeCall'
    var raceGets = 0;
    (String, List<int>)? otherSealed;
    LkcClient? targetClient;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      final res = r.response;
      final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
      final path = r.uri.path;
      if (path == '/v2/keys') {
        if (r.method == 'GET') {
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'data': userKey}));
        } else if (r.method == 'PUT') {
          final parsed = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
          userKey = {
            'recipient': parsed['recipient'],
            'signing_key': parsed['signing_key'],
            'prev_signing_key': parsed['signing_key'],
            'next_seq': (parsed['seq'] as int) + 1,
          };
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'data': null}));
        }
        await res.close();
        return;
      }
      if (r.uri.pathSegments.length == 4 && r.uri.pathSegments[0] == 'v2' && r.uri.pathSegments[1] == 'sync') {
        final key = '${r.uri.pathSegments[2]}/${r.uri.pathSegments[3]}';
        switch (r.method) {
          case 'GET':
            if (key == 'lkc/identity.age' && mode == 'raceWrongPwd') {
              raceGets++;
              if (raceGets == 1) {
                res.statusCode = 404;
              } else {
                res.headers.set('ETag', '"${otherSealed!.$1}"');
                res.add(otherSealed.$2);
              }
            } else {
              final entry = files[key];
              if (entry == null) {
                res.statusCode = 404;
              } else {
                res.headers.set('ETag', '"${entry.$1}"');
                res.add(entry.$2);
              }
            }
          case 'PUT':
            if (key == 'lkc/identity.age' && mode == 'fail500') {
              res.statusCode = 500;
            } else {
              final etag = 'e${++version}';
              files[key] = (etag, body);
              res
                ..statusCode = 204
                ..headers.set('ETag', '"$etag"');
            }
          default:
            res.statusCode = 404;
        }
        await res.close();
        return;
      }
      res.statusCode = 404;
      await res.close();
    });

    final base = Uri.parse('http://127.0.0.1:${server.port}');
    final tokenJson = jsonEncode({
      'access': 'a1',
      'refresh': 'r1',
      'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    });
    FlutterSecureStorage.setMockInitialValues({'lkcToken': tokenJson, 'bakPwd': 'pw'});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');

    final now = DateTime.fromMillisecondsSinceEpoch(0);
    final userU1 = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);

    // Pre-build a 2FA account key sealed with `otherKey` for the race simulation, then clear server files.
    final otherKey = SyncKeyring.generateSecretKey();
    final seedClient = LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: base.resolve('/auth/v1/')),
      baseUrl: base,
      cache: LkcMemoryCache(),
    )..user.value = userU1;
    await (await seedClient.teams()).accountKey(passphrase: 'pw', secretKey: otherKey, allowLegacy: false);
    otherSealed = files.remove('lkc/identity.age');
    userKey = {'next_seq': 1};
    expect(otherSealed, isNotNull);

    final client = LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: base.resolve('/auth/v1/')),
      baseUrl: base,
      cache: LkcMemoryCache(),
    )..user.value = userU1;
    targetClient = client;

    final stagedIds = <String>[];
    SyncKeyring.debugOnExternalStage = (id) {
      stagedIds.add(id);
      if (mode == 'abortAfterStage') {
        targetClient?.user.value = null;
      }
    };

    // 1. Attempt #1 on `client` fails with HTTP 500 -> leaves stage #1 unresolved in `client` and keyring.
    mode = 'fail500';
    await expectLater(client.ensurePersonalAuth('test'), throwsA(isA<LkcException>()));
    final staged = await SyncKeyring.pendingSecretKey();
    expect(staged, isNotNull);
    expect(stagedIds, hasLength(1));

    // 2. Attempt #2 on the SAME `client` hits `wrongPassphrase` on `t.accountKey`:
    //    must clear ONLY stage #2, keeping stage #1 protected against conflicting imports.
    mode = 'raceWrongPwd';
    raceGets = 0;
    expect(await client.ensurePersonalAuth('test'), isFalse);
    expect(stagedIds, hasLength(2));
    await expectLater(_storeOverHeld(otherKey), throwsA(anything));
    expect(client.debugPendingExternalStageIds, [stagedIds[0]]);

    // 3. Attempt #3 on the SAME `client` invalidates `stillValid()` right after
    //    `stageExternalSecretKeyCommit` returns (deterministically hitting line 596):
    //    must clear ONLY stage #3, keeping stage #1 protected.
    mode = 'abortAfterStage';
    expect(await client.ensurePersonalAuth('test'), isFalse);
    expect(stagedIds, hasLength(3));
    await expectLater(_storeOverHeld(otherKey), throwsA(anything));
    expect(client.debugPendingExternalStageIds, [stagedIds[0]]);

    // 4. Restoring `client.user` and completing `ensurePersonalAuth` settles stage #1
    //    and promotes `staged`, after which replacing with `otherKey` succeeds.
    mode = 'ok';
    client.user.value = userU1;
    expect(await client.ensurePersonalAuth('test'), isTrue);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), staged);
    await _storeOverHeld(otherKey);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), otherKey);
  });

  test('recovered external intent after restart is bound to its creating account', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);

    final files = <String, (String, List<int>)>{};
    final userKeys = <String, Map<String, dynamic>>{};
    var currentUid = 'u1';
    var failPut = true;
    var version = 0;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      final res = r.response;
      final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
      if (r.uri.path == '/v2/keys') {
        if (r.method == 'GET') {
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'data': userKeys[currentUid] ?? {'next_seq': 1}}));
        } else if (r.method == 'PUT') {
          final parsed = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
          userKeys[currentUid] = {
            'recipient': parsed['recipient'],
            'signing_key': parsed['signing_key'],
            'prev_signing_key': parsed['signing_key'],
            'next_seq': (parsed['seq'] as int) + 1,
          };
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'data': null}));
        }
        await res.close();
        return;
      }
      if (r.uri.pathSegments.length == 4 && r.uri.pathSegments[0] == 'v2' && r.uri.pathSegments[1] == 'sync') {
        final key = '$currentUid:${r.uri.pathSegments[2]}/${r.uri.pathSegments[3]}';
        final entry = files[key];
        switch (r.method) {
          case 'GET':
            if (entry == null) {
              res.statusCode = 404;
            } else {
              res.headers.set('ETag', '"${entry.$1}"');
              res.add(entry.$2);
            }
          case 'PUT':
            if (failPut) {
              res.statusCode = 500;
            } else {
              final etag = 'e${++version}';
              files[key] = (etag, body);
              res
                ..statusCode = 204
                ..headers.set('ETag', '"$etag"');
            }
          default:
            res.statusCode = 404;
        }
        await res.close();
        return;
      }
      res.statusCode = 404;
      await res.close();
    });

    final base = Uri.parse('http://127.0.0.1:${server.port}');
    final tokenJson = jsonEncode({
      'access': 'a1',
      'refresh': 'r1',
      'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    });
    final conflictingKey = SyncKeyring.generateSecretKey();
    FlutterSecureStorage.setMockInitialValues({'lkcToken': tokenJson, 'bakPwd': 'pw'});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');

    final now = DateTime.fromMillisecondsSinceEpoch(0);
    LkcClient clientFor(String uid) => LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: base.resolve('/auth/v1/')),
      baseUrl: base,
      cache: LkcMemoryCache(),
    )..user.value = LkcUser(id: uid, name: uid, group: 'user', createdAt: now, updatedAt: now);

    // 1. Account u1 stages an external commit and fails with 500 before restart.
    currentUid = 'u1';
    failPut = true;
    final c1 = clientFor('u1');
    await expectLater(c1.ensurePersonalAuth('test'), throwsA(isA<LkcException>()));
    final staged = await SyncKeyring.pendingSecretKey();
    expect(staged, isNotNull);

    // Promote `staged` to active `syncSecretKey` (simulating internal sync promotion before crash)
    // and simulate process restart (`SyncKeyring.resetForTest` + fresh LkcClient with empty stage list).
    await SecureStoreProps.syncSecretKey.write(staged, limited: false);
    final persistedPending = await const SecureProp('syncKeyPending').storage.read(key: 'syncKeyPending');
    expect(persistedPending, isNotNull);
    final pendingMap = jsonDecode(persistedPending!) as Map<String, dynamic>;
    final intent = jsonDecode(pendingMap['ext-intent:lkc-account-key'] as String) as Map<String, dynamic>;
    expect(intent['owners'], ['u1']);

    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': tokenJson,
      'bakPwd': 'pw',
      'syncSecretKey': staged!,
      'syncKeyPending': persistedPending,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');

    // 2. After restart, account u2 opens its 2FA account key with the same `staged` key
    //    (stage-less `_settleExternalCommit` for u2): u1's unresolved intent MUST remain intact!
    currentUid = 'u2';
    failPut = false;
    final c2AfterRestart = clientFor('u2');
    expect(await c2AfterRestart.ensurePersonalAuth('test'), isTrue);
    await expectLater(_storeOverHeld(conflictingKey), throwsA(anything));

    // 3. If u1's remote `lkc/identity.age` was meanwhile sealed by another device with
    //    `conflictingKey`, u1 enters `_accountKeyWith` (since `staged` is already in `syncSecretKey`),
    //    receives `wrongPassphrase`, and preserves u1's external write intent so raw
    //    `storeSecretKey` still rejects `conflictingKey`. Explicit `importSecretKey`
    //    proves `conflictingKey` opens u1's remote two-factor key and unlocks replacement.
    currentUid = 'u1';
    final u1OtherDeviceClient = clientFor('u1');
    await SecureStoreProps.syncSecretKey.write(conflictingKey, limited: false);
    expect(await u1OtherDeviceClient.ensurePersonalAuth('test'), isTrue);
    await SecureStoreProps.syncSecretKey.write(staged, limited: false);
    await const SecureProp('lkcAccountKey.u1').write(null, limited: false);

    final c1AfterRestart = clientFor('u1');
    await expectLater(c1AfterRestart.ensurePersonalAuth('test'), throwsA(isA<SyncPasswordMismatch>()));
    await expectLater(_storeOverHeld(conflictingKey), throwsA(anything));
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), staged);
    await c1AfterRestart.importSecretKey(conflictingKey, replacing: staged);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), conflictingKey);
    expect(await c1AfterRestart.ensurePersonalAuth('test'), isTrue);
  });

  test('pending passphrase record is retained across secret-key mismatch and syncLkcAccount isolates probes', () async {
    SecureProp.legacyApart = false;
    const currentUid = 'u1';
    Completer<void>? probeStarted;
    Completer<void>? releaseProbe;
    addTearDown(() {
      SecureProp.legacyApart = null;
      LkcClient.debugOnAccountKeyHeldRead = null;
    });
    final homebase = await _SignedHomebase.start(
      currentUid,
      beforeGet: (rest) async {
        final started = probeStarted;
        final release = releaseProbe;
        if (rest == 'test/identity.age' && started != null && release != null && !started.isCompleted) {
          started.complete();
          await release.future;
        }
      },
    );
    final files = homebase.files;
    final base = homebase.base;
    final tokenJson = jsonEncode({
      'access': 'a1',
      'refresh': 'r1',
      'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    });
    final realKey = SyncKeyring.generateSecretKey();
    final wrongKey = SyncKeyring.generateSecretKey();
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': tokenJson,
      'bakPwd': 'oldPw',
      'syncSecretKey': realKey,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');

    final now = DateTime.fromMillisecondsSinceEpoch(0);
    LkcClient clientFor(String uid) => LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: base.resolve('/auth/v1/')),
      baseUrl: base,
      cache: LkcMemoryCache(),
    )..user.value = LkcUser(id: uid, name: uid, group: 'user', createdAt: now, updatedAt: now);

    // 1. Seed u1's remote `lkc/identity.age` under `(oldPw, realKey)`.
    final seedClient = clientFor('u1');
    expect(await seedClient.ensurePersonalAuth('test'), isTrue);

    // 2. Device currently holds `wrongKey`, password changed `oldPw -> newPw` offline:
    //    flush sees `wrongPassphrase` on both `oldPw` and `newPw` due to `wrongKey`,
    //    and MUST retain `lkcAccountKeyPendingPwd.u1` rather than clearing it!
    await const SecureProp('lkcAccountKey.u1').write(null, limited: false);
    await SecureStoreProps.bakPwd.write('newPw', limited: false);
    await SecureStoreProps.syncSecretKey.write(wrongKey, limited: false);
    final c1 = clientFor('u1');
    await c1.changePersonalAuthPassphrase(old: 'oldPw', newPassphrase: 'newPw');
    final retainedPending = await const SecureProp('lkcAccountKeyPendingPwd.u1').read(limited: false);
    expect(retainedPending, isNotNull, reason: 'ambiguous wrongPassphrase must not drop pending passphrase record');

    // 2a. Queued `changePersonalAuthPassphrase` whose account switches away before its
    //     serialized callback starts MUST still persist `u1`'s recovery record rather than
    //     silently dropping it!
    // The first held inside its turn; the second made then, the account
    // switched right after: both are `u1`'s.
    final entered = Completer<void>();
    final release = Completer<void>();
    var turns = 0;
    LkcClient.debugInPassphraseChange = (_) async {
      if (turns++ > 0) return;
      entered.complete();
      await release.future;
    };
    addTearDown(() {
      LkcClient.debugInPassphraseChange = null;
      // One held at the hook goes on, the test failing or not.
      if (!release.isCompleted) release.complete();
    });
    final firstChange = c1.changePersonalAuthPassphrase(old: 'newPw', newPassphrase: 'queuedPw');
    await _reach('the first change at its hook', entered.future, firstChange);
    final secondChange = c1.changePersonalAuthPassphrase(old: 'queuedPw', newPassphrase: 'finalPw');
    c1.user.value = LkcUser(id: 'u2', name: 'u2', group: 'user', createdAt: now, updatedAt: now);
    release.complete();
    await Future.wait([firstChange, secondChange]);
    LkcClient.debugInPassphraseChange = null;
    expect(await const SecureProp('lkcAccountKeyPendingPwd.u2').read(limited: false), isNull);
    final afterSwitchPending = await const SecureProp('lkcAccountKeyPendingPwd.u1').read(limited: false);
    expect(afterSwitchPending, isNotNull);
    final decodedPending = jsonDecode(afterSwitchPending!) as Map<String, dynamic>;
    expect(decodedPending['target'], 'finalPw');
    expect(decodedPending['sources'], containsAll(['oldPw', 'newPw', 'queuedPw']));
    // Restore u1 and target `newPw` for subsequent assertions.
    c1.user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);
    await const SecureProp('lkcAccountKeyPendingPwd.u1').write(retainedPending, limited: false);

    // Once the user imports `realKey`, `ensurePersonalAuth` flushes `oldPw -> newPw` and clears `lkcAccountKeyPendingPwd.u1`!
    await _storeOverHeld(realKey);
    expect(await c1.ensurePersonalAuth('test'), isTrue);
    expect(await const SecureProp('lkcAccountKeyPendingPwd.u1').read(limited: false), isNull);

    // 2b. Key-refetch invalidation check (`_refetchAccountKey`):
    //     Another device rotates u1's account key and uploads a signed file.
    //     If `stillValid()` turns false after reading `held`, `_accountKeyProp('u1')`
    //     must NOT be overwritten; a valid refetch then caches the rotated key.
    final initialCachedKey = await const SecureProp('lkcAccountKey.u1').read(limited: false);
    expect(initialCachedKey, isNotNull);
    final rotator = clientFor('u1');
    final rotatedKey = await (await rotator.teams()).rotateAccountKey(
      passphrase: 'newPw',
      secretKey: realKey,
      allowLegacy: false,
    );
    expect(rotatedKey.toText(), isNot(initialCachedKey));
    final rotatorSync = await rotator.sync('test');
    rotatorSync.setPersonalAuth(
      auth: LkcPersonalAuth.open(
        key: rotatedKey,
        versions: '',
        save: (_) async => true,
        fetchKey: () async => null,
      ),
    );
    final srcFile = File('${dir.path}/rot-src.age')..writeAsStringSync('age-encryption.org/v1\n---\npayload\n');
    final dstFile = File('${dir.path}/rot-dst.age');
    await rotatorSync.upload(name: 'rotated.age', from: srcFile.path);

    final syncU1 = await c1.sync('test');
    final heldReadUids = <String>[];
    LkcClient.debugOnAccountKeyHeldRead = (uid) {
      heldReadUids.add(uid);
      c1.user.value = null;
    };
    await expectLater(syncU1.download(name: 'rotated.age', to: dstFile.path), throwsA(anything));
    expect(heldReadUids, ['u1'], reason: 'download must reach the account-key invalidation hook for u1');
    expect(
      await const SecureProp('lkcAccountKey.u1').read(limited: false),
      initialCachedKey,
      reason: 'invalidated refetch must not write rotated key into cache',
    );

    // Re-open personal auth validly: valid refetch caches `rotatedKey` and verifies download!
    LkcClient.debugOnAccountKeyHeldRead = null;
    final c1Valid = clientFor('u1');
    expect(await c1Valid.ensurePersonalAuth('test'), isTrue);
    final syncU1Valid = await c1Valid.sync('test');
    await syncU1Valid.download(name: 'rotated.age', to: dstFile.path);
    expect(await const SecureProp('lkcAccountKey.u1').read(limited: false), rotatedKey.toText());
    // The key before it, kept after (an unlock or a refetch that read it
    // before the rotation), never takes its place; one held while another
    // change reads it waits.
    final older = LkcAccountKey.fromText(text: initialCachedKey!);
    final reading = Completer<void>();
    final releaseKeep = Completer<void>();
    addTearDown(() {
      if (!releaseKeep.isCompleted) releaseKeep.complete();
    });
    final stale = LkcAccountKeyStore.keep('u1', older, stillValid: () => true, afterRead: () {
      reading.complete();
      return releaseKeep.future;
    });
    await _reach('keep at afterRead', reading.future, stale);
    var rotatedKept = false;
    final newer = LkcAccountKeyStore.keep('u1', rotatedKey, stillValid: () => true).then((k) => rotatedKept = true);
    await pumpEventQueue();
    expect(rotatedKept, isFalse, reason: 'the second change waits for the first');
    releaseKeep.complete();
    expect((await stale)!.toText(), rotatedKey.toText());
    await newer;
    expect(await const SecureProp('lkcAccountKey.u1').read(limited: false), rotatedKey.toText());
    // From the key file itself (an unlock after a reset elsewhere): in its
    // place whatever is held.
    expect(await LkcAccountKeyStore.put('u1', older, stillValid: () => true), isTrue);
    expect((await LkcAccountKeyStore.held('u1'))?.toText(), older.toText());
    expect(await LkcAccountKeyStore.put('u1', rotatedKey, stillValid: () => false), isFalse);
    expect((await LkcAccountKeyStore.held('u1'))?.toText(), older.toText());
    // Hidden here, then kept again: read here once more.
    await const SecureProp('lkcAccountKeyHidden.u1').write('1', limited: false);
    expect(await LkcAccountKeyStore.held('u1'), isNull);
    await LkcAccountKeyStore.keep('u1', rotatedKey, stillValid: () => true);
    expect((await LkcAccountKeyStore.held('u1'))?.toText(), rotatedKey.toText());
    // Hidden newer descendant: `putIfNotOlder` with an older ancestor leaves
    // the synced key and hidden marker intact and rejects as stale, while
    // re-opening an equal or newer key succeeds and clears the hidden marker.
    await const SecureProp('lkcAccountKeyHidden.u1').write('1', limited: false);
    expect(
      await LkcAccountKeyStore.putIfNotOlder('u1', older, stillValid: () => true),
      LkcAccountKeyPutStatus.stale,
    );
    expect(await const SecureProp('lkcAccountKey.u1').read(limited: false), rotatedKey.toText());
    expect(await const SecureProp('lkcAccountKeyHidden.u1').read(limited: false), '1');
    expect(
      await LkcAccountKeyStore.putIfNotOlder('u1', rotatedKey, stillValid: () => true),
      LkcAccountKeyPutStatus.written,
    );
    expect(await const SecureProp('lkcAccountKeyHidden.u1').read(limited: false), isNull);
    expect((await LkcAccountKeyStore.held('u1'))?.toText(), rotatedKey.toText());
    // Hidden newer descendant: `keep` with an older ancestor must not overwrite
    // the stored key, clear its hidden marker, or return the stale candidate;
    // fresh-opening the current key still writes and clears the marker.
    await const SecureProp('lkcAccountKeyHidden.u1').write('1', limited: false);
    expect(await LkcAccountKeyStore.keep('u1', older, stillValid: () => true), isNull);
    expect(await const SecureProp('lkcAccountKey.u1').read(limited: false), rotatedKey.toText());
    expect(await const SecureProp('lkcAccountKeyHidden.u1').read(limited: false), '1');
    expect((await LkcAccountKeyStore.keep('u1', rotatedKey, stillValid: () => true))?.toText(), rotatedKey.toText());
    expect(await const SecureProp('lkcAccountKeyHidden.u1').read(limited: false), isNull);

    // 3. `syncLkcAccount`: invalidates in-flight probe & clears Rust missing-key status for u1
    //    while preserving missing-key status for folder remotes!
    await SyncKeyring.ofLkc(syncU1Valid, 'u1'); // Creates 2FA `test/identity.age` for u1
    final folderSealedBytes = files['u1:test/identity.age']!.$2;

    FlutterSecureStorage.setMockInitialValues({'lkcToken': tokenJson, 'bakPwd': 'newPw'});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    SyncKeyring.allowAutoGenerateSecretKey = () => false;

    // Seed a folder remote synced here that reports `secretKeyMissing` in Rust
    // (a restore's failed lookup would leave nothing behind to report it).
    final folder = _ReadOnlyKeyFile('folder-1', Uint8List.fromList(folderSealedBytes));
    await expectLater(SyncKeyring.ofFiles(folder), throwsA(isA<SyncSecretKeyMissing>()));
    expect(SyncKeyring.secretKeyMissing.value, isTrue);

    // Start an in-flight probe for u1, then switch to u2 before the probe completes.
    probeStarted = Completer<void>();
    final heldProbe = releaseProbe = Completer<void>();
    addTearDown(() {
      if (!heldProbe.isCompleted) heldProbe.complete();
    });
    final probeFuture = SyncKeyring.lkcSealedWithSecretKey(syncU1Valid, 'u1');
    await _reach('the probe at the server', probeStarted.future, probeFuture);
    SyncKeyring.syncLkcAccount('u2');
    // Folder remote's missing-key status MUST remain preserved!
    expect(SyncKeyring.secretKeyMissing.value, isTrue);

    releaseProbe.complete();
    expect(await probeFuture, isTrue);

    // Release folder remote: if u1's stale probe had NOT been invalidated, `secretKeyMissing`
    // would stay true! With invalidation, it drops to false.
    SyncKeyring.release('folder-1');
    expect(SyncKeyring.secretKeyMissing.value, isFalse);
  });

  test('a key sealed by an earlier password alone is sealed again, not taken for one a secret key seals', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);
    final homebase = await _SignedHomebase.start('u1');
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': jsonEncode({
        'access': 'a1',
        'refresh': 'r1',
        'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      }),
      'bakPwd': 'newPw',
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    final client = LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: homebase.base.resolve('/auth/v1/')),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    )..user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);

    // An older build's file: the old password alone; the password here
    // changed since, recorded.
    final original = (await (await client.teams()).accountKey(passphrase: 'oldPw', allowLegacy: true)).key();
    await const SecureProp('lkcAccountKeyPendingPwd.u1').write(jsonEncode({'sources': ['oldPw'], 'target': 'newPw'}), limited: false);

    expect(await client.ensurePersonalAuth('test'), isTrue);
    expect(SyncKeyring.accountKeySealedFor('u1'), isFalse);
    expect(await const SecureProp('lkcAccountKeyPendingPwd.u1').read(limited: false), isNull);
    final secretKey = await SecureStoreProps.syncSecretKey.read(limited: false);
    expect(secretKey, isNotNull);
    final opened = await (await client.teams()).fetchAccountKey(passphrase: 'newPw', secretKey: secretKey, allowLegacy: false);
    expect(opened?.twoFactor(), isTrue);
    expect(opened?.key().fingerprint(), original.fingerprint(), reason: 'the same key, sealed anew');
  });

  test('a passphrase record holding only its target seals the key again with the password here', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);
    final homebase = await _SignedHomebase.start('u1');
    final secretKey = SyncKeyring.generateSecretKey();
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': jsonEncode({
        'access': 'a1',
        'refresh': 'r1',
        'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      }),
      'bakPwd': 'targetPw',
      'syncSecretKey': secretKey,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    LkcClient clientFor() => LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: homebase.base.resolve('/auth/v1/')),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    )..user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);

    // The key file sealed with the target an earlier change recorded; the
    // password here changed again since.
    expect(await clientFor().ensurePersonalAuth('test'), isTrue);
    await const SecureProp('lkcAccountKey.u1').write(null, limited: false);
    await SecureStoreProps.bakPwd.write('newPw', limited: false);
    await const SecureProp('lkcAccountKeyPendingPwd.u1').write(jsonEncode({'target': 'targetPw'}), limited: false);

    expect(await clientFor().ensurePersonalAuth('test'), isTrue);
    expect(await const SecureProp('lkcAccountKeyPendingPwd.u1').read(limited: false), isNull);
    // Sealed with the password here now.
    await const SecureProp('lkcAccountKey.u1').write(null, limited: false);
    expect(await clientFor().ensurePersonalAuth('test'), isTrue);
  });

  test('creationsSince detects a creation already in flight at mark that finishes before check', () async {
    const uid = 'u-creation-race';
    final started = Completer<void>();
    final finish = Completer<void>();
    final creation = LkcAccountKeyStore.creating(uid, () async {
      started.complete();
      await finish.future;
    });
    await started.future;
    final mark = LkcAccountKeyStore.creationsMark(uid);
    expect(LkcAccountKeyStore.creationsSince(uid, mark), isTrue);

    finish.complete();
    await creation;
    // Even after creation finishes and `_creating` is empty, `creationsSince`
    // must stay true for the mark taken while creation was in flight.
    expect(LkcAccountKeyStore.creationsSince(uid, mark), isTrue);

    final after = LkcAccountKeyStore.creationsMark(uid);
    expect(LkcAccountKeyStore.creationsSince(uid, after), isFalse);
  });

  test('wrongPassphrase preserves external intent when staged committed under an unrecorded old password', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);
    final homebase = await _SignedHomebase.start('u1');
    final tokenJson = jsonEncode({
      'access': 'a1',
      'refresh': 'r1',
      'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    });
    final staged = SyncKeyring.generateSecretKey();
    final otherKey = SyncKeyring.generateSecretKey();
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': tokenJson,
      'bakPwd': 'unrecordedOldPw',
      'syncSecretKey': staged,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');

    final now = DateTime.fromMillisecondsSinceEpoch(0);
    LkcClient clientFor() => LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: homebase.base.resolve('/auth/v1/')),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    )..user.value = LkcUser(id: 'u1', name: 'u1', group: 'user', createdAt: now, updatedAt: now);

    // Seed remote `lkc/identity.age` sealed with `(unrecordedOldPw, staged)`.
    expect(await clientFor().ensurePersonalAuth('test'), isTrue);

    // Simulate a lost-response restart where `ext-intent:lkc-account-key` still
    // protects `staged` for `u1`, and the device now has a different `bakPwd`
    // without `unrecordedOldPw` in `lkcAccountKeyPendingPwd.u1`.
    final pendingJson = jsonEncode({
      'ext-intent:lkc-account-key': jsonEncode({
        'epoch': 0,
        'pwd': staged,
        'owners': ['u1'],
        'unowned': false,
      }),
    });
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': tokenJson,
      'bakPwd': 'newPw',
      'syncSecretKey': staged,
      'syncKeyPending': pendingJson,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');

    final c1 = clientFor();
    await expectLater(c1.ensurePersonalAuth('test'), throwsA(isA<SyncPasswordMismatch>()));
    await expectLater(_storeOverHeld(otherKey), throwsA(anything));
    await expectLater(c1.importSecretKey(otherKey, replacing: staged), throwsA(anything));
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), staged);
    expect(await SyncKeyring.externalAccountKeyIntent(), isNotNull);
  });

  test('teams() throws StateError instead of returning replacement account when account switches mid-call', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);
    final homebase = await _SignedHomebase.start('u1');
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': jsonEncode({
        'access': 'a1',
        'refresh': 'r1',
        'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      }),
    });
    SecureProp.resetRateLimits();

    final now = DateTime.fromMillisecondsSinceEpoch(0);
    final userA = LkcUser(id: 'uA', name: 'uA', group: 'user', createdAt: now, updatedAt: now);
    final userB = LkcUser(id: 'uB', name: 'uB', group: 'user', createdAt: now, updatedAt: now);

    // 1. Account switches while awaiting a cached `teams()` future for uA.
    final client = LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: homebase.base.resolve('/auth/v1/')),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    )..user.value = userA;
    await client.teams();

    final callForA = client.teams();
    client.user.value = userB;
    await expectLater(callForA, throwsA(isA<StateError>()));
    // Account B can still obtain its own LkcTeams cleanly afterward.
    final teamsB = await client.teams();
    expect(teamsB.current(), isTrue);

    // 2. Account switches while initial `_ensureSession()` is in flight.
    final freshClient = LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: homebase.base.resolve('/auth/v1/')),
      baseUrl: homebase.base,
      cache: LkcMemoryCache(),
    )..user.value = userA;
    final initialForA = freshClient.teams();
    freshClient.user.value = userB;
    await expectLater(initialForA, throwsA(isA<StateError>()));
  });

  test('unowned and legacy external intents stay isolated from arbitrary accounts; multi-owner clears per account', () async {
    SecureProp.legacyApart = false;
    addTearDown(() => SecureProp.legacyApart = null);

    // Per-account in-memory homebase so u1 and u2 have distinct remote keys.
    final files = <String, (String, List<int>)>{};
    final userKeys = <String, Map<String, dynamic>>{};
    var currentUid = 'u1';
    var version = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      final res = r.response;
      final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
      if (r.uri.path == '/v2/keys') {
        res.headers.contentType = ContentType.json;
        if (r.method == 'GET') {
          res.write(jsonEncode({'data': userKeys[currentUid] ?? {'next_seq': 1}}));
        } else if (r.method == 'PUT') {
          final parsed = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
          userKeys[currentUid] = {
            'recipient': parsed['recipient'],
            'signing_key': parsed['signing_key'],
            'prev_signing_key': parsed['signing_key'],
            'next_seq': (parsed['seq'] as int) + 1,
          };
          res.write(jsonEncode({'data': null}));
        }
        await res.close();
        return;
      }
      if (r.uri.pathSegments.length == 4 && r.uri.pathSegments[0] == 'v2' && r.uri.pathSegments[1] == 'sync') {
        final key = '$currentUid:${r.uri.pathSegments[2]}/${r.uri.pathSegments[3]}';
        final entry = files[key];
        switch (r.method) {
          case 'GET':
            if (entry == null) {
              res.statusCode = 404;
            } else {
              res.headers.set('ETag', '"${entry.$1}"');
              res.add(entry.$2);
            }
          case 'PUT':
            final etag = 'e${++version}';
            files[key] = (etag, body);
            res
              ..statusCode = 204
              ..headers.set('ETag', '"$etag"');
          default:
            res.statusCode = 404;
        }
        await res.close();
        return;
      }
      res.statusCode = 404;
      await res.close();
    });

    final base = Uri.parse('http://127.0.0.1:${server.port}');
    final tokenJson = jsonEncode({
      'access': 'a1',
      'refresh': 'r1',
      'expires_at': DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    });
    final keyA = SyncKeyring.generateSecretKey();
    final keyB = SyncKeyring.generateSecretKey();
    final now = DateTime.fromMillisecondsSinceEpoch(0);
    LkcClient clientFor(String uid) => LkcClient(
      oidc: LkcOidc(clientId: 'test', redirectUrl: 'test://auth/callback', issuer: base.resolve('/auth/v1/')),
      baseUrl: base,
      cache: LkcMemoryCache(),
    )..user.value = LkcUser(id: uid, name: uid, group: 'user', createdAt: now, updatedAt: now);

    // Seed both u1 and u2 remote 2FA account keys sealed under (pw, keyB).
    FlutterSecureStorage.setMockInitialValues({'lkcToken': tokenJson, 'bakPwd': 'pw', 'syncSecretKey': keyB});
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    currentUid = 'u1';
    expect(await clientFor('u1').ensurePersonalAuth('test'), isTrue);
    currentUid = 'u2';
    expect(await clientFor('u2').ensurePersonalAuth('test'), isTrue);

    // (a1) Explicit unowned intent: u2 proving keyB opens u2's remote MUST NOT clear unowned: true.
    for (final ringReady in [true, false]) {
      final unownedPending = jsonEncode({
        'ext-intent:lkc-account-key': jsonEncode({'epoch': 0, 'pwd': keyA, 'owners': <String>[], 'unowned': true}),
      });
      FlutterSecureStorage.setMockInitialValues({
        'lkcToken': tokenJson,
        'bakPwd': 'pw',
        'syncSecretKey': keyA,
        'syncKeyPending': unownedPending,
      });
      SecureProp.resetRateLimits();
      SyncKeyring.resetForTest();
      if (ringReady) SyncKeyring.init(label: 'Test sync key');

      currentUid = 'u2';
      await expectLater(clientFor('u2').importSecretKey(keyB, replacing: keyA), throwsA(anything));
      expect(await SecureStoreProps.syncSecretKey.read(limited: false), keyA);
      final after = await SyncKeyring.externalAccountKeyIntent();
      expect(after, isNotNull);
      expect(after!.key, keyA);
      expect(after.owners, isEmpty);
      expect(after.unowned, isTrue);
    }

    // (a2) Legacy intent format `{"epoch":0,"pwd":"<keyA>"}` (omits owners/unowned):
    //      externalAccountKeyIntent parses as unowned: true, owners: empty (NOT null),
    //      and u2 cannot clear it.
    final legacyPending = jsonEncode({
      'ext-intent:lkc-account-key': jsonEncode({'epoch': 0, 'pwd': keyA}),
    });
    FlutterSecureStorage.setMockInitialValues({
      'lkcToken': tokenJson,
      'bakPwd': 'pw',
      'syncSecretKey': keyA,
      'syncKeyPending': legacyPending,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    final parsedLegacy = await SyncKeyring.externalAccountKeyIntent();
    expect(parsedLegacy, isNotNull);
    expect(parsedLegacy!.key, keyA);
    expect(parsedLegacy.owners, isEmpty);
    expect(parsedLegacy.unowned, isTrue);

    currentUid = 'u2';
    await expectLater(clientFor('u2').importSecretKey(keyB, replacing: keyA), throwsA(anything));
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), keyA);
    final afterLegacy = await SyncKeyring.externalAccountKeyIntent();
    expect(afterLegacy, isNotNull);
    expect(afterLegacy!.key, keyA);
    expect(afterLegacy.owners, isEmpty);
    expect(afterLegacy.unowned, isTrue);

    // (b) Multi-owner ['u1', 'u2']: u1 clears only u1 while keeping u2 protected;
    //     once u2 also proves keyB, the intent clears and import succeeds.
    for (final ringReady in [true, false]) {
      final multiPending = jsonEncode({
        'ext-intent:lkc-account-key': jsonEncode({
          'epoch': 0,
          'pwd': keyA,
          'owners': ['u1', 'u2'],
          'unowned': false,
        }),
      });
      FlutterSecureStorage.setMockInitialValues({
        'lkcToken': tokenJson,
        'bakPwd': 'pw',
        'syncSecretKey': keyA,
        'syncKeyPending': multiPending,
      });
      SecureProp.resetRateLimits();
      SyncKeyring.resetForTest();
      if (ringReady) SyncKeyring.init(label: 'Test sync key');

      currentUid = 'u1';
      await expectLater(clientFor('u1').importSecretKey(keyB, replacing: keyA), throwsA(anything));
      expect(await SecureStoreProps.syncSecretKey.read(limited: false), keyA);
      final remaining = await SyncKeyring.externalAccountKeyIntent();
      expect(remaining, isNotNull);
      expect(remaining!.key, keyA);
      expect(remaining.owners, {'u2'});
      expect(remaining.unowned, isFalse);

      currentUid = 'u2';
      await clientFor('u2').importSecretKey(keyB, replacing: keyA);
      expect(await SecureStoreProps.syncSecretKey.read(limited: false), keyB);
      expect(await SyncKeyring.externalAccountKeyIntent(), isNull);
    }
  });

  test('clearExternalAccountKeyIntentWithoutKeys coordinates with concurrent SyncKeyring.init and delegates when ready', () async {
    SecureProp.legacyApart = false;
    addTearDown(() {
      SecureProp.legacyApart = null;
      SyncKeyring.debugDuringClearExternalIntent = null;
      SyncKeyring.debugDuringImport = null;
    });
    final keyA = SyncKeyring.generateSecretKey();
    final keyB = SyncKeyring.generateSecretKey();
    final pendingJson = jsonEncode({
      'ext-intent:lkc-account-key': jsonEncode({
        'epoch': 0,
        'pwd': keyA,
        'owners': ['u1'],
        'unowned': false,
      }),
    });

    // 1. Concurrent SyncKeyring.init() + _said call during pre-init clear must
    //    wait behind the _importing barrier until storage mutation completes.
    FlutterSecureStorage.setMockInitialValues({
      'bakPwd': 'pw',
      'syncSecretKey': keyA,
      'syncKeyPending': pendingJson,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    Future<void>? concurrentStore;
    var storeCompleted = false;
    SyncKeyring.debugDuringClearExternalIntent = () async {
      SyncKeyring.init(label: 'Test sync key');
      concurrentStore = SyncKeyring.storeSecretKey(keyB, replacing: keyA).whenComplete(() {
        storeCompleted = true;
      });
      await pumpEventQueue();
      expect(storeCompleted, isFalse, reason: '_said must wait for pre-init intent clear to finish');
    };
    await SyncKeyring.clearExternalAccountKeyIntentWithoutKeys(keyA, account: 'u1');
    SyncKeyring.debugDuringClearExternalIntent = null;
    await concurrentStore;
    expect(storeCompleted, isTrue);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), keyB);
    expect(await SyncKeyring.externalAccountKeyIntent(), isNull);

    // 2. When SyncKeyring is already initialized (and Rust has hydrated
    //    recovered_external_commit), clearExternalAccountKeyIntentWithoutKeys
    //    delegates to _ring without deadlocking or leaving stale Rust state.
    FlutterSecureStorage.setMockInitialValues({
      'bakPwd': 'pw',
      'syncSecretKey': keyA,
      'syncKeyPending': pendingJson,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'Test sync key');
    // Force Rust to hydrate recovered_external_commit for keyA/u1 in memory.
    await SyncKeyring.clearExternalSecretKeyCommit(keyA, account: 'other-user');
    final hydrated = await SyncKeyring.externalAccountKeyIntent();
    expect(hydrated, isNotNull);
    expect(hydrated!.key, keyA);
    expect(hydrated.owners, {'u1'});
    expect(hydrated.unowned, isFalse);

    await SyncKeyring.clearExternalAccountKeyIntentWithoutKeys(keyA, account: 'u1');
    expect(await SyncKeyring.externalAccountKeyIntent(), isNull);
    await SyncKeyring.storeSecretKey(keyB, replacing: keyA);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), keyB);

    // 3. When SyncKeyring.init() runs while clearExternalAccountKeyIntentWithoutKeys
    //    is queued behind another pre-init _slotLock holder, the inner `if (ready)`
    //    recheck delegates cleanly to _ring without deadlocking.
    FlutterSecureStorage.setMockInitialValues({
      'bakPwd': 'pw',
      'syncSecretKey': keyA,
      'syncKeyPending': pendingJson,
    });
    SecureProp.resetRateLimits();
    SyncKeyring.resetForTest();
    Future<void>? queuedClear;
    SyncKeyring.debugDuringImport = () async {
      queuedClear = SyncKeyring.clearExternalAccountKeyIntentWithoutKeys(keyA, account: 'u1');
      SyncKeyring.init(label: 'Test sync key');
    };
    await SyncKeyring.storeSecretKey(keyA, replacing: keyA);
    SyncKeyring.debugDuringImport = null;
    await queuedClear;
    expect(await SyncKeyring.externalAccountKeyIntent(), isNull);
    await SyncKeyring.storeSecretKey(keyB, replacing: keyA);
    expect(await SecureStoreProps.syncSecretKey.read(limited: false), keyB);
  });
}

/// Waits for the fixture's [arrived], failing with [what] when [op] ends
/// first or neither comes in time.
Future<void> _reach(String what, Future<void> arrived, Future<Object?> op) async {
  final reached = await Future.any([
    arrived.then((_) => true),
    op.then((_) => false, onError: (Object _) => false),
  ]).timeout(const Duration(seconds: 5), onTimeout: () => fail('$what: timed out'));
  if (!reached) fail('$what: finished before its request');
}

final class _ReadOnlyKeyFile implements SyncKeyFile {
  final String _id;
  final Uint8List _body;
  _ReadOnlyKeyFile(this._id, this._body);

  @override
  String get id => _id;

  @override
  Future<({Uint8List body, String version})?> read() async => (body: _body, version: 'v1');

  @override
  Future<String?> write(Uint8List body, {required String? ifVersion}) async => null;

  @override
  Future<bool> canCreate() async => false;
}

/// [key] stored over whatever is held as it is called: what the person was
/// shown.
Future<void> _storeOverHeld(String key) async =>
    SyncKeyring.storeSecretKey(key, replacing: await SecureStoreProps.syncSecretKey.read(limited: false));

/// Homebase's keys and sync files of [uid], in memory, on loopback.
final class _SignedHomebase {
  _SignedHomebase._(this.base);

  final Uri base;
  final files = <String, (String etag, List<int> body, ({String signer, String pk, String sig, String? ver})? signed)>{};
  final userKeys = <String, Map<String, Object?>>{};
  var _version = 0;

  /// Closed at the test's end; [beforeGet] is awaited before each file read
  /// is answered.
  static Future<_SignedHomebase> start(String uid, {Future<void> Function(String rest)? beforeGet}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final h = _SignedHomebase._(Uri.parse('http://127.0.0.1:${server.port}'));
    server.listen((r) async {
      final body = await r.fold<List<int>>([], (a, b) => a..addAll(b));
      final res = r.response;
      final path = r.uri.path;
      if (path == '/v2/keys') {
        res.headers.contentType = ContentType.json;
        if (r.method == 'GET') {
          final existing = h.userKeys[uid] ?? {'recipient': null, 'signing_key': null, 'next_seq': 1, 'prev_signing_key': null};
          res.write(jsonEncode({'data': existing}));
        } else if (r.method == 'PUT') {
          final parsed = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
          final prev = h.userKeys[uid]?['signing_key'] ?? parsed['signing_key'];
          h.userKeys[uid] = {
            'recipient': parsed['recipient'],
            'signing_key': parsed['signing_key'],
            'prev_signing_key': prev,
            'next_seq': (parsed['seq'] as int) + 1,
          };
          res.write(jsonEncode({'data': null}));
        } else {
          res.write(jsonEncode({'code': 0}));
        }
        await res.close();
        return;
      }
      const prefix = '/v2/sync/';
      if (path.startsWith(prefix)) {
        final rest = path.substring(prefix.length);
        final key = '$uid:$rest';
        final entry = h.files[key];
        switch (r.method) {
          case 'HEAD':
            if (entry == null) {
              res.statusCode = 404;
            } else {
              res
                ..statusCode = 200
                ..headers.set('ETag', '"${entry.$1}"');
            }
          case 'GET':
            await beforeGet?.call(rest);
            final entry = h.files[key];
            if (entry == null) {
              res.statusCode = 404;
            } else {
              res.headers.set('ETag', '"${entry.$1}"');
              if (entry.$3 case final s?) {
                res.headers
                  ..set('X-Signer', s.signer)
                  ..set('X-Signing-Key', s.pk)
                  ..set('X-Signature', s.sig);
                if (s.ver != null) res.headers.set('X-Sync-Version', s.ver!);
              }
              res.add(entry.$2);
            }
          case 'PUT':
            final etag = 'e${++h._version}';
            final sigHdr = r.headers.value('x-signature');
            final pk = h.userKeys[uid]?['signing_key'] as String?;
            final signed = (sigHdr != null && pk != null)
                ? (signer: uid, pk: pk, sig: sigHdr, ver: r.headers.value('x-sync-version'))
                : null;
            h.files[key] = (etag, body, signed);
            res
              ..statusCode = 204
              ..headers.set('ETag', '"$etag"');
          default:
            res.statusCode = 404;
        }
        await res.close();
        return;
      }
      res.statusCode = 404;
      await res.close();
    });
    return h;
  }
}
