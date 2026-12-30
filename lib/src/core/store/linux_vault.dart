import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

/// How [SecureStore] secrets and the SQLite database key are protected on Linux.
enum LinuxVaultMode {
  /// System D-Bus Secret Service (`org.freedesktop.secrets`, default).
  keyring,

  /// Mode 1A: X25519 identity sealed by a user passphrase via `age` scrypt
  /// (`vault.id.age` + `vault.enc`, both `0600`).
  passphrase,

  /// Mode 1B: random X25519 identity stored in a `0600` local file
  /// (`vault.key` + `vault.enc`) for passwordless startup.
  keyfile,

  /// Fresh-install in-memory session when `org.freedesktop.secrets` is absent
  /// and the user has not chosen a persistent backend yet.
  ephemeral,
}

/// Availability state of the Linux D-Bus Secret Service (`org.freedesktop.secrets`).
enum LinuxKeyringState {
  /// Secret Service responded normally.
  available,

  /// Secret Service exists, but the default collection is currently locked
  /// (`PlatformException(code: 'KeyringLocked')`).
  locked,

  /// `org.freedesktop.secrets` / `libsecret` is missing or unreachable.
  unavailable,

  /// Not probed yet (e.g., local 1A/1B vault booted without triggering an OS
  /// keyring unlock dialog). Call [LinuxVault.recheckKeyring] on demand.
  unknown,
}

/// Startup decision produced by [LinuxVault.probe].
enum LinuxVaultProbe {
  /// Use the platform's system keyring as usual.
  useKeyring,

  /// Local passphrase vault (`vault.id.age`) exists and must be unlocked
  /// before opening the database.
  needsPassphraseUnlock,

  /// Local keyfile vault (`vault.key`) exists and has been unlocked
  /// automatically.
  readyKeyfile,

  /// Fresh Linux install with no `org.freedesktop.secrets` and no existing
  /// database: the app may launch into an ephemeral in-memory session and
  /// prompt for a persistent mode (1A / 1B / keyring) before saving data.
  freshNoKeyring,

  /// An encrypted `store.db` already exists without a local vault, while
  /// `org.freedesktop.secrets` is unavailable or locked. Never downgrade or
  /// overwrite; ask the user to start/unlock their keyring or explicitly reset.
  existingDbKeyringUnavailable,
}

/// Failure category raised by [LinuxVault].
enum LinuxVaultErrorKind {
  vaultLocked,
  invalidState,
  keyringUnavailable,
  permissionFailed,
  corruptedVault,
  migrationFailed,
}

/// Typed failure raised by [LinuxVault] operations.
final class LinuxVaultException implements Exception {
  const LinuxVaultException(this.kind, this.message, {this.cause});

  final LinuxVaultErrorKind kind;
  final String message;
  final Object? cause;

  @override
  String toString() =>
      'LinuxVaultException(${kind.name}): $message${cause == null ? '' : ' ($cause)'}';
}

/// Immutable snapshot of [LinuxVault]'s active state.
@immutable
final class LinuxVaultStatus {
  const LinuxVaultStatus({
    this.mode = LinuxVaultMode.keyring,
    this.keyringState = LinuxKeyringState.available,
    this.locked = false,
    this.keyfilePermissionsTightened = false,
    this.vaultDir,
    this.lastKeyringError,
  });

  final LinuxVaultMode mode;
  final LinuxKeyringState keyringState;
  final bool locked;

  /// True when an overly broad `vault.key` / `vault.id.age` / `vault.enc` mode
  /// was found at startup and tightened back to `0600`.
  final bool keyfilePermissionsTightened;

  final String? vaultDir;
  final String? lastKeyringError;

  bool get keyringAvailable => keyringState == LinuxKeyringState.available;
  bool get isFallbackActive => mode != LinuxVaultMode.keyring;

  LinuxVaultStatus copyWith({
    LinuxVaultMode? mode,
    LinuxKeyringState? keyringState,
    bool? locked,
    bool? keyfilePermissionsTightened,
    String? vaultDir,
    Object? lastKeyringError = _unset,
  }) => LinuxVaultStatus(
    mode: mode ?? this.mode,
    keyringState: keyringState ?? this.keyringState,
    locked: locked ?? this.locked,
    keyfilePermissionsTightened:
        keyfilePermissionsTightened ?? this.keyfilePermissionsTightened,
    vaultDir: vaultDir ?? this.vaultDir,
    lastKeyringError: identical(lastKeyringError, _unset)
        ? this.lastKeyringError
        : lastKeyringError as String?,
  );

  static const _unset = Object();
}

/// Unified Linux fallback vault for [SecureStore] and [SqliteDb].
///
/// Wraps all `SecureStore` entries (including [SecureStoreProps.hivePwd]) in an
/// `age` envelope encrypted to an X25519 identity:
/// - **Mode 1A (`passphrase`)**: identity sealed with `age -p` (scrypt) in
///   `vault.id.age`; entries sealed to its recipient in `vault.enc`.
/// - **Mode 1B (`keyfile`)**: identity stored in `0600` `vault.key`; entries
///   sealed to its recipient in `vault.enc`.
/// - **Ephemeral**: in-memory entries only on a fresh Linux launch with no
///   D-Bus Secret Service, avoiding a startup crash while keeping zero
///   plaintext on disk until the user chooses 1A, 1B, or keyring.
///
/// Switching between 1A, 1B, and the system keyring only re-wraps or relocates
/// the key envelope; `store.db` does not need to be re-encrypted.
abstract final class LinuxVault {
  /// Encrypted JSON map of all `SecureStore` entries (X25519 `age`).
  static const encFileName = 'vault.enc';

  /// Mode 1A: X25519 identity encrypted with the user's passphrase (`age -p`).
  static const passphraseKeyFileName = 'vault.id.age';

  /// Mode 1B: raw X25519 identity stored with owner-only `0600` permissions.
  static const keyfileName = 'vault.key';

  /// Minimum Unicode scalar count accepted for a Mode 1A master passphrase.
  static const minPassphraseLength = 8;

  static const _probeKey = '_fllib_keyring_probe';
  static const _vaultSchemaVersion = 1;
  static const _mode0600 = 0x180;
  static const _mode0700 = 0x1C0;
  static const _modeMask = 0xFFF;

  static final ValueNotifier<LinuxVaultStatus> status = ValueNotifier(
    const LinuxVaultStatus(),
  );

  /// Active platform override for unit tests on non-Linux hosts.
  @visibleForTesting
  static bool? linuxOverride;

  /// Optional system keyring stand-in for tests.
  @visibleForTesting
  static FlutterSecureStoragePlatform? systemPlatformOverride;

  static bool get _isLinux => linuxOverride ?? Platform.isLinux;

  static FlutterSecureStoragePlatform? _systemPlatform;
  static _LocalVaultStoragePlatform? _localPlatform;
  static String? _dir;
  static String? _identity;
  static String? _recipient;
  static final Map<String, String> _entries = {};
  static Future<void>? _serial;

  static LinuxVaultMode get mode => status.value.mode;
  static bool get isActive => status.value.isFallbackActive;
  static bool get isEphemeral => status.value.mode == LinuxVaultMode.ephemeral;
  static bool get isLocked => status.value.locked;
  static bool get isKeyringAvailable => status.value.keyringAvailable;

  /// Inspects [dir] (typically `await Paths.storeDir`) and installs the
  /// appropriate [SecureStore] backend.
  ///
  /// Local vault files (`vault.id.age` / `vault.key`) are checked before
  /// touching `org.freedesktop.secrets` so Mode 1A/1B startups never trigger
  /// an unsolicited OS keyring unlock popup.
  static Future<LinuxVaultProbe> probe(String dir) => _runSerialized(() async {
    if (!_isLinux) {
      _dir = dir;
      _clearMemory();
      _restoreSystemPlatformIfNeeded();
      status.value = LinuxVaultStatus(
        mode: LinuxVaultMode.keyring,
        keyringState: LinuxKeyringState.available,
        vaultDir: dir,
      );
      return LinuxVaultProbe.useKeyring;
    }

    _captureSystemPlatform();

    final passPath = _file(dir, passphraseKeyFileName).path;
    final keyPath = _file(dir, keyfileName).path;
    final encPath = _file(dir, encFileName).path;
    final dbPath = dir.joinPath(SqliteDb.fileName);

    final passExists = _existsNoFollow(passPath);
    final keyExists = _existsNoFollow(keyPath);
    final encExists = _existsNoFollow(encPath);
    final dbExists = _isNonEmptyRegularFileOrThrow(dbPath);

    // Local vault files always take precedence over keyring availability: if
    // the user previously selected 1A/1B and later installed gnome-keyring,
    // `store.db`'s key still lives inside `vault.enc` until migrated.
    if (passExists) {
      _requireRegularFile(passPath);
      if (encExists) _requireRegularFile(encPath);
      if (!encExists && dbExists) {
        throw const LinuxVaultException(
          LinuxVaultErrorKind.corruptedVault,
          'vault.id.age is present alongside store.db, but vault.enc is missing',
        );
      }
      var tightened = _ensureFile0600(passPath);
      if (encExists) {
        tightened = _ensureFile0600(encPath) || tightened;
      }
      _dir = dir;
      _clearMemory();
      _installLocalPlatform();
      status.value = LinuxVaultStatus(
        mode: LinuxVaultMode.passphrase,
        keyringState: LinuxKeyringState.unknown,
        locked: true,
        keyfilePermissionsTightened: tightened,
        vaultDir: dir,
      );
      return LinuxVaultProbe.needsPassphraseUnlock;
    }

    if (keyExists) {
      _requireRegularFile(keyPath);
      if (encExists) _requireRegularFile(encPath);
      if (!encExists && dbExists) {
        throw const LinuxVaultException(
          LinuxVaultErrorKind.corruptedVault,
          'vault.key is present alongside store.db, but vault.enc is missing',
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
        throw LinuxVaultException(
          LinuxVaultErrorKind.corruptedVault,
          'Failed to read local keyfile',
          cause: e,
        );
      }
      final String recipient;
      try {
        recipient = await AgeCryptor.recipientOf(identity);
      } catch (e) {
        throw LinuxVaultException(
          LinuxVaultErrorKind.corruptedVault,
          'Local keyfile is invalid',
          cause: e,
        );
      }
      final decoded = encExists
          ? await _readEncFile(File(encPath), identity)
          : <String, String>{};
      _dir = dir;
      _entries
        ..clear()
        ..addAll(decoded);
      _identity = identity;
      _recipient = recipient;
      _installLocalPlatform();
      status.value = LinuxVaultStatus(
        mode: LinuxVaultMode.keyfile,
        keyringState: LinuxKeyringState.unknown,
        locked: false,
        keyfilePermissionsTightened: tightened,
        vaultDir: dir,
      );
      return LinuxVaultProbe.readyKeyfile;
    }

    final keyringProbe = await _probeSystemKeyring();

    if (encExists) {
      _requireRegularFile(encPath);
      // An orphaned `vault.enc` without `vault.id.age` or `vault.key` can
      // remain if a previous `migrateToKeyring` or `keyring -> 1A/1B` stopped
      // right before deleting `vault.enc`. Recover automatically if the system
      // keyring holds the database key (or no DB exists yet).
      if (keyringProbe.state == LinuxKeyringState.available) {
        final sys = systemPlatformOverride ?? _systemPlatform;
        final hasDbKey = !dbExists ||
            (sys != null &&
                await sys.read(
                      key: SecureStoreProps.hivePwd.key,
                      options: const <String, String>{},
                    ) !=
                    null);
        if (hasDbKey) {
          _deleteStrictly(File(encPath));
          _dir = dir;
          _clearMemory();
          _restoreSystemPlatformIfNeeded();
          status.value = LinuxVaultStatus(
            mode: LinuxVaultMode.keyring,
            keyringState: LinuxKeyringState.available,
            locked: false,
            vaultDir: dir,
          );
          return LinuxVaultProbe.useKeyring;
        }
      }
      throw const LinuxVaultException(
        LinuxVaultErrorKind.corruptedVault,
        'vault.enc exists without vault.id.age or vault.key',
      );
    }

    if (keyringProbe.state == LinuxKeyringState.available) {
      _dir = dir;
      _clearMemory();
      _restoreSystemPlatformIfNeeded();
      status.value = LinuxVaultStatus(
        mode: LinuxVaultMode.keyring,
        keyringState: LinuxKeyringState.available,
        locked: false,
        vaultDir: dir,
      );
      return LinuxVaultProbe.useKeyring;
    }

    if (dbExists) {
      _dir = dir;
      _clearMemory();
      _restoreSystemPlatformIfNeeded();
      status.value = LinuxVaultStatus(
        mode: LinuxVaultMode.keyring,
        keyringState: keyringProbe.state,
        locked: false,
        vaultDir: dir,
        lastKeyringError: keyringProbe.error,
      );
      return LinuxVaultProbe.existingDbKeyringUnavailable;
    }

    _dir = dir;
    _clearMemory();
    _installLocalPlatform();
    status.value = LinuxVaultStatus(
      mode: LinuxVaultMode.ephemeral,
      keyringState: keyringProbe.state,
      locked: false,
      vaultDir: dir,
      lastKeyringError: keyringProbe.error,
    );
    return LinuxVaultProbe.freshNoKeyring;
  });

  /// Unlocks a Mode 1A (`passphrase`) vault with [passphrase].
  ///
  /// Throws [WrongPasswordException] if [passphrase] is incorrect.
  static Future<void> unlockWithPassphrase(String passphrase) =>
      _runSerialized(() async {
        if (status.value.mode != LinuxVaultMode.passphrase) {
          throw const LinuxVaultException(
            LinuxVaultErrorKind.invalidState,
            'Vault is not in passphrase mode',
          );
        }
        final dir = _requireDir();
        final passPath = _file(dir, passphraseKeyFileName).path;
        final encPath = _file(dir, encFileName).path;
        final dbPath = dir.joinPath(SqliteDb.fileName);

        if (!_existsNoFollow(passPath)) {
          throw const LinuxVaultException(
            LinuxVaultErrorKind.corruptedVault,
            'vault.id.age is missing',
          );
        }
        _requireRegularFile(passPath);
        final encExists = _existsNoFollow(encPath);
        if (encExists) _requireRegularFile(encPath);
        final dbExists = _isNonEmptyRegularFileOrThrow(dbPath);
        if (!encExists && dbExists) {
          throw const LinuxVaultException(
            LinuxVaultErrorKind.corruptedVault,
            'vault.id.age is present alongside store.db, but vault.enc is missing',
          );
        }

        var tightened = _ensureFile0600(passPath);
        if (encExists) {
          tightened = _ensureFile0600(encPath) || tightened;
        }

        final Uint8List plain;
        try {
          plain = await AgeCryptor.decrypt(
            await File(passPath).readAsBytes(),
            passphrase,
          );
        } on WrongPasswordException {
          rethrow;
        } catch (e) {
          throw LinuxVaultException(
            LinuxVaultErrorKind.corruptedVault,
            'Failed to decrypt vault.id.age',
            cause: e,
          );
        }
        final String identity;
        try {
          identity = utf8.decode(plain).trim();
        } catch (e) {
          throw LinuxVaultException(
            LinuxVaultErrorKind.corruptedVault,
            'Decrypted vault.id.age is not valid UTF-8',
            cause: e,
          );
        } finally {
          _zeroize(plain);
        }

        final String recipient;
        try {
          recipient = await AgeCryptor.recipientOf(identity);
        } catch (e) {
          throw LinuxVaultException(
            LinuxVaultErrorKind.corruptedVault,
            'Decrypted vault identity is invalid',
            cause: e,
          );
        }

        final decoded = encExists
            ? await _readEncFile(File(encPath), identity)
            : <String, String>{};

        // Clean up any leftover `vault.key` from an interrupted 1B -> 1A
        // upgrade once 1A decryption succeeds.
        final staleKeyFile = _file(dir, keyfileName);
        if (_existsNoFollow(staleKeyFile.path)) {
          _deleteStrictly(staleKeyFile);
        }

        _entries
          ..clear()
          ..addAll(decoded);
        _identity = identity;
        _recipient = recipient;
        _installLocalPlatform();

        status.value = status.value.copyWith(
          locked: false,
          keyfilePermissionsTightened:
              status.value.keyfilePermissionsTightened || tightened,
        );
      });

  /// Enables or switches to Mode 1A (passphrase-protected local vault).
  ///
  /// Works from `ephemeral`, `keyfile` (1B), or `keyring`. Re-uses the
  /// existing X25519 identity when upgrading from 1B so `vault.enc` and
  /// `store.db` remain untouched. To rotate an existing Mode 1A passphrase,
  /// call [changePassphrase] instead.
  static Future<void> enablePassphrase(
    String passphrase, {
    String? dir,
  }) => _runSerialized(() async {
    _requireLinux();
    _validatePassphrase(passphrase);
    if (status.value.locked) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.vaultLocked,
        'Unlock the vault before changing protection mode',
      );
    }
    final prevMode = status.value.mode;
    if (prevMode == LinuxVaultMode.passphrase) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.invalidState,
        'Vault is already in passphrase mode; use changePassphrase',
      );
    }
    final rawTargetDir = dir ?? _requireDir();
    final targetDir = _resolveTargetDir(rawTargetDir);
    Directory(targetDir).createSync(recursive: true);
    final resolvedTargetDir = Directory(targetDir).resolveSymbolicLinksSync();
    if (_dir != null && resolvedTargetDir != _canonicalDir(_dir!)) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.invalidState,
        'Cannot switch an active vault to a different directory',
      );
    }
    _captureSystemPlatform();

    // When migrating out of keyring mode, install `_localPlatform` FIRST so any
    // concurrent `FlutterSecureStorage` read/write queues behind `_runSerialized`
    // instead of landing in the system keyring after the snapshot is taken.
    final installedBarrier = prevMode == LinuxVaultMode.keyring;
    if (installedBarrier) _installLocalPlatform();

    var createdEnc = false;
    var createdPass = false;
    final passPath = _file(resolvedTargetDir, passphraseKeyFileName).path;
    final encPath = _file(resolvedTargetDir, encFileName).path;
    late Map<String, String> currentEntries;
    late String identity;
    late String recipient;
    try {
      currentEntries = await _collectEntriesForMigration(
        prevMode,
        resolvedTargetDir,
      );
      final pair = await _ensureKeyPair();
      identity = pair.identity;
      recipient = pair.recipient;

      final needWriteEnc =
          !_existsNoFollow(encPath) ||
          prevMode == LinuxVaultMode.ephemeral ||
          prevMode == LinuxVaultMode.keyring;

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
          throw const LinuxVaultException(
            LinuxVaultErrorKind.migrationFailed,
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
        await _writeAndVerifyEncFile(encPath, currentEntries, identity, recipient);
      } else {
        _requireRegularFile(encPath);
        _ensureFile0600(encPath);
      }

      // 2) Write `vault.id.age` atomically (`0600`) as the commit point and
      // verify read-back.
      createdPass = !_existsNoFollow(passPath);
      _writeFile0600Atomic(passPath, sealedIdBytes);
      final diskVerify = await AgeCryptor.decrypt(
        await File(passPath).readAsBytes(),
        passphrase,
      );
      try {
        if (utf8.decode(diskVerify).trim() != identity) {
          throw const LinuxVaultException(
            LinuxVaultErrorKind.migrationFailed,
            'Failed to verify written vault.id.age',
          );
        }
      } finally {
        _zeroize(diskVerify);
      }

      // 3) Remove superseded keyfile strictly inside the rollback boundary so
      // a deletion failure rolls back `vault.id.age` instead of leaving disk
      // and in-memory mode split.
      if (prevMode == LinuxVaultMode.keyfile) {
        _deleteStrictly(_file(resolvedTargetDir, keyfileName));
      }
    } catch (_) {
      if (createdPass) _deleteBestEffort(File(passPath));
      if (createdEnc) _deleteBestEffort(File(encPath));
      if (installedBarrier) _restoreSystemPlatformIfNeeded();
      rethrow;
    }

    if (prevMode == LinuxVaultMode.keyring) {
      await _deleteMigratedKeyringKeys(currentEntries.keys);
    }

    _dir = resolvedTargetDir;
    _entries
      ..clear()
      ..addAll(currentEntries);
    _identity = identity;
    _recipient = recipient;
    _installLocalPlatform();

    status.value = LinuxVaultStatus(
      mode: LinuxVaultMode.passphrase,
      keyringState: status.value.keyringState,
      locked: false,
      keyfilePermissionsTightened: false,
      vaultDir: resolvedTargetDir,
      lastKeyringError: status.value.lastKeyringError,
    );
  });

  /// Enables or switches to Mode 1B (`0600` local keyfile for passwordless
  /// startup).
  ///
  /// Callers must surface the local-file isolation trade-off to the user first.
  static Future<void> enableKeyfile({String? dir}) => _runSerialized(() async {
    _requireLinux();
    if (status.value.locked) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.vaultLocked,
        'Unlock the vault before switching to a keyfile',
      );
    }
    final rawTargetDir = dir ?? _requireDir();
    final prevMode = status.value.mode;
    final targetDir = _resolveTargetDir(rawTargetDir);
    Directory(targetDir).createSync(recursive: true);
    final resolvedTargetDir = Directory(targetDir).resolveSymbolicLinksSync();
    if (_dir != null && resolvedTargetDir != _canonicalDir(_dir!)) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.invalidState,
        'Cannot switch an active vault to a different directory',
      );
    }
    if (prevMode == LinuxVaultMode.keyfile &&
        _existsNoFollow(_file(resolvedTargetDir, keyfileName).path)) {
      _ensureFile0600(_file(resolvedTargetDir, keyfileName).path);
      final existingEnc = _file(resolvedTargetDir, encFileName).path;
      if (_existsNoFollow(existingEnc)) _ensureFile0600(existingEnc);
      return;
    }

    _captureSystemPlatform();

    final installedBarrier = prevMode == LinuxVaultMode.keyring;
    if (installedBarrier) _installLocalPlatform();

    final keyPath = _file(resolvedTargetDir, keyfileName).path;
    final encPath = _file(resolvedTargetDir, encFileName).path;
    var createdEnc = false;
    var createdKey = false;
    late Map<String, String> currentEntries;
    late String identity;
    late String recipient;
    Uint8List? keyBytes;
    try {
      currentEntries = await _collectEntriesForMigration(
        prevMode,
        resolvedTargetDir,
      );
      final pair = await _ensureKeyPair();
      identity = pair.identity;
      recipient = pair.recipient;

      final needWriteEnc =
          !_existsNoFollow(encPath) ||
          prevMode == LinuxVaultMode.ephemeral ||
          prevMode == LinuxVaultMode.keyring;

      keyBytes = Uint8List.fromList(utf8.encode('$identity\n'));
      // 1) Write & verify `vault.enc` FIRST before writing commit point `vault.key`.
      if (needWriteEnc) {
        createdEnc = !_existsNoFollow(encPath);
        await _writeAndVerifyEncFile(encPath, currentEntries, identity, recipient);
      } else {
        _requireRegularFile(encPath);
        _ensureFile0600(encPath);
      }

      // 2) Write `vault.key` atomically with `0600` and verify read-back.
      createdKey = !_existsNoFollow(keyPath);
      _writeFile0600Atomic(keyPath, keyBytes);
      if (File(keyPath).readAsStringSync().trim() != identity) {
        throw const LinuxVaultException(
          LinuxVaultErrorKind.migrationFailed,
          'Failed to verify written vault.key',
        );
      }

      // 3) Remove superseded `vault.id.age` inside the rollback boundary so a
      // failure deletes the newly created plaintext `vault.key` cleanly.
      if (prevMode == LinuxVaultMode.passphrase) {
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

    if (prevMode == LinuxVaultMode.keyring) {
      await _deleteMigratedKeyringKeys(currentEntries.keys);
    }

    _dir = resolvedTargetDir;
    _entries
      ..clear()
      ..addAll(currentEntries);
    _identity = identity;
    _recipient = recipient;
    _installLocalPlatform();

    status.value = LinuxVaultStatus(
      mode: LinuxVaultMode.keyfile,
      keyringState: status.value.keyringState,
      locked: false,
      keyfilePermissionsTightened: false,
      vaultDir: resolvedTargetDir,
      lastKeyringError: status.value.lastKeyringError,
    );
  });

  /// Rotates the Mode 1A master passphrase without re-encrypting `vault.enc`
  /// or `store.db`.
  ///
  /// Verifies [currentPassphrase] against the on-disk `vault.id.age` and
  /// verifies the newly sealed envelope in memory before overwriting disk.
  static Future<void> changePassphrase({
    required String currentPassphrase,
    required String newPassphrase,
  }) => _runSerialized(() async {
    if (status.value.mode != LinuxVaultMode.passphrase) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.invalidState,
        'Passphrase rotation is only available in passphrase mode',
      );
    }
    if (status.value.locked) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.vaultLocked,
        'Unlock the vault before changing the passphrase',
      );
    }
    _validatePassphrase(newPassphrase);

    final dir = _requireDir();
    final passPath = _file(dir, passphraseKeyFileName).path;
    if (!_existsNoFollow(passPath)) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.corruptedVault,
        'vault.id.age is missing',
      );
    }
    _requireRegularFile(passPath);

    final Uint8List plain;
    try {
      plain = await AgeCryptor.decrypt(
        await File(passPath).readAsBytes(),
        currentPassphrase,
      );
    } on WrongPasswordException {
      rethrow;
    } catch (e) {
      throw LinuxVaultException(
        LinuxVaultErrorKind.corruptedVault,
        'Failed to decrypt vault.id.age',
        cause: e,
      );
    }

    final String identity;
    try {
      identity = utf8.decode(plain).trim();
    } catch (e) {
      throw LinuxVaultException(
        LinuxVaultErrorKind.corruptedVault,
        'Decrypted vault.id.age is not valid UTF-8',
        cause: e,
      );
    } finally {
      _zeroize(plain);
    }

    if (_identity != null && identity != _identity) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.corruptedVault,
        'On-disk vault.id.age does not match unlocked session identity',
      );
    }
    try {
      await AgeCryptor.recipientOf(identity);
    } catch (e) {
      throw LinuxVaultException(
        LinuxVaultErrorKind.corruptedVault,
        'Decrypted vault identity is invalid',
        cause: e,
      );
    }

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
        throw const LinuxVaultException(
          LinuxVaultErrorKind.migrationFailed,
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
        throw const LinuxVaultException(
          LinuxVaultErrorKind.migrationFailed,
          'Failed to verify written vault.id.age',
        );
      }
    } finally {
      _zeroize(postVerify);
    }
    _identity = identity;
  });

  /// Re-checks whether `org.freedesktop.secrets` is reachable and updates
  /// [status].
  static Future<bool> recheckKeyring() => _runSerialized(() async {
    if (!_isLinux) return true;
    _captureSystemPlatform();
    final res = await _probeSystemKeyring();
    status.value = status.value.copyWith(
      keyringState: res.state,
      lastKeyringError: res.error,
    );
    return res.state == LinuxKeyringState.available;
  });

  /// Losslessly migrates secrets from `ephemeral`, `passphrase` (1A), or
  /// `keyfile` (1B) back into the system keyring (`org.freedesktop.secrets`).
  ///
  /// Every written entry is read back and verified before local vault files
  /// are removed; on partial failure, written keyring entries are rolled back.
  static Future<void> migrateToKeyring() => _runSerialized(() async {
    if (status.value.mode == LinuxVaultMode.keyring) return;
    if (status.value.locked) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.vaultLocked,
        'Unlock the vault before migrating to the system keyring',
      );
    }
    _captureSystemPlatform();
    final sys = systemPlatformOverride ?? _systemPlatform;
    final probeRes = await _probeSystemKeyring();
    if (sys == null || probeRes.state != LinuxKeyringState.available) {
      status.value = status.value.copyWith(
        keyringState: probeRes.state,
        lastKeyringError: probeRes.error,
      );
      throw LinuxVaultException(
        LinuxVaultErrorKind.keyringUnavailable,
        'org.freedesktop.secrets is unavailable',
        cause: probeRes.error,
      );
    }

    final snapshot = Map<String, String>.from(_entries);
    final priorValues = <String, String?>{};
    final writtenKeys = <String>[];
    try {
      for (final entry in snapshot.entries) {
        priorValues[entry.key] = await sys.read(
          key: entry.key,
          options: const <String, String>{},
        );
        await sys.write(
          key: entry.key,
          value: entry.value,
          options: const <String, String>{},
        );
        writtenKeys.add(entry.key);
        final readBack = await sys.read(
          key: entry.key,
          options: const <String, String>{},
        );
        // `flutter_secure_storage_linux` returns `null` for an empty string.
        final matches =
            readBack == entry.value || (entry.value.isEmpty && readBack == null);
        if (!matches) {
          throw LinuxVaultException(
            LinuxVaultErrorKind.migrationFailed,
            'Keyring verification mismatch for "${entry.key}"',
          );
        }
      }

      // Delete local key files (`vault.id.age` / `vault.key`) inside the same
      // rollback boundary: if removing the active key file fails, roll back
      // written keyring entries so disk and keyring stay consistent.
      if (_dir case final dir?) {
        final passFile = _file(dir, passphraseKeyFileName);
        final keyFile = _file(dir, keyfileName);
        if (status.value.mode == LinuxVaultMode.passphrase) {
          if (_existsNoFollow(keyFile.path)) _deleteStrictly(keyFile);
          if (_existsNoFollow(passFile.path)) _deleteStrictly(passFile);
        } else {
          if (_existsNoFollow(passFile.path)) _deleteStrictly(passFile);
          if (_existsNoFollow(keyFile.path)) _deleteStrictly(keyFile);
        }
      }
    } catch (e) {
      // Best-effort rollback of any partially written keyring entries.
      for (final key in writtenKeys.reversed) {
        try {
          final prev = priorValues[key];
          if (prev == null) {
            await sys.delete(key: key, options: const <String, String>{});
          } else {
            await sys.write(
              key: key,
              value: prev,
              options: const <String, String>{},
            );
          }
        } catch (re) {
          Loggers.store.warning('Rolling back keyring key "$key"', re);
        }
      }
      if (e is LinuxVaultException) rethrow;
      throw LinuxVaultException(
        LinuxVaultErrorKind.migrationFailed,
        'Failed writing secrets to system keyring',
        cause: e,
      );
    }

    // Delete `vault.enc` after the key-file commit point. If interrupted here,
    // `probe()` detects the orphaned `vault.enc` + valid keyring `hivePwd`
    // and cleans it up automatically.
    if (_dir case final dir?) {
      final encFile = _file(dir, encFileName);
      if (_existsNoFollow(encFile.path)) _deleteBestEffort(encFile);
    }

    _restoreSystemPlatformIfNeeded();
    _clearMemory();

    status.value = LinuxVaultStatus(
      mode: LinuxVaultMode.keyring,
      keyringState: LinuxKeyringState.available,
      locked: false,
      keyfilePermissionsTightened: false,
      vaultDir: _dir,
    );
  });

  /// Locks a Mode 1A vault, clearing cached plaintext secrets and identity
  /// from memory until [unlockWithPassphrase] is called again.
  ///
  /// Note: this locks [SecureStore] only; callers locking an active session
  /// should also close [SqliteDb] if they want to tear down the open database
  /// handle while locked.
  static Future<void> lock() => _runSerialized(() async {
    if (status.value.mode != LinuxVaultMode.passphrase) return;
    _clearMemory();
    status.value = status.value.copyWith(locked: true);
  });

  /// Moves any existing `store.db` (plus `-wal`/`-shm`/`-journal`) and local
  /// vault files aside under a single collision-free timestamped suffix and
  /// resets to an empty state so the user can choose a fresh backend without
  /// deleting old data.
  ///
  /// Throws [StateError] if [SqliteDb] is still open.
  static Future<String> archiveAndReset(String dir) => _runSerialized(() async {
    if (SqliteDb.isOpen || SqliteDb.isOpening) {
      throw StateError('Close SqliteDb before calling LinuxVault.archiveAndReset');
    }
    final baseStamp = DateTime.now().millisecondsSinceEpoch;
    final candidates = <String>[
      for (final suffix in const ['', '-wal', '-shm', '-journal'])
        '${dir.joinPath(SqliteDb.fileName)}$suffix',
      _file(dir, encFileName).path,
      _file(dir, passphraseKeyFileName).path,
      _file(dir, keyfileName).path,
    ];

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

    // Tighten a regular `vault.key` to `0600` before archiving it.
    final keyPath = _file(dir, keyfileName).path;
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
        File(src).renameSync(dst);
        moved.add((src, dst));
      }
    } catch (_) {
      for (final (from, to) in moved.reversed) {
        try {
          File(to).renameSync(from);
        } catch (_) {}
      }
      rethrow;
    }

    _dir = dir;
    _clearMemory();
    _captureSystemPlatform();
    final keyringProbe = _isLinux
        ? await _probeSystemKeyring()
        : (state: LinuxKeyringState.available, error: null);
    if (keyringProbe.state == LinuxKeyringState.available) {
      _restoreSystemPlatformIfNeeded();
      status.value = LinuxVaultStatus(
        mode: LinuxVaultMode.keyring,
        keyringState: LinuxKeyringState.available,
        locked: false,
        vaultDir: dir,
      );
    } else {
      _installLocalPlatform();
      status.value = LinuxVaultStatus(
        mode: LinuxVaultMode.ephemeral,
        keyringState: keyringProbe.state,
        locked: false,
        vaultDir: dir,
        lastKeyringError: keyringProbe.error,
      );
    }
    return '${dir.joinPath(SqliteDb.fileName)}$archiveSuffix';
  });

  /// Whether [error] indicates Linux `libsecret` / `org.freedesktop.secrets`
  /// is missing or unreachable.
  static bool isKeyringUnavailableError(Object error) {
    if (error is! PlatformException) return false;
    final code = error.code.toLowerCase();
    final msg = '${error.message ?? ''} ${error.details ?? ''}'.toLowerCase();
    if (code.contains('libsecret')) return true;
    return msg.contains('org.freedesktop.secrets') ||
        msg.contains('secret_service') ||
        msg.contains('cannot autolaunch d-bus') ||
        msg.contains('dbus-launch') ||
        msg.contains('org.freedesktop.dbus.error.serviceunknown') ||
        msg.contains('org.freedesktop.dbus.error.spawn');
  }

  /// Whether [error] indicates the Linux system keyring exists but is locked.
  static bool isKeyringLockedError(Object error) {
    if (error is! PlatformException) return false;
    return error.code.toLowerCase() == 'keyringlocked';
  }

  /// Restores global state for tests.
  @visibleForTesting
  static Future<void> resetForTest() => _runSerialized(() async {
    _restoreSystemPlatformIfNeeded();
    _systemPlatform = null;
    _localPlatform = null;
    _dir = null;
    _clearMemory();
    linuxOverride = null;
    systemPlatformOverride = null;
    status.value = const LinuxVaultStatus();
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

  static void _clearMemory() {
    _entries.clear();
    _identity = null;
    _recipient = null;
  }

  static void _zeroize(Uint8List buf) {
    buf.fillRange(0, buf.length, 0);
  }

  static void _requireLinux() {
    if (!_isLinux) {
      throw UnsupportedError('LinuxVault fallback modes are only supported on Linux');
    }
  }

  static String _requireDir() {
    final d = _dir;
    if (d == null || d.isEmpty) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.invalidState,
        'LinuxVault.probe(dir) must be called first',
      );
    }
    return d;
  }

  static File _file(String dir, String name) => File(dir.joinPath(name));

  static String _stripTrailingSep(String path) {
    final sep = Platform.pathSeparator;
    var out = path;
    while (out.length > 1 && out.endsWith(sep)) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  /// Resolves symlinks on [dir] (or its deepest existing ancestor when [dir]
  /// does not exist yet) so symlink-traversal aliases like `/active/link/..`
  /// cannot masquerade as the active directory.
  static String _canonicalDir(String dir) {
    final abs = Directory(dir).absolute;
    if (abs.existsSync()) {
      return _stripTrailingSep(abs.resolveSymbolicLinksSync());
    }
    var cursor = abs;
    final tail = <String>[];
    while (!cursor.existsSync()) {
      final parent = cursor.parent;
      if (parent.path == cursor.path) break;
      final base = cursor.path.substring(
        parent.path.endsWith(Platform.pathSeparator)
            ? parent.path.length
            : parent.path.length + 1,
      );
      if (base.isNotEmpty) tail.add(base);
      cursor = parent;
    }
    var resolved = cursor.existsSync()
        ? cursor.resolveSymbolicLinksSync()
        : cursor.path;
    for (final seg in tail.reversed) {
      resolved = resolved.joinPath(seg);
    }
    return _stripTrailingSep(Uri.file(resolved).normalizePath().toFilePath());
  }

  /// Validates [rawTargetDir] against `_dir` (if bound) BEFORE creating any
  /// directory on disk, returning the canonical path.
  static String _resolveTargetDir(String rawTargetDir) {
    final canonical = _canonicalDir(rawTargetDir);
    if (_dir != null && canonical != _canonicalDir(_dir!)) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.invalidState,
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
      throw LinuxVaultException(
        LinuxVaultErrorKind.permissionFailed,
        'Refusing non-regular file or symlink at $path ($type)',
      );
    }
  }

  static bool _isNonEmptyRegularFileOrThrow(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) {
      throw LinuxVaultException(
        LinuxVaultErrorKind.permissionFailed,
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

  static Future<({LinuxKeyringState state, String? error})>
  _probeSystemKeyring() async {
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys == null) {
      return (
        state: LinuxKeyringState.unavailable,
        error: 'System secure storage platform unavailable',
      );
    }
    try {
      await sys.read(key: _probeKey, options: const <String, String>{});
      return (state: LinuxKeyringState.available, error: null);
    } on Exception catch (e) {
      if (isKeyringLockedError(e)) {
        return (state: LinuxKeyringState.locked, error: '$e');
      }
      return (state: LinuxKeyringState.unavailable, error: '$e');
    }
  }

  static Future<Map<String, String>> _collectEntriesForMigration(
    LinuxVaultMode prevMode,
    String targetDir,
  ) async {
    if (prevMode == LinuxVaultMode.keyring) {
      final sys = systemPlatformOverride ?? _systemPlatform;
      if (sys == null) {
        throw const LinuxVaultException(
          LinuxVaultErrorKind.migrationFailed,
          'System keyring platform is unavailable for migration',
        );
      }
      try {
        final all = Map<String, String>.from(
          await sys.readAll(options: const <String, String>{}),
        );
        all.remove(_probeKey);
        final dbExists = _isNonEmptyRegularFileOrThrow(
          targetDir.joinPath(SqliteDb.fileName),
        );
        if (dbExists && !all.containsKey(SecureStoreProps.hivePwd.key)) {
          final direct = await sys.read(
            key: SecureStoreProps.hivePwd.key,
            options: const <String, String>{},
          );
          if (direct != null && direct.isNotEmpty) {
            all[SecureStoreProps.hivePwd.key] = direct;
          } else {
            throw const LinuxVaultException(
              LinuxVaultErrorKind.migrationFailed,
              'System keyring did not return database encryption key for existing store.db',
            );
          }
        }
        return all;
      } catch (e) {
        if (e is LinuxVaultException) rethrow;
        throw LinuxVaultException(
          LinuxVaultErrorKind.migrationFailed,
          'Could not read entries from system keyring for migration',
          cause: e,
        );
      }
    }
    return Map<String, String>.from(_entries);
  }

  static Future<({String identity, String recipient})> _ensureKeyPair() async {
    if (_identity case final id? when _recipient != null) {
      return (identity: id, recipient: _recipient!);
    }
    return AgeCryptor.generateKey();
  }

  static Future<void> _deleteMigratedKeyringKeys(Iterable<String> keys) async {
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys == null) return;
    for (final k in keys) {
      try {
        await sys.delete(key: k, options: const <String, String>{});
      } catch (e) {
        Loggers.store.warning('Removing migrated keyring key "$k"', e);
      }
    }
  }

  static Future<Map<String, String>> _readEncFile(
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
      return out;
    } catch (e) {
      if (e is LinuxVaultException) rethrow;
      throw LinuxVaultException(
        LinuxVaultErrorKind.corruptedVault,
        'Failed to decrypt or parse vault.enc',
        cause: e,
      );
    } finally {
      if (plain != null) _zeroize(plain);
    }
  }

  static Future<void> _writeAndVerifyEncFile(
    String encPath,
    Map<String, String> entries,
    String identity,
    String recipient,
  ) async {
    final payload = Uint8List.fromList(
      utf8.encode(jsonEncode({'v': _vaultSchemaVersion, 'entries': entries})),
    );
    final Uint8List sealed;
    try {
      sealed = await AgeCryptor.encryptTo(payload, recipient);
    } finally {
      _zeroize(payload);
    }
    _writeFile0600Atomic(encPath, sealed);
    final readBack = await _readEncFile(File(encPath), identity);
    if (!mapEquals(readBack, entries)) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.migrationFailed,
        'Failed to verify written vault.enc',
      );
    }
  }

  static Future<void> _persistEncIfNeeded(Map<String, String> nextEntries) async {
    final m = status.value.mode;
    if (m != LinuxVaultMode.passphrase && m != LinuxVaultMode.keyfile) return;
    final dir = _requireDir();
    final recipient = _recipient;
    if (recipient == null) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.vaultLocked,
        'Vault recipient is unavailable while locked',
      );
    }
    final payload = Uint8List.fromList(
      utf8.encode(
        jsonEncode({'v': _vaultSchemaVersion, 'entries': nextEntries}),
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
      throw LinuxVaultException(
        LinuxVaultErrorKind.migrationFailed,
        'Failed to remove superseded vault file ${f.path}',
        cause: e,
      );
    }
    if (_existsNoFollow(f.path)) {
      throw LinuxVaultException(
        LinuxVaultErrorKind.migrationFailed,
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

  /// Writes [bytes] to [path] atomically with `0600` permissions and zero
  /// world-readable window:
  /// 1. Refuses if [path] currently points to a symlink.
  /// 2. Creates a sibling temp dir via `mkdtemp(3)` (`0700`) and verifies its
  ///    mode (`0700` masked against `0xFFF`).
  /// 3. Creates the temp file inside it, `chmod`s it to `0600`, verifies mode,
  ///    writes and flushes [bytes].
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
      if (Platform.isLinux || Platform.isMacOS) {
        _posixChmod(stageDir.path, _mode0700);
        final dirMode = stageDir.statSync().mode & _modeMask;
        if (dirMode != _mode0700) {
          throw LinuxVaultException(
            LinuxVaultErrorKind.permissionFailed,
            'Could not enforce 0700 on ${stageDir.path} (got 0${dirMode.toRadixString(8)})',
          );
        }
      }
      final tmpFile = File(stageDir.path.joinPath('payload'));
      tmpFile.createSync(exclusive: true);
      if (Platform.isLinux || Platform.isMacOS) {
        _posixChmod(tmpFile.path, _mode0600);
        final actual = tmpFile.statSync().mode & _modeMask;
        if (actual != _mode0600) {
          throw LinuxVaultException(
            LinuxVaultErrorKind.permissionFailed,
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
      tmpFile.renameSync(target.path);
    } finally {
      try {
        if (stageDir.existsSync()) stageDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// Ensures an existing regular file at [path] has `0600` permissions.
  /// Returns `true` if permissions were overly broad (or carried special bits)
  /// and had to be tightened.
  static bool _ensureFile0600(String path) {
    if (!Platform.isLinux && !Platform.isMacOS) return false;
    _requireRegularFile(path);
    final f = File(path);
    final current = f.statSync().mode & _modeMask;
    if (current == _mode0600) return false;
    _posixChmod(path, _mode0600);
    final after = f.statSync().mode & _modeMask;
    if (after != _mode0600) {
      throw LinuxVaultException(
        LinuxVaultErrorKind.permissionFailed,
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
      // `mode_t` is `uint16_t` on Darwin and `uint32_t` on Linux.
      final chmod = Platform.isMacOS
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
      throw LinuxVaultException(
        LinuxVaultErrorKind.permissionFailed,
        'POSIX chmod/malloc symbols unavailable',
        cause: e,
      );
    }
  }

  static void _posixChmod(String path, int mode) {
    if (path.contains('\x00')) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.permissionFailed,
        'Refusing path containing NUL byte',
      );
    }
    final fns = _loadPosixFns();
    final encoded = utf8.encode(path);
    final ptr = fns.malloc(encoded.length + 1);
    if (ptr == ffi.nullptr) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.permissionFailed,
        'Failed to allocate path buffer for chmod',
      );
    }
    try {
      ptr.asTypedList(encoded.length + 1)
        ..setAll(0, encoded)
        ..[encoded.length] = 0;
      final rc = fns.chmod(ptr, mode);
      if (rc != 0) {
        throw LinuxVaultException(
          LinuxVaultErrorKind.permissionFailed,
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
  // If an operation was queued behind a migration back to `keyring` (or a
  // failed `keyring -> local` barrier rollback), forward it to the active
  // system keyring platform instead of writing to stale local state.
  static FlutterSecureStoragePlatform? _staleRedirectTarget() {
    if (status.value.mode != LinuxVaultMode.keyring) return null;
    final sys = systemPlatformOverride ?? _systemPlatform;
    if (sys == null || sys is _LocalVaultStoragePlatform) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.invalidState,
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
    await _persistEncIfNeeded(next);
    _entries[key] = value;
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
    final next = Map<String, String>.from(_entries)..remove(key);
    await _persistEncIfNeeded(next);
    _entries.remove(key);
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
        await _persistEncIfNeeded(const <String, String>{});
        _entries.clear();
      });

  static void _ensureUnlocked() {
    if (status.value.locked) {
      throw const LinuxVaultException(
        LinuxVaultErrorKind.vaultLocked,
        'Local passphrase vault is locked',
      );
    }
  }
}

final class _LocalVaultStoragePlatform extends FlutterSecureStoragePlatform {
  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) => LinuxVault._storageRead(key, options);

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => LinuxVault._storageWrite(key, value, options);

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) => LinuxVault._storageContainsKey(key, options);

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) => LinuxVault._storageDelete(key, options);

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) => LinuxVault._storageReadAll(options);

  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      LinuxVault._storageDeleteAll(options);
}
