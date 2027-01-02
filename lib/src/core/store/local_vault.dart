import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart'
    show AndroidOptions;
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

/// How [SecureStore] secrets and the SQLite database key are protected.
enum LocalVaultMode {
  /// Operating system's built-in keystore (Keychain on Apple, Keystore on
  /// Android, Secret Service on Linux, Credential Manager/DPAPI on Windows).
  system,

  /// Mode 1A: X25519 identity sealed by a user passphrase via `age` scrypt
  /// (`vault.id.age` + `vault.enc`, `0600` on POSIX).
  passphrase,

  /// Mode 1B: random X25519 identity stored in a local file (`vault.key` +
  /// `vault.enc`, `0600` on POSIX) for passwordless startup.
  keyfile,

  /// Fresh-install in-memory session when the system keystore is unavailable
  /// and the user has not chosen a persistent backend yet.
  ephemeral,
}

/// Availability state of the operating system's built-in keystore.
enum SystemKeystoreState {
  /// System keystore responded normally.
  available,

  /// System keystore exists, but is currently locked or requires user
  /// authentication.
  locked,

  /// System keystore is missing, broken, unentitled, or unreachable.
  unavailable,

  /// Not probed yet (e.g., local 1A/1B vault booted without triggering an OS
  /// unlock dialog). Call [LocalVault.recheckKeystore] on demand.
  unknown,
}

/// Startup decision produced by [LocalVault.probe].
enum LocalVaultProbe {
  /// Use the operating system's built-in keystore as usual.
  useSystem,

  /// Local passphrase vault (`vault.id.age`) exists and must be unlocked
  /// before opening the database.
  needsPassphraseUnlock,

  /// Local keyfile vault (`vault.key`) exists and has been unlocked
  /// automatically.
  readyKeyfile,

  /// Fresh install with no usable system keystore and no existing database:
  /// the app may launch into an ephemeral in-memory session and prompt for a
  /// persistent mode (1A / 1B / system) before saving data.
  freshNoKeystore,

  /// An encrypted `store.db` already exists without a local vault, while the
  /// system keystore is unavailable or locked. Never downgrade or overwrite;
  /// ask the user to unlock/fix their system keystore or explicitly archive
  /// and switch modes.
  existingDbKeystoreUnavailable,
}

/// Failure category raised by [LocalVault].
enum LocalVaultErrorKind {
  vaultLocked,
  invalidState,
  keystoreUnavailable,
  permissionFailed,
  corruptedVault,
  migrationFailed,
  migrationConflict,
}

/// Typed failure raised by [LocalVault] operations.
final class LocalVaultException implements Exception {
  const LocalVaultException(this.kind, this.message, {this.cause});

  final LocalVaultErrorKind kind;
  final String message;
  final Object? cause;

  @override
  String toString() =>
      'LocalVaultException(${kind.name}): $message${cause == null ? '' : ' ($cause)'}';
}

/// Immutable snapshot of [LocalVault]'s active state.
@immutable
final class LocalVaultStatus {
  const LocalVaultStatus({
    this.mode = LocalVaultMode.system,
    this.keystoreState = SystemKeystoreState.available,
    this.locked = false,
    this.keyfilePermissionsTightened = false,
    this.vaultDir,
    this.lastKeystoreError,
  });

  final LocalVaultMode mode;
  final SystemKeystoreState keystoreState;
  final bool locked;

  /// True when an overly broad `vault.key` / `vault.id.age` / `vault.enc` mode
  /// was found at startup on POSIX and tightened back to `0600`.
  final bool keyfilePermissionsTightened;

  final String? vaultDir;
  final String? lastKeystoreError;

  bool get keystoreAvailable => keystoreState == SystemKeystoreState.available;
  bool get isFallbackActive => mode != LocalVaultMode.system;

  LocalVaultStatus copyWith({
    LocalVaultMode? mode,
    SystemKeystoreState? keystoreState,
    bool? locked,
    bool? keyfilePermissionsTightened,
    String? vaultDir,
    Object? lastKeystoreError = _unset,
  }) => LocalVaultStatus(
    mode: mode ?? this.mode,
    keystoreState: keystoreState ?? this.keystoreState,
    locked: locked ?? this.locked,
    keyfilePermissionsTightened:
        keyfilePermissionsTightened ?? this.keyfilePermissionsTightened,
    vaultDir: vaultDir ?? this.vaultDir,
    lastKeystoreError: identical(lastKeystoreError, _unset)
        ? this.lastKeystoreError
        : lastKeystoreError as String?,
  );

  static const _unset = Object();
}

/// Cross-platform unified local vault and fallback backend for [SecureStore]
/// and [SqliteDb].
///
/// Serves both as a resilience fallback when the OS keystore is unavailable or
/// damaged (Linux without `org.freedesktop.secrets`, rooted Android with a
/// broken Keystore, Windows DPAPI/Credential Manager errors, unsigned Apple
/// builds) and as an opt-in passphrase-protected key vault on any native
/// platform.
///
/// Wraps all `SecureStore` entries (including [SecureStoreProps.hivePwd] and
/// synced entries like `bakPwd`, `syncIdentity.*`, `lkcAccountKey.*`, and
/// `lkcTeamTrust.*`) in an `age` envelope encrypted to an X25519 identity:
/// - **Mode 1A (`passphrase`)**: identity sealed with `age -p` (scrypt) in
///   `vault.id.age`; entries sealed to its recipient in `vault.enc`.
/// - **Mode 1B (`keyfile`)**: identity stored in `vault.key` (`0600` on POSIX);
///   entries sealed to its recipient in `vault.enc`.
/// - **Ephemeral**: in-memory entries only on a fresh launch when the system
///   keystore is unavailable, avoiding a startup crash while keeping zero
///   plaintext on disk until the user chooses 1A, 1B, or system keystore.
///
/// Switching between 1A, 1B, and the system keystore only re-wraps or relocates
/// the key envelope; `store.db` does not need to be re-encrypted.
abstract final class LocalVault {
  /// Encrypted JSON map of all `SecureStore` entries (X25519 `age`).
  static const encFileName = 'vault.enc';

  /// Mode 1A: X25519 identity encrypted with the user's passphrase (`age -p`).
  static const passphraseKeyFileName = 'vault.id.age';

  /// Mode 1B: raw X25519 identity stored with owner-only `0600` permissions on
  /// POSIX platforms.
  static const keyfileName = 'vault.key';

  /// Minimum Unicode scalar count accepted for a Mode 1A master passphrase.
  static const minPassphraseLength = 8;

  static const _probeKey = '_fllib_keystore_probe';
  static const _vaultSchemaVersion = 1;
  static const _mode0600 = 0x180;
  static const _mode0700 = 0x1C0;
  static const _modeMask = 0xFFF;

  static final ValueNotifier<LocalVaultStatus> status = ValueNotifier(
    const LocalVaultStatus(),
  );

  /// Optional system keystore stand-in for tests.
  @visibleForTesting
  static FlutterSecureStoragePlatform? systemPlatformOverride;

  /// Optional override for [SecureStore.platformStorageOptions] in tests.
  @visibleForTesting
  static Map<String, String>? storageOptionsOverride;

  /// Optional override for [SecureStore.platformSyncedOptions] in tests.
  @visibleForTesting
  static Map<String, String>? syncedOptionsOverride;

  /// Whether the current host supports POSIX `chmod` permission enforcement.
  static bool get supportsPosixChmod =>
      !kIsWeb &&
      (Platform.isLinux ||
          Platform.isMacOS ||
          Platform.isAndroid ||
          Platform.isIOS);

  static Map<String, String> get _storageOptions =>
      storageOptionsOverride ?? SecureStore.platformStorageOptions;

  static Map<String, String>? get _syncedOptions =>
      syncedOptionsOverride ?? SecureStore.platformSyncedOptions;

  static bool _isSyncedOptions(Map<String, String> options) =>
      options['synchronizable'] == 'true';

  static FlutterSecureStoragePlatform? _systemPlatform;
  static _LocalVaultStoragePlatform? _localPlatform;
  static String? _dir;
  static String? _identity;
  static String? _recipient;
  static final Map<String, String> _entries = {};

  /// Keys written through a synced [SecureStore] namespace (e.g. Apple iCloud
  /// Keychain for `bakPwd`, `syncIdentity.*`, `lkcAccountKey.*`,
  /// `lkcTeamTrust.*`). Preserved across `system <-> local` migrations and
  /// isolated from device-local `SecureStore.reset()`.
  static final Set<String> _syncedKeys = {};

  /// Snapshot of synced key values at the time they were imported from the OS
  /// synced keystore (e.g. iCloud Keychain). Used on `migrateToSystem()` to:
  /// - avoid overwriting newer remote values when this device never edited a key,
  /// - detect two-way conflicts when both this device and another device edited
  ///   the same key, and
  /// - propagate local deletions of imported synced keys (when remote is unchanged).
  static final Map<String, String> _syncedBaseline = {};

  /// Synced keys explicitly written or deleted locally since import from the
  /// OS synced keystore. Ensures deleting and re-creating a key with the same
  /// value is still treated as a local change during `migrateToSystem()`.
  static final Set<String> _syncedDirty = {};
  static Future<void>? _serial;
  static Future<void>? _transition;

  /// Waits for any in-flight backend transition (`system <-> local`) to settle
  /// so callers like [SecureProp] bind their primary and legacy operations to
  /// the same storage backend.
  static Future<void> waitForTransition() async {
    while (_transition != null) {
      await _transition;
    }
  }

  static LocalVaultMode get mode => status.value.mode;
  static bool get isActive => status.value.isFallbackActive;
  static bool get isEphemeral => status.value.mode == LocalVaultMode.ephemeral;
  static bool get isLocked => status.value.locked;
  static bool get isKeystoreAvailable => status.value.keystoreAvailable;

  /// Inspects [dir] (typically `await Paths.storeDir`) and installs the
  /// appropriate [SecureStore] backend.
  ///
  /// Local vault files (`vault.id.age` / `vault.key`) are checked before
  /// touching the OS keystore so Mode 1A/1B startups never trigger an
  /// unsolicited system unlock dialog.
  ///
  /// Pass [hasExistingData] when the caller knows legacy data (such as unmigrated
  /// Hive boxes) already lives in [dir] without a `store.db` yet, so an
  /// unavailable keystore returns [LocalVaultProbe.existingDbKeystoreUnavailable]
  /// without switching into ephemeral mode or deleting an orphaned `vault.enc`.
  static Future<LocalVaultProbe> probe(
    String dir, {
    bool hasExistingData = false,
  }) => _runSerialized(() async {
    if (kIsWeb) {
      _dir = dir;
      _clearMemory();
      _restoreSystemPlatformIfNeeded();
      status.value = LocalVaultStatus(
        mode: LocalVaultMode.system,
        keystoreState: SystemKeystoreState.available,
        vaultDir: dir,
      );
      return LocalVaultProbe.useSystem;
    }

    _captureSystemPlatform();

    final canonicalDir = _canonicalDir(dir);
    final passPath = _file(canonicalDir, passphraseKeyFileName).path;
    final keyPath = _file(canonicalDir, keyfileName).path;
    final encPath = _file(canonicalDir, encFileName).path;
    final dbPath = canonicalDir.joinPath(SqliteDb.fileName);

    final passExists = _existsNoFollow(passPath);
    final keyExists = _existsNoFollow(keyPath);
    final encExists = _existsNoFollow(encPath);
    final dbExists = _isNonEmptyRegularFileOrThrow(dbPath);

    // Local vault files always take precedence over OS keystore availability:
    // if the user selected 1A/1B (proactively or as a fallback), `store.db`'s
    // key lives inside `vault.enc` until explicitly migrated back.
    if (passExists) {
      _requireRegularFile(passPath);
      if (encExists) _requireRegularFile(encPath);
      if (!encExists && (dbExists || hasExistingData)) {
        throw const LocalVaultException(
          LocalVaultErrorKind.corruptedVault,
          'vault.id.age is present alongside existing data, but vault.enc is missing',
        );
      }
      var tightened = _ensureFile0600(passPath);
      if (encExists) {
        tightened = _ensureFile0600(encPath) || tightened;
      }
      _dir = canonicalDir;
      _clearMemory();
      _installLocalPlatform();
      status.value = LocalVaultStatus(
        mode: LocalVaultMode.passphrase,
        keystoreState: SystemKeystoreState.unknown,
        locked: true,
        keyfilePermissionsTightened: tightened,
        vaultDir: canonicalDir,
      );
      return LocalVaultProbe.needsPassphraseUnlock;
    }

    if (keyExists) {
      _requireRegularFile(keyPath);
      if (encExists) _requireRegularFile(encPath);
      if (!encExists && (dbExists || hasExistingData)) {
        throw const LocalVaultException(
          LocalVaultErrorKind.corruptedVault,
          'vault.key is present alongside existing data, but vault.enc is missing',
        );
      }
      var tightened = _ensureFile0600(keyPath);
      if (encExists) {
        tightened = _ensureFile0600(encPath) || tightened;
      }
      final String identity;
      try {
        identity = File(keyPath).readAsStringSync().trim();
      } catch (e) {
        throw LocalVaultException(
          LocalVaultErrorKind.corruptedVault,
          'Failed to read local keyfile',
          cause: e,
        );
      }
      final String recipient;
      try {
        recipient = await AgeCryptor.recipientOf(identity);
      } catch (e) {
        throw LocalVaultException(
          LocalVaultErrorKind.corruptedVault,
          'Local keyfile is invalid',
          cause: e,
        );
      }
      final decoded = encExists
          ? await _readEncFile(File(encPath), identity)
          : const _VaultPayload(
              entries: {},
              syncedKeys: {},
              syncedBaseline: {},
              syncedDirty: {},
            );
      _dir = canonicalDir;
      _entries
        ..clear()
        ..addAll(decoded.entries);
      _syncedKeys
        ..clear()
        ..addAll(decoded.syncedKeys);
      _syncedBaseline
        ..clear()
        ..addAll(decoded.syncedBaseline);
      _syncedDirty
        ..clear()
        ..addAll(decoded.syncedDirty);
      _identity = identity;
      _recipient = recipient;
      _installLocalPlatform();
      status.value = LocalVaultStatus(
        mode: LocalVaultMode.keyfile,
        keystoreState: SystemKeystoreState.unknown,
        locked: false,
        keyfilePermissionsTightened: tightened,
        vaultDir: canonicalDir,
      );
      return LocalVaultProbe.readyKeyfile;
    }

    final keystoreProbe = await _probeSystemKeystore();

    if (encExists) {
      _requireRegularFile(encPath);
      // An orphaned `vault.enc` without `vault.id.age` or `vault.key` can
      // remain if a previous `migrateToSystem` or `system -> 1A/1B` stopped
      // right before deleting `vault.enc`. Recover automatically if the system
      // keystore holds the database key (or no DB exists yet).
      if (keystoreProbe.state == SystemKeystoreState.available) {
        final sys = systemPlatformOverride ?? _systemPlatform;
        final hasDbKey = (!dbExists && !hasExistingData) ||
            (sys != null &&
                await sys.read(
                      key: SecureStoreProps.hivePwd.key,
                      options: _storageOptions,
                    ) !=
                    null);
        if (hasDbKey) {
          _deleteStrictly(File(encPath));
          _dir = canonicalDir;
          _clearMemory();
          _restoreSystemPlatformIfNeeded();
          status.value = LocalVaultStatus(
            mode: LocalVaultMode.system,
            keystoreState: SystemKeystoreState.available,
            locked: false,
            vaultDir: canonicalDir,
          );
          return LocalVaultProbe.useSystem;
        }
        throw const LocalVaultException(
          LocalVaultErrorKind.corruptedVault,
          'vault.enc exists without vault.id.age or vault.key',
        );
      }
      // System keystore is unavailable or locked:
      // - Without an existing store.db or caller-reported legacy data, the
      //   unreadable orphaned `vault.enc` (e.g. crash before writing
      //   `vault.id.age` / `vault.key`) protects nothing; delete it so a fresh
      //   session starts cleanly in ephemeral.
      // - With existing data, keep it untouched and fall through to
      //   `existingDbKeystoreUnavailable` so the user can unlock the keystore.
      if (!dbExists && !hasExistingData) _deleteStrictly(File(encPath));
    }

    if (keystoreProbe.state == SystemKeystoreState.available) {
      _dir = canonicalDir;
      _clearMemory();
      _restoreSystemPlatformIfNeeded();
      status.value = LocalVaultStatus(
        mode: LocalVaultMode.system,
        keystoreState: SystemKeystoreState.available,
        locked: false,
        vaultDir: canonicalDir,
      );
      return LocalVaultProbe.useSystem;
    }

    if (dbExists || hasExistingData) {
      _dir = canonicalDir;
      _clearMemory();
      _restoreSystemPlatformIfNeeded();
      status.value = LocalVaultStatus(
        mode: LocalVaultMode.system,
        keystoreState: keystoreProbe.state,
        locked: false,
        vaultDir: canonicalDir,
        lastKeystoreError: keystoreProbe.error,
      );
      return LocalVaultProbe.existingDbKeystoreUnavailable;
    }

    _dir = canonicalDir;
    _clearMemory();
    _installLocalPlatform();
    status.value = LocalVaultStatus(
      mode: LocalVaultMode.ephemeral,
      keystoreState: keystoreProbe.state,
      locked: false,
      vaultDir: canonicalDir,
      lastKeystoreError: keystoreProbe.error,
    );
    return LocalVaultProbe.freshNoKeystore;
  });

  /// Unlocks a Mode 1A (`passphrase`) vault with [passphrase].
  ///
  /// Throws [WrongPasswordException] if [passphrase] is incorrect.
  static Future<void> unlockWithPassphrase(String passphrase) =>
      _runSerialized(() async {
        if (status.value.mode != LocalVaultMode.passphrase) {
          throw const LocalVaultException(
            LocalVaultErrorKind.invalidState,
            'Vault is not in passphrase mode',
          );
        }
        final dir = _requireDir();
        final passPath = _file(dir, passphraseKeyFileName).path;
        final encPath = _file(dir, encFileName).path;
        final dbPath = dir.joinPath(SqliteDb.fileName);

        if (!_existsNoFollow(passPath)) {
          throw const LocalVaultException(
            LocalVaultErrorKind.corruptedVault,
            'vault.id.age is missing',
          );
        }
        _requireRegularFile(passPath);
        final encExists = _existsNoFollow(encPath);
        if (encExists) _requireRegularFile(encPath);
        final dbExists = _isNonEmptyRegularFileOrThrow(dbPath);
        if (!encExists && dbExists) {
          throw const LocalVaultException(
            LocalVaultErrorKind.corruptedVault,
            'vault.id.age is present alongside store.db, but vault.enc is missing',
          );
        }

        var tightened = _ensureFile0600(passPath);
        if (encExists) {
          tightened = _ensureFile0600(encPath) || tightened;
        }

        final identity = await _decryptPassphraseIdentity(passPath, passphrase);
        final String recipient;
        try {
          recipient = await AgeCryptor.recipientOf(identity);
        } catch (e) {
          throw LocalVaultException(
            LocalVaultErrorKind.corruptedVault,
            'Decrypted vault identity is invalid',
            cause: e,
          );
        }

        final decoded = encExists
            ? await _readEncFile(File(encPath), identity)
            : const _VaultPayload(
                entries: {},
                syncedKeys: {},
                syncedBaseline: {},
                syncedDirty: {},
              );

        // Clean up any leftover `vault.key` from an interrupted 1B -> 1A
        // upgrade once 1A decryption succeeds.
        final staleKeyFile = _file(dir, keyfileName);
        if (_existsNoFollow(staleKeyFile.path)) {
          _deleteStrictly(staleKeyFile);
        }

        _entries
          ..clear()
          ..addAll(decoded.entries);
        _syncedKeys
          ..clear()
          ..addAll(decoded.syncedKeys);
        _syncedBaseline
          ..clear()
          ..addAll(decoded.syncedBaseline);
        _syncedDirty
          ..clear()
          ..addAll(decoded.syncedDirty);
        _identity = identity;
        _recipient = recipient;
        _installLocalPlatform();

        status.value = status.value.copyWith(
          locked: false,
          keyfilePermissionsTightened:
              status.value.keyfilePermissionsTightened || tightened,
        );
      });

  /// Verifies [passphrase] against the on-disk `vault.id.age` without mutating
  /// vault state. Throws [WrongPasswordException] if incorrect.
  static Future<void> verifyPassphrase(String passphrase) =>
      _runSerialized(() async {
        await _verifyActivePassphraseInternal(passphrase);
      });

  /// Enables or switches to Mode 1A (passphrase-protected local vault).
  ///
  /// Works from `ephemeral`, `keyfile` (1B), or `system`. Re-uses the
  /// existing X25519 identity when upgrading from 1B so `vault.enc` and
  /// `store.db` remain untouched. To rotate an existing Mode 1A passphrase,
  /// call [changePassphrase] instead.
  static Future<void> enablePassphrase(
    String passphrase, {
    String? dir,
  }) => _runTransition(() => _runSerialized(() async {
    _requireNative();
    _validatePassphrase(passphrase);
    if (status.value.locked) {
      throw const LocalVaultException(
        LocalVaultErrorKind.vaultLocked,
        'Unlock the vault before changing protection mode',
      );
    }
    final prevMode = status.value.mode;
    if (prevMode == LocalVaultMode.passphrase) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'Vault is already in passphrase mode; use changePassphrase',
      );
    }
    final rawTargetDir = dir ?? _requireDir();
    final targetDir = _resolveTargetDir(rawTargetDir);
    Directory(targetDir).createSync(recursive: true);
    final resolvedTargetDir = _canonicalizeExistingDir(targetDir);
    if (_dir != null && !_pathsEqual(resolvedTargetDir, _canonicalDir(_dir!))) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'Cannot switch an active vault to a different directory',
      );
    }
    _captureSystemPlatform();

    // When migrating out of system mode, install `_localPlatform` FIRST so any
    // concurrent `FlutterSecureStorage` read/write queues behind `_runSerialized`
    // instead of landing in the system keystore after the snapshot is taken.
    final installedBarrier = prevMode == LocalVaultMode.system;
    if (installedBarrier) _installLocalPlatform();

    var createdEnc = false;
    var createdPass = false;
    final passPath = _file(resolvedTargetDir, passphraseKeyFileName).path;
    final encPath = _file(resolvedTargetDir, encFileName).path;
    late _MigrationSnapshot snapshot;
    late String identity;
    late String recipient;
    try {
      snapshot = await _collectEntriesForMigration(
        prevMode,
        resolvedTargetDir,
      );
      final pair = await _ensureKeyPair();
      identity = pair.identity;
      recipient = pair.recipient;

      final needWriteEnc =
          !_existsNoFollow(encPath) ||
          prevMode == LocalVaultMode.ephemeral ||
          prevMode == LocalVaultMode.system;

      // Pre-seal and verify in memory before touching disk.
      final idBytes = Uint8List.fromList(utf8.encode(identity));
      final String sealedId;
      try {
        sealedId = await AgeCryptor.encrypt(idBytes, passphrase);
      } finally {
        _zeroize(idBytes);
      }
      final sealedIdBytes = Uint8List.fromList(utf8.encode(sealedId));
      final memVerify = await AgeCryptor.decrypt(sealedIdBytes, passphrase);
      try {
        if (utf8.decode(memVerify).trim() != identity) {
          throw const LocalVaultException(
            LocalVaultErrorKind.migrationFailed,
            'In-memory verification of vault.id.age failed',
          );
        }
      } finally {
        _zeroize(memVerify);
      }

      // 1) Write & verify `vault.enc` FIRST so a mid-migration failure never
      // leaves `vault.id.age` pointing at a missing `vault.enc`.
      if (needWriteEnc) {
        createdEnc = !_existsNoFollow(encPath);
        await _writeAndVerifyEncFile(
          encPath,
          snapshot.entries,
          snapshot.syncedKeys,
          snapshot.syncedBaseline,
          snapshot.syncedDirty,
          identity,
          recipient,
        );
      } else {
        _requireRegularFile(encPath);
        _ensureFile0600(encPath);
      }

      // 2) Write `vault.id.age` atomically (`0600` on POSIX) as the commit
      // point and verify read-back.
      createdPass = !_existsNoFollow(passPath);
      _writeFile0600Atomic(passPath, sealedIdBytes);
      final diskVerify = await AgeCryptor.decrypt(
        await File(passPath).readAsBytes(),
        passphrase,
      );
      try {
        if (utf8.decode(diskVerify).trim() != identity) {
          throw const LocalVaultException(
            LocalVaultErrorKind.migrationFailed,
            'Failed to verify written vault.id.age',
          );
        }
      } finally {
        _zeroize(diskVerify);
      }

      // 3) Remove superseded keyfile strictly inside the rollback boundary so
      // a deletion failure rolls back `vault.id.age` instead of leaving disk
      // and in-memory mode split.
      if (prevMode == LocalVaultMode.keyfile) {
        _deleteStrictly(_file(resolvedTargetDir, keyfileName));
      }
    } catch (_) {
      if (createdPass) _deleteBestEffort(File(passPath));
      if (createdEnc) _deleteBestEffort(File(encPath));
      if (installedBarrier) _restoreSystemPlatformIfNeeded();
      rethrow;
    }

    if (prevMode == LocalVaultMode.system) {
      await _deleteMigratedKeystoreKeys(snapshot.deviceLocalKeysToDelete);
    }

    _dir = resolvedTargetDir;
    _entries
      ..clear()
      ..addAll(snapshot.entries);
    _syncedKeys
      ..clear()
      ..addAll(snapshot.syncedKeys);
    _syncedBaseline
      ..clear()
      ..addAll(snapshot.syncedBaseline);
    _syncedDirty
      ..clear()
      ..addAll(snapshot.syncedDirty);
    _identity = identity;
    _recipient = recipient;
    _installLocalPlatform();

    status.value = LocalVaultStatus(
      mode: LocalVaultMode.passphrase,
      keystoreState: status.value.keystoreState,
      locked: false,
      keyfilePermissionsTightened: false,
      vaultDir: resolvedTargetDir,
      lastKeystoreError: status.value.lastKeystoreError,
    );
  }));

  /// Enables or switches to Mode 1B (local keyfile for passwordless startup).
  ///
  /// Callers must surface the local-file isolation trade-off to the user first.
  /// When leaving Mode 1A (`passphrase`), [currentPassphrase] is required and
  /// verified against `vault.id.age` before downgrading to a plaintext keyfile.
  static Future<void> enableKeyfile({
    String? dir,
    String? currentPassphrase,
  }) => _runTransition(() => _runSerialized(() async {
    _requireNative();
    if (status.value.locked) {
      throw const LocalVaultException(
        LocalVaultErrorKind.vaultLocked,
        'Unlock the vault before switching to a keyfile',
      );
    }
    final prevMode = status.value.mode;
    if (prevMode == LocalVaultMode.passphrase) {
      if (currentPassphrase == null || currentPassphrase.isEmpty) {
        throw const WrongPasswordException();
      }
      await _verifyActivePassphraseInternal(currentPassphrase);
    }
    final rawTargetDir = dir ?? _requireDir();
    final targetDir = _resolveTargetDir(rawTargetDir);
    Directory(targetDir).createSync(recursive: true);
    final resolvedTargetDir = _canonicalizeExistingDir(targetDir);
    if (_dir != null && !_pathsEqual(resolvedTargetDir, _canonicalDir(_dir!))) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'Cannot switch an active vault to a different directory',
      );
    }
    if (prevMode == LocalVaultMode.keyfile &&
        _existsNoFollow(_file(resolvedTargetDir, keyfileName).path)) {
      _ensureFile0600(_file(resolvedTargetDir, keyfileName).path);
      final existingEnc = _file(resolvedTargetDir, encFileName).path;
      if (_existsNoFollow(existingEnc)) _ensureFile0600(existingEnc);
      return;
    }

    _captureSystemPlatform();

    final installedBarrier = prevMode == LocalVaultMode.system;
    if (installedBarrier) _installLocalPlatform();

    final keyPath = _file(resolvedTargetDir, keyfileName).path;
    final encPath = _file(resolvedTargetDir, encFileName).path;
    var createdEnc = false;
    var createdKey = false;
    late _MigrationSnapshot snapshot;
    late String identity;
    late String recipient;
    Uint8List? keyBytes;
    try {
      snapshot = await _collectEntriesForMigration(
        prevMode,
        resolvedTargetDir,
      );
      final pair = await _ensureKeyPair();
      identity = pair.identity;
      recipient = pair.recipient;

      final needWriteEnc =
          !_existsNoFollow(encPath) ||
          prevMode == LocalVaultMode.ephemeral ||
          prevMode == LocalVaultMode.system;

      keyBytes = Uint8List.fromList(utf8.encode('$identity\n'));
      // 1) Write & verify `vault.enc` FIRST before writing commit point `vault.key`.
      if (needWriteEnc) {
        createdEnc = !_existsNoFollow(encPath);
        await _writeAndVerifyEncFile(
          encPath,
          snapshot.entries,
          snapshot.syncedKeys,
          snapshot.syncedBaseline,
          snapshot.syncedDirty,
          identity,
          recipient,
        );
      } else {
        _requireRegularFile(encPath);
        _ensureFile0600(encPath);
      }

      // 2) Write `vault.key` atomically (`0600` on POSIX) and verify read-back.
      createdKey = !_existsNoFollow(keyPath);
      _writeFile0600Atomic(keyPath, keyBytes);
      if (File(keyPath).readAsStringSync().trim() != identity) {
        throw const LocalVaultException(
          LocalVaultErrorKind.migrationFailed,
          'Failed to verify written vault.key',
        );
      }

      // 3) Remove superseded `vault.id.age` inside the rollback boundary so a
      // failure deletes the newly created plaintext `vault.key` cleanly.
      if (prevMode == LocalVaultMode.passphrase) {
        _deleteStrictly(_file(resolvedTargetDir, passphraseKeyFileName));
      }
    } catch (_) {
      if (createdKey) _deleteBestEffort(File(keyPath));
      if (createdEnc) _deleteBestEffort(File(encPath));
      if (installedBarrier) _restoreSystemPlatformIfNeeded();
      rethrow;
    } finally {
      if (keyBytes != null) _zeroize(keyBytes);
    }

    if (prevMode == LocalVaultMode.system) {
      await _deleteMigratedKeystoreKeys(snapshot.deviceLocalKeysToDelete);
    }

    _dir = resolvedTargetDir;
    _entries
      ..clear()
      ..addAll(snapshot.entries);
    _syncedKeys
      ..clear()
      ..addAll(snapshot.syncedKeys);
    _syncedBaseline
      ..clear()
      ..addAll(snapshot.syncedBaseline);
    _syncedDirty
      ..clear()
      ..addAll(snapshot.syncedDirty);
    _identity = identity;
    _recipient = recipient;
    _installLocalPlatform();

    status.value = LocalVaultStatus(
      mode: LocalVaultMode.keyfile,
      keystoreState: status.value.keystoreState,
      locked: false,
      keyfilePermissionsTightened: false,
      vaultDir: resolvedTargetDir,
      lastKeystoreError: status.value.lastKeystoreError,
    );
  }));

  /// Rotates the Mode 1A master passphrase without re-encrypting `vault.enc`
  /// or `store.db`.
  ///
  /// Verifies [currentPassphrase] against the on-disk `vault.id.age` and
  /// verifies the newly sealed envelope in memory before overwriting disk.
  static Future<void> changePassphrase({
    required String currentPassphrase,
    required String newPassphrase,
  }) => _runSerialized(() async {
    _validatePassphrase(newPassphrase);
    final identity = await _verifyActivePassphraseInternal(currentPassphrase);
    final dir = _requireDir();
    final passPath = _file(dir, passphraseKeyFileName).path;

    // Seal and verify BEFORE overwriting `vault.id.age` on disk.
    final idBytes = Uint8List.fromList(utf8.encode(identity));
    final String resealed;
    try {
      resealed = await AgeCryptor.encrypt(idBytes, newPassphrase);
    } finally {
      _zeroize(idBytes);
    }
    final resealedBytes = Uint8List.fromList(utf8.encode(resealed));
    final preVerify = await AgeCryptor.decrypt(resealedBytes, newPassphrase);
    try {
      if (utf8.decode(preVerify).trim() != identity) {
        throw const LocalVaultException(
          LocalVaultErrorKind.migrationFailed,
          'Pre-write verification of re-wrapped vault.id.age failed',
        );
      }
    } finally {
      _zeroize(preVerify);
    }

    _writeFile0600Atomic(passPath, resealedBytes);
    final postVerify = await AgeCryptor.decrypt(
      await File(passPath).readAsBytes(),
      newPassphrase,
    );
    try {
      if (utf8.decode(postVerify).trim() != identity) {
        throw const LocalVaultException(
          LocalVaultErrorKind.migrationFailed,
          'Failed to verify written vault.id.age',
        );
      }
    } finally {
      _zeroize(postVerify);
    }
    _identity = identity;
  });

  /// Re-checks whether the operating system's built-in keystore is reachable
  /// and updates [status].
  static Future<bool> recheckKeystore() => _runSerialized(() async {
    if (kIsWeb) return true;
    _captureSystemPlatform();
    final res = await _probeSystemKeystore();
    status.value = status.value.copyWith(
      keystoreState: res.state,
      lastKeystoreError: res.error,
    );
    return res.state == SystemKeystoreState.available;
  });

  /// Explicitly resets the underlying OS keystore (e.g., Android Keystore
  /// wrapped key corruption from #1784) without touching any active local
  /// `vault.enc` files, then re-probes OS keystore availability.
  static Future<bool> resetSystemKeystore() => _runSerialized(() async {
    if (kIsWeb) return true;
    if (status.value.mode == LocalVaultMode.system) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'Cannot reset system keystore while system mode is active',
      );
    }
    _captureSystemPlatform();
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys == null || sys is _LocalVaultStoragePlatform) {
      throw const LocalVaultException(
        LocalVaultErrorKind.keystoreUnavailable,
        'System keystore platform is unavailable',
      );
    }
    final resetOpts = (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
        ? const AndroidOptions(resetOnError: true).params
        : _storageOptions;
    await sys.deleteAll(options: resetOpts);
    final probe = await _probeSystemKeystore();
    status.value = status.value.copyWith(
      keystoreState: probe.state,
      lastKeystoreError: probe.error,
    );
    return probe.state == SystemKeystoreState.available;
  });

  /// Losslessly migrates secrets from `ephemeral`, `passphrase` (1A), or
  /// `keyfile` (1B) back into the operating system's built-in keystore.
  ///
  /// When leaving Mode 1A (`passphrase`), [currentPassphrase] is required and
  /// verified against `vault.id.age`. Every written entry is read back and
  /// verified before local vault files are removed; on partial failure,
  /// written/deleted keystore entries are rolled back.
  ///
  /// On Apple platforms, synced keys (e.g. `bakPwd`, `syncIdentity.*`) are
  /// reconciled against their imported baseline:
  /// - locally unchanged keys preserve whatever value iCloud Keychain now holds,
  /// - locally deleted keys delete the iCloud entry if it still holds the
  ///   imported value, and
  /// - two-way edits (different local and remote values) raise
  ///   [LocalVaultErrorKind.migrationConflict] unless [overwriteSyncedConflicts]
  ///   is `true`.
  static Future<void> migrateToSystem({
    String? currentPassphrase,
    bool overwriteSyncedConflicts = false,
  }) =>
      _runTransition(() => _runSerialized(() async {
        if (status.value.mode == LocalVaultMode.system) return;
        if (status.value.locked) {
          throw const LocalVaultException(
            LocalVaultErrorKind.vaultLocked,
            'Unlock the vault before migrating to the system keystore',
          );
        }
        if (status.value.mode == LocalVaultMode.passphrase) {
          if (currentPassphrase == null || currentPassphrase.isEmpty) {
            throw const WrongPasswordException();
          }
          await _verifyActivePassphraseInternal(currentPassphrase);
        }
        _captureSystemPlatform();
        final sys = systemPlatformOverride ?? _systemPlatform;
        final probeRes = await _probeSystemKeystore();
        if (sys == null || probeRes.state != SystemKeystoreState.available) {
          status.value = status.value.copyWith(
            keystoreState: probeRes.state,
            lastKeystoreError: probeRes.error,
          );
          throw LocalVaultException(
            LocalVaultErrorKind.keystoreUnavailable,
            'System keystore is unavailable',
            cause: probeRes.error,
          );
        }

        final storageOpts = _storageOptions;
        final syncedOpts = _syncedOptions;
        final snapshot = Map<String, String>.from(_entries);
        final syncedSnapshot = Set<String>.from(_syncedKeys);
        final baselineSnapshot = Map<String, String>.from(_syncedBaseline);
        final dirtySnapshot = Set<String>.from(_syncedDirty);
        final written =
            <({
              String key,
              Map<String, String> opts,
              String? prev,
              String? archiveOf,
            })>[];
        final staleLocalToDrop = <String>[];

        Future<void> writeVerified(
          String key,
          String value,
          Map<String, String> opts, {
          void Function(String? prev)? validatePrev,
        }) async {
          final prev = await sys.read(key: key, options: opts);
          validatePrev?.call(prev);
          // Never destroy an older `hivePwd` already sitting in the system
          // keystore (e.g. for a database previously archived via
          // `archiveAndReset`): archive it under a distinct verified key first.
          if (key == SecureStoreProps.hivePwd.key &&
              identical(opts, storageOpts) &&
              prev != null &&
              prev.isNotEmpty &&
              prev != value) {
            final stamp = DateTime.now()
                .toUtc()
                .toIso8601String()
                .replaceAll(RegExp('[^0-9A-Za-z]'), '');
            var archiveKey = '${key}_archived_$stamp';
            var seq = 1;
            while (await sys.read(key: archiveKey, options: opts) != null) {
              archiveKey = '${key}_archived_${stamp}_${seq++}';
            }
            await sys.write(key: archiveKey, value: prev, options: opts);
            written.add((
              key: archiveKey,
              opts: opts,
              prev: null,
              archiveOf: key,
            ));
            final archivedReadBack = await sys.read(
              key: archiveKey,
              options: opts,
            );
            if (archivedReadBack != prev) {
              throw const LocalVaultException(
                LocalVaultErrorKind.migrationFailed,
                'Failed to verify archived previous hivePwd before overwriting',
              );
            }
          }
          await sys.write(key: key, value: value, options: opts);
          written.add((key: key, opts: opts, prev: prev, archiveOf: null));
          final readBack = await sys.read(key: key, options: opts);
          // Some platform backends (e.g. libsecret) return `null` for `""`.
          final matches =
              readBack == value || (value.isEmpty && readBack == null);
          if (!matches) {
            throw LocalVaultException(
              LocalVaultErrorKind.migrationFailed,
              'Keystore verification mismatch for "$key"',
            );
          }
        }

        try {
          // 1) Restore device-local entries.
          for (final entry in snapshot.entries) {
            if (syncedOpts != null && syncedSnapshot.contains(entry.key)) {
              continue;
            }
            await writeVerified(entry.key, entry.value, storageOpts);
          }

          // 2) Reconcile Apple synced keys (including deletion tombstones).
          if (syncedOpts != null) {
            final allSyncedKeys = <String>{
              ...syncedSnapshot,
              ...baselineSnapshot.keys,
            }.toList()
              ..sort();

            for (final key in allSyncedKeys) {
              final hasBaseline = baselineSnapshot.containsKey(key);
              final baseVal = baselineSnapshot[key];
              final hasLocal =
                  syncedSnapshot.contains(key) && snapshot.containsKey(key);
              final localVal = hasLocal ? snapshot[key] : null;
              final hasDeviceLocal = !hasLocal && snapshot.containsKey(key);

              String? currentRemote;
              var missingEntitlement = false;
              try {
                currentRemote = await sys.read(key: key, options: syncedOpts);
              } catch (e) {
                if (_isMissingEntitlementError(e)) {
                  missingEntitlement = true;
                } else {
                  rethrow;
                }
              }

              if (missingEntitlement) {
                if (hasLocal) {
                  await writeVerified(key, localVal!, storageOpts);
                }
                continue;
              }

              // Case A: Unchanged locally (never mutated since import) ->
              // preserve current remote state without clobbering newer edits.
              if (hasBaseline &&
                  hasLocal &&
                  !dirtySnapshot.contains(key) &&
                  localVal == baseVal) {
                if (currentRemote != null) staleLocalToDrop.add(key);
                continue;
              }

              // Case B: Deleted locally -> delete remote only if it still
              // matches the imported baseline (never clobber a newer remote edit).
              // If the user explicitly wrote a device-local entry for the same
              // key (step 1), never schedule it for device-local cleanup.
              if (hasBaseline && !hasLocal) {
                if (currentRemote == null) {
                  if (!hasDeviceLocal) staleLocalToDrop.add(key);
                } else if (currentRemote == baseVal ||
                    overwriteSyncedConflicts) {
                  await sys.delete(key: key, options: syncedOpts);
                  written.add((
                    key: key,
                    opts: syncedOpts,
                    prev: currentRemote,
                    archiveOf: null,
                  ));
                  if (await sys.read(key: key, options: syncedOpts) != null) {
                    throw LocalVaultException(
                      LocalVaultErrorKind.migrationFailed,
                      'Failed to verify deletion of synced key "$key"',
                    );
                  }
                  if (!hasDeviceLocal) staleLocalToDrop.add(key);
                } else {
                  // Another device updated this key after import; keep it.
                  if (!hasDeviceLocal) staleLocalToDrop.add(key);
                }
                continue;
              }

              // Case C & D: Modified, re-created, or newly created locally.
              if (!hasLocal) continue;
              bool isRemoteDiverged(String? remote) => hasBaseline
                  ? (remote != null && remote != baseVal && remote != localVal)
                  : (remote != null && remote != localVal);
              if (isRemoteDiverged(currentRemote) &&
                  !overwriteSyncedConflicts) {
                throw LocalVaultException(
                  LocalVaultErrorKind.migrationConflict,
                  'Synced key "$key" changed in both local vault and system synced keystore',
                );
              }

              try {
                // Keystore APIs lack atomic compare-and-swap; re-verify `prev`
                // inside `writeVerified` immediately before `sys.write` so any
                // remote update arriving after the initial read raises
                // `migrationConflict` instead of being silently overwritten.
                await writeVerified(
                  key,
                  localVal!,
                  syncedOpts,
                  validatePrev: overwriteSyncedConflicts
                      ? null
                      : (prev) {
                          if (isRemoteDiverged(prev)) {
                            throw LocalVaultException(
                              LocalVaultErrorKind.migrationConflict,
                              'Synced key "$key" changed in system synced keystore during migration',
                            );
                          }
                        },
                );
                staleLocalToDrop.add(key);
              } catch (syncedErr) {
                // Verification failures from `writeVerified` must fail and roll
                // back rather than silently downgrading to device-local.
                if (syncedErr is LocalVaultException) rethrow;
                // Mirror `SecureProp.write` semantics: only fall back to
                // device-local storage when unentitled (-34018) OR a fresh
                // post-failure read confirms the synced store still holds no
                // value that would shadow the device-local fallback.
                if (!_isMissingEntitlementError(syncedErr)) {
                  final heldAfter = await sys.read(
                    key: key,
                    options: syncedOpts,
                  );
                  if (heldAfter != null) rethrow;
                }
                Loggers.store.warning(
                  'Migrating "$key" to device-local fallback (synced unavailable)',
                  syncedErr,
                );
                await writeVerified(key, localVal!, storageOpts);
              }
            }
          }

          // Delete local key files (`vault.id.age` / `vault.key`) inside the
          // same rollback boundary: if removing the active key file fails,
          // roll back written keystore entries so disk and keystore match.
          if (_dir case final dir?) {
            final passFile = _file(dir, passphraseKeyFileName);
            final keyFile = _file(dir, keyfileName);
            if (status.value.mode == LocalVaultMode.passphrase) {
              if (_existsNoFollow(keyFile.path)) _deleteStrictly(keyFile);
              if (_existsNoFollow(passFile.path)) _deleteStrictly(passFile);
            } else {
              if (_existsNoFollow(passFile.path)) _deleteStrictly(passFile);
              if (_existsNoFollow(keyFile.path)) _deleteStrictly(keyFile);
            }
          }
        } catch (e) {
          final failedRestores = <String>{};
          for (final rec in written.reversed) {
            // If restoring the original `hivePwd` failed, keep its archived
            // copy intact so the older database key is never lost.
            if (rec.archiveOf case final orig?
                when failedRestores.contains(orig)) {
              continue;
            }
            try {
              if (rec.prev == null) {
                await sys.delete(key: rec.key, options: rec.opts);
              } else {
                await sys.write(
                  key: rec.key,
                  value: rec.prev!,
                  options: rec.opts,
                );
              }
            } catch (re) {
              failedRestores.add(rec.key);
              Loggers.store.warning('Rolling back keystore key "${rec.key}"', re);
            }
          }
          if (e is LocalVaultException) rethrow;
          throw LocalVaultException(
            LocalVaultErrorKind.migrationFailed,
            'Failed writing secrets to system keystore',
            cause: e,
          );
        }

        // Remove any redundant device-local copies for keys successfully
        // restored to the synced store (matching `SecureProp.write` cleanup).
        for (final key in staleLocalToDrop) {
          try {
            await sys.delete(key: key, options: storageOpts);
          } catch (e) {
            Loggers.store.warning('Cleaning redundant device-local "$key"', e);
          }
        }

        // Delete `vault.enc` after the key-file commit point. If interrupted
        // here, `probe()` detects orphaned `vault.enc` + valid keystore
        // `hivePwd` and cleans it up automatically.
        if (_dir case final dir?) {
          final encFile = _file(dir, encFileName);
          if (_existsNoFollow(encFile.path)) _deleteBestEffort(encFile);
        }

        _restoreSystemPlatformIfNeeded();
        _clearMemory();

        status.value = LocalVaultStatus(
          mode: LocalVaultMode.system,
          keystoreState: SystemKeystoreState.available,
          locked: false,
          keyfilePermissionsTightened: false,
          vaultDir: _dir,
        );
      }));

  /// Locks a Mode 1A vault, clearing cached plaintext secrets and identity
  /// from memory until [unlockWithPassphrase] is called again.
  ///
  /// Note: this locks [SecureStore] only; callers locking an active session
  /// should enforce UI/service gates (and close [SqliteDb] if tearing down the
  /// UI tree while locked).
  static Future<void> lock() => _runSerialized(() async {
    if (status.value.mode != LocalVaultMode.passphrase) return;
    _clearMemory();
    status.value = status.value.copyWith(locked: true);
  });

  /// Moves any existing `store.db` (plus `-wal`/`-shm`/`-journal`), local
  /// vault files, and caller-supplied [extraPaths] (such as legacy Hive box
  /// files) aside under a single collision-free timestamped suffix and resets
  /// to an empty state so the user can choose a fresh backend without deleting
  /// old data.
  ///
  /// Throws [StateError] if [SqliteDb] is still open or opening.
  static Future<String> archiveAndReset(
    String dir, {
    Iterable<String> extraPaths = const [],
  }) => _runSerialized(() async {
    if (SqliteDb.isOpen || SqliteDb.isOpening) {
      throw StateError(
        'Close SqliteDb before calling LocalVault.archiveAndReset',
      );
    }
    final canonicalDir = _canonicalDir(dir);
    final baseStamp = DateTime.now().millisecondsSinceEpoch;
    final candidates = <String>[
      for (final suffix in const ['', '-wal', '-shm', '-journal'])
        '${canonicalDir.joinPath(SqliteDb.fileName)}$suffix',
      _file(canonicalDir, encFileName).path,
      _file(canonicalDir, passphraseKeyFileName).path,
      _file(canonicalDir, keyfileName).path,
    ];
    for (final extra in extraPaths) {
      if (extra.isEmpty) continue;
      final resolved = _resolveExtraArchivePath(canonicalDir, extra);
      if (!candidates.any((existing) => _pathsEqual(existing, resolved))) {
        candidates.add(resolved);
      }
    }

    // Pick a collision-free archive suffix across all candidate files.
    var attempt = 0;
    late String archiveSuffix;
    while (true) {
      archiveSuffix = attempt == 0
          ? '.archived-$baseStamp'
          : '.archived-$baseStamp-$attempt';
      final collides = candidates.any(
        (p) => _existsNoFollow('$p$archiveSuffix'),
      );
      if (!collides) break;
      attempt++;
    }

    // Tighten a regular `vault.key` to `0600` on POSIX before archiving it.
    final keyPath = _file(canonicalDir, keyfileName).path;
    if (FileSystemEntity.typeSync(keyPath, followLinks: false) ==
        FileSystemEntityType.file) {
      try {
        _ensureFile0600(keyPath);
      } catch (e) {
        Loggers.store.warning('Tightening vault.key before archive', e);
      }
    }

    final moved = <(String from, String to)>[];
    try {
      for (final src in candidates) {
        if (!_existsNoFollow(src)) continue;
        final dst = '$src$archiveSuffix';
        _renameSyncWithRetry(File(src), dst);
        moved.add((src, dst));
      }
    } catch (_) {
      for (final (from, to) in moved.reversed) {
        try {
          _renameSyncWithRetry(File(to), from);
        } catch (_) {}
      }
      rethrow;
    }

    _dir = canonicalDir;
    _clearMemory();
    _captureSystemPlatform();
    final keystoreProbe = kIsWeb
        ? (state: SystemKeystoreState.available, error: null)
        : await _probeSystemKeystore();
    if (keystoreProbe.state == SystemKeystoreState.available) {
      _restoreSystemPlatformIfNeeded();
      status.value = LocalVaultStatus(
        mode: LocalVaultMode.system,
        keystoreState: SystemKeystoreState.available,
        locked: false,
        vaultDir: canonicalDir,
      );
    } else {
      _installLocalPlatform();
      status.value = LocalVaultStatus(
        mode: LocalVaultMode.ephemeral,
        keystoreState: keystoreProbe.state,
        locked: false,
        vaultDir: canonicalDir,
        lastKeystoreError: keystoreProbe.error,
      );
    }
    return '${canonicalDir.joinPath(SqliteDb.fileName)}$archiveSuffix';
  });

  /// Whether [error] indicates the OS keystore is missing, broken, or
  /// unreachable (Linux libsecret/D-Bus, Android Keystore/TEE, Apple Keychain
  /// entitlement/missing keychain, Windows Credential Manager/DPAPI).
  static bool isKeystoreUnavailableError(Object error) {
    if (error is! PlatformException) return false;
    final code = error.code.toLowerCase();
    final msg = '${error.message ?? ''} ${error.details ?? ''}'.toLowerCase();
    if (code.contains('libsecret')) return true;
    return msg.contains('org.freedesktop.secrets') ||
        msg.contains('secret_service') ||
        msg.contains('cannot autolaunch d-bus') ||
        msg.contains('dbus-launch') ||
        msg.contains('org.freedesktop.dbus.error.serviceunknown') ||
        msg.contains('org.freedesktop.dbus.error.spawn') ||
        msg.contains('keystoreexception') ||
        msg.contains('aeadbadtagexception') ||
        msg.contains('badpaddingexception') ||
        msg.contains('unrecoverablekeyexception') ||
        msg.contains('invalidkeyexception') ||
        msg.contains('androidkeystore') ||
        msg.contains('-34018') ||
        msg.contains('errsecmissingentitlement') ||
        msg.contains('errsecnosuchkeychain') ||
        msg.contains('errsecnotavailable') ||
        msg.contains('cryptprotectdata') ||
        msg.contains('cryptunprotectdata') ||
        msg.contains('credread') ||
        msg.contains('credwrite') ||
        msg.contains('error_no_such_login_session') ||
        msg.contains('error_no_such_logon_session') ||
        msg.contains('getapplicationsupportpath') ||
        msg.contains('encryptionkey is null');
  }

  /// Whether [error] indicates the OS keystore exists but is currently locked
  /// or requires user authentication.
  static bool isKeystoreLockedError(Object error) {
    if (error is! PlatformException) return false;
    final code = error.code.toLowerCase();
    final msg = '${error.message ?? ''} ${error.details ?? ''}'.toLowerCase();
    return code == 'keyringlocked' ||
        code == 'usernotauthenticatedexception' ||
        msg.contains('-25308') ||
        msg.contains('errsecinteractionnotallowed') ||
        msg.contains('-25293') ||
        msg.contains('errsecauthfailed') ||
        msg.contains('usernotauthenticatedexception') ||
        msg.contains('keychain is locked') ||
        msg.contains('keyring is locked');
  }

  /// Restores global state for tests.
  @visibleForTesting
  static Future<void> resetForTest() => _runSerialized(() async {
    _restoreSystemPlatformIfNeeded();
    _systemPlatform = null;
    _localPlatform = null;
    _dir = null;
    _clearMemory();
    systemPlatformOverride = null;
    storageOptionsOverride = null;
    syncedOptionsOverride = null;
    status.value = const LocalVaultStatus();
  });

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  static Future<T> _runSerialized<T>(Future<T> Function() fn) {
    final prev = _serial;
    final gate = Completer<void>();
    final tail = gate.future;
    _serial = tail;

    Future<T> run() async {
      try {
        return await fn();
      } finally {
        if (identical(_serial, tail)) _serial = null;
        gate.complete();
      }
    }

    return prev == null ? run() : prev.then((_) => run());
  }

  static Future<T> _runTransition<T>(Future<T> Function() fn) {
    final prev = _transition;
    final gate = Completer<void>();
    final tail = gate.future;
    _transition = tail;

    Future<T> run() async {
      try {
        return await fn();
      } finally {
        if (identical(_transition, tail)) _transition = null;
        gate.complete();
      }
    }

    return prev == null ? run() : prev.then((_) => run());
  }

  static bool _isMissingEntitlementError(Object e) {
    if (e is! PlatformException) return false;
    final msg = '${e.code} ${e.message ?? ''} ${e.details ?? ''}'.toLowerCase();
    return msg.contains('-34018') || msg.contains('errsecmissingentitlement');
  }

  static void _clearMemory() {
    _entries.clear();
    _syncedKeys.clear();
    _syncedBaseline.clear();
    _syncedDirty.clear();
    _identity = null;
    _recipient = null;
  }

  static void _zeroize(Uint8List buf) {
    buf.fillRange(0, buf.length, 0);
  }

  static void _requireNative() {
    if (kIsWeb) {
      throw UnsupportedError(
        'LocalVault fallback modes are not supported on web',
      );
    }
  }

  static String _requireDir() {
    final d = _dir;
    if (d == null || d.isEmpty) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'LocalVault.probe(dir) must be called first',
      );
    }
    return d;
  }

  static Future<String> _decryptPassphraseIdentity(
    String passPath,
    String passphrase,
  ) async {
    final Uint8List plain;
    try {
      plain = await AgeCryptor.decrypt(
        await File(passPath).readAsBytes(),
        passphrase,
      );
    } on WrongPasswordException {
      rethrow;
    } catch (e) {
      throw LocalVaultException(
        LocalVaultErrorKind.corruptedVault,
        'Failed to decrypt vault.id.age',
        cause: e,
      );
    }
    try {
      return utf8.decode(plain).trim();
    } catch (e) {
      throw LocalVaultException(
        LocalVaultErrorKind.corruptedVault,
        'Decrypted vault.id.age is not valid UTF-8',
        cause: e,
      );
    } finally {
      _zeroize(plain);
    }
  }

  static Future<String> _verifyActivePassphraseInternal(
    String passphrase,
  ) async {
    if (status.value.mode != LocalVaultMode.passphrase) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'Passphrase verification is only available in passphrase mode',
      );
    }
    if (status.value.locked) {
      throw const LocalVaultException(
        LocalVaultErrorKind.vaultLocked,
        'Unlock the vault before verifying the passphrase',
      );
    }
    final dir = _requireDir();
    final passPath = _file(dir, passphraseKeyFileName).path;
    if (!_existsNoFollow(passPath)) {
      throw const LocalVaultException(
        LocalVaultErrorKind.corruptedVault,
        'vault.id.age is missing',
      );
    }
    _requireRegularFile(passPath);
    final identity = await _decryptPassphraseIdentity(passPath, passphrase);
    if (_identity != null && identity != _identity) {
      throw const LocalVaultException(
        LocalVaultErrorKind.corruptedVault,
        'On-disk vault.id.age does not match unlocked session identity',
      );
    }
    try {
      await AgeCryptor.recipientOf(identity);
    } catch (e) {
      throw LocalVaultException(
        LocalVaultErrorKind.corruptedVault,
        'Decrypted vault identity is invalid',
        cause: e,
      );
    }
    return identity;
  }

  static File _file(String dir, String name) => File(dir.joinPath(name));

  static String _stripExtendedPrefix(String path) {
    if (!Platform.isWindows) return path;
    if (path.startsWith(r'\\?\UNC\')) {
      return r'\\' + path.substring(8);
    }
    if (path.startsWith(r'\\?\')) {
      return path.substring(4);
    }
    return path;
  }

  static String _stripTrailingSep(String path) {
    var out = _stripExtendedPrefix(path);
    if (Platform.isWindows) {
      out = out.replaceAll('/', r'\');
      // Preserve drive root (`C:\`) and UNC share root (`\\server\share`).
      final driveRoot = RegExp(r'^[A-Za-z]:\\+$');
      if (driveRoot.hasMatch(out)) return '${out.substring(0, 2)}\\';
      while (out.length > 3 && out.endsWith(r'\')) {
        out = out.substring(0, out.length - 1);
      }
      return out;
    }
    while (out.length > 1 && out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  static bool _pathsEqual(String a, String b) {
    final na = _stripTrailingSep(a);
    final nb = _stripTrailingSep(b);
    return Platform.isWindows ? na.toLowerCase() == nb.toLowerCase() : na == nb;
  }

  static String _resolveExtraArchivePath(String canonicalDir, String raw) {
    final trimmed = _stripTrailingSep(
      Platform.isWindows ? raw.replaceAll('/', r'\') : raw,
    );
    if (trimmed.isEmpty) {
      throw ArgumentError.value(raw, 'extraPaths', 'Path must not be empty');
    }
    final file = File(trimmed).absolute;
    final parent = _canonicalDir(file.parent.path);
    final cleanPath = _stripTrailingSep(file.path);
    final cleanParent = _stripTrailingSep(file.parent.path);
    final sep = Platform.pathSeparator;
    final name = cleanPath.length > cleanParent.length
        ? cleanPath
              .substring(cleanParent.length)
              .replaceFirst(RegExp('^${RegExp.escape(sep)}+'), '')
        : '';
    if (name.isEmpty || name == '.' || name == '..') {
      throw ArgumentError.value(raw, 'extraPaths', 'Path must name a file');
    }
    final resolved = parent.joinPath(name);
    final prefix = canonicalDir.endsWith(sep)
        ? canonicalDir
        : '$canonicalDir$sep';
    final withinDir =
        _pathsEqual(parent, canonicalDir) ||
        (Platform.isWindows
            ? parent.toLowerCase().startsWith(prefix.toLowerCase())
            : parent.startsWith(prefix));
    if (!withinDir) {
      throw ArgumentError.value(
        raw,
        'extraPaths',
        'Path must reside within the archive directory',
      );
    }
    final type = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw ArgumentError.value(
        raw,
        'extraPaths',
        'Only regular files are supported in extraPaths',
      );
    }
    return resolved;
  }

  static String _canonicalizeExistingDir(String dir) =>
      _stripTrailingSep(Directory(dir).resolveSymbolicLinksSync());

  /// Resolves symlinks on [dir] (or its deepest existing ancestor when [dir]
  /// does not exist yet) so symlink-traversal aliases like `/active/link/..`
  /// cannot masquerade as the active directory.
  static String _canonicalDir(String dir) {
    final normalizedInput = Platform.isWindows ? dir.replaceAll('/', r'\') : dir;
    final abs = Directory(normalizedInput).absolute;
    if (abs.existsSync()) {
      return _canonicalizeExistingDir(abs.path);
    }
    var cursor = abs;
    final tail = <String>[];
    while (!cursor.existsSync()) {
      final parent = cursor.parent;
      if (_pathsEqual(parent.path, cursor.path)) break;
      final cleanCursor = _stripTrailingSep(cursor.path);
      final cleanParent = _stripTrailingSep(parent.path);
      final sep = Platform.pathSeparator;
      final base = cleanCursor.length > cleanParent.length
          ? cleanCursor
                .substring(cleanParent.length)
                .replaceFirst(RegExp('^${RegExp.escape(sep)}+'), '')
          : '';
      if (base.isNotEmpty) tail.add(base);
      cursor = parent;
    }
    var resolved = cursor.existsSync()
        ? _canonicalizeExistingDir(cursor.path)
        : _stripTrailingSep(cursor.path);
    for (final seg in tail.reversed) {
      resolved = resolved.joinPath(seg);
    }
    return _stripTrailingSep(
      Uri.file(
        resolved,
        windows: Platform.isWindows,
      ).normalizePath().toFilePath(windows: Platform.isWindows),
    );
  }

  /// Validates [rawTargetDir] against `_dir` (if bound) BEFORE creating any
  /// directory on disk, returning the canonical path.
  static String _resolveTargetDir(String rawTargetDir) {
    final canonical = _canonicalDir(rawTargetDir);
    if (_dir != null && !_pathsEqual(canonical, _canonicalDir(_dir!))) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'Cannot switch an active vault to a different directory',
      );
    }
    return canonical;
  }

  static void _validatePassphrase(String passphrase) {
    if (passphrase.runes.length < minPassphraseLength ||
        passphrase.trim().isEmpty) {
      throw ArgumentError(
        'Passphrase must be at least $minPassphraseLength characters',
      );
    }
  }

  static bool _existsNoFollow(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.notFound;

  static void _requireRegularFile(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw LocalVaultException(
        LocalVaultErrorKind.permissionFailed,
        'Refusing non-regular file or symlink at $path ($type)',
      );
    }
  }

  static bool _isNonEmptyRegularFileOrThrow(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) {
      throw LocalVaultException(
        LocalVaultErrorKind.permissionFailed,
        'Refusing non-regular database file or symlink at $path ($type)',
      );
    }
    return File(path).lengthSync() > 0;
  }

  static void _captureSystemPlatform() {
    if (systemPlatformOverride case final override?) {
      _systemPlatform = override;
      return;
    }
    if (_systemPlatform != null) return;
    final current = FlutterSecureStoragePlatform.instance;
    if (current is! _LocalVaultStoragePlatform) {
      _systemPlatform = current;
    }
  }

  static void _installLocalPlatform() {
    _localPlatform ??= _LocalVaultStoragePlatform();
    if (!identical(FlutterSecureStoragePlatform.instance, _localPlatform)) {
      FlutterSecureStoragePlatform.instance = _localPlatform!;
    }
  }

  static void _restoreSystemPlatformIfNeeded() {
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys != null &&
        FlutterSecureStoragePlatform.instance is _LocalVaultStoragePlatform) {
      FlutterSecureStoragePlatform.instance = sys;
    }
  }

  static Future<({SystemKeystoreState state, String? error})>
  _probeSystemKeystore() async {
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys == null) {
      return (
        state: SystemKeystoreState.unavailable,
        error: 'System secure storage platform unavailable',
      );
    }
    try {
      // On Windows, `flutter_secure_storage_windows` 4.2.2 swallows
      // `encryptionKey == NULL` inside `read()` and returns `null`, whereas
      // `containsKey()` runs native `GetApplicationSupportPath` + `CredReadW`
      // + `GetLastError()` and throws non-ERROR_NOT_FOUND Win32 errors.
      if (!kIsWeb && Platform.isWindows) {
        await sys.containsKey(key: _probeKey, options: _storageOptions);
      }
      await sys.read(key: _probeKey, options: _storageOptions);
      return (state: SystemKeystoreState.available, error: null);
    } on Exception catch (e) {
      if (isKeystoreLockedError(e)) {
        return (state: SystemKeystoreState.locked, error: '$e');
      }
      return (state: SystemKeystoreState.unavailable, error: '$e');
    }
  }

  static Future<_MigrationSnapshot> _collectEntriesForMigration(
    LocalVaultMode prevMode,
    String targetDir,
  ) async {
    if (prevMode == LocalVaultMode.system) {
      final sys = systemPlatformOverride ?? _systemPlatform;
      if (sys == null) {
        throw const LocalVaultException(
          LocalVaultErrorKind.migrationFailed,
          'System keystore platform is unavailable for migration',
        );
      }
      final opts = _storageOptions;
      try {
        final all = Map<String, String>.from(
          await sys.readAll(options: opts),
        );
        all.remove(_probeKey);
        final dbExists = _isNonEmptyRegularFileOrThrow(
          targetDir.joinPath(SqliteDb.fileName),
        );
        if (dbExists && !all.containsKey(SecureStoreProps.hivePwd.key)) {
          final direct = await sys.read(
            key: SecureStoreProps.hivePwd.key,
            options: opts,
          );
          if (direct != null && direct.isNotEmpty) {
            all[SecureStoreProps.hivePwd.key] = direct;
          } else {
            throw const LocalVaultException(
              LocalVaultErrorKind.migrationFailed,
              'System keystore did not return database encryption key for existing store.db',
            );
          }
        }
        final deviceLocalKeys = List<String>.from(all.keys);
        final syncedKeys = <String>{};
        final syncedBaseline = <String, String>{};

        // On Apple platforms, synced secrets (`bakPwd`, `syncIdentity.*`,
        // `lkcAccountKey.*`, `lkcTeamTrust.*`) live in `SecureStore.synced`
        // (iCloud Keychain) and take precedence over legacy device-local
        // copies. Copy all synced entries without deleting them from iCloud
        // Keychain, recording their imported baseline for safe reconciliation.
        if (_syncedOptions case final syncedOpts?) {
          try {
            final syncedMap = Map<String, String>.from(
              await sys.readAll(options: syncedOpts),
            );
            syncedMap.remove(_probeKey);
            for (final e in syncedMap.entries) {
              all[e.key] = e.value;
              syncedKeys.add(e.key);
              syncedBaseline[e.key] = e.value;
            }
          } catch (e) {
            // On unsigned/unentitled Apple builds (-34018), iCloud Keychain is
            // permanently unavailable and secrets live in device-local storage.
            // Any other error may be transient and must abort migration rather
            // than silently dropping synced secrets.
            if (!_isMissingEntitlementError(e)) {
              throw LocalVaultException(
                LocalVaultErrorKind.migrationFailed,
                'Could not read synced keystore entries for migration',
                cause: e,
              );
            }
            Loggers.store.warning(
              'Synced keystore unavailable (missing entitlement); migrating device-local entries only',
              e,
            );
          }
        }
        return _MigrationSnapshot(
          entries: all,
          syncedKeys: syncedKeys,
          syncedBaseline: syncedBaseline,
          syncedDirty: const {},
          deviceLocalKeysToDelete: deviceLocalKeys,
        );
      } catch (e) {
        if (e is LocalVaultException) rethrow;
        throw LocalVaultException(
          LocalVaultErrorKind.migrationFailed,
          'Could not read entries from system keystore for migration',
          cause: e,
        );
      }
    }
    return _MigrationSnapshot(
      entries: Map<String, String>.from(_entries),
      syncedKeys: Set<String>.from(_syncedKeys),
      syncedBaseline: Map<String, String>.from(_syncedBaseline),
      syncedDirty: Set<String>.from(_syncedDirty),
      deviceLocalKeysToDelete: const [],
    );
  }

  static Future<({String identity, String recipient})> _ensureKeyPair() async {
    if (_identity case final id? when _recipient != null) {
      return (identity: id, recipient: _recipient!);
    }
    return AgeCryptor.generateKey();
  }

  static Future<void> _deleteMigratedKeystoreKeys(Iterable<String> keys) async {
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys == null) return;
    final opts = _storageOptions;
    for (final k in keys) {
      try {
        await sys.delete(key: k, options: opts);
      } catch (e) {
        Loggers.store.warning('Removing migrated keystore key "$k"', e);
      }
    }
  }

  static Future<_VaultPayload> _readEncFile(
    File encFile,
    String identity,
  ) async {
    _requireRegularFile(encFile.path);
    Uint8List? plain;
    try {
      plain = await AgeCryptor.decryptWith(
        await encFile.readAsBytes(),
        identity,
      );
      final parsed = jsonDecode(utf8.decode(plain));
      if (parsed is! Map<String, dynamic>) {
        throw const FormatException('Vault payload is not a JSON object');
      }
      if (parsed['v'] != _vaultSchemaVersion) {
        throw FormatException(
          'Unsupported vault schema version: ${parsed['v']}',
        );
      }
      final rawEntries = parsed['entries'];
      if (rawEntries is! Map) {
        throw const FormatException('Vault payload missing "entries" map');
      }
      final out = <String, String>{};
      for (final e in rawEntries.entries) {
        if (e.key is! String || e.value is! String) {
          throw const FormatException('Vault entries must map String to String');
        }
        out[e.key as String] = e.value as String;
      }
      final syncedKeys = <String>{};
      if (parsed['syncedKeys'] case final rawSynced?) {
        if (rawSynced is! List) {
          throw const FormatException('Vault "syncedKeys" must be a JSON list');
        }
        for (final item in rawSynced) {
          if (item is! String) {
            throw const FormatException('Vault "syncedKeys" elements must be String');
          }
          if (out.containsKey(item)) syncedKeys.add(item);
        }
      }
      final syncedBaseline = <String, String>{};
      if (parsed['syncedBaseline'] case final rawBaseline?) {
        if (rawBaseline is! Map) {
          throw const FormatException(
            'Vault "syncedBaseline" must be a JSON object',
          );
        }
        for (final e in rawBaseline.entries) {
          if (e.key is! String || e.value is! String) {
            throw const FormatException(
              'Vault "syncedBaseline" must map String to String',
            );
          }
          syncedBaseline[e.key as String] = e.value as String;
        }
      }
      final syncedDirty = <String>{};
      if (parsed['syncedDirty'] case final rawDirty?) {
        if (rawDirty is! List) {
          throw const FormatException('Vault "syncedDirty" must be a JSON list');
        }
        for (final item in rawDirty) {
          if (item is! String) {
            throw const FormatException(
              'Vault "syncedDirty" elements must be String',
            );
          }
          syncedDirty.add(item);
        }
      }
      return _VaultPayload(
        entries: out,
        syncedKeys: syncedKeys,
        syncedBaseline: syncedBaseline,
        syncedDirty: syncedDirty,
      );
    } catch (e) {
      if (e is LocalVaultException) rethrow;
      throw LocalVaultException(
        LocalVaultErrorKind.corruptedVault,
        'Failed to decrypt or parse vault.enc',
        cause: e,
      );
    } finally {
      if (plain != null) _zeroize(plain);
    }
  }

  static Map<String, Object> _encodeVaultPayload(
    Map<String, String> entries,
    Set<String> syncedKeys,
    Map<String, String> syncedBaseline,
    Set<String> syncedDirty,
  ) {
    final activeSynced = [
      for (final k in syncedKeys)
        if (entries.containsKey(k)) k,
    ]..sort();
    final sortedBaseline = <String, String>{
      for (final k in syncedBaseline.keys.toList()..sort())
        k: syncedBaseline[k]!,
    };
    final sortedDirty = syncedDirty.toList()..sort();
    return {
      'v': _vaultSchemaVersion,
      'entries': entries,
      if (activeSynced.isNotEmpty) 'syncedKeys': activeSynced,
      if (sortedBaseline.isNotEmpty) 'syncedBaseline': sortedBaseline,
      if (sortedDirty.isNotEmpty) 'syncedDirty': sortedDirty,
    };
  }

  static Future<void> _writeAndVerifyEncFile(
    String encPath,
    Map<String, String> entries,
    Set<String> syncedKeys,
    Map<String, String> syncedBaseline,
    Set<String> syncedDirty,
    String identity,
    String recipient,
  ) async {
    final payload = Uint8List.fromList(
      utf8.encode(
        jsonEncode(
          _encodeVaultPayload(entries, syncedKeys, syncedBaseline, syncedDirty),
        ),
      ),
    );
    final Uint8List sealed;
    try {
      sealed = await AgeCryptor.encryptTo(payload, recipient);
    } finally {
      _zeroize(payload);
    }
    _writeFile0600Atomic(encPath, sealed);
    final readBack = await _readEncFile(File(encPath), identity);
    final expectedSynced = syncedKeys.where(entries.containsKey).toSet();
    if (!mapEquals(readBack.entries, entries) ||
        !setEquals(readBack.syncedKeys, expectedSynced) ||
        !mapEquals(readBack.syncedBaseline, syncedBaseline) ||
        !setEquals(readBack.syncedDirty, syncedDirty)) {
      throw const LocalVaultException(
        LocalVaultErrorKind.migrationFailed,
        'Failed to verify written vault.enc',
      );
    }
  }

  static Future<void> _persistEncIfNeeded(
    Map<String, String> nextEntries,
    Set<String> nextSyncedKeys,
    Map<String, String> nextSyncedBaseline,
    Set<String> nextSyncedDirty,
  ) async {
    final m = status.value.mode;
    if (m != LocalVaultMode.passphrase && m != LocalVaultMode.keyfile) return;
    final dir = _requireDir();
    final recipient = _recipient;
    if (recipient == null) {
      throw const LocalVaultException(
        LocalVaultErrorKind.vaultLocked,
        'Vault recipient is unavailable while locked',
      );
    }
    final payload = Uint8List.fromList(
      utf8.encode(
        jsonEncode(
          _encodeVaultPayload(
            nextEntries,
            nextSyncedKeys,
            nextSyncedBaseline,
            nextSyncedDirty,
          ),
        ),
      ),
    );
    final Uint8List sealed;
    try {
      sealed = await AgeCryptor.encryptTo(payload, recipient);
    } finally {
      _zeroize(payload);
    }
    _writeFile0600Atomic(_file(dir, encFileName).path, sealed);
  }

  static void _deleteStrictly(File f) {
    try {
      if (_existsNoFollow(f.path)) f.deleteSync();
    } catch (e) {
      throw LocalVaultException(
        LocalVaultErrorKind.migrationFailed,
        'Failed to remove superseded vault file ${f.path}',
        cause: e,
      );
    }
    if (_existsNoFollow(f.path)) {
      throw LocalVaultException(
        LocalVaultErrorKind.migrationFailed,
        'Superseded vault file still exists: ${f.path}',
      );
    }
  }

  static void _deleteBestEffort(File f) {
    try {
      if (_existsNoFollow(f.path)) f.deleteSync();
    } catch (e) {
      Loggers.store.warning('Deleting temporary/superseded file ${f.path}', e);
    }
  }

  /// Renames [file] to [dest], retrying brief Windows Defender / indexer
  /// sharing violations (`ERROR_ACCESS_DENIED = 5`, `ERROR_SHARING_VIOLATION = 32`).
  static void _renameSyncWithRetry(File file, String dest) {
    const maxAttempts = 5;
    for (var attempt = 1; ; attempt++) {
      try {
        file.renameSync(dest);
        return;
      } on FileSystemException catch (e) {
        final code = e.osError?.errorCode;
        final transientWin =
            Platform.isWindows && (code == 5 || code == 32);
        if (!transientWin || attempt >= maxAttempts) rethrow;
        sleep(Duration(milliseconds: 20 * attempt));
      }
    }
  }

  /// Writes [bytes] to [path] atomically with `0600` permissions on POSIX and
  /// zero world-readable window:
  /// 1. Refuses if [path] currently points to a symlink.
  /// 2. Creates a sibling temp dir (`0700` on POSIX) and verifies its mode.
  /// 3. Creates the temp file inside it, `chmod`s to `0600` on POSIX, verifies
  ///    mode, writes and flushes [bytes].
  /// 4. Atomically renames it over [path], then removes the temp dir.
  static void _writeFile0600Atomic(String path, Uint8List bytes) {
    if (_existsNoFollow(path)) {
      _requireRegularFile(path);
    }
    final target = File(path);
    final parent = target.parent;
    parent.createSync(recursive: true);

    final stageDir = parent.createTempSync('.sb_vault_');
    try {
      if (supportsPosixChmod) {
        _posixChmod(stageDir.path, _mode0700);
        final dirMode = stageDir.statSync().mode & _modeMask;
        if (dirMode != _mode0700) {
          throw LocalVaultException(
            LocalVaultErrorKind.permissionFailed,
            'Could not enforce 0700 on ${stageDir.path} (got 0${dirMode.toRadixString(8)})',
          );
        }
      }
      final tmpFile = File(stageDir.path.joinPath('payload'));
      tmpFile.createSync(exclusive: true);
      if (supportsPosixChmod) {
        _posixChmod(tmpFile.path, _mode0600);
        final actual = tmpFile.statSync().mode & _modeMask;
        if (actual != _mode0600) {
          throw LocalVaultException(
            LocalVaultErrorKind.permissionFailed,
            'Could not enforce 0600 on ${tmpFile.path} (got 0${actual.toRadixString(8)})',
          );
        }
      }
      final raf = tmpFile.openSync(mode: FileMode.writeOnly);
      try {
        raf.writeFromSync(bytes);
        raf.flushSync();
      } finally {
        raf.closeSync();
      }
      _renameSyncWithRetry(tmpFile, target.path);
    } finally {
      try {
        if (stageDir.existsSync()) stageDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// Ensures an existing regular file at [path] has `0600` permissions on POSIX.
  /// Returns `true` if permissions were overly broad (or carried special bits)
  /// and had to be tightened.
  static bool _ensureFile0600(String path) {
    if (!supportsPosixChmod) return false;
    _requireRegularFile(path);
    final f = File(path);
    final current = f.statSync().mode & _modeMask;
    if (current == _mode0600) return false;
    _posixChmod(path, _mode0600);
    final after = f.statSync().mode & _modeMask;
    if (after != _mode0600) {
      throw LocalVaultException(
        LocalVaultErrorKind.permissionFailed,
        'Could not tighten $path to 0600 (got 0${after.toRadixString(8)})',
      );
    }
    return true;
  }

  static ({
    int Function(ffi.Pointer<ffi.Uint8>, int) chmod,
    ffi.Pointer<ffi.Uint8> Function(int) malloc,
    void Function(ffi.Pointer<ffi.Uint8>) free,
  })?
  _posixFns;

  static ({
    int Function(ffi.Pointer<ffi.Uint8>, int) chmod,
    ffi.Pointer<ffi.Uint8> Function(int) malloc,
    void Function(ffi.Pointer<ffi.Uint8>) free,
  })
  _loadPosixFns() {
    if (_posixFns case final cached?) return cached;
    try {
      final libc = ffi.DynamicLibrary.process();
      // `mode_t` is `uint16_t` on Darwin (macOS/iOS) and 32-bit Android
      // Bionic (`armeabi-v7a`/`x86`), and `uint32_t` on Linux and 64-bit
      // Android (`arm64-v8a`/`x86_64`).
      final modeIs16Bit =
          Platform.isMacOS ||
          Platform.isIOS ||
          (Platform.isAndroid && ffi.sizeOf<ffi.IntPtr>() == 4);
      final chmod = modeIs16Bit
          ? libc.lookupFunction<
              ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Uint16),
              int Function(ffi.Pointer<ffi.Uint8>, int)>('chmod')
          : libc.lookupFunction<
              ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Uint32),
              int Function(ffi.Pointer<ffi.Uint8>, int)>('chmod');
      final malloc = libc.lookupFunction<
          ffi.Pointer<ffi.Uint8> Function(ffi.Size),
          ffi.Pointer<ffi.Uint8> Function(int)>('malloc');
      final free = libc.lookupFunction<
          ffi.Void Function(ffi.Pointer<ffi.Uint8>),
          void Function(ffi.Pointer<ffi.Uint8>)>('free');
      return _posixFns = (chmod: chmod, malloc: malloc, free: free);
    } catch (e) {
      throw LocalVaultException(
        LocalVaultErrorKind.permissionFailed,
        'POSIX chmod/malloc symbols unavailable',
        cause: e,
      );
    }
  }

  static void _posixChmod(String path, int mode) {
    if (path.contains('\x00')) {
      throw const LocalVaultException(
        LocalVaultErrorKind.permissionFailed,
        'Refusing path containing NUL byte',
      );
    }
    final fns = _loadPosixFns();
    final encoded = utf8.encode(path);
    final ptr = fns.malloc(encoded.length + 1);
    if (ptr == ffi.nullptr) {
      throw const LocalVaultException(
        LocalVaultErrorKind.permissionFailed,
        'Failed to allocate path buffer for chmod',
      );
    }
    try {
      ptr.asTypedList(encoded.length + 1)
        ..setAll(0, encoded)
        ..[encoded.length] = 0;
      final rc = fns.chmod(ptr, mode);
      if (rc != 0) {
        throw LocalVaultException(
          LocalVaultErrorKind.permissionFailed,
          'chmod(0${mode.toRadixString(8)}) failed for $path (rc=$rc)',
        );
      }
    } finally {
      fns.free(ptr);
    }
  }

  // Storage-platform operations routed from [_LocalVaultStoragePlatform].
  // All mutating operations persist a copy to disk BEFORE committing `_entries`
  // so a disk write failure can never leave memory and disk diverged.
  // If an operation was queued behind a migration back to `system` (or a
  // failed `system -> local` barrier rollback), forward it to the active
  // system keystore platform with the caller's exact options.
  static FlutterSecureStoragePlatform? _staleRedirectTarget() {
    if (status.value.mode != LocalVaultMode.system) return null;
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys == null || sys is _LocalVaultStoragePlatform) {
      throw const LocalVaultException(
        LocalVaultErrorKind.invalidState,
        'Local vault backend is no longer active',
      );
    }
    return sys;
  }

  static Future<String?> _storageRead(
    String key,
    Map<String, String> options,
  ) => _runSerialized(() async {
    if (_staleRedirectTarget() case final sys?) {
      return sys.read(key: key, options: options);
    }
    _ensureUnlocked();
    return _entries[key];
  });

  static Future<void> _storageWrite(
    String key,
    String value,
    Map<String, String> options,
  ) => _runSerialized(() async {
    if (_staleRedirectTarget() case final sys?) {
      return sys.write(key: key, value: value, options: options);
    }
    _ensureUnlocked();
    final next = Map<String, String>.from(_entries)..[key] = value;
    final nextSynced = Set<String>.from(_syncedKeys);
    final nextDirty = Set<String>.from(_syncedDirty);
    if (_isSyncedOptions(options)) {
      nextSynced.add(key);
      nextDirty.add(key);
    } else {
      nextSynced.remove(key);
    }
    await _persistEncIfNeeded(next, nextSynced, _syncedBaseline, nextDirty);
    _entries[key] = value;
    if (_isSyncedOptions(options)) {
      _syncedKeys.add(key);
      _syncedDirty.add(key);
    } else {
      _syncedKeys.remove(key);
    }
  });

  static Future<bool> _storageContainsKey(
    String key,
    Map<String, String> options,
  ) => _runSerialized(() async {
    if (_staleRedirectTarget() case final sys?) {
      return sys.containsKey(key: key, options: options);
    }
    _ensureUnlocked();
    return _entries.containsKey(key);
  });

  static Future<void> _storageDelete(
    String key,
    Map<String, String> options,
  ) => _runSerialized(() async {
    if (_staleRedirectTarget() case final sys?) {
      return sys.delete(key: key, options: options);
    }
    _ensureUnlocked();
    if (!_entries.containsKey(key)) return;
    // On Apple platforms where device-local and synced stores are separate
    // namespaces, a device-local delete (e.g. legacy cleanup) must not delete
    // an entry owned by the synced namespace.
    if (_syncedOptions != null &&
        !_isSyncedOptions(options) &&
        _syncedKeys.contains(key)) {
      return;
    }
    final next = Map<String, String>.from(_entries)..remove(key);
    final nextSynced = Set<String>.from(_syncedKeys)..remove(key);
    final nextDirty = Set<String>.from(_syncedDirty);
    if (_isSyncedOptions(options) || _syncedKeys.contains(key)) {
      nextDirty.add(key);
    }
    await _persistEncIfNeeded(next, nextSynced, _syncedBaseline, nextDirty);
    _entries.remove(key);
    _syncedKeys.remove(key);
    _syncedDirty
      ..clear()
      ..addAll(nextDirty);
  });

  static Future<Map<String, String>> _storageReadAll(
    Map<String, String> options,
  ) => _runSerialized(() async {
    if (_staleRedirectTarget() case final sys?) {
      return sys.readAll(options: options);
    }
    _ensureUnlocked();
    return Map<String, String>.from(_entries);
  });

  static Future<void> _storageDeleteAll(Map<String, String> options) =>
      _runSerialized(() async {
        if (_staleRedirectTarget() case final sys?) {
          return sys.deleteAll(options: options);
        }
        _ensureUnlocked();
        if (_entries.isEmpty) return;
        final syncedScope = _isSyncedOptions(options);
        final next = Map<String, String>.from(_entries);
        final nextSynced = Set<String>.from(_syncedKeys);
        final nextDirty = Set<String>.from(_syncedDirty);
        if (syncedScope) {
          for (final k in _syncedKeys) {
            next.remove(k);
            nextDirty.add(k);
          }
          nextSynced.clear();
        } else {
          for (final k in _entries.keys) {
            if (!_syncedKeys.contains(k)) next.remove(k);
          }
        }
        if (next.length == _entries.length) return;
        await _persistEncIfNeeded(next, nextSynced, _syncedBaseline, nextDirty);
        _entries
          ..clear()
          ..addAll(next);
        _syncedKeys
          ..clear()
          ..addAll(nextSynced);
        _syncedDirty
          ..clear()
          ..addAll(nextDirty);
      });

  static void _ensureUnlocked() {
    if (status.value.locked) {
      throw const LocalVaultException(
        LocalVaultErrorKind.vaultLocked,
        'Local passphrase vault is locked',
      );
    }
  }
}

final class _VaultPayload {
  const _VaultPayload({
    required this.entries,
    required this.syncedKeys,
    required this.syncedBaseline,
    required this.syncedDirty,
  });

  final Map<String, String> entries;
  final Set<String> syncedKeys;
  final Map<String, String> syncedBaseline;
  final Set<String> syncedDirty;
}

final class _MigrationSnapshot {
  const _MigrationSnapshot({
    required this.entries,
    required this.syncedKeys,
    required this.syncedBaseline,
    required this.syncedDirty,
    required this.deviceLocalKeysToDelete,
  });

  final Map<String, String> entries;
  final Set<String> syncedKeys;
  final Map<String, String> syncedBaseline;
  final Set<String> syncedDirty;
  final List<String> deviceLocalKeysToDelete;
}

final class _LocalVaultStoragePlatform extends FlutterSecureStoragePlatform {
  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) => LocalVault._storageRead(key, options);

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => LocalVault._storageWrite(key, value, options);

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) => LocalVault._storageContainsKey(key, options);

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) => LocalVault._storageDelete(key, options);

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) => LocalVault._storageReadAll(options);

  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      LocalVault._storageDeleteAll(options);
}
