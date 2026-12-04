part of 'base.dart';

/// LK Cloud's sync (homebase's `/v2/sync/{app}`) as a backup destination.
///
/// Every write is conditional, on the version this device last read of the
/// file or on there being none, so a write another device beat is refused
/// with [RemoteChangedException], and [writtenTag] is the version a write
/// made. Answers carry homebase's clock, which [SyncClock] follows.
final class LkcRemoteStorage
    implements RemoteStorage<String>, ConditionalStorage {
  LkcRemoteStorage(this.client, this.app);

  final LkcClient client;

  /// Homebase's name of the app: `serverbox`, `gptbox`, …
  final String app;

  LkcSync? _sync;

  /// The version last read or written of each file, null when there is none.
  final _known = <String, String?>{};
  final _written = <String, String>{};
  String? _cacheAccount;

  void _syncCacheAccount(String? account) {
    if (_cacheAccount != account) {
      _known.clear();
      _written.clear();
      _cacheAccount = account;
    }
  }

  /// The account and the app: another account's files are another remote.
  @override
  String get identity => 'lkc|${client.user.value?.id ?? ''}|$app';

  @override
  Object get configToken => (client.accountSessionGen, identity);

  Future<(String, T)> _call<T>(
    String relativePath,
    Future<T> Function(LkcSync sync) f, {
    String? expectedAccount,
  }) async {
    final sync = _sync ??= await client.sync(app);
    // The account and session the call is made for: each request of it goes
    // under that session, none under one signed in meanwhile. Never dispatch
    // while the account profile for the active session has not loaded yet.
    final account = client.user.value?.id;
    final session = sync.sessionIdentity();
    if (account == null ||
        session == null ||
        client.userSessionIdentity != session ||
        (expectedAccount != null && account != expectedAccount)) {
      throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    }
    _syncCacheAccount(account);
    try {
      final authed = await client.ensurePersonalAuth(app);
      // An account whose key is sealed with a secret key not here signs
      // its files: nothing goes unsigned, whatever this device saw so far.
      if (!authed &&
          (client.user.value?.id != account ||
              SyncKeyring.accountKeySealedFor(account) ||
              await client.personalRequiresSignature(app, name: relativePath.isEmpty ? null : relativePath))) {
        if (client.user.value?.id != account) {
          throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
        }
        throw await client.personalAuthUnavailable();
      }
      if (client.user.value?.id != account || sync.sessionIdentity() != session || client.userSessionIdentity != session) {
        throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
      }
      return (account, await f(sync.pinned(identity: session)));
    } on LkcSyncError catch (e) {
      if (e.kind == LkcSyncErrorKind.changed) {
        if (_cacheAccount == account) _known.remove(relativePath);
        throw RemoteChangedException(relativePath);
      }
      throw e.exception;
    } finally {
      final offset = sync.offsetMs();
      if (offset != 0) SyncClock.offsetMs = offset;
    }
  }

  String _local(String relativePath, String? localPath) =>
      localPath ?? Paths.doc.joinPath(relativePath);

  /// Conditional on the version last read; one never read is asked for first.
  @override
  Future<void> upload({required String relativePath, String? localPath}) async {
    final startAccount = client.user.value?.id;
    if (startAccount == null) {
      throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    }
    _syncCacheAccount(startAccount);
    if (!_known.containsKey(relativePath)) {
      await _head(relativePath, expectedAccount: startAccount);
    }
    if (client.user.value?.id != startAccount) {
      throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    }
    final ifMatch = _known[relativePath];
    final (account, etag) = await _call(
      relativePath,
      (s) => s.upload(
        name: relativePath,
        from: _local(relativePath, localPath),
        ifMatch: ifMatch,
      ),
      expectedAccount: startAccount,
    );
    if (client.user.value?.id == account) {
      _syncCacheAccount(account);
      _known[relativePath] = etag;
      _written[relativePath] = etag;
    }
  }

  @override
  Future<void> download({
    required String relativePath,
    String? localPath,
  }) async {
    final (account, fetched) = await _call(
      relativePath,
      (s) => s.download(name: relativePath, to: _local(relativePath, localPath)),
    );
    if (client.user.value?.id == account) {
      _syncCacheAccount(account);
      _known[relativePath] = fetched.etag;
    }
    if (fetched.missing) {
      throw const LkcException(code: LkcCode.notFound, status: 404);
    }
  }

  @override
  Future<void> delete(String relativePath) async {
    final startAccount = client.user.value?.id;
    if (startAccount == null) {
      throw const LkcException(code: LkcCode.perm, reason: 'signed_out');
    }
    _syncCacheAccount(startAccount);
    final ifMatch = _known[relativePath];
    final (account, _) = await _call(
      relativePath,
      (s) => s.delete(name: relativePath, ifMatch: ifMatch),
      expectedAccount: startAccount,
    );
    if (client.user.value?.id == account) {
      _syncCacheAccount(account);
      _known[relativePath] = null;
      _written.remove(relativePath);
    }
  }

  /// Throws when homebase cannot say: a sync must not take that for absent
  /// and write as though nothing were there.
  @override
  Future<bool> exists(String relativePath) async =>
      await _head(relativePath) != null;

  @override
  Future<List<String>> list() async {
    final (_, files) = await _call('', (s) => s.list());
    return [for (final f in files) f.name];
  }

  @override
  Future<String?> versionTag(String relativePath) async {
    try {
      return await _head(relativePath);
    } catch (e) {
      Loggers.app.warning('LK Cloud version tag', e);
      return null;
    }
  }

  @override
  String? writtenTag(String relativePath) {
    _syncCacheAccount(client.user.value?.id);
    return _written[relativePath];
  }

  /// Drops cached ETags after remote files are deleted out-of-band.
  void clearCache() {
    _known.clear();
    _written.clear();
  }

  Future<String?> _head(String relativePath, {String? expectedAccount}) async {
    final (account, etag) = await _call(
      relativePath,
      (s) => s.head(name: relativePath),
      expectedAccount: expectedAccount,
    );
    if (client.user.value?.id == account) {
      _syncCacheAccount(account);
      _known[relativePath] = etag;
    }
    return etag;
  }
}

extension LkcSyncErrorX on LkcSyncError {
  /// As the rest of LK Cloud's refusals: [LkcException.reason] says what the
  /// user can do. An answer this build cannot read is a [FormatException].
  Exception get exception => switch (kind) {
    LkcSyncErrorKind.signedOut => const LkcException(code: LkcCode.perm),
    LkcSyncErrorKind.refused => LkcException(
      code: LkcCode.perm,
      reason: reason,
      message: detail,
      status: 403,
    ),
    LkcSyncErrorKind.tooLarge => LkcException(
      code: LkcCode.quota,
      reason: 'file_too_large',
      message: detail,
      status: 413,
    ),
    // Not homebase's answer as this build knows it: a defect to report.
    LkcSyncErrorKind.invalid => FormatException(detail),
    LkcSyncErrorKind.untrusted => SyncUntrusted(detail),
    _ => LkcException(message: detail),
  };
}
