import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show RequestOptions, Response;
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/src/core/sync/log/host.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

/// [Webdav] against a server that answers as OpenList does: a name with a bare
/// `%` sent as is in its `href` (flutter_server_box#1825), which made the
/// listing throw and a restore impossible.
void main() {
  late HttpServer server;
  final requests = <String>[];

  setUp(() async {
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add('${request.method} ${request.uri.path}');
      await request.drain<void>();
      final response = request.response;
      switch (request.method) {
        case 'PROPFIND':
          response.statusCode = 207;
          response.headers.contentType = ContentType('application', 'xml');
          response.write(_listing);
        case 'GET':
          response.write('{}');
        default:
          response.statusCode = HttpStatus.created;
      }
      await response.close();
    });
  });

  tearDown(() => server.close(force: true));

  Webdav storage() => Webdav(
    client: WebdavClient.basicAuth(
      url: 'http://127.0.0.1:${server.port}/dav/',
      user: 'user',
      pwd: 'pwd',
    ),
  );

  test('a name with a bare % lists rather than failing the whole folder', () async {
    final names = await storage().list();

    expect(names, unorderedEquals(['srvbox_bak_1.json', '100%.txt']));
  });

  test('files stay where earlier versions put them', () async {
    final dir = await Directory.systemTemp.createTemp('webdav-storage-');
    addTearDown(() => dir.delete(recursive: true));
    final local = '${dir.path}/a.json';
    await File(local).writeAsString('{}');

    await storage().upload(relativePath: 'a.json', localPath: local);
    await storage().download(relativePath: 'a.json', localPath: local);

    expect(requests, containsAll(['PUT /dav/lpkt-apps/a.json', 'GET /dav/lpkt-apps/a.json']));
  });

  test('exists tells absent from not known', () async {
    var status = HttpStatus.notFound;
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => other.close(force: true));
    other.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = status;
      if (status == 207) {
        request.response.headers.contentType = ContentType('application', 'xml');
        request.response.write(_fileProp);
      }
      await request.response.close();
    });
    final storage = Webdav(
      client: WebdavClient.basicAuth(
        url: 'http://127.0.0.1:${other.port}/dav/',
        user: 'user',
        pwd: 'pwd',
      ),
    );

    status = 207;
    expect(await storage.exists('a.json'), isTrue, reason: '207');

    // 409/410: its folder is not there either, or the resource is gone.
    for (status in [HttpStatus.notFound, HttpStatus.conflict, HttpStatus.gone]) {
      expect(await storage.exists('a.json'), isFalse, reason: '$status');
    }
    for (status in [HttpStatus.tooManyRequests, HttpStatus.serviceUnavailable, HttpStatus.unauthorized]) {
      await expectLater(storage.exists('a.json'), throwsA(isA<WebdavException<Object?>>()), reason: '$status');
    }
    await other.close(force: true);
    await expectLater(storage.exists('a.json'), throwsA(anything));
  });

  group('Webdav.test', () {
    test('rejects invalid URLs without issuing a request', () async {
      await expectLater(Webdav.test('', 'u', 'p'), throwsFormatException);
      await expectLater(Webdav.test('ftp://example.com/dav/', 'u', 'p'), throwsFormatException);
      await expectLater(Webdav.test('https://', 'u', 'p'), throwsFormatException);
    });

    test('rejects a plain HTTP root whose OPTIONS answers 200 but PROPFIND answers 405', () async {
      final nonDav = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => nonDav.close(force: true));
      nonDav.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        if (request.method == 'OPTIONS') {
          res.statusCode = HttpStatus.ok;
        } else {
          res.statusCode = HttpStatus.methodNotAllowed;
        }
        await res.close();
      });

      await expectLater(
        Webdav.test('http://127.0.0.1:${nonDav.port}/', 'u', 'p'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 405)),
      );
    });

    test('rejects 401 unauthorized responses', () async {
      final authed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => authed.close(force: true));
      authed.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set(HttpHeaders.wwwAuthenticateHeader, 'Basic realm="dav"');
        await request.response.close();
      });

      await expectLater(
        Webdav.test('http://127.0.0.1:${authed.port}/dav/', 'u', 'wrong'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 401)),
      );
    });

    test('rejects non-WebDAV HTML returned with 200 OK', () async {
      final htmlServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => htmlServer.close(force: true));
      htmlServer.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.html
          ..write('<html><body>hello</body></html>');
        await request.response.close();
      });

      await expectLater(
        Webdav.test('http://127.0.0.1:${htmlServer.port}/', 'u', 'p'),
        throwsA(isA<WebdavException<Object?>>()),
      );
    });

    test('succeeds on an existing prefix collection', () async {
      await Webdav.test('http://127.0.0.1:${server.port}/dav/', 'user', 'pwd');
      expect(requests, ['PROPFIND /dav/lpkt-apps/']);
    });

    test('falls back to base collection when prefix returns 404 on a fresh server', () async {
      final seen = <String>[];
      final fresh = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fresh.close(force: true));
      fresh.listen((request) async {
        seen.add('${request.method} ${request.uri.path}');
        await request.drain<void>();
        final res = request.response;
        if (request.uri.path == '/dav/lpkt-apps/') {
          res.statusCode = HttpStatus.notFound;
        } else if (request.method == 'PROPFIND' && request.uri.path == '/dav/') {
          res.statusCode = 207;
          res.headers.contentType = ContentType('application', 'xml');
          res.write(_rootProp);
        } else {
          res.statusCode = HttpStatus.methodNotAllowed;
        }
        await res.close();
      });

      await Webdav.test('http://127.0.0.1:${fresh.port}/dav/', 'user', 'pwd');
      expect(seen, ['PROPFIND /dav/lpkt-apps/', 'PROPFIND /dav/']);
    });

    test('still rejects when prefix returns 404 and base returns 405', () async {
      final partial = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => partial.close(force: true));
      partial.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        res.statusCode = request.uri.path.contains('lpkt-apps')
            ? HttpStatus.notFound
            : HttpStatus.methodNotAllowed;
        await res.close();
      });

      await expectLater(
        Webdav.test('http://127.0.0.1:${partial.port}/', 'user', 'pwd'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 405)),
      );
    });

    test('accepts URLs without trailing slash, with surrounding spaces, and empty credentials', () async {
      await Webdav.test('  http://127.0.0.1:${server.port}/dav  ', '', '');
      expect(requests, ['PROPFIND /dav/lpkt-apps/']);
    });

    test('rejects an empty multistatus XML response where readProps returns null', () async {
      final emptyDav = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => emptyDav.close(force: true));
      emptyDav.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = 207
          ..headers.contentType = ContentType('application', 'xml')
          ..write('<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"/>');
        await request.response.close();
      });

      await expectLater(
        Webdav.test('http://127.0.0.1:${emptyDav.port}/dav/', 'u', 'p'),
        throwsA(isA<WebdavException<Object?>>()),
      );
    });

    test('rejects a non-directory file endpoint even when PROPFIND returns 207', () async {
      final fileDav = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fileDav.close(force: true));
      fileDav.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = 207
          ..headers.contentType = ContentType('application', 'xml')
          ..write(_fileProp);
        await request.response.close();
      });

      await expectLater(
        Webdav.test('http://127.0.0.1:${fileDav.port}/dav/srvbox_bak_v4.age', 'u', 'p'),
        throwsA(isA<WebdavException<Object?>>()),
      );
    });

    test('falls back to base collection when prefix returns 207 with embedded 404', () async {
      final seen = <String>[];
      final embedded404 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => embedded404.close(force: true));
      embedded404.listen((request) async {
        seen.add('${request.method} ${request.uri.path}');
        await request.drain<void>();
        final res = request.response;
        res.statusCode = 207;
        res.headers.contentType = ContentType('application', 'xml');
        res.write(request.uri.path == '/dav/lpkt-apps/' ? _embedded404Prop : _rootProp);
        await res.close();
      });

      await Webdav.test('http://127.0.0.1:${embedded404.port}/dav/', 'user', 'pwd');
      expect(seen, ['PROPFIND /dav/lpkt-apps/', 'PROPFIND /dav/']);
    });

    test('aborts in-flight probe when CancelToken is cancelled', () async {
      final hanging = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final hold = Completer<void>();
      addTearDown(() async {
        if (!hold.isCompleted) hold.complete();
        await hanging.close(force: true);
      });
      hanging.listen((request) async {
        await request.drain<void>();
        await hold.future;
        try {
          await request.response.close();
        } catch (_) {}
      });

      final cancel = CancelToken();
      final future = Webdav.test(
        'http://127.0.0.1:${hanging.port}/dav/',
        'user',
        'pwd',
        cancelToken: cancel,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancel.cancel('user cancelled');

      await expectLater(
        future,
        throwsA(isA<DioException>().having((e) => e.type, 'type', DioExceptionType.cancel)),
      );
    });

    test('isRemoteFailure treats WebdavException 4xx as remote rather than host defect', () {
      expect(
        isRemoteFailure(WebdavException<String>(message: 'Method not allowed', statusCode: 405)),
        isTrue,
      );
      expect(
        isRemoteFailure(WebdavException<String>(message: 'Unauthorized', statusCode: 401)),
        isTrue,
      );
    });

    test('formatError and syncReply return concise text without HTML body and null when empty', () async {
      final resp = Response<String>(
        requestOptions: RequestOptions(path: '/lpkt-apps/'),
        statusCode: 405,
        statusMessage: 'Method Not Allowed',
        data: '<html><body>405 Method Not Allowed</body></html>',
      );
      final err = WebdavException<String>(
        message: 'WebDAV operation failed',
        statusCode: 405,
        statusMessage: 'Method Not Allowed',
        response: resp,
      );
      expect(Webdav.formatError(err), '405 Method Not Allowed · WebDAV operation failed');
      expect(Webdav.formatError(err), isNot(contains('<html>')));

      final reply = await syncReply<void>(() => Future<void>.error(err));
      expect(reply.errorKind, 'remote');
      expect(reply.error, '405 Method Not Allowed · WebDAV operation failed');
      expect(reply.error, isNot(contains('<html>')));

      expect(Webdav.formatError(WebdavException<Object?>(message: '   ')), isNull);
    });
  });

  group('path traversal defenses', () {
    test('Webdav.list drops traversal displaynames and operations reject traversal paths', () async {
      final traversalServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => traversalServer.close(force: true));
      traversalServer.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = 207
          ..headers.contentType = ContentType('application', 'xml')
          ..write('''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/lpkt-apps/good.bak</D:href>
    <D:propstat><D:prop><D:displayname>good.bak</D:displayname><D:resourcetype/></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/lpkt-apps/evil</D:href>
    <D:propstat><D:prop><D:displayname>../../.ssh/authorized_keys</D:displayname><D:resourcetype/></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/lpkt-apps/evil2</D:href>
    <D:propstat><D:prop><D:displayname>..\\..\\evil.bat</D:displayname><D:resourcetype/></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>''');
        await request.response.close();
      });

      final webdav = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${traversalServer.port}/dav/',
          user: 'u',
          pwd: 'p',
        ),
      );
      expect(await webdav.list(), ['good.bak']);

      for (final bad in [
        '../evil',
        r'..\evil',
        '/abs',
        'a/../b',
        'a\x00b',
        'a\nb',
        '.. ',
        '. ',
        'C:evil',
        '',
      ]) {
        await expectLater(
          webdav.download(relativePath: bad),
          throwsArgumentError,
          reason: 'download must reject: $bad',
        );
        await expectLater(
          webdav.upload(relativePath: bad),
          throwsArgumentError,
          reason: 'upload must reject: $bad',
        );
        await expectLater(
          webdav.delete(bad),
          throwsArgumentError,
          reason: 'delete must reject: $bad',
        );
      }

      final syncFiles = WebdavSyncFiles(() => webdav, 'sync');
      expect(await syncFiles.list(''), hasLength(1));
      for (final bad in ['../outside', r'..\outside', 'sub/file', '..', '.', '']) {
        await expectLater(syncFiles.delete(bad), throwsArgumentError);
        await expectLater(syncFiles.read(bad), throwsArgumentError);
      }
    });
  });

  group('WebDAV missing-ancestor 409/410 handling (SERVERBOX-29O / SERVERBOX-29J)', () {
    test('Webdav.isMissingStatus recognizes 404, 409, and 410 only', () {
      for (final s in [HttpStatus.notFound, HttpStatus.conflict, HttpStatus.gone]) {
        expect(Webdav.isMissingStatus(s), isTrue, reason: '$s');
      }
      for (final s in [
        null,
        HttpStatus.ok,
        HttpStatus.unauthorized,
        HttpStatus.forbidden,
        HttpStatus.methodNotAllowed,
        HttpStatus.internalServerError,
      ]) {
        expect(Webdav.isMissingStatus(s), isFalse, reason: '$s');
      }
    });

    test('Webdav.test falls back to base collection when prefix returns 409 or 410', () async {
      for (final prefixStatus in [HttpStatus.conflict, HttpStatus.gone]) {
        final seen = <String>[];
        final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => srv.close(force: true));
        srv.listen((request) async {
          seen.add('${request.method} ${request.uri.path}');
          await request.drain<void>();
          final res = request.response;
          if (request.uri.path == '/dav/lpkt-apps/') {
            res.statusCode = prefixStatus;
          } else if (request.method == 'PROPFIND' && request.uri.path == '/dav/') {
            res.statusCode = 207;
            res.headers.contentType = ContentType('application', 'xml');
            res.write(_rootProp);
          } else {
            res.statusCode = HttpStatus.methodNotAllowed;
          }
          await res.close();
        });

        await Webdav.test('http://127.0.0.1:${srv.port}/dav/', 'user', 'pwd');
        expect(seen, ['PROPFIND /dav/lpkt-apps/', 'PROPFIND /dav/'], reason: '$prefixStatus');
      }
    });

    test('Webdav.list and WebdavSyncFiles treat 404/409/410 as absent and rethrow 401/500', () async {
      var status = HttpStatus.conflict;
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        // On a real Nutstore endpoint whose prefix folder does not exist yet,
        // the WebDAV root `/dav/` still responds 207 while missing subpaths
        // return 409 AncestorsNotFound.
        if (status == HttpStatus.conflict && request.method == 'PROPFIND' && request.uri.path == '/dav/') {
          res.statusCode = 207;
          res.headers.contentType = ContentType('application', 'xml');
          res.write(_rootProp);
        } else {
          res.statusCode = status;
        }
        await res.close();
      });

      final webdav = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${srv.port}/dav/',
          user: 'u',
          pwd: 'p',
        ),
      );
      final syncFiles = WebdavSyncFiles(() => webdav, 'srvbox_sync');

      for (status in [HttpStatus.notFound, HttpStatus.conflict, HttpStatus.gone]) {
        expect(await webdav.list(), isEmpty, reason: 'list $status');
        expect(await syncFiles.read('identity.age'), isNull, reason: 'read $status');
        expect(await syncFiles.list(''), isEmpty, reason: 'sync list $status');
        await syncFiles.delete('identity.age');
      }

      for (status in [HttpStatus.unauthorized, HttpStatus.internalServerError]) {
        await expectLater(webdav.list(), throwsA(isA<WebdavException<Object?>>()));
        await expectLater(syncFiles.read('identity.age'), throwsA(isA<WebdavException<Object?>>()));
        await expectLater(syncFiles.list(''), throwsA(isA<WebdavException<Object?>>()));
        await expectLater(syncFiles.delete('identity.age'), throwsA(isA<WebdavException<Object?>>()));
      }
    });

    test('WebdavSyncFiles.delete and isAbsentDeleteErrorFor handle 409 fail-closed edge cases', () async {
      var targetPropStatus = 207;
      var targetPropBody = '''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/lpkt-apps/srvbox_sync/seg-1.age</D:href>
    <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>4</D:getcontentlength></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>''';
      var parentPropStatus = 207;
      var rootPropStatus = 207;
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        if (request.method == 'DELETE') {
          res.statusCode = HttpStatus.conflict;
        } else if (request.method == 'PROPFIND' && request.uri.path.endsWith('seg-1.age')) {
          res.statusCode = targetPropStatus;
          if (targetPropStatus == 207) {
            res.headers.contentType = ContentType('application', 'xml');
            res.write(targetPropBody);
          }
        } else if (request.method == 'PROPFIND' && request.uri.path.endsWith('/srvbox_sync/')) {
          res.statusCode = parentPropStatus;
          if (parentPropStatus == 207) {
            res.headers.contentType = ContentType('application', 'xml');
            res.write('''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/lpkt-apps/srvbox_sync/</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>''');
          }
        } else if (request.method == 'PROPFIND' && request.uri.path == '/dav/') {
          res.statusCode = rootPropStatus;
          if (rootPropStatus == 207) {
            res.headers.contentType = ContentType('application', 'xml');
            res.write(_rootProp);
          }
        } else {
          res.statusCode = HttpStatus.notFound;
        }
        await res.close();
      });

      final webdav = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${srv.port}/dav/',
          user: 'u',
          pwd: 'p',
        ),
      );
      final syncFiles = WebdavSyncFiles(() => webdav, 'srvbox_sync');

      // Existing file cannot be deleted -> 409 must propagate.
      await expectLater(
        syncFiles.delete('seg-1.age'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );

      // 207 with empty multistatus (readProps returns null) fails closed -> 409 must propagate.
      targetPropBody = '<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:"/>';
      await expectLater(
        syncFiles.delete('seg-1.age'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );

      // 207 with malformed XML fails closed -> 409 must propagate.
      targetPropBody = 'not-xml';
      await expectLater(
        syncFiles.delete('seg-1.age'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );

      // Target PROPFIND returns 500 -> must propagate original 409.
      targetPropStatus = HttpStatus.internalServerError;
      await expectLater(
        syncFiles.delete('seg-1.age'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );

      // Target PROPFIND returns 409 while parent dir still exists (207) -> must propagate.
      targetPropStatus = HttpStatus.conflict;
      parentPropStatus = 207;
      await expectLater(
        syncFiles.delete('seg-1.age'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );

      // Target PROPFIND returns 409 while parent dir probe errors (500) -> must propagate.
      parentPropStatus = HttpStatus.internalServerError;
      await expectLater(
        syncFiles.delete('seg-1.age'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );

      // Global server/WAF 409 outage (target, parent, and root all return 409) -> must propagate.
      parentPropStatus = HttpStatus.conflict;
      rootPropStatus = HttpStatus.conflict;
      await expectLater(
        syncFiles.delete('seg-1.age'),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );

      // Target directly under WebDAV root (prefix == '') has no intermediate ancestor -> fail closed.
      final rootWebdav = Webdav(
        prefix: '',
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${srv.port}/dav/',
          user: 'u',
          pwd: 'p',
        ),
      );
      rootPropStatus = 207;
      expect(
        await rootWebdav.isAbsentDeleteErrorFor(
          WebdavException(message: 'Conflict', statusCode: HttpStatus.conflict),
          'seg-1.age',
        ),
        isFalse,
      );

      // Target PROPFIND returns 404 (already deleted concurrently) -> safely suppressed.
      targetPropStatus = HttpStatus.notFound;
      await syncFiles.delete('seg-1.age');

      // Target 409 + parent 404 (Nutstore when prefix exists, subfolder missing) -> safely suppressed.
      targetPropStatus = HttpStatus.conflict;
      parentPropStatus = HttpStatus.notFound;
      await syncFiles.delete('seg-1.age');

      // Target 409 + parent 409 + root 207 (Nutstore when prefix missing, root healthy) -> safely suppressed.
      parentPropStatus = HttpStatus.conflict;
      rootPropStatus = 207;
      await syncFiles.delete('seg-1.age');

      // Target 409 + parent 409 + root 404 (base collection deleted) -> safely suppressed.
      rootPropStatus = HttpStatus.notFound;
      await syncFiles.delete('seg-1.age');

      // Unconfigured client still recognizes 404/410 and fails closed on 409.
      final unconfigured = Webdav();
      expect(
        await unconfigured.isAbsentDeleteErrorFor(
          WebdavException(message: 'Not Found', statusCode: HttpStatus.notFound),
          'seg-1.age',
        ),
        isTrue,
      );
      expect(
        await unconfigured.isAbsentDeleteErrorFor(
          WebdavException(message: 'Conflict', statusCode: HttpStatus.conflict),
          'seg-1.age',
        ),
        isFalse,
      );
    });

    test('WebdavSyncFiles.write recreates folder and retries once when PUT returns 409', () async {
      var folderExists = false;
      var mkcolCount = 0;
      var putCount = 0;
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        if (request.method == 'MKCOL') {
          mkcolCount++;
          folderExists = true;
          res.statusCode = HttpStatus.created;
        } else if (request.method == 'PUT') {
          putCount++;
          if (putCount == 2) {
            // Simulate remote folder disappearing between `_createParent` and `PUT`.
            folderExists = false;
          }
          res.statusCode = folderExists ? HttpStatus.created : HttpStatus.conflict;
        } else {
          res.statusCode = HttpStatus.ok;
        }
        await res.close();
      });

      final webdav = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${srv.port}/dav/',
          user: 'u',
          pwd: 'p',
        ),
      );
      final syncFiles = WebdavSyncFiles(() => webdav, 'srvbox_sync');

      await syncFiles.write('identity.age', Uint8List.fromList([1]));
      final mkcolBefore = mkcolCount;
      await syncFiles.write('seg-1.age', Uint8List.fromList([2]));

      expect(putCount, 3);
      expect(mkcolCount, greaterThan(mkcolBefore));
    });

    test('WebdavSyncFiles.write rethrows when retry PUT still returns 409 or retry MKCOL fails', () async {
      var putCount = 0;
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv.close(force: true));
      srv.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        if (request.method == 'MKCOL') {
          res.statusCode = HttpStatus.created;
        } else if (request.method == 'PUT') {
          putCount++;
          res.statusCode = HttpStatus.conflict;
        } else {
          res.statusCode = HttpStatus.ok;
        }
        await res.close();
      });

      final webdav = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${srv.port}/dav/',
          user: 'u',
          pwd: 'p',
        ),
      );
      final syncFiles = WebdavSyncFiles(() => webdav, 'srvbox_sync');

      // Case 1: retry PUT still gets 409 -> rethrows after single retry (2 PUTs total).
      await expectLater(
        syncFiles.write('identity.age', Uint8List.fromList([1])),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 409)),
      );
      expect(putCount, 2);

      // Case 2: first PUT returns 409, then retry MKCOL returns 403 ->
      // rethrows 403 immediately without issuing a second PUT.
      var failNextMkcol = false;
      final srv2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => srv2.close(force: true));
      var putCount2 = 0;
      srv2.listen((request) async {
        await request.drain<void>();
        final res = request.response;
        if (request.method == 'MKCOL') {
          res.statusCode = failNextMkcol ? HttpStatus.forbidden : HttpStatus.created;
        } else if (request.method == 'PUT') {
          putCount2++;
          failNextMkcol = true;
          res.statusCode = HttpStatus.conflict;
        } else {
          res.statusCode = HttpStatus.ok;
        }
        await res.close();
      });
      final webdav2 = Webdav(
        client: WebdavClient.basicAuth(
          url: 'http://127.0.0.1:${srv2.port}/dav/',
          user: 'u',
          pwd: 'p',
        ),
      );
      final syncFiles2 = WebdavSyncFiles(() => webdav2, 'srvbox_sync');
      await expectLater(
        syncFiles2.write('seg-1.age', Uint8List.fromList([2])),
        throwsA(isA<WebdavException<Object?>>().having((e) => e.statusCode, 'statusCode', 403)),
      );
      expect(putCount2, 1);
    });
  });
}

const _rootProp = '''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>''';

const _fileProp = '''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/srvbox_bak_v4.age/lpkt-apps/</D:href>
    <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>42</D:getcontentlength></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>''';

const _embedded404Prop = '''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/lpkt-apps/</D:href>
    <D:status>HTTP/1.1 404 Not Found</D:status>
  </D:response>
</D:multistatus>''';

const _listing = '''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/lpkt-apps/</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/lpkt-apps/srvbox_bak_1.json</D:href>
    <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>2</D:getcontentlength></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/lpkt-apps/100%.txt</D:href>
    <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>1</D:getcontentlength></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/lpkt-apps/sub/</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
    <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>''';
