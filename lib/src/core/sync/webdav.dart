part of 'base.dart';

final class Webdav implements RemoteStorage<String> {
  Webdav({this.prefix = defaultPrefix, this.client});

  /// {@template webdav_prefix}
  /// Some WebDAV provider only support non-root path
  /// {@endtemplate}
  static const defaultPrefix = 'lpkt-apps/';

  /// The prefix of the path.
  ///
  /// - Defaults to [defaultPrefix].
  ///
  /// {@macro webdav_prefix}
  String prefix;

  /// The WebDAV client.
  ///
  /// {@template webdav_client}
  /// You should call [init] before using this.
  /// {@endtemplate}
  WebdavClient? client;

  static final shared = Webdav();

  static Future<void> initShared() async {
    String? pwd;
    try {
      pwd = await SecureStoreProps.webdavPwd.read();
    } catch (e) {
      dprint('Failed to read migrated WebDAV password: $e');
    }
    // ignore: deprecated_member_use_from_same_package
    pwd ??= PrefProps.webdavPwd.get();
    shared.client = WebdavClient.basicAuth(
      url: PrefProps.webdavUrl.get() ?? '',
      user: PrefProps.webdavUser.get() ?? '',
      pwd: pwd ?? '',
    );
  }

  /// Formats [e] as a concise single-line summary without dumping raw response
  /// payloads (such as full HTML error pages). Returns null when [e] carries no
  /// status or message.
  static String? formatError(WebdavException<Object?> e) {
    final status = [
      if (e.statusCode != null) '${e.statusCode}',
      if (e.statusMessage case final sm? when sm.trim().isNotEmpty) sm.trim(),
    ].join(' ');
    final detail = e.message.trim();
    if (status.isEmpty && detail.isEmpty) return null;
    if (status.isEmpty) return detail;
    if (detail.isEmpty) return status;
    return '$status · $detail';
  }

  /// Extracts the HTTP status code from a WebDAV or Dio error, if present.
  static int? statusCodeOf(Object e) => switch (e) {
    WebdavException(:final statusCode) => statusCode,
    DioException(:final response) => response?.statusCode,
    _ => null,
  };

  /// Whether HTTP [status] indicates a missing resource or missing ancestor
  /// collection on read-only queries (some servers such as Nutstore answer
  /// `409 Conflict` when a parent folder has not been created yet, or
  /// `410 Gone`).
  static bool isMissingStatus(int? status) =>
      status == HttpStatus.notFound ||
      status == HttpStatus.conflict ||
      status == HttpStatus.gone;

  static String _parentDirOf(String path) {
    final normalized = path.replaceAll(RegExp(r'^/+|/+$'), '');
    final slash = normalized.lastIndexOf('/');
    return slash < 0 ? '' : '${normalized.substring(0, slash)}/';
  }

  /// Whether a failed `DELETE` [error] indicates that [targetPath] (or one of
  /// its ancestor collections) is already absent rather than a live resource
  /// whose deletion failed.
  ///
  /// `404` and `410` return `true` immediately. `409 Conflict` is verified via
  /// `PROPFIND` so a failed delete of an existing resource or a server-wide
  /// `409` outage is never silently ignored:
  /// - `PROPFIND targetPath` returning 404/410 -> `true`.
  /// - `PROPFIND targetPath` returning 2xx (including empty/mismatched
  ///   multistatus) or any non-409 error -> `false`.
  /// - `PROPFIND targetPath` returning 409 -> probes the parent collection
  ///   (fails closed when [targetPath] is directly under the root with no
  ///   intermediate collection): parent 404/410 -> `true`; parent 2xx or
  ///   non-409 error -> `false`; parent 409 (e.g. Nutstore `AncestorsNotFound`
  ///   for a missing grandparent) -> probes `/` to distinguish a healthy
  ///   endpoint (2xx) or deleted base collection (404/410) from a global 409
  ///   outage (409/error -> `false`).
  static Future<bool> isAbsentDeleteError(
    WebdavClient client,
    Object error, {
    required String targetPath,
  }) async {
    final status = statusCodeOf(error);
    if (status == HttpStatus.notFound || status == HttpStatus.gone) {
      return true;
    }
    if (status != HttpStatus.conflict) return false;
    try {
      await client.readProps(targetPath);
      return false;
    } catch (e) {
      final probe = statusCodeOf(e);
      if (probe == HttpStatus.notFound || probe == HttpStatus.gone) {
        return true;
      }
      if (probe != HttpStatus.conflict) return false;
    }
    final parentDir = _parentDirOf(targetPath);
    if (parentDir.isEmpty) return false;
    try {
      await client.readProps(parentDir);
      return false;
    } catch (e) {
      final probe = statusCodeOf(e);
      if (probe == HttpStatus.notFound || probe == HttpStatus.gone) {
        return true;
      }
      if (probe != HttpStatus.conflict) return false;
    }
    try {
      await client.readProps('/');
      return true;
    } catch (e) {
      final root = statusCodeOf(e);
      return root == HttpStatus.notFound || root == HttpStatus.gone;
    }
  }

  /// Instance helper for [isAbsentDeleteError] scoped to this [Webdav]'s
  /// [client] and [prefix].
  Future<bool> isAbsentDeleteErrorFor(Object error, String relativePath) async {
    final status = statusCodeOf(error);
    if (status == HttpStatus.notFound || status == HttpStatus.gone) {
      return true;
    }
    final c = client;
    if (c == null) return false;
    final safe = _requireSafeRelativePath(relativePath);
    return isAbsentDeleteError(c, error, targetPath: prefix + safe);
  }

  /// Verifies that [url] speaks WebDAV under [prefix] with [user]/[pwd].
  ///
  /// Uses `PROPFIND` rather than `OPTIONS` (`ping`), because plain HTTP roots
  /// commonly answer `OPTIONS` with 200 while rejecting WebDAV methods with
  /// 405. When [prefix] does not exist yet (404/409/410), probes the base
  /// collection instead.
  static Future<void> test(
    String url,
    String user,
    String pwd, {
    String prefix = defaultPrefix,
    Duration timeout = const Duration(seconds: 15),
    CancelToken? cancelToken,
  }) async {
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw FormatException('Invalid WebDAV URL', url);
    }
    final client = WebdavClient.basicAuth(
      url: trimmed,
      user: user,
      pwd: pwd,
      options: WebdavOptions(
        connectTimeout: timeout,
        sendTimeout: timeout,
        receiveTimeout: timeout,
      ),
    );
    WebdavFile? probed;
    try {
      probed = await client.readProps(prefix, cancelToken: cancelToken);
    } on WebdavException catch (e) {
      if (!isMissingStatus(e.statusCode)) rethrow;
    }
    probed ??= await client.readProps('/', cancelToken: cancelToken);
    if (probed == null || !probed.isDir) {
      throw WebdavException(message: 'Endpoint is not a WebDAV directory');
    }
  }

  static final _controlChars = RegExp(r'[\x00-\x1F\x7F]');

  static bool _isSafeSegment(String segment) =>
      segment.isNotEmpty &&
      segment != '.' &&
      segment != '..' &&
      !segment.contains('/') &&
      !segment.contains(r'\') &&
      !segment.contains(':') &&
      !segment.endsWith(' ') &&
      !segment.endsWith('.') &&
      !_controlChars.hasMatch(segment);

  static bool _isSafeEntryName(String name) => _isSafeSegment(name);

  static String _requireSafeRelativePath(String relativePath) {
    if (relativePath.isEmpty ||
        relativePath.startsWith('/') ||
        relativePath.contains(r'\') ||
        _controlChars.hasMatch(relativePath)) {
      throw ArgumentError.value(
        relativePath,
        'relativePath',
        'Invalid WebDAV relative path',
      );
    }
    for (final segment in relativePath.split('/')) {
      if (!_isSafeSegment(segment)) {
        throw ArgumentError.value(
          relativePath,
          'relativePath',
          'Path traversal is not allowed',
        );
      }
    }
    return relativePath;
  }

  /// {@macro webdav_client}
  @override
  Future<void> upload({
    required String relativePath,
    String? localPath,
  }) async {
    final safe = _requireSafeRelativePath(relativePath);
    return client!.writeFile(
      localPath ?? Paths.doc.joinPath(safe),
      prefix + safe,
    );
  }

  /// {@macro webdav_client}
  @override
  Future<void> delete(String relativePath) async {
    final safe = _requireSafeRelativePath(relativePath);
    return client!.remove(prefix + safe);
  }

  /// {@macro webdav_client}
  @override
  Future<void> download({
    required String relativePath,
    String? localPath,
  }) async {
    final safe = _requireSafeRelativePath(relativePath);
    return client!.readFile(
      prefix + safe,
      localPath ?? Paths.doc.joinPath(safe),
    );
  }

  /// Check if a file exists in WebDAV storage
  @override
  Future<bool> exists(String relativePath) async {
    final safe = _requireSafeRelativePath(relativePath);
    try {
      return await client!.exists(prefix + safe);
    } on WebdavException catch (e) {
      // How some servers say that the folder it would be in is not there.
      if (isMissingStatus(e.statusCode)) {
        return false;
      }
      rethrow;
    }
  }

  @override
  String get identity => '${client?.url ?? ''}|$prefix';

  /// The ETag, and nothing else.
  ///
  /// There was a modification-time-and-size fallback here for servers that
  /// send no ETag, and it is the wrong kind of weak. `getlastmodified` is an
  /// HTTP date — **one second of resolution** — so a write that lands in the
  /// same second as the one already recorded, at the same length, reads as no
  /// change at all and the sync is skipped. That is a missed update, which is
  /// the failure this check must not have. Answering null costs those servers
  /// the shortcut and nothing else.
  @override
  Future<String?> versionTag(String relativePath) async {
    try {
      final safe = _requireSafeRelativePath(relativePath);
      final eTag = (await client!.readProps(prefix + safe))?.eTag;
      return eTag == null || eTag.isEmpty ? null : eTag;
    } on ArgumentError {
      rethrow;
    } catch (e) {
      Loggers.app.warning('WebDAV version tag', e);
      return null;
    }
  }

  /// {@macro webdav_client}
  @override
  Future<List<String>> list() async {
    final List<WebdavFile> list;
    try {
      list = await client!.readDir(prefix);
    } on WebdavException catch (e) {
      if (isMissingStatus(e.statusCode)) return const [];
      rethrow;
    }
    final names = <String>[];
    for (final item in list) {
      final name = item.name;
      if (item.isDir || !_isSafeEntryName(name)) continue;
      names.add(name);
    }
    return names;
  }
}
