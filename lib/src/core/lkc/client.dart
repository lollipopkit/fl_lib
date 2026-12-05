import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fl_lib/src/core/logger.dart';
import 'package:fl_lib/src/core/lkc/account_key.dart';
import 'package:fl_lib/src/core/lkc/auth.dart';
import 'package:fl_lib/src/core/lkc/model.dart';
import 'package:fl_lib/src/core/rust.dart';
import 'package:fl_lib/src/rust/api/lkc.dart';
import 'package:fl_lib/src/rust/api/team.dart';
import 'package:fl_lib/src/core/store/iface.dart';
import 'package:fl_lib/src/core/store/secure.dart';
import 'package:fl_lib/src/core/sync/log/errors.dart';
import 'package:fl_lib/src/core/sync/log/keys.dart';
import 'package:fl_lib/src/core/utils/platform/base.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';

/// The `code` of a homebase reply.
enum LkcCode { ok, internal, perm, notFound, param, quota }

/// A request LK Cloud refused, or a reply that isn't its.
final class LkcException implements Exception {
  /// Null when the reply isn't the API's: a proxy's error page, the object store.
  final LkcCode? code;

  /// A stable snake_case key saying what the user can fix, such as `file_quota`.
  /// Translate by it; [message] is its English text.
  final String? reason;
  final String? message;

  /// The HTTP status.
  final int? status;

  const LkcException({this.code, this.reason, this.message, this.status});

  /// The token is missing, expired or revoked, or the user lacks the right.
  bool get isPerm => code == LkcCode.perm;

  @override
  String toString() =>
      'LkcException(${code?.name ?? 'status $status'}${reason == null ? '' : ', $reason'})';
}

/// A client of LK Cloud (homebase): sign-in, account, subscriptions and files.
///
/// The user signs in at the IdP with the app's public client ([LkcOidc]);
/// homebase is sent the IdP's access token. The tokens live in fl_lib's Rust
/// ([LkcSession], `fl_lkc`), the one place they are refreshed: the IdP takes a
/// refresh only in the access token's last minute and answers an early one,
/// or a spent one sent again, by ending every session of the person. This
/// side signs in in the browser and hands the tokens over.
final class LkcClient {
  static const defaultBaseUrl = 'https://api.lolli.tech';

  /// Conduit, LK Cloud's model gateway.
  static const defaultConduitUrl = 'https://cpa.lolli.tech';

  /// Uptimer, LK Cloud's uptime monitoring service.
  static const defaultUptimerUrl = 'https://up.lolli.tech';

  // Not on the object store: an upload of 5 GB takes as long as it takes.
  static const _connectTimeout = Duration(seconds: 15);
  static const _receiveTimeout = Duration(seconds: 30);

  final LkcOidc oidc;
  final Uri baseUrl;

  /// Where Conduit serves: [conduitKey] and the OpenAI API (`/v1`).
  final Uri conduitUrl;

  /// Where Uptimer serves (`/api/v1/me/...`).
  final Uri uptimerUrl;

  /// Whether this app may sell plans by the web checkout.
  ///
  /// Off on iOS and macOS: an App Store app may neither sell digital content
  /// outside of in-app purchase nor link to such a purchase (3.1.1, 3.1.3(b)).
  /// The Stripe portal can switch plans, so it is held to this too.
  final bool webCheckout;

  /// Where the session is kept, written by [LkcSession] through this side.
  final SecureProp tokenProp;
  final Dio _api;

  /// Talks to the object store: never sends the token.
  final Dio _store;
  final Dio _conduit;
  final Dio _uptimer;
  final LkcIdp _idp;

  /// The session, restored from [tokenProp] the first time it is asked for.
  LkcSession? _session;
  Future<LkcSession>? _restoring;

  /// The signed-in user, null when signed out.
  final user = ValueNotifier<LkcUser?>(null);

  /// The effective plan of each line the user holds one in, null until read.
  final entitlements = ValueNotifier<List<LkcEntitlement>?>(null);

  /// What every plan grants, worded for the locale last read, null until
  /// read. Public, as is [catalog].
  final paywall = ValueNotifier<LkcPaywall?>(null);

  /// The plan catalog, null until read.
  final catalog = ValueNotifier<LkcCatalog?>(null);

  /// What the user's own files take, null until read.
  final usage = ValueNotifier<LkcUsage?>(null);

  /// The last replies of the reads above, shown until the network answers.
  final LkcCache cache;

  LkcClient({
    required this.oidc,
    Uri? baseUrl,
    Uri? conduitUrl,
    Uri? uptimerUrl,
    bool? webCheckout,
    this.tokenProp = SecureStoreProps.lkcToken,
    Dio? api,
    Dio? store,
    Dio? conduit,
    Dio? uptimer,
    Dio? idp,
    @visibleForTesting Future<bool> Function(Uri url)? openBrowser,
    @visibleForTesting bool? loopback,
    LkcCache? cache,
  }) : cache = cache ?? LkcCache(),
       baseUrl = baseUrl ?? Uri.parse(defaultBaseUrl),
       conduitUrl = conduitUrl ?? Uri.parse(defaultConduitUrl),
       uptimerUrl = uptimerUrl ?? Uri.parse(defaultUptimerUrl),
       webCheckout = webCheckout ?? (!isIOS && !isMacOS),
       _api = api ?? Dio(),
       _store = store ?? Dio(),
       _conduit = conduit ?? Dio(),
       _uptimer = uptimer ?? Dio(),
       _idp = LkcIdp(
         oidc,
         _timed(idp ?? Dio()),
         openBrowser:
             openBrowser ??
             (url) => launchUrl(url, mode: LaunchMode.externalApplication),
         loopback: loopback,
       ) {
    _timed(_api).options.baseUrl = this.baseUrl.toString();
    _store.options.validateStatus = (_) => true;
    _timed(_conduit).options
      ..baseUrl = this.conduitUrl.toString()
      ..validateStatus = (_) => true;
    _timed(_uptimer).options
      ..baseUrl = this.uptimerUrl.toString()
      ..validateStatus = (_) => true;
    // The amounts the paywall was worded from here before homebase worded it.
    // TODO: rm once no install keeps them.
    this.cache.remove('benefits');
    catalog.value = _cached(
      _kCatalog,
      (d) => LkcCatalog.fromJson(_Tagged.of(d)!.data),
    );
    user.addListener(_onUserChanged);
  }

  LkcSync? _sessionProbe;
  BigInt? _userSession;
  var _signInToken = 0;
  int? _pendingSignInToken;
  var _settingUser = false;
  var _accountSessionGen = 0;
  String? _lastUserId;

  /// Monotonic counter bumped on sign-in, sign-out, and account changes so
  /// sync cycles detect `A -> B -> A` reconfigurations.
  int get accountSessionGen => _accountSessionGen;

  void _onUserChanged() {
    if (_settingUser) return;
    final nextId = user.value?.id;
    if (nextId != _lastUserId) {
      _lastUserId = nextId;
      _accountSessionGen++;
    }
    _pendingSignInToken = null;
    _userSession = user.value == null ? null : sessionIdentity;
  }

  void _setUserForSession(LkcUser? u, BigInt? session, {int? clearSignInToken}) {
    _settingUser = true;
    try {
      final nextId = u?.id;
      final nextSession = u == null ? null : session;
      if (nextId != _lastUserId ||
          (nextSession != null && _userSession != null && nextSession != _userSession)) {
        _accountSessionGen++;
      }
      _lastUserId = nextId;
      if (clearSignInToken != null && _pendingSignInToken == clearSignInToken) {
        _pendingSignInToken = null;
      }
      _userSession = nextSession;
      user.value = u;
    } finally {
      _settingUser = false;
    }
  }

  BigInt? _sessionIdentityOf(LkcSession session) {
    _sessionProbe ??= LkcSync(session: session, app: '_session');
    return _sessionProbe!.sessionIdentity();
  }

  /// The active Rust session identity, or null when signed out or before restore.
  BigInt? get sessionIdentity {
    final session = _session;
    if (session == null) return null;
    return _sessionIdentityOf(session);
  }

  /// The session identity the current [user] profile was loaded for, or null
  /// when signed out or while a sign-in is still loading the new profile.
  BigInt? get userSessionIdentity => _pendingSignInToken != null ? null : _userSession;

  /// Whether [uid] is bound to the currently active session.
  bool isBoundUser(String uid) {
    final cur = sessionIdentity;
    return cur != null && user.value?.id == uid && userSessionIdentity == cur;
  }

  /// Per locale: the rows are worded in it.
  static String _kPaywall(String locale) => 'paywall.$locale';
  static const _kCatalog = 'plans';
  static const _kUser = 'user';
  static const _kEntitlements = 'entitlements';

  /// This install's push registration, to drop it on the way out.
  static const _kDevice = 'device';

  /// [key]'s cached reply, parsed; null when there is none or it no longer parses.
  T? _cached<T>(String key, T Function(Object? data) parse) {
    final data = cache.read(key);
    if (data == null) return null;
    try {
      return parse(data);
    } catch (_) {
      cache.remove(key);
      return null;
    }
  }

  /// Replies of every status for the caller, and no request left hanging.
  static Dio _timed(Dio dio) {
    dio.options
      ..validateStatus = ((_) => true)
      ..connectTimeout = _connectTimeout
      ..receiveTimeout = _receiveTimeout;
    return dio;
  }

  bool get signedIn => _session?.signedIn() ?? false;

  /// A restore that failed (the keychain locked, the library not loaded) is
  /// tried again by the next caller.
  Future<LkcSession> _ensureSession() => _restoring ??= _restore().catchError(
    (Object e, StackTrace s) {
      _restoring = null;
      Error.throwWithStackTrace(e, s);
    },
  );

  Future<LkcSession> _restore() async {
    await FlRust.ensureInitialized();
    final saved = await tokenProp.read();
    final session = await LkcSession.restore(
      issuer: oidc.issuer.toString(),
      clientId: oidc.clientId,
      api: baseUrl.toString(),
      stored: saved,
      save: _saveSession,
      // However it ended (the IdP, homebase, a refresh lost): the account
      // shown goes with it.
      signedOut: (why) {
        Loggers.app.warning('LK Cloud signed out: $why');
        _clear();
      },
    );
    // Kept by no build that reads it: a homebase token of the hand-off
    // sign-in (TODO: rm once no such build is around), or a half-written one.
    if (saved != null && !session.signedIn()) await _saveSession(null);
    _session = session;
    _sessionProbe = LkcSync(session: session, app: '_session');
    if (_pendingSignInToken == null && _userSession == null && user.value != null && session.signedIn()) {
      _userSession = _sessionProbe!.sessionIdentity();
    }
    return session;
  }

  /// Written for [LkcSession], which sends a refresh only once its mark is.
  Future<bool> _saveSession(String? json) async {
    try {
      await tokenProp.write(json);
      return true;
    } catch (e) {
      debugPrint('LKC session not saved: ${e.runtimeType}');
      return false;
    }
  }

  /// One app's files on homebase ([LkcSync]), on this session.
  ///
  /// One per app for the process: the client knows its own writes, so one
  /// that listens must be the one that writes, or every upload comes back as
  /// another device's.
  Future<LkcSync> sync(String app) => _syncs[app] ??= _ensureSession()
      .then((session) {
        final s = LkcSync(session: session, app: app);
        if (_personalAuth case (final uid, final auth) when isBoundUser(uid)) {
          s.setPersonalAuth(auth: auth);
        }
        _resolvedSyncs[app] = s;
        return s;
      })
      .catchError((Object e, StackTrace s) {
        _syncs.remove(app);
        _resolvedSyncs.remove(app);
        Error.throwWithStackTrace(e, s);
      });

  final _syncs = <String, Future<LkcSync>>{};
  final _resolvedSyncs = <String, LkcSync>{};

  /// Personal-space Ed25519 signing and rollback protection for the signed-in
  /// account.
  (String, LkcPersonalAuth)? _personalAuth;
  (String, Future<bool>)? _personalAuthPending;
  var _personalAuthGen = 0;
  final _passphraseOps = <String, Future<void>>{};
  final _passphraseFlushes = <String, Future<void>>{};
  final _versionsOps = <String, Future<void>>{};

  /// Device-local marker set once `lkc/identity.age` has been opened or sealed
  /// with two-factor `(passphrase, secretKey)`, rejecting later passphrase-only
  /// downgrades.
  static SecureProp accountKey2faProp(String uid) => SecureProp('lkcAccountKey2fa.$uid');

  static Future<bool> isAccountKey2fa(String uid) async =>
      (await accountKey2faProp(uid).read(limited: false)) == '1';

  static Future<void> markAccountKey2fa(String uid) =>
      accountKey2faProp(uid).write('1', limited: false);

  /// What this device has seen signed (`PersonalVersions`): device-local
  /// only, never synced remotely or overwritten by server state.
  static SecureProp _personalVersionsProp(String uid) => SecureProp('lkcPersonalVersions.$uid');

  /// Device-local pending old passphrase when a backup password change could
  /// not yet re-seal `lkc/identity.age` (e.g. offline).
  static SecureProp _pendingAccountKeyPwdProp(String uid) => SecureProp('lkcAccountKeyPendingPwd.$uid');

  /// Test hook invoked immediately after reading the cached account key during
  /// [_refetchAccountKey].
  @visibleForTesting
  static FutureOr<void> Function(String uid)? debugOnAccountKeyHeldRead;

  /// Detaches personal-space signing auth (and optionally clears the cached
  /// account key, e.g. after replacing the client-side secret key).
  Future<void> resetPersonalAuth({bool clearCachedKey = false}) async {
    final uid = user.value?.id ?? _personalAuth?.$1;
    _detachPersonalAuth();
    if (clearCachedKey && uid != null) {
      await LkcAccountKeyStore.clearHere(uid);
      // Again: an open begun meanwhile read the key before it went. Not one
      // of another account signed in since: that key is not this one.
      final now = user.value?.id;
      if (now == null || now == uid) _detachPersonalAuth();
    }
  }

  /// Personal auth off every sync, and any open under way stale.
  void _detachPersonalAuth() {
    _personalAuthGen++;
    _personalAuth = null;
    _personalAuthPending = null;
    for (final s in _resolvedSyncs.values) {
      s.clearPersonalAuth();
    }
  }

  /// Whether an unsigned answer for [name] of [app] is refused on this device
  /// for the signed-in account; with no [name], for the app's files in
  /// general. While personal signing cannot be opened here, only what this
  /// says is unrefused may be read or written unsigned.
  Future<bool> personalRequiresSignature(String app, {String? name}) async {
    final uid = user.value?.id;
    if (uid == null) return false;
    if (_personalAuth case (final id, final auth) when id == uid) {
      return auth.requiresSignature(app: app, name: name);
    }
    final raw = await _serializeVersions(uid, () => _personalVersionsProp(uid).read(limited: false));
    if (raw == null || raw.trim().isEmpty) return false;
    await FlRust.ensureInitialized();
    return LkcPersonalAuth.versionsRequireSignature(versions: raw, app: app, name: name);
  }

  /// Why personal signing cannot be opened here ([ensurePersonalAuth] said
  /// false): what the person is to do about it.
  Future<Exception> personalAuthUnavailable() async {
    if (user.value == null) return const LkcException(code: LkcCode.perm, reason: 'signed_out');
    final pwd = await SecureStoreProps.bakPwd.read(limited: false);
    if (pwd == null || pwd.isEmpty) return const SyncPasswordMissing();
    final secretKey = await SecureStoreProps.syncSecretKey.read(limited: false);
    if (secretKey == null || secretKey.isEmpty) return const SyncSecretKeyMissing();
    return const LkcException(
      code: LkcCode.perm,
      reason: 'personal_auth_unavailable',
      message: 'Personal sync signing unavailable',
    );
  }

  /// Attaches personal-space Ed25519 signing and verification to [app]'s
  /// [LkcSync] when credentials are available. Returns false when neither a
  /// cached account key nor the backup password and a secret key (held, or
  /// made now where the app allows) open one; [personalAuthUnavailable] says
  /// why.
  Future<bool> ensurePersonalAuth(String app) async {
    final uid = user.value?.id;
    if (uid == null) return false;
    await _ensureSession();
    final sid = userSessionIdentity;
    if (sid == null || !isBoundUser(uid)) return false;
    SyncKeyring.syncLkcAccount(uid);
    if (_personalAuth case (final id, final auth)) {
      if (id == uid) {
        final gen = _personalAuthGen;
        await _flushPendingAccountKeyPassphrase(uid);
        final s = await sync(app);
        if (gen == _personalAuthGen &&
            isBoundUser(uid) &&
            sessionIdentity == sid &&
            identical(_personalAuth?.$2, auth)) {
          s.setPersonalAuth(auth: auth);
          return true;
        }
        return false;
      }
      // Signed-in account changed without passing through `_clear`.
      _detachPersonalAuth();
    }
    final pending = _personalAuthPending;
    final Future<bool> job;
    if (pending != null && pending.$1 == uid) {
      job = pending.$2;
    } else {
      late final Future<bool> created;
      created = _openPersonalAuth(uid, app, sid).whenComplete(() {
        if (identical(_personalAuthPending?.$2, created)) {
          _personalAuthPending = null;
        }
      });
      _personalAuthPending = (uid, created);
      job = created;
    }
    final ready = await job;
    if (!ready || !isBoundUser(uid) || sessionIdentity != sid) return false;
    final current = _personalAuth;
    if (current == null || current.$1 != uid) return false;
    final auth = current.$2;
    final gen = _personalAuthGen;
    final s = await sync(app);
    // Re-check after awaiting `sync(app)` in case sign-out/switch occurred.
    if (gen != _personalAuthGen ||
        !isBoundUser(uid) ||
        sessionIdentity != sid ||
        !identical(_personalAuth?.$2, auth)) {
      return false;
    }
    s.setPersonalAuth(auth: auth);
    for (final existing in _resolvedSyncs.values) {
      existing.setPersonalAuth(auth: auth);
    }
    return true;
  }

  Future<bool> _openPersonalAuth(String uid, String app, BigInt sid) async {
    final gen = _personalAuthGen;
    bool stillValid() => gen == _personalAuthGen && isBoundUser(uid) && sessionIdentity == sid;

    // Flush any deferred passphrase change on `lkc/identity.age` when online.
    await _flushPendingAccountKeyPassphrase(uid);
    if (!stillValid()) return false;
    final keyChanges = _accountKeyChanges;
    var key = await LkcAccountKeyStore.held(uid);
    if (!stillValid()) return false;
    if (key == null) {
      // Register creation before reading credentials so a concurrent password
      // change sees this attempt via `creationsSince` and retains its recovery
      // record until the key file is settled.
      key = await LkcAccountKeyStore.creating(uid, () async {
        final pwd = await SecureStoreProps.bakPwd.read(limited: false);
        if (!stillValid() || pwd == null || pwd.isEmpty) return null;
        final secretKey = await SecureStoreProps.syncSecretKey.read(limited: false);
        if (!stillValid()) return null;
        return secretKey == null || secretKey.isEmpty
            ? SyncKeyring.withSecretKeyLock(() => _accountKeyWithNewSecretKey(uid, app, pwd, stillValid))
            : _accountKeyWith(uid, pwd, secretKey, stillValid);
      });
      if (key == null || !stillValid()) return false;
      key = await LkcAccountKeyStore.keep(uid, key, stillValid: stillValid);
      if (key == null) return false;
    }
    // Verify the open was not invalidated while awaiting storage or network.
    if (!stillValid()) return false;
    final versionsProp = _personalVersionsProp(uid);
    final savedVersions =
        await _serializeVersions(uid, () => versionsProp.read(limited: false)) ?? '';
    if (!stillValid()) return false;
    // A key rotated, reset or opened here since it was read: signed with that
    // one. Nothing awaited after the last check: one kept later finds this
    // auth attached ([updatePersonalAuthKey]).
    var signer = key;
    for (var seen = keyChanges; seen != _accountKeyChanges;) {
      seen = _accountKeyChanges;
      final held = await LkcAccountKeyStore.held(uid);
      if (!stillValid()) return false;
      if (held != null) signer = held;
    }
    final auth = LkcPersonalAuth.open(
      key: signer,
      versions: savedVersions,
      save: (json) => _serializeVersions(uid, () async {
        if (!stillValid()) return false;
        try {
          final previous = await versionsProp.read(limited: false);
          if (!stillValid()) return false;
          await versionsProp.write(json, limited: false);
          if (!stillValid()) {
            // Session or auth ended while the write was awaited: revert under
            // `_serializeVersions(uid)` before any newer session for `uid` can
            // read or write `versionsProp`.
            try {
              await versionsProp.write(previous, limited: false);
            } catch (revertErr) {
              Loggers.app.warning('Failed to revert personal sync versions after session change', revertErr);
            }
            return false;
          }
          return true;
        } catch (e) {
          Loggers.app.warning('Personal sync versions not saved', e);
          return false;
        }
      }),
      fetchKey: () => _refetchAccountKey(uid, stillValid),
    );
    _personalAuth = (uid, auth);
    return true;
  }

  final List<({String uid, String candidate, String stageId})> _pendingExternalCommits = [];

  @visibleForTesting
  List<String> get debugPendingExternalStageIds => [for (final e in _pendingExternalCommits) e.stageId];

  Future<void> _settleExternalCommit(String uid, String candidate, {String? currentStageId}) async {
    final canonical = SyncKeyring.normalizeSecretKey(candidate) ?? candidate;
    final ids = <String>[
      for (final entry in _pendingExternalCommits)
        if (entry.uid == uid && entry.candidate == canonical) entry.stageId,
      if (currentStageId != null &&
          !_pendingExternalCommits.any((e) => e.uid == uid && e.candidate == canonical && e.stageId == currentStageId))
        currentStageId,
    ];
    for (final id in ids) {
      await SyncKeyring.commitSecretKey(canonical, stageId: id, account: uid);
      _pendingExternalCommits.removeWhere((e) => e.uid == uid && e.candidate == canonical && e.stageId == id);
    }
    if (!_pendingExternalCommits.any((e) => e.uid == uid && e.candidate == canonical)) {
      await SyncKeyring.commitSecretKey(canonical, account: uid);
    }
  }

  Future<void> _clearExternalCommit(String uid, String candidate) async {
    final canonical = SyncKeyring.normalizeSecretKey(candidate) ?? candidate;
    final ids = <String>[
      for (final entry in _pendingExternalCommits)
        if (entry.uid == uid && entry.candidate == canonical) entry.stageId,
    ];
    for (final id in ids) {
      await SyncKeyring.clearExternalSecretKeyCommit(canonical, stageId: id, account: uid);
      _pendingExternalCommits.removeWhere((e) => e.uid == uid && e.candidate == canonical && e.stageId == id);
    }
    if (!_pendingExternalCommits.any((e) => e.uid == uid && e.candidate == canonical)) {
      await SyncKeyring.clearExternalSecretKeyCommit(canonical, account: uid);
    }
  }

  /// Clears only [stageId] for an attempt known not to have committed, leaving
  /// any earlier unresolved stages for [candidate] tracked for settlement.
  Future<void> _clearExternalStage(String uid, String candidate, String stageId) async {
    final canonical = SyncKeyring.normalizeSecretKey(candidate) ?? candidate;
    await SyncKeyring.clearExternalSecretKeyCommit(canonical, stageId: stageId, account: uid);
    _pendingExternalCommits.removeWhere((e) => e.uid == uid && e.candidate == canonical && e.stageId == stageId);
  }

  /// The account key opened (made if no device has) with [secretKey], kept
  /// as two-factor once its file is.
  Future<LkcAccountKey?> _accountKeyWith(String uid, String pwd, String secretKey, bool Function() stillValid) async {
    final upgraded = await isAccountKey2fa(uid);
    if (!stillValid()) return null;
    LkcOpenedAccountKey? opened;
    try {
      final t = await teams();
      if (!stillValid()) return null;
      try {
        opened = await t.accountKey(passphrase: pwd, secretKey: secretKey, allowLegacy: !upgraded);
      } on LkcTeamError catch (e) {
        if (e.kind != LkcTeamErrorKind.wrongPassphrase) throw _mapTeamError(e, uid);
        if (!stillValid()) return null;
        final pendingPwd = await _readPendingPassphrase(_pendingAccountKeyPwdProp(uid));
        if (!stillValid()) return null;
        if (pendingPwd != null) {
          final candidates = <String>[
            for (final c in {...pendingPwd.sources, ?pendingPwd.target, ?pendingPwd.rawFallback})
              if (c.isNotEmpty && c != pwd) c,
          ];
          var matchedPending = false;
          for (final oldPwd in candidates) {
            if (oldPwd == pwd || oldPwd.isEmpty) continue;
            if (!stillValid()) return null;
            try {
              final candidateOpen = await t.fetchAccountKey(
                passphrase: oldPwd,
                secretKey: secretKey,
                allowLegacy: !upgraded,
              );
              if (candidateOpen != null) {
                matchedPending = true;
                if (candidateOpen.twoFactor()) {
                  await markAccountKey2fa(uid);
                  if (SyncKeyring.ready) await _settleExternalCommit(uid, secretKey);
                }
                break;
              }
            } on LkcTeamError catch (oldErr) {
              if (oldErr.kind != LkcTeamErrorKind.wrongPassphrase) {
                throw _mapTeamError(oldErr, uid);
              }
            }
          }
          if (matchedPending) {
            if (!stillValid()) return null;
            await _flushPendingAccountKeyPassphrase(uid);
            if (!stillValid()) return null;
            final allowLegacyNow = !await isAccountKey2fa(uid);
            if (!stillValid()) return null;
            try {
              opened = await t.accountKey(passphrase: pwd, secretKey: secretKey, allowLegacy: allowLegacyNow);
            } on LkcTeamError catch (reopenErr) {
              throw _mapTeamError(reopenErr, uid);
            }
          }
        }
        if (opened == null) {
          if (!stillValid()) return null;
          // Preserve any unresolved external write intent: `wrongPassphrase`
          // cannot distinguish a lost-response commit under an unrecorded old
          // password from another device's seal. Importing a replacement key
          // must go through `importSecretKey`, which proves the new key opens
          // the remote two-factor account key before clearing the guard.
          throw _mapTeamError(e, uid);
        }
      }
    } on StateError {
      if (!stillValid()) return null;
      rethrow;
    }
    if (opened.twoFactor()) {
      await markAccountKey2fa(uid);
      if (SyncKeyring.ready) await _settleExternalCommit(uid, secretKey);
    }
    if (!stillValid()) return null;
    SyncKeyring.clearAccountKeySealed(uid);
    return opened.key();
  }

  /// No secret key here (under [SyncKeyring.withSecretKeyLock]): the account
  /// key is the first thing sealed with one, made now where the app allows
  /// and kept once the account key holds it, so nothing is written unsigned
  /// before. None is made where the account's files are already sealed with
  /// one: that one is to be imported ([SyncKeyring.secretKeyMissing]).
  Future<LkcAccountKey?> _accountKeyWithNewSecretKey(String uid, String app, String pwd, bool Function() stillValid) async {
    final stored = await SecureStoreProps.syncSecretKey.read(limited: false);
    if (!stillValid()) return null;
    if (stored != null && stored.isNotEmpty) return _accountKeyWith(uid, pwd, stored, stillValid);
    // An app that syncs no keys makes no secret key.
    if (!SyncKeyring.ready) return null;
    final s = await sync(app);
    if (!stillValid() || await SyncKeyring.lkcSealedWithSecretKey(s, uid)) return null;
    final t = await teams();
    if (!stillValid()) return null;
    // The password the file opens with: this one, or one it replaced.
    var sealPwd = pwd;
    try {
      // Read only: there and opened by the password alone, or not there.
      await t.fetchAccountKey(passphrase: pwd, allowLegacy: true);
    } on LkcTeamError catch (e) {
      if (e.kind != LkcTeamErrorKind.wrongPassphrase) throw _mapTeamError(e, uid);
      if (!stillValid()) return null;
      final staged = await SyncKeyring.pendingSecretKey();
      if (!stillValid()) return null;
      if (staged != null && staged.isNotEmpty) {
        LkcOpenedAccountKey? recovered;
        var stagedWrongPassphrase = false;
        var matchedPendingPassphrase = false;
        try {
          recovered = await t.fetchAccountKey(
            passphrase: pwd,
            secretKey: staged,
            allowLegacy: false,
          );
        } on LkcTeamError catch (stagedErr) {
          if (stagedErr.kind != LkcTeamErrorKind.wrongPassphrase) {
            throw _mapTeamError(stagedErr, uid);
          }
          stagedWrongPassphrase = true;
        }
        if (stagedWrongPassphrase) {
          // A password change recorded while `syncSecretKey` was still pending
          // could not yet re-seal `lkc/identity.age`: check deferred source
          // passphrases before treating `staged` as rejected.
          final pendingPwd = await _readPendingPassphrase(_pendingAccountKeyPwdProp(uid));
          if (!stillValid()) return null;
          if (pendingPwd != null) {
            final candidates = <String>[
              for (final c in {...pendingPwd.sources, ?pendingPwd.target, ?pendingPwd.rawFallback})
                if (c.isNotEmpty && c != pwd) c,
            ];
            for (final oldPwd in candidates) {
              if (oldPwd == pwd || oldPwd.isEmpty) continue;
              if (!stillValid()) return null;
              try {
                final candidateOpen = await t.fetchAccountKey(
                  passphrase: oldPwd,
                  secretKey: staged,
                  allowLegacy: false,
                );
                if (candidateOpen != null && candidateOpen.twoFactor()) {
                  recovered = candidateOpen;
                  stagedWrongPassphrase = false;
                  matchedPendingPassphrase = true;
                  break;
                }
              } on LkcTeamError catch (oldErr) {
                if (oldErr.kind != LkcTeamErrorKind.wrongPassphrase) {
                  throw _mapTeamError(oldErr, uid);
                }
              }
            }
          }
        }
        if (!stillValid()) return null;
        if (!stagedWrongPassphrase) {
          if (recovered == null) return null;
          if (recovered.twoFactor()) {
            await markAccountKey2fa(uid);
            await _settleExternalCommit(uid, staged);
            if (matchedPendingPassphrase) {
              await _flushPendingAccountKeyPassphrase(uid);
            }
            if (!stillValid()) return null;
            SyncKeyring.clearAccountKeySealed(uid);
            final LkcOpenedAccountKey published;
            try {
              published = await t.accountKey(
                passphrase: pwd,
                secretKey: staged,
                allowLegacy: false,
              );
            } on LkcTeamError catch (pubErr) {
              throw _mapTeamError(pubErr, uid);
            }
            if (!stillValid() || !published.twoFactor()) return null;
            return published.key();
          }
        }
        // When `stagedWrongPassphrase` is true, preserve any durable
        // `ext-intent:lkc-account-key` guard: `wrongPassphrase` cannot rule out
        // a lost-response commit of `staged` under an unrecorded old password.
        // Verified replacement is unlocked explicitly via `importSecretKey`.
      }
      if (!stillValid()) return null;
      // Sealed by the password alone, with one this one replaced: sealed
      // again below, then given this password. Else a secret key seals it.
      final source = await isAccountKey2fa(uid) ? null : await _legacySource(t, uid, pwd, stillValid);
      if (!stillValid()) return null;
      if (source == null) {
        SyncKeyring.accountKeySealed(uid);
        return null;
      }
      sealPwd = source;
    }
    if (!stillValid()) return null;
    final candidate = await SyncKeyring.secretKeyCandidate();
    if (candidate == null || !stillValid()) return null;
    final allowLegacy = !await isAccountKey2fa(uid);
    if (!stillValid()) return null;
    final stageId = await SyncKeyring.stageExternalSecretKeyCommit(candidate, account: uid);
    _pendingExternalCommits.add((uid: uid, candidate: candidate, stageId: stageId));
    if (!stillValid()) {
      await _clearExternalStage(uid, candidate, stageId);
      return null;
    }
    final LkcOpenedAccountKey opened;
    try {
      opened = await t.accountKey(passphrase: sealPwd, secretKey: candidate, allowLegacy: allowLegacy);
    } on LkcTeamError catch (e) {
      // Sealed with another device's meanwhile.
      if (e.kind != LkcTeamErrorKind.wrongPassphrase) throw _mapTeamError(e, uid);
      await _clearExternalStage(uid, candidate, stageId);
      if (!stillValid()) return null;
      SyncKeyring.accountKeySealed(uid);
      return null;
    }
    if (!opened.twoFactor()) {
      await _clearExternalStage(uid, candidate, stageId);
      return null;
    }
    await markAccountKey2fa(uid);
    await _settleExternalCommit(uid, candidate, currentStageId: stageId);
    if (!stillValid()) return null;
    if (sealPwd != pwd) await _flushPendingAccountKeyPassphrase(uid);
    if (!stillValid()) return null;
    SyncKeyring.clearAccountKeySealed(uid);
    return opened.key();
  }

  /// A password the pending record says [pwd] replaced that opens the
  /// account's file by itself (read only); null when none does.
  Future<String?> _legacySource(LkcTeams t, String uid, String pwd, bool Function() stillValid) async {
    final record = await _readPendingPassphrase(_pendingAccountKeyPwdProp(uid));
    if (record == null) return null;
    for (final old in {...record.sources, ?record.target, ?record.rawFallback}) {
      if (old.isEmpty || old == pwd || !stillValid()) continue;
      try {
        if (await t.fetchAccountKey(passphrase: old, allowLegacy: true) != null) return old;
      } on LkcTeamError catch (e) {
        if (e.kind != LkcTeamErrorKind.wrongPassphrase) throw _mapTeamError(e, uid);
      }
    }
    return null;
  }

  /// The account key file read again (another device may have rotated the
  /// key) and kept here; null when it cannot be.
  Future<String?> _refetchAccountKey(String uid, bool Function() stillValid) async {
    try {
      final pwd = await SecureStoreProps.bakPwd.read(limited: false);
      final secretKey = await SecureStoreProps.syncSecretKey.read(limited: false);
      if (pwd == null || pwd.isEmpty || secretKey == null || secretKey.isEmpty) return null;
      final upgraded = await isAccountKey2fa(uid);
      if (!stillValid()) return null;
      final t = await teams();
      if (!stillValid()) return null;
      final opened = await t.fetchAccountKey(passphrase: pwd, secretKey: secretKey, allowLegacy: !upgraded);
      if (opened == null || !stillValid()) return null;
      final key = opened.key();
      if (key.userId() != uid) return null;
      if (opened.twoFactor()) await markAccountKey2fa(uid);
      if (!stillValid()) return null;
      final text = key.toText();
      // Kept only as the signer takes it: a rotation of the key held, the
      // check and the write with no other change to it between.
      final kept = await LkcAccountKeyStore.keep(
        uid,
        key,
        stillValid: stillValid,
        afterRead: () => debugOnAccountKeyHeldRead?.call(uid),
      );
      return kept?.toText() == text && stillValid() ? text : null;
    } catch (e, s) {
      Loggers.app.warning('Account key not read again', e, s);
      return null;
    }
  }

  static Exception _mapTeamError(LkcTeamError e, String uid) => switch (e.kind) {
    LkcTeamErrorKind.wrongPassphrase => SyncPasswordMismatch(uid),
    LkcTeamErrorKind.untrusted => SyncUntrusted(e.detail),
    LkcTeamErrorKind.signedOut => const LkcException(code: LkcCode.perm),
    LkcTeamErrorKind.refused => LkcException(code: LkcCode.perm, reason: e.detail, message: e.detail),
    _ => LkcException(message: e.detail),
  };

  /// Updates the active personal-space signing key after an account key
  /// rotation here.
  /// Counts [updatePersonalAuthKey]: an open under way takes a key kept
  /// meanwhile.
  var _accountKeyChanges = 0;

  /// [key] signs from now on: a rotation of the one held takes its place, a
  /// key of another chain (a reset) opens personal auth anew with it.
  Future<void> updatePersonalAuthKey(LkcAccountKey key) async {
    _accountKeyChanges++;
    if (_personalAuth case (final uid, final auth) when uid == key.userId()) {
      try {
        await auth.updateKey(key: key);
      } on LkcSyncError catch (e) {
        if (e.kind != LkcSyncErrorKind.untrusted) rethrow;
        Loggers.app.info('Personal auth opened anew for another account key: $e');
        if (identical(_personalAuth?.$2, auth)) {
          _detachPersonalAuth();
        }
      }
    }
  }

  Future<T> _serializeVersions<T>(String uid, Future<T> Function() op) {
    final prev = _versionsOps[uid] ?? Future<void>.value();
    final run = prev.then((_) => op(), onError: (_) => op());
    final done = run.then((_) {}, onError: (_) {});
    late final Future<void> tracked;
    tracked = done.whenComplete(() {
      if (identical(_versionsOps[uid], tracked)) {
        _versionsOps.remove(uid);
      }
    });
    _versionsOps[uid] = tracked;
    return run;
  }

  Future<void> _serializePassphrase(String uid, Future<void> Function() op) {
    final prev = _passphraseOps[uid] ?? Future<void>.value();
    final run = prev.then((_) => op(), onError: (_) => op());
    late final Future<void> tracked;
    tracked = run.whenComplete(() {
      if (identical(_passphraseOps[uid], tracked)) {
        _passphraseOps.remove(uid);
      }
    });
    _passphraseOps[uid] = tracked;
    return tracked;
  }

  static const _pendingPassphraseVersion = 1;
  static const _pendingPassphraseKeys = {'v', 'sources', 'from', 'target'};

  /// Reads persisted pending passphrase recovery state (`sources` + `target`),
  /// tracking any unversioned raw-string fallback separately from structured
  /// recovery sources so a literal JSON-shaped legacy passphrase cannot
  /// auto-reseal to a parsed `target` without a current/explicit password.
  static Future<({List<String> sources, String? target, String? rawFallback})?> _readPendingPassphrase(
    SecureProp prop,
  ) async {
    final raw = await prop.read(limited: false);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final hasMarker = decoded['v'] == _pendingPassphraseVersion;
        final isKnownLegacyShape =
            decoded.isNotEmpty &&
            decoded.keys.every(_pendingPassphraseKeys.contains) &&
            (decoded['sources'] is List || decoded['from'] is String || decoded['target'] is String);
        if (hasMarker || isKnownLegacyShape) {
          final sources = <String>[];
          final rawSources = decoded['sources'];
          if (rawSources is List) {
            for (final item in rawSources) {
              if (item is String && item.isNotEmpty && !sources.contains(item)) {
                sources.add(item);
              }
            }
          }
          final from = decoded['from'];
          if (from is String && from.isNotEmpty && !sources.contains(from)) {
            sources.insert(0, from);
          }
          final rawTarget = decoded['target'];
          var target = rawTarget is String && rawTarget.isNotEmpty ? rawTarget : null;
          String? rawFallback;
          if (!hasMarker) {
            // Unversioned JSON matching the legacy shape could be either a
            // pre-v1 structured record or a literal legacy plain-string
            // passphrase: track the raw text separately so it is only tried
            // when a current backup password or explicit target is present.
            if (!decoded.containsKey('sources') && !decoded.containsKey('from') && target != null) {
              if (!sources.contains(target)) sources.add(target);
              target = null;
            }
            if (!sources.contains(raw) && target != raw) {
              rawFallback = raw;
            }
          }
          // A versioned structured record with nothing usable: never take its JSON as a passphrase.
          if (sources.isEmpty && target == null && rawFallback == null) return null;
          return (sources: sources, target: target, rawFallback: rawFallback);
        }
      }
    } on FormatException {
      // TODO: remove with the legacy plain-string record (only the source
      // passphrase) once every install has written a JSON one.
    }
    return (sources: const <String>[], target: null, rawFallback: raw);
  }

  static Future<void> _writePendingPassphrase(
    SecureProp prop, {
    required List<String> sources,
    String? target,
  }) => prop.write(
    jsonEncode({
      'v': _pendingPassphraseVersion,
      'sources': sources,
      if (target != null && target.isNotEmpty) 'target': target,
    }),
    limited: false,
  );

  /// Re-seals `lkc/identity.age` after the backup password changes. Persists
  /// both the candidate source passphrases and the intended target locally
  /// before resealing so offline or partially completed multi-step changes
  /// (`A -> B -> C`) recover cleanly without losing track of `B`.
  /// Awaited as a queued [changePersonalAuthPassphrase] for an account
  /// begins.
  @visibleForTesting
  static Future<void> Function(String uid)? debugInPassphraseChange;

  Future<void> changePersonalAuthPassphrase({
    required String old,
    required String newPassphrase,
  }) async {
    if (old.isEmpty || newPassphrase.isEmpty || old == newPassphrase) return;
    // Ensure a saved session is loaded before checking binding; when already
    // loaded, validate synchronously so a subsequent account switch still
    // preserves the queued change for the bound initiating account.
    if (_session == null) {
      try {
        await _ensureSession();
      } catch (_) {
        return;
      }
    }
    final uid = user.value?.id;
    final sid = userSessionIdentity;
    if (uid == null || sid == null || !isBoundUser(uid)) return;
    await _serializePassphrase(uid, () async {
      await debugInPassphraseChange?.call(uid);
      // Always persist the recovery state for the bound account that initiated
      // the change so a sign-out or account switch while queued never silently
      // drops `old -> newPassphrase`. Flush immediately only if that account
      // and session are still bound and active.
      final pendingProp = _pendingAccountKeyPwdProp(uid);
      final existing = await _readPendingPassphrase(pendingProp);
      final sources = <String>[];
      if (existing != null) {
        for (final s in existing.sources) {
          if (!sources.contains(s)) sources.add(s);
        }
        if (existing.target case final prevTarget? when !sources.contains(prevTarget)) {
          sources.add(prevTarget);
        }
        if (existing.rawFallback case final raw? when !sources.contains(raw)) {
          sources.add(raw);
        }
      }
      if (!sources.contains(old)) sources.add(old);
      await _writePendingPassphrase(pendingProp, sources: sources, target: newPassphrase);
      if (signedIn && isBoundUser(uid) && sessionIdentity == sid) {
        await _flushPendingAccountKeyPassphraseUnlocked(uid, targetPassphrase: newPassphrase);
      }
    });
  }

  Future<void> _flushPendingAccountKeyPassphrase(String uid) async {
    if (_passphraseFlushes[uid] case final existing?) return existing;
    // None deferred: every call goes on without queueing behind a change.
    if (await _pendingAccountKeyPwdProp(uid).read(limited: false) == null) return;
    if (_passphraseFlushes[uid] case final existing?) return existing;
    late final Future<void> job;
    job = _serializePassphrase(uid, () => _flushPendingAccountKeyPassphraseUnlocked(uid)).whenComplete(() {
      if (identical(_passphraseFlushes[uid], job)) {
        _passphraseFlushes.remove(uid);
      }
    });
    _passphraseFlushes[uid] = job;
    return job;
  }


  Future<void> _flushPendingAccountKeyPassphraseUnlocked(String uid, {String? targetPassphrase}) async {
    if (user.value?.id != uid) return;
    try {
      await _ensureSession();
    } catch (_) {}
    bool sameAccount() => signedIn && isBoundUser(uid);
    if (!sameAccount()) return;
    final pendingProp = _pendingAccountKeyPwdProp(uid);
    final record = await _readPendingPassphrase(pendingProp);
    if (record == null) return;
    if (!sameAccount()) return;
    final storedPwd = targetPassphrase == null ? await SecureStoreProps.bakPwd.read(limited: false) : null;
    final explicitNewPwd = targetPassphrase ?? (storedPwd != null && storedPwd.isNotEmpty ? storedPwd : null);
    final newPwd = explicitNewPwd ?? record.target;
    final secretKey = await SecureStoreProps.syncSecretKey.read(limited: false);
    if (!sameAccount()) return;
    if (newPwd == null || newPwd.isEmpty || secretKey == null || secretKey.isEmpty) return;

    // Structured recovery sources may reseal to either an explicit/current
    // password or the record's own target. A raw-string fallback from an
    // unversioned record may only reseal when a current backup password or an
    // explicitly selected target is present.
    final structuredCandidates = <String>[
      for (final c in {...record.sources, ?record.target})
        if (c.isNotEmpty && c != newPwd) c,
    ];
    final rawFallback = record.rawFallback;
    final useRawFallback = explicitNewPwd != null &&
        rawFallback != null &&
        rawFallback.isNotEmpty &&
        rawFallback != newPwd &&
        !structuredCandidates.contains(rawFallback);
    final candidates = <String>[
      ...structuredCandidates,
      if (useRawFallback) rawFallback,
    ];
    if (candidates.isEmpty) {
      if (rawFallback == null || explicitNewPwd != null) {
        await pendingProp.write(null, limited: false);
      }
      return;
    }
    // Persist intended target alongside source candidates before resealing,
    // without discarding or promoting an unused raw fallback when no explicit
    // target is available.
    if ((rawFallback == null || explicitNewPwd != null) &&
        (record.target != newPwd || !listEquals(candidates, record.sources))) {
      await _writePendingPassphrase(pendingProp, sources: candidates, target: newPwd);
    }

    final upgraded = await isAccountKey2fa(uid);
    if (!sameAccount()) return;
    try {
      final t = await teams();
      if (!sameAccount()) return;
      final creations = LkcAccountKeyStore.creationsMark(uid);
      final hasKey = await t.hasAccountKey();
      if (!sameAccount()) return;
      if (!hasKey) {
        // None made yet: nothing to seal again, unless one was being made here
        // or made since it was asked (with a password the record may name).
        if (!LkcAccountKeyStore.creationsSince(uid, creations)) await pendingProp.write(null, limited: false);
        return;
      }

      for (final oldPwd in candidates) {
        if (!sameAccount()) return;
        if (oldPwd == newPwd) continue;
        try {
          await t.changeKeyPassphrase(
            old: oldPwd,
            new_: newPwd,
            secretKey: secretKey,
            allowLegacy: !upgraded,
          );
          if (!sameAccount()) return;
          await markAccountKey2fa(uid);
          if (!sameAccount()) return;
          await pendingProp.write(null, limited: false);
          return;
        } on LkcTeamError catch (e) {
          if (e.kind == LkcTeamErrorKind.wrongPassphrase) {
            // Retain all recorded candidates: `wrongPassphrase` may reflect a
            // secret-key mismatch rather than an obsolete source passphrase.
            continue;
          }
          Loggers.app.warning('Deferred LK Cloud account key passphrase change failed', e);
          return;
        }
      }

      // None of the recorded source passphrases opened the remote key with the
      // current secret key; clear the pending record ONLY when the remote key
      // is confirmed sealed under `(newPwd, secretKey)` (or no longer exists),
      // never on an ambiguous `wrongPassphrase` mismatch.
      if (!sameAccount()) return;
      try {
        final creationsBeforeFetch = LkcAccountKeyStore.creationsMark(uid);
        final fetched = await t.fetchAccountKey(
          passphrase: newPwd,
          secretKey: secretKey,
          allowLegacy: !upgraded,
        );
        if (!sameAccount()) return;
        if (fetched == null) {
          if (!LkcAccountKeyStore.creationsSince(uid, creationsBeforeFetch)) {
            await pendingProp.write(null, limited: false);
          }
        } else if (fetched.twoFactor()) {
          await markAccountKey2fa(uid);
          if (!sameAccount()) return;
          await pendingProp.write(null, limited: false);
        }
      } on LkcTeamError catch (e) {
        if (e.kind != LkcTeamErrorKind.wrongPassphrase) {
          Loggers.app.warning('Deferred LK Cloud account key passphrase verification failed', e);
        }
      }
    } catch (e, s) {
      Loggers.app.warning('Deferred LK Cloud account key passphrase change failed', e, s);
    }
  }

  /// Imports [key] as this device's sync secret key. When an unresolved
  /// external account-key write intent protects a different key for the
  /// signed-in account, probes the account's remote `lkc/identity.age` with
  /// [key] first and clears that account's external intent only upon positive
  /// two-factor decryption proof.
  Future<void> importSecretKey(String key, {required String? replacing}) =>
      SyncKeyring.storeSecretKeyAfter(
        key,
        replacing: replacing,
        prepare: _verifyAndClearExternalIntentForImport,
      );

  Future<void> _verifyAndClearExternalIntentForImport(String canonical) async {
    final intent = await SyncKeyring.externalAccountKeyIntent();
    if (intent == null || intent.key == canonical) return;
    final uid = user.value?.id;
    if (uid == null || !intent.owners.contains(uid)) return;
    await _ensureSession();
    final sid = userSessionIdentity;
    if (sid == null || !isBoundUser(uid)) return;
    bool stillValid() => isBoundUser(uid) && sessionIdentity == sid;

    final pwd = await SecureStoreProps.bakPwd.read(limited: false);
    if (!stillValid()) return;
    final pendingPwd = await _readPendingPassphrase(_pendingAccountKeyPwdProp(uid));
    if (!stillValid()) return;
    final pwds = <String>[
      if (pwd != null && pwd.isNotEmpty) pwd,
      if (pendingPwd != null)
        for (final c in {...pendingPwd.sources, ?pendingPwd.target, ?pendingPwd.rawFallback})
          if (c.isNotEmpty && c != pwd) c,
    ];
    if (pwds.isEmpty) return;

    final t = await teams();
    if (!stillValid()) return;
    var proved = false;
    for (final candidatePwd in pwds) {
      if (!stillValid()) return;
      try {
        final opened = await t.fetchAccountKey(
          passphrase: candidatePwd,
          secretKey: canonical,
          allowLegacy: false,
        );
        if (opened != null && opened.twoFactor()) {
          proved = true;
          break;
        }
      } on LkcTeamError catch (e) {
        if (e.kind != LkcTeamErrorKind.wrongPassphrase) {
          throw _mapTeamError(e, uid);
        }
      }
    }
    if (!proved || !stillValid()) return;
    if (SyncKeyring.ready) {
      await _clearExternalCommit(uid, intent.key);
    } else {
      await SyncKeyring.clearExternalAccountKeyIntentWithoutKeys(
        intent.key,
        account: uid,
      );
    }
  }

  /// The signed-in account's teams and its key ([LkcTeams]), on this
  /// session; see [LkcTeamAccount].
  Future<LkcTeams> teams() async {
    final id = user.value?.id;
    if (id == null) throw StateError('LK Cloud: not signed in');
    final initSession = _session != null ? sessionIdentity : null;
    if (_session != null && !isBoundUser(id)) {
      throw StateError('LK Cloud: not signed in');
    }
    bool sameIdentity() => isBoundUser(id) && (initSession == null || sessionIdentity == initSession);
    if (_teams case (final cachedId, final job)) {
      if (cachedId == id) {
        // Made under a session since ended (signed in again): made anew.
        final made = await job;
        if (made.current() && sameIdentity()) return made;
        if (identical(_teams?.$2, job)) _teams = null;
        if (!sameIdentity()) throw StateError('LK Cloud: not signed in');
      } else {
        _teams = null;
      }
    }
    late final Future<LkcTeams> created;
    created = _ensureSession()
        .then((session) {
          if (!sameIdentity()) throw StateError('LK Cloud: not signed in');
          return LkcTeams(session: session, userId: id);
        })
        .catchError((Object e, StackTrace s) {
          if (identical(_teams?.$2, created)) _teams = null;
          Error.throwWithStackTrace(e, s);
        });
    _teams = (id, created);
    return await created;
  }

  (String, Future<LkcTeams>)? _teams;

  /// Load the saved session and its user. A session the IdP or homebase
  /// refuses is dropped; on any other error it is kept, and the error thrown.
  Future<void> init() async {
    // The names of the lines the account row shows; the page reads it again.
    if (catalog.value == null) {
      unawaited(refreshCatalog().then((_) {}, onError: (_) {}));
    }
    final session = await _ensureSession();
    if (!session.signedIn()) return _signedOut();
    final initSession = _sessionIdentityOf(session);
    // Show the last-read account in the UI until homebase confirms who owns the
    // restored session, without binding `_userSession` to an unverified cached
    // profile (an interrupted sign-in could have saved a different session).
    if (_pendingSignInToken == null && _userSession == null && user.value == null) {
      final cachedUser = _cached(
        _kUser,
        (d) => LkcUser.fromJson(d as Map<String, dynamic>),
      );
      if (cachedUser != null) {
        _setUserForSession(cachedUser, null);
      }
    }
    entitlements.value ??= _cached(
      _kEntitlements,
      (d) => _list(d, LkcEntitlement.fromJson),
    );
    try {
      await refresh();
    } on LkcException catch (e) {
      // Only forget on a homebase permission refusal for the session `init`
      // started with (not a local session-change guard or a newer `signIn`).
      if (e.isPerm &&
          initSession != null &&
          _sessionIdentityOf(session) == initSession &&
          _pendingSignInToken == null) {
        await forget('homebase refused the account: ${e.message}');
      }
      rethrow;
    }
  }

  /// Re-read the user and the entitlements.
  Future<void> refresh() async {
    await _refreshUser();
    await refreshEntitlements();
    _refreshedAt = DateTime.now();
  }

  DateTime? _refreshedAt;

  /// Whether [refresh] ran in the last minute: a page opened again needn't.
  bool get fresh {
    final at = _refreshedAt;
    return at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 1);
  }

  Future<LkcUser> _refreshUser({int? signInToken}) async {
    final session = await _ensureSession();
    final reqSession = _sessionIdentityOf(session);
    final data = await _call('GET', '/auth/user');
    final u = LkcUser.fromJson(data as Map<String, dynamic>);
    if (reqSession == null ||
        _sessionIdentityOf(session) != reqSession ||
        (signInToken != null ? _pendingSignInToken != signInToken : _pendingSignInToken != null)) {
      throw const LkcException(reason: 'session_superseded', message: 'Signed-in session changed');
    }
    SyncKeyring.syncLkcAccount(u.id);
    _setUserForSession(u, reqSession, clearSignInToken: signInToken);
    cache.write(_kUser, data);
    return u;
  }

  /// Sign in at the IdP: AppAuth where the app has a URL scheme, a loopback
  /// redirect elsewhere. Null when the user cancels.
  Future<LkcUser?> signIn() async {
    final tokens = await _idp.signIn();
    if (tokens == null) return null;
    final session = await _ensureSession();
    // Unbind any previous profile before the new session is installed so sync
    // calls cannot pair the old account ID with the new session during refresh.
    final signInToken = ++_signInToken;
    final prevUser = user.value;
    final prevUserSession = _userSession;
    _pendingSignInToken = signInToken;
    _userSession = null;
    _accountSessionGen++;
    // Drop cached profile before installing new tokens and wait for the
    // removals to finish so an interrupted sign-in cannot leave the prior
    // account's cache beside the new session.
    try {
      await cache.remove(_kUser);
      await cache.remove(_kEntitlements);
      if (cache.read(_kUser) != null || cache.read(_kEntitlements) != null) {
        throw StateError('LK Cloud: failed to clear cached profile before sign-in');
      }
      await session.signIn(
        access: tokens.access,
        refresh: tokens.refresh,
        expiresAtMs: tokens.expiresAt.millisecondsSinceEpoch,
      );
    } catch (e) {
      if (_pendingSignInToken == signInToken) {
        _pendingSignInToken = null;
        if (prevUser != null &&
            user.value?.id == prevUser.id &&
            prevUserSession != null &&
            _sessionIdentityOf(session) == prevUserSession) {
          _userSession = prevUserSession;
        }
      }
      if (e is LkcError) throw LkcException(message: e.detail);
      rethrow;
    }
    final installedSession = _sessionIdentityOf(session);
    // Drop the previous account's team/signing handles immediately once the
    // new session is installed, before `/auth/user` resolves the new profile.
    _teams = null;
    _detachPersonalAuth();
    try {
      final u = await _refreshUser(signInToken: signInToken);
      await refreshEntitlements();
      return u;
    } catch (_) {
      if (_pendingSignInToken == signInToken) {
        _pendingSignInToken = null;
      }
      // Drop the tokens only if this sign-in's installed session is still the
      // active unbound session (never tear down a newer concurrent sign-in).
      if (installedSession != null &&
          _sessionIdentityOf(session) == installedSession &&
          _userSession != installedSession) {
        _clear();
        await session.signOut(why: 'the account could not be read after signing in');
      }
      rethrow;
    }
  }

  /// Run by [signOut] while the session still holds, to end what the app
  /// made with it (a [conduitKey], say). One that fails is logged and passed.
  final beforeSignOut = <Future<void> Function()>[];

  /// Told whenever the user is known to be signed out: by [signOut], by a
  /// session that ended (the IdP, homebase, a refresh lost), and by [init]
  /// finding none. Maybe more than once for one sign-out.
  final onSignedOut = <void Function()>[];

  void _signedOut() {
    for (final f in [...onSignedOut]) {
      try {
        f();
      } catch (e, s) {
        Loggers.app.warning('LK Cloud signed out', e, s);
      }
    }
  }

  /// Sign out here and end the session at the IdP; [why] is logged.
  Future<void> signOut([String why = 'signed out by the user']) async {
    await _unregisterDevice();
    for (final f in [...beforeSignOut]) {
      try {
        await f();
      } catch (e, s) {
        Loggers.app.warning('LK Cloud before sign-out', e, s);
      }
    }
    _clear();
    await (await _ensureSession()).signOut(why: why);
  }

  /// Signed out here only: homebase refused the token. [why] is logged.
  Future<void> forget([String why = 'homebase refused the session']) async {
    _clear();
    await _session?.forget(why: why);
  }

  void _clear() {
    // Of the account signed in: another's teams and signing auth are not this one's.
    _accountSessionGen++;
    _teams = null;
    _detachPersonalAuth();
    SyncKeyring.syncLkcAccount(null);
    _refreshedAt = null;
    usage.value = null;
    _setUserForSession(null, null);
    entitlements.value = null;
    cache
      ..remove(_kUser)
      ..remove(_kEntitlements);
    _signedOut();
  }

  /// The access token to send, refreshed by the session once due. A session
  /// that is over, or none: [LkcCode.perm].
  Future<String> _accessToken() async {
    final session = _session ?? await _ensureSession();
    // Asked without waiting while it needs no refresh: Rust says when it does.
    if (session.freshAccessToken() case final token?) return token;
    try {
      return await session.accessToken();
    } on LkcError catch (e) {
      if (e.failure == LkcFailure.rejected) {
        _clear();
        throw const LkcException(code: LkcCode.perm);
      }
      throw LkcException(message: e.detail);
    }
  }

  Future<void> updateUser({String? name, String? avatar}) async {
    await _call('POST', '/auth/user', body: {'name': ?name, 'avatar': ?avatar});
    await _refreshUser();
  }

  /// Whether the user has a subscription only its app store can cancel. Ask
  /// them to cancel it there before [deleteAccount]: the server can't, and it
  /// would keep renewing.
  Future<bool> hasStoreSubscription() async {
    final list = await refreshEntitlements();
    return list.any((e) => e.source.isStore && e.status != LkcStatus.canceled);
  }

  /// Delete the account and its files; web subscriptions are canceled.
  ///
  /// The tokens are revoked and dropped too: the IdP identity stays, and a
  /// valid token would make an empty account again.
  Future<void> deleteAccount() async {
    await _unregisterDevice();
    await _call('DELETE', '/auth/user');
    await signOut('the account was deleted');
  }

  // Conduit

  /// This device's Conduit API key for this app ([LkcOidc.clientId]). Conduit
  /// knows the user by the sign-in: nothing to register there. Asked again
  /// for the same [device], it answers a new key and the old one stops
  /// working. [deviceName] is what the user sees in Conduit's portal.
  Future<String> conduitKey({
    required String device,
    String? deviceName,
  }) async {
    final data = await _conduitCall(
      'POST',
      '/v0/user/app-keys',
      body: {
        'app': oidc.clientId,
        'device_id': device,
        'device_name': ?deviceName,
      },
    );
    final item = data is Map ? data['item'] : null;
    final key = item is Map ? item['key'] : null;
    if (key is! String || key.isEmpty) {
      throw const LkcException(message: 'Conduit sent no key');
    }
    return key;
  }

  /// Ends the key [conduitKey] made for [device]; one already gone is done.
  Future<void> dropConduitKey(String device) async {
    try {
      await _conduitCall(
        'DELETE',
        '/v0/user/app-keys/${Uri.encodeComponent(oidc.clientId)}/${Uri.encodeComponent(device)}',
      );
    } on LkcException catch (e) {
      if (e.status != HttpStatus.notFound) rethrow;
    }
  }

  /// Conduit's reply, or its `error` as an [LkcException]. Its refusal says
  /// nothing of the LK Cloud session, which stays.
  Future<Object?> _conduitCall(String method, String path, {Object? body}) async {
    final token = await _accessToken();
    final Response<Object?> res;
    try {
      res = await _conduit.request<Object?>(
        path,
        data: body,
        options: Options(
          method: method,
          headers: {HttpHeaders.authorizationHeader: 'Bearer $token'},
        ),
      );
    } on DioException catch (e) {
      throw LkcException(message: e.message ?? e.type.name);
    }
    final status = res.statusCode ?? 0;
    final data = res.data;
    if (status >= 200 && status < 300) return data;
    final error = data is Map ? data['error'] : null;
    throw LkcException(
      status: status,
      message: error is String ? error : null,
    );
  }

  // Uptimer

  /// The heartbeat push URL for a one-time [token] issued by Uptimer.
  Uri uptimerPushUrl(String token) =>
      uptimerUrl.resolve('/api/v1/push/${Uri.encodeComponent(token)}');

  /// Sends an authenticated request to Uptimer ([uptimerUrl]) using the
  /// signed-in LK Cloud access token. Uptimer's refusal says nothing of the
  /// LK Cloud session, which stays.
  Future<Object?> uptimerCall(
    String method,
    String path, {
    Map<String, dynamic>? query,
    Object? body,
  }) async {
    final token = await _accessToken();
    final Response<Object?> res;
    try {
      res = await _uptimer.request<Object?>(
        path,
        queryParameters: query,
        data: body,
        options: Options(
          method: method,
          headers: {
            HttpHeaders.authorizationHeader: 'Bearer $token',
            HttpHeaders.acceptHeader: 'application/json',
          },
        ),
      );
    } on DioException catch (e) {
      throw LkcException(message: e.message ?? e.type.name);
    }
    final status = res.statusCode ?? 0;
    Object? data = res.data;
    if (data is String && data.isNotEmpty) {
      try {
        data = jsonDecode(data);
      } on FormatException {
        if (status >= 200 && status < 300) {
          throw LkcException(status: status, message: 'Invalid JSON reply');
        }
      }
    }
    if (status >= 200 && status < 300) return data;
    String? reason;
    String? message;
    if (data is Map) {
      final err = data['error'];
      if (err is Map) {
        final code = err['code'];
        final msg = err['message'];
        if (code is String) reason = code;
        if (msg is String) message = msg;
      } else if (err is String) {
        message = err;
      }
    }
    throw LkcException(status: status, reason: reason, message: message);
  }

  // Push devices

  /// Register this device's APNs [token] for push to the signed-in user,
  /// after signing in and whenever the app has a token (it may change).
  ///
  /// [appId] is the APNs topic, the app's bundle id; [sandbox] is APNs'
  /// development environment, a debug or profile build's.
  Future<LkcDevice> registerDevice({
    required String token,
    required String appId,
    required bool sandbox,
  }) {
    final registering = _registerDevice(token, appId, sandbox);
    _registering = registering;
    return registering;
  }

  /// A registration in flight, which a sign-out waits for to drop what it adds.
  Future<LkcDevice>? _registering;

  Future<LkcDevice> _registerDevice(
    String token,
    String appId,
    bool sandbox,
  ) async {
    final device = LkcDevice.fromJson(
      await _call(
        'POST',
        '/v2/devices',
        body: {
          'platform': 'ios',
          'app_id': appId,
          'token': token,
          'sandbox': sandbox,
        },
      ) as Map<String, dynamic>,
    );
    cache.write(_kDevice, device.id);
    return device;
  }

  /// Every device registered for push to the user.
  Future<List<LkcDevice>> devices() async =>
      _list(await _call('GET', '/v2/devices'), LkcDevice.fromJson);

  Future<void> deleteDevice(String id) async {
    await _call('DELETE', '/v2/devices/${Uri.encodeComponent(id)}');
    if (cache.read(_kDevice) == id) cache.remove(_kDevice);
  }

  /// No more push here for the user who is leaving. Best effort: one that
  /// fails stays with the account until APNs reports the token gone, or the
  /// same token is registered again by whoever signs in next.
  Future<void> _unregisterDevice() async {
    await _registering?.then((_) {}, onError: (_) {});
    _registering = null;
    final id = cache.read(_kDevice);
    if (id is! String || !signedIn) return;
    try {
      await deleteDevice(id);
    } catch (e) {
      debugPrint('LKC device unregister: ${e.runtimeType}');
    }
  }

  // Subscriptions

  Future<List<LkcEntitlement>> refreshEntitlements() async {
    final session = await _ensureSession();
    final reqSession = _sessionIdentityOf(session);
    final data = await _call('GET', '/v2/entitlements');
    final list = _list(data, LkcEntitlement.fromJson);
    if (reqSession == null ||
        _sessionIdentityOf(session) != reqSession ||
        _pendingSignInToken != null) {
      throw const LkcException(reason: 'session_superseded', message: 'Signed-in session changed');
    }
    entitlements.value = list;
    cache.write(_kEntitlements, data);
    return list;
  }

  /// The effective plan of [line], if any.
  LkcEntitlement? entitlementOf(String line) =>
      entitlements.value?.where((e) => e.line.name == line).firstOrNull;

  /// Every subscription, ended ones included, newest change first.
  Future<List<LkcEntitlement>> subscriptions() async => _list(
    await _call('GET', '/v2/billing/subscriptions'),
    LkcEntitlement.fromJson,
  );

  /// Read [paywall] again in [localeName] (`l10n.localeName`). Public: no
  /// sign-in needed. What was read before in that locale shows meanwhile, and
  /// stays when homebase does not answer.
  Future<LkcPaywall> refreshPaywall(String localeName) async {
    // Homebase resolves the tag: `zh` and `zh-TW` to its Chinese scripts.
    final locale = localeName.replaceAll('_', '-');
    final key = _kPaywall(locale);
    if (_paywallKey != key) {
      _paywallKey = key;
      // Another locale's rows until this one's arrive, rather than none.
      final kept = _cached(
        key,
        (d) => LkcPaywall.fromJson(_Tagged.of(d)!.data as Map<String, dynamic>),
      );
      if (kept != null) paywall.value = kept;
    }
    final data = await _public(
      '/v2/billing/paywall',
      key,
      query: {'locale': locale},
    );
    final LkcPaywall read;
    try {
      read = LkcPaywall.fromJson(data as Map<String, dynamic>);
    } catch (_) {
      // Not kept: its ETag would bring the same body back as a 304.
      cache.remove(key);
      rethrow;
    }
    // A read for a locale asked for since answers late.
    if (_paywallKey == key) paywall.value = read;
    return read;
  }

  /// The cache key [paywall] was last read under.
  String? _paywallKey;

  /// Read [catalog] again. Public: no sign-in needed.
  Future<LkcCatalog> refreshCatalog() async {
    final data = await _public('/v2/billing/plans', _kCatalog);
    return catalog.value = LkcCatalog.fromJson(data);
  }

  /// The `data` of a public reply, kept under [key] with its ETag: the copy
  /// kept is sent for again, and a 304 confirms it.
  Future<Object?> _public(
    String path,
    String key, {
    Map<String, String>? query,
  }) async {
    final kept = _Tagged.of(cache.read(key));
    final res = await _api.get<Object?>(
      path,
      queryParameters: query,
      options: Options(headers: {HttpHeaders.ifNoneMatchHeader: ?kept?.etag}),
    );
    if (res.statusCode == HttpStatus.notModified && kept != null) {
      return kept.data;
    }
    final data = unwrap(res.statusCode, res.data);
    cache.write(key, {
      'etag': ?res.headers.value(HttpHeaders.etagHeader),
      'data': data,
    });
    return data;
  }

  /// Open the Stripe checkout of [plan] in the browser, with a discount [code].
  /// The entitlements are read again when the app comes back.
  ///
  /// Throws [StateError] where [webCheckout] is off.
  Future<void> openCheckout(String plan, {String? code}) async {
    _checkWebCheckout();
    final res = await _call(
      'POST',
      '/v2/billing/stripe/checkout',
      body: {
        'plan': plan,
        if (code != null && code.trim().isNotEmpty) 'code': code.trim(),
      },
    );
    await _openBilling(res);
  }

  /// Open the Stripe customer portal, where the user manages web subscriptions.
  ///
  /// Throws [StateError] where [webCheckout] is off.
  Future<void> openPortal() async {
    _checkWebCheckout();
    await _openBilling(await _call('POST', '/v2/billing/stripe/portal'));
  }

  void _checkWebCheckout() {
    if (!webCheckout) throw StateError('Web checkout is off on this platform');
  }

  AppLifecycleListener? _returnListener;

  Future<void> _openBilling(Object? res) async {
    final url = Uri.parse((res as Map<String, dynamic>)['url'] as String);
    _returnListener?.dispose();
    _returnListener = AppLifecycleListener(
      onResume: () {
        _returnListener?.dispose();
        _returnListener = null;
        unawaited(
          refreshEntitlements().then(
            (_) {},
            onError: (Object e) {
              debugPrint('LKC entitlements after billing: $e');
            },
          ),
        );
      },
    );
    if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
      _returnListener?.dispose();
      _returnListener = null;
      throw StateError('No browser to open the billing page');
    }
  }

  // Files

  /// The files of [dir] (the user's own by default), newest first.
  Future<List<LkcFile>> files({String? dir}) async => _list(
    await _call('GET', '/file/meta', query: {'dir': ?dir}),
    LkcFile.fromJson,
  );

  /// What the files of [dir] (the user's own by default) take, and its quota.
  /// What the files of [dir] take, and its quota; the user's own, also kept
  /// in [usage], by default.
  Future<LkcUsage> refreshUsage({String? dir}) async {
    final u = LkcUsage.fromJson(
      await _call('GET', '/file/usage', query: {'dir': ?dir})
          as Map<String, dynamic>,
    );
    if (dir == null) usage.value = u;
    return u;
  }

  /// Upload [size] bytes of [data] straight to the object store, up to 5 GB.
  /// Returns the stored name.
  ///
  /// [name] is the stored name, a random one keeping [originalName]'s
  /// extension when null. Rejections carry the reasons `file_exists`,
  /// `file_too_large`, `file_quota`, `upload_unknown` and `upload_size`.
  Future<String> upload({
    required Stream<List<int>> data,
    required int size,
    required String originalName,
    String? name,
    String? dir,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    final upload = LkcUpload.fromJson(
      await _call(
        'POST',
        '/file/uploads',
        body: {
          'original_name': originalName,
          'size': size,
          'name': ?name,
          'dir': ?dir,
        },
      ) as Map<String, dynamic>,
    );
    final res = await _store.putUri<void>(
      upload.url,
      data: data,
      options: Options(
        headers: {Headers.contentLengthHeader: size},
        contentType: 'application/octet-stream',
        responseType: ResponseType.plain,
      ),
      onSendProgress: onProgress,
      cancelToken: cancelToken,
    );
    final status = res.statusCode ?? 0;
    if (status < 200 || status >= 300) throw LkcException(status: status);
    return await _call('POST', '/file/uploads/${upload.id}/complete') as String;
  }

  /// [upload] of a local [file].
  Future<String> uploadFile(
    File file, {
    String? originalName,
    String? name,
    String? dir,
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async => upload(
    data: file.openRead(),
    size: await file.length(),
    originalName: originalName ?? file.uri.pathSegments.last,
    name: name,
    dir: dir,
    onProgress: onProgress,
    cancelToken: cancelToken,
  );

  /// A URL to download [name] from for about an hour, saved as its original name.
  Future<LkcLink> link(String name, {String? dir}) async => LkcLink.fromJson(
    await _call('GET', '/file/link', query: {'name': name, 'dir': ?dir})
        as Map<String, dynamic>,
  );

  /// Delete files by their stored names. Returns the names deleted; names
  /// without a file are skipped.
  Future<List<String>> deleteFiles(List<String> names, {String? dir}) async {
    final res = await _call(
      'DELETE',
      '/file',
      body: {'names': names, 'dir': ?dir},
    );
    return [for (final n in res as List? ?? const []) n as String];
  }

  // Transport

  /// The `data` of a homebase reply, or throws its rejection.
  Future<Object?> _call(
    String method,
    String path, {
    Map<String, dynamic>? query,
    Object? body,
    bool auth = true,
  }) async {
    final token = auth ? await _accessToken() : null;
    final res = await _api.request<Object?>(
      path,
      queryParameters: query,
      data: body,
      options: Options(
        method: method,
        headers: {if (auth) HttpHeaders.authorizationHeader: 'Bearer $token'},
      ),
    );
    return unwrap(res.statusCode, res.data);
  }

  /// The `data` of a reply [body], or throws its rejection. Dio decodes a JSON
  /// reply; anything else, such as a proxy's error page, stays a string.
  @visibleForTesting
  static Object? unwrap(int? status, Object? body) {
    final Object? json;
    try {
      json = body is String && body.isNotEmpty ? jsonDecode(body) : body;
    } on FormatException {
      throw LkcException(status: status);
    }
    if (json is! Map<String, dynamic>) throw LkcException(status: status);
    // An `Ok` reply leaves the code out.
    final idx = json['code'] ?? 0;
    final code = idx is int && idx >= 0 && idx < LkcCode.values.length
        ? LkcCode.values[idx]
        : null;
    if (code == LkcCode.ok) return json['data'];
    final reason = json['reason'] as String?;
    final data = json['data'];
    throw LkcException(
      code: code,
      reason: reason,
      message: reason != null && data is String ? data : json['msg'] as String?,
      status: status,
    );
  }

  static List<T> _list<T>(
    Object? data,
    T Function(Map<String, dynamic>) fromJson,
  ) => [
    for (final e in data as List? ?? const [])
      fromJson(e as Map<String, dynamic>),
  ];

  void dispose() {
    paywall.dispose();
    catalog.dispose();
    usage.dispose();
    _returnListener?.dispose();
    user.dispose();
    entitlements.dispose();
    _api.close();
    _store.close();
    _conduit.close();
    _uptimer.close();
  }
}

/// A public reply kept with its ETag.
extension type const _Tagged(Map<String, dynamic> _json) {
  /// Null for none, or a copy kept before ETags were.
  static _Tagged? of(Object? json) =>
      json is Map<String, dynamic> ? _Tagged(json) : null;

  String? get etag => _json['etag'] as String?;
  Object? get data => _json['data'];
}

/// Replies kept in the app's preferences: nothing secret, the tokens are elsewhere.
class LkcCache {
  final String prefix;

  LkcCache({this.prefix = 'lkc_cache_'});

  Object? read(String key) {
    final raw = PrefStore.shared.get<String>('$prefix$key');
    if (raw == null) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  void write(String key, Object? data) {
    // Not a setting: no backup or sync is due for it.
    unawaited(
      PrefStore.shared.set(
        '$prefix$key',
        jsonEncode(data),
        updateLastUpdateTsOnSet: false,
      ),
    );
  }

  FutureOr<void> remove(String key) =>
      PrefStore.shared.remove('$prefix$key', updateLastUpdateTsOnRemove: false).then((_) {});
}

/// A cache held in memory only, for tests and for apps without preferences.
final class LkcMemoryCache extends LkcCache {
  final _data = <String, Object?>{};

  LkcMemoryCache();

  @override
  Object? read(String key) => _data[key];

  @override
  void write(String key, Object? data) => _data[key] = data;

  @override
  void remove(String key) => _data.remove(key);
}
