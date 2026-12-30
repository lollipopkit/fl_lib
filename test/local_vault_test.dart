import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ConfigurableKeystorePlatform extends TestFlutterSecureStoragePlatform {
  _ConfigurableKeystorePlatform() : super({});

  bool available = false;
  bool locked = false;
  int readCalls = 0;
  String? failWriteKey;
  bool emptyStringReadsAsNull = true;
  Object? syncedReadError;
  Object? syncedWriteError;
  Completer<void>? readAllGate;

  /// Separate synced namespace (simulating Apple iCloud Keychain) keyed by
  /// `options['synchronizable'] == 'true'`.
  final Map<String, String> syncedData = {};
  final List<Map<String, String>> observedOptions = [];

  void _check() {
    if (locked) {
      throw PlatformException(
        code: 'KeyringLocked',
        message: 'Default keystore collection is locked',
      );
    }
    if (!available) {
      throw PlatformException(
        code: 'Libsecret error',
        message:
            'secret_service_get_sync: The name org.freedesktop.secrets was not provided by any .service files',
      );
    }
  }

  bool _isSynced(Map<String, String> options) =>
      options['synchronizable'] == 'true';

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    readCalls++;
    observedOptions.add(Map<String, String>.from(options));
    _check();
    if (_isSynced(options)) {
      if (syncedReadError case final err?) throw err;
      return syncedData[key];
    }
    final v = await super.read(key: key, options: options);
    if (emptyStringReadsAsNull && v == '') return null;
    return v;
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) {
    observedOptions.add(Map<String, String>.from(options));
    _check();
    if (failWriteKey == key) {
      throw PlatformException(
        code: 'StorageError',
        message: 'Simulated write fail',
      );
    }
    if (_isSynced(options)) {
      if (syncedWriteError case final err?) throw err;
      syncedData[key] = value;
      return Future.value();
    }
    return super.write(key: key, value: value, options: options);
  }

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) {
    observedOptions.add(Map<String, String>.from(options));
    _check();
    if (_isSynced(options)) {
      if (syncedReadError case final err?) throw err;
      return Future.value(syncedData.containsKey(key));
    }
    return super.containsKey(key: key, options: options);
  }

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) async {
    observedOptions.add(Map<String, String>.from(options));
    _check();
    if (readAllGate case final gate?) await gate.future;
    if (_isSynced(options)) {
      if (syncedReadError case final err?) throw err;
      return Map.from(syncedData);
    }
    return super.readAll(options: options);
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) {
    observedOptions.add(Map<String, String>.from(options));
    _check();
    if (_isSynced(options)) {
      syncedData.remove(key);
      return Future.value();
    }
    return super.delete(key: key, options: options);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _ConfigurableKeystorePlatform sysKeystore;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('local_vault_test');
    sysKeystore = _ConfigurableKeystorePlatform();
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    SecureProp.resetRateLimits();
    await LocalVault.resetForTest();
    LocalVault.systemPlatformOverride = sysKeystore;
    FlutterSecureStoragePlatform.instance = sysKeystore;
  });

  tearDown(() async {
    await SqliteDb.close();
    await LocalVault.resetForTest();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('fresh install without system keystore probes freshNoKeystore and enters ephemeral', () async {
    final res = await LocalVault.probe(dir.path);
    expect(res, LocalVaultProbe.freshNoKeystore);
    expect(LocalVault.mode, LocalVaultMode.ephemeral);
    expect(LocalVault.isEphemeral, isTrue);
    expect(LocalVault.status.value.keystoreState, SystemKeystoreState.unavailable);
    // Probe uses SecureStore.platformStorageOptions (e.g. accountName on Darwin).
    expect(sysKeystore.observedOptions.last, SecureStore.platformStorageOptions);

    // Ephemeral SecureStore works in memory without touching disk.
    await SecureStore.storage.write(key: 'temp_secret', value: 'hello');
    expect(await SecureStore.storage.read(key: 'temp_secret'), 'hello');
    expect(File('${dir.path}/${LocalVault.encFileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${LocalVault.passphraseKeyFileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${LocalVault.keyfileName}').existsSync(), isFalse);
  });

  test('locked keystore is distinguished from unavailable across platforms', () async {
    sysKeystore.locked = true;
    final res = await LocalVault.probe(dir.path);
    expect(res, LocalVaultProbe.freshNoKeystore);
    expect(LocalVault.status.value.keystoreState, SystemKeystoreState.locked);
    expect(
      LocalVault.isKeystoreLockedError(
        PlatformException(code: 'KeyringLocked', message: 'locked'),
      ),
      isTrue,
    );
    expect(
      LocalVault.isKeystoreLockedError(
        PlatformException(code: 'SecError', message: 'errSecInteractionNotAllowed (-25308)'),
      ),
      isTrue,
    );
    expect(
      LocalVault.isKeystoreLockedError(
        PlatformException(code: 'UserNotAuthenticatedException', message: 'locked'),
      ),
      isTrue,
    );
  });

  test('existing store.db without local vault and unavailable keystore refuses downgrade', () async {
    final dbFile = File('${dir.path}/${SqliteDb.fileName}');
    dbFile.writeAsBytesSync(List.filled(4096, 0x42));

    final res = await LocalVault.probe(dir.path);
    expect(res, LocalVaultProbe.existingDbKeystoreUnavailable);
    expect(LocalVault.mode, LocalVaultMode.system);
    expect(LocalVault.isEphemeral, isFalse);
    expect(dbFile.readAsBytesSync().length, 4096);
  });

  test('Mode 1A: ephemeral -> passphrase, persist DB, lock, wrong pwd, unlock, rotate pwd, 0600 tightening', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);

    final memDb = SqliteDb.openEphemeral();
    expect(SqliteDb.isEphemeral, isTrue);
    memDb.execute('CREATE TABLE items (id TEXT PRIMARY KEY, title TEXT NOT NULL);');
    memDb.execute("INSERT INTO items (id, title) VALUES ('1', 'prod-hk');");
    memDb.execute('CREATE TABLE cleared (id TEXT PRIMARY KEY);');
    memDb.execute('PRAGMA user_version = 7;');
    final kv = SqliteStore('setting');
    kv.set('theme', 'dark');
    await SecureStore.storage.write(key: 'custom_token', value: 'tok-123');

    await expectLater(
      SqliteDb.persistEphemeralToDisk(dir.path),
      throwsStateError,
    );

    await expectLater(LocalVault.enablePassphrase('short'), throwsArgumentError);
    await expectLater(LocalVault.enablePassphrase('🔑🔑🔑🔑'), throwsArgumentError);

    await LocalVault.enablePassphrase('serverbox-passphrase-1');
    expect(LocalVault.mode, LocalVaultMode.passphrase);
    expect(LocalVault.isLocked, isFalse);

    await expectLater(
      LocalVault.enablePassphrase('bypass-passphrase-9'),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.invalidState,
        ),
      ),
    );

    await expectLater(
      SqliteDb.persistEphemeralToDisk(dir.path),
      throwsStateError,
    );
    expect(SqliteDb.isEphemeral, isTrue);
    expect(File('${dir.path}/${SqliteDb.fileName}').existsSync(), isFalse);

    final gate = Completer<void>();
    final first = SqliteDb.persistEphemeralToDisk(
      dir.path,
      prepareSchema: (db) async {
        await gate.future;
        db.execute('CREATE TABLE IF NOT EXISTS items (id TEXT PRIMARY KEY, title TEXT NOT NULL);');
        db.execute('CREATE TABLE IF NOT EXISTS cleared (id TEXT PRIMARY KEY);');
        db.execute("INSERT INTO cleared (id) VALUES ('stale-seed');");
      },
    );
    await expectLater(
      SqliteDb.persistEphemeralToDisk(dir.path),
      throwsStateError,
    );
    gate.complete();
    await first;

    expect(SqliteDb.isEphemeral, isFalse);
    expect(SqliteDb.isOpen, isTrue);
    expect(File('${dir.path}/${SqliteDb.fileName}').existsSync(), isTrue);

    if (LocalVault.supportsPosixChmod) {
      final idMode = File('${dir.path}/${LocalVault.passphraseKeyFileName}').statSync().mode & 0xFFF;
      final encMode = File('${dir.path}/${LocalVault.encFileName}').statSync().mode & 0xFFF;
      expect(idMode, 0x180);
      expect(encMode, 0x180);
    }

    expect(kv.get<String>('theme'), 'dark');
    expect(
      SqliteDb.instance.select('SELECT title FROM items WHERE id = ?;', ['1']).first['title'],
      'prod-hk',
    );
    expect(SqliteDb.instance.select('SELECT * FROM cleared;'), isEmpty);
    expect(SqliteDb.instance.select('PRAGMA user_version;').first.values.first, 7);
    expect(await SecureStore.storage.read(key: 'custom_token'), 'tok-123');
    final dekBefore = await SecureStoreProps.hivePwd.read(limited: false);
    expect(dekBefore, isNotNull);

    await LocalVault.lock();
    expect(LocalVault.isLocked, isTrue);
    await expectLater(
      SecureStore.storage.read(key: 'custom_token'),
      throwsA(
        isA<LocalVaultException>().having((e) => e.kind, 'kind', LocalVaultErrorKind.vaultLocked),
      ),
    );

    await expectLater(
      LocalVault.unlockWithPassphrase('wrong-passphrase'),
      throwsA(isA<WrongPasswordException>()),
    );
    expect(LocalVault.isLocked, isTrue);

    await LocalVault.unlockWithPassphrase('serverbox-passphrase-1');
    expect(LocalVault.isLocked, isFalse);
    expect(await SecureStore.storage.read(key: 'custom_token'), 'tok-123');

    await expectLater(
      LocalVault.changePassphrase(
        currentPassphrase: 'wrong-old',
        newPassphrase: 'new-passphrase-2',
      ),
      throwsA(isA<WrongPasswordException>()),
    );
    await LocalVault.changePassphrase(
      currentPassphrase: 'serverbox-passphrase-1',
      newPassphrase: 'new-passphrase-2',
    );

    await SqliteDb.close();
    final passFile = File('${dir.path}/${LocalVault.passphraseKeyFileName}');
    if (LocalVault.supportsPosixChmod) {
      Process.runSync('chmod', ['0644', passFile.path]);
    }
    final callsBeforeProbe = sysKeystore.readCalls;
    final reprobe = await LocalVault.probe(dir.path);
    expect(reprobe, LocalVaultProbe.needsPassphraseUnlock);
    expect(sysKeystore.readCalls, callsBeforeProbe);
    expect(LocalVault.isLocked, isTrue);
    if (LocalVault.supportsPosixChmod) {
      expect(LocalVault.status.value.keyfilePermissionsTightened, isTrue);
      expect(passFile.statSync().mode & 0xFFF, 0x180);
    }

    await expectLater(
      LocalVault.unlockWithPassphrase('serverbox-passphrase-1'),
      throwsA(isA<WrongPasswordException>()),
    );
    await LocalVault.unlockWithPassphrase('new-passphrase-2');
    expect(await SecureStoreProps.hivePwd.read(limited: false), dekBefore);
    await SqliteDb.open(dir.path);
    expect(kv.get<String>('theme'), 'dark');
  });

  test('Mode 1B: keyfile auto-unlock, tightens perms, upgrades 1B<->1A, migrates to system with empty values & rollback', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    SqliteDb.openEphemeral();

    await LocalVault.enableKeyfile();
    expect(LocalVault.mode, LocalVaultMode.keyfile);
    expect(File('${dir.path}/${LocalVault.keyfileName}').existsSync(), isTrue);
    await SqliteDb.persistEphemeralToDisk(dir.path);
    await SecureStore.storage.write(key: 'api_key', value: 'secret-value');
    await SecureStore.storage.write(key: 'empty_val', value: '');
    final dek = await SecureStoreProps.hivePwd.read(limited: false);
    expect(dek, isNotNull);

    await SqliteDb.close();
    final keyFile = File('${dir.path}/${LocalVault.keyfileName}');
    if (LocalVault.supportsPosixChmod) {
      Process.runSync('chmod', ['0644', keyFile.path]);
    }

    sysKeystore.available = true;
    final callsBeforeProbe = sysKeystore.readCalls;
    final reprobe = await LocalVault.probe(dir.path);
    expect(reprobe, LocalVaultProbe.readyKeyfile);
    expect(sysKeystore.readCalls, callsBeforeProbe);
    expect(LocalVault.status.value.keystoreState, SystemKeystoreState.unknown);
    if (LocalVault.supportsPosixChmod) {
      expect(LocalVault.status.value.keyfilePermissionsTightened, isTrue);
      expect(keyFile.statSync().mode & 0xFFF, 0x180);
    }

    expect(await LocalVault.recheckKeystore(), isTrue);
    expect(LocalVault.isKeystoreAvailable, isTrue);

    await LocalVault.enablePassphrase('upgraded-passphrase');
    expect(LocalVault.mode, LocalVaultMode.passphrase);
    expect(keyFile.existsSync(), isFalse);
    expect(File('${dir.path}/${LocalVault.passphraseKeyFileName}').existsSync(), isTrue);
    expect(await SecureStoreProps.hivePwd.read(limited: false), dek);

    // Downgrade 1A -> 1B requires verifying the current passphrase.
    await expectLater(
      LocalVault.enableKeyfile(),
      throwsA(isA<WrongPasswordException>()),
    );
    await expectLater(
      LocalVault.enableKeyfile(currentPassphrase: 'wrong-pass'),
      throwsA(isA<WrongPasswordException>()),
    );
    await LocalVault.enableKeyfile(currentPassphrase: 'upgraded-passphrase');
    expect(LocalVault.mode, LocalVaultMode.keyfile);
    expect(File('${dir.path}/${LocalVault.passphraseKeyFileName}').existsSync(), isFalse);
    expect(keyFile.existsSync(), isTrue);
    expect(await SecureStoreProps.hivePwd.read(limited: false), dek);

    sysKeystore.failWriteKey = 'api_key';
    await expectLater(
      LocalVault.migrateToSystem(),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.migrationFailed,
        ),
      ),
    );
    expect(LocalVault.mode, LocalVaultMode.keyfile);
    expect(keyFile.existsSync(), isTrue);
    expect(sysKeystore.data, isEmpty);

    sysKeystore.failWriteKey = null;
    await LocalVault.migrateToSystem();
    expect(LocalVault.mode, LocalVaultMode.system);
    expect(keyFile.existsSync(), isFalse);
    expect(File('${dir.path}/${LocalVault.encFileName}').existsSync(), isFalse);
    expect(sysKeystore.data['api_key'], 'secret-value');
    expect(sysKeystore.data['hivePwd'], dek);

    await SqliteDb.open(dir.path);
    expect(SqliteDb.isOpen, isTrue);
  });

  test('Apple synced keys (bakPwd, syncIdentity, lkcAccountKey, lkcTeamTrust) survive system <-> 1A round-trip, write/read works, and SecureStore.reset preserves synced keys', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    sysKeystore.available = true;
    sysKeystore.data[SecureStoreProps.hivePwd.key] = 'A' * 43 + '=';
    sysKeystore.data[SecureStoreProps.bakPwd.key] = 'stale-device-local-pwd';
    sysKeystore.syncedData[SecureStoreProps.bakPwd.key] = 'icloud-backup-pwd';
    sysKeystore.syncedData['syncIdentity.r1'] = 'id-secret-1';
    sysKeystore.syncedData['lkcAccountKey.u1'] = 'acct-key-1';
    sysKeystore.syncedData['lkcTeamTrust.t1'] = 'trust-anchor-1';

    expect(await LocalVault.probe(dir.path), LocalVaultProbe.useSystem);
    await LocalVault.enablePassphrase('proactive-passphrase-1');

    expect(LocalVault.mode, LocalVaultMode.passphrase);
    expect(await SecureStoreProps.bakPwd.read(limited: false), 'icloud-backup-pwd');
    expect(await SecureStoreProps.bakPwd.inSyncedStore(), isFalse);
    expect(await SecureStore.synced.read(key: 'syncIdentity.r1'), 'id-secret-1');
    expect(await SecureStore.synced.read(key: 'lkcAccountKey.u1'), 'acct-key-1');
    expect(await SecureStore.synced.read(key: 'lkcTeamTrust.t1'), 'trust-anchor-1');

    // Device-local keys removed from system keystore, but synced iCloud copies stay untouched.
    expect(sysKeystore.data.containsKey(SecureStoreProps.hivePwd.key), isFalse);
    expect(sysKeystore.data.containsKey(SecureStoreProps.bakPwd.key), isFalse);
    expect(sysKeystore.syncedData[SecureStoreProps.bakPwd.key], 'icloud-backup-pwd');

    // Writing bakPwd while LocalVault is active must NOT self-delete via SecureProp._legacy!
    await SecureStoreProps.bakPwd.write('rotated-bak-pwd', limited: false);
    expect(await SecureStoreProps.bakPwd.read(limited: false), 'rotated-bak-pwd');

    // Device-local SecureStore.reset() must preserve synced keys.
    await SecureStore.storage.write(key: 'temp_local_only', value: 'gone');
    await SecureStore.reset();
    expect(await SecureStore.storage.read(key: 'temp_local_only'), isNull);
    expect(await SecureStoreProps.bakPwd.read(limited: false), 'rotated-bak-pwd');
    expect(await SecureStore.synced.read(key: 'lkcAccountKey.u1'), 'acct-key-1');
    // Re-seed hivePwd before migrating back.
    await SecureStoreProps.hivePwd.write('A' * 43 + '=', limited: false);

    // Leaving Mode 1A to system requires current passphrase.
    await expectLater(
      LocalVault.migrateToSystem(),
      throwsA(isA<WrongPasswordException>()),
    );
    await LocalVault.migrateToSystem(currentPassphrase: 'proactive-passphrase-1');
    expect(LocalVault.mode, LocalVaultMode.system);

    // Synced entries restored to synced namespace; device-local restored to local namespace.
    expect(sysKeystore.data[SecureStoreProps.hivePwd.key], 'A' * 43 + '=');
    expect(sysKeystore.syncedData[SecureStoreProps.bakPwd.key], 'rotated-bak-pwd');
    expect(sysKeystore.syncedData['lkcAccountKey.u1'], 'acct-key-1');
    expect(sysKeystore.syncedData['lkcTeamTrust.t1'], 'trust-anchor-1');
    expect(sysKeystore.data.containsKey(SecureStoreProps.bakPwd.key), isFalse);
  });

  test('resetSystemKeystore rejects active system mode and clears broken OS keystore without touching active local vault.enc', () async {
    sysKeystore.available = true;
    sysKeystore.data[SecureStoreProps.hivePwd.key] = 'A' * 43 + '=';
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.useSystem);
    await expectLater(
      LocalVault.resetSystemKeystore(),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.invalidState,
        ),
      ),
    );
    expect(sysKeystore.data[SecureStoreProps.hivePwd.key], 'A' * 43 + '=');

    await LocalVault.resetForTest();
    LocalVault.systemPlatformOverride = sysKeystore;
    FlutterSecureStoragePlatform.instance = sysKeystore;
    sysKeystore.available = false;
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    await LocalVault.enableKeyfile();
    await SecureStore.storage.write(key: 'local_secret', value: 'intact');

    // Simulate OS keystore becoming usable after reset.
    sysKeystore.available = true;
    sysKeystore.data['corrupt_old'] = 'junk';
    expect(await LocalVault.resetSystemKeystore(), isTrue);
    expect(sysKeystore.data, isEmpty);
    expect(await SecureStore.storage.read(key: 'local_secret'), 'intact');
    expect(LocalVault.isKeystoreAvailable, isTrue);
  });

  test('Apple synced read/write transient errors abort migration instead of dropping or shadowing bakPwd', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    sysKeystore.available = true;
    sysKeystore.data[SecureStoreProps.hivePwd.key] = 'A' * 43 + '=';
    sysKeystore.syncedData[SecureStoreProps.bakPwd.key] = 'icloud-pwd';

    expect(await LocalVault.probe(dir.path), LocalVaultProbe.useSystem);

    // 1) Transient error reading synced namespace aborts system -> 1A.
    sysKeystore.syncedReadError = PlatformException(
      code: 'KeychainError',
      message: 'temporary IPC timeout',
    );
    await expectLater(
      LocalVault.enablePassphrase('transient-test-pass'),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.migrationFailed,
        ),
      ),
    );
    expect(LocalVault.mode, LocalVaultMode.system);
    expect(File('${dir.path}/${LocalVault.encFileName}').existsSync(), isFalse);

    // 2) Clean system -> 1A succeeds, then transient synced write+read error
    // during migrateToSystem must NOT fall back to device-local storage.
    sysKeystore.syncedReadError = null;
    await LocalVault.enablePassphrase('transient-test-pass');
    await SecureStoreProps.bakPwd.write('new-bak-pwd', limited: false);

    sysKeystore.syncedWriteError = PlatformException(
      code: 'KeychainError',
      message: 'iCloud sync unavailable transiently',
    );
    sysKeystore.syncedReadError = PlatformException(
      code: 'KeychainError',
      message: 'iCloud sync unavailable transiently',
    );
    await expectLater(
      LocalVault.migrateToSystem(currentPassphrase: 'transient-test-pass'),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.migrationFailed,
        ),
      ),
    );
    expect(LocalVault.mode, LocalVaultMode.passphrase);
    expect(sysKeystore.data.containsKey(SecureStoreProps.bakPwd.key), isFalse);
    expect(await SecureStoreProps.bakPwd.read(limited: false), 'new-bak-pwd');

    // 3) Missing entitlement (-34018) cleanly falls back to device-local.
    sysKeystore.syncedWriteError = PlatformException(
      code: '-34018',
      message: 'errSecMissingEntitlement',
    );
    sysKeystore.syncedReadError = PlatformException(
      code: '-34018',
      message: 'errSecMissingEntitlement',
    );
    await LocalVault.migrateToSystem(currentPassphrase: 'transient-test-pass');
    expect(LocalVault.mode, LocalVaultMode.system);
    expect(sysKeystore.data[SecureStoreProps.bakPwd.key], 'new-bak-pwd');
  });

  test('concurrent SecureProp.write during Apple system -> 1A barrier does not self-delete via legacy cleanup', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    sysKeystore.available = true;
    sysKeystore.data[SecureStoreProps.hivePwd.key] = 'A' * 43 + '=';
    sysKeystore.syncedData[SecureStoreProps.bakPwd.key] = 'old-bak-pwd';

    expect(await LocalVault.probe(dir.path), LocalVaultProbe.useSystem);

    final gate = Completer<void>();
    sysKeystore.readAllGate = gate;

    final migrateFut = LocalVault.enablePassphrase('barrier-race-pass');
    // Let migration enter the barrier (readAll suspended on gate).
    await Future<void>.delayed(Duration.zero);
    final writeFut = SecureStoreProps.bakPwd.write(
      'concurrent-bak-pwd',
      limited: false,
    );
    await Future<void>.delayed(Duration.zero);
    gate.complete();

    await Future.wait([migrateFut, writeFut]);
    expect(LocalVault.mode, LocalVaultMode.passphrase);
    expect(
      await SecureStoreProps.bakPwd.read(limited: false),
      'concurrent-bak-pwd',
    );
  });

  test('orphaned vault.enc after interrupted migrateToSystem auto-recovers when system holds hivePwd', () async {
    sysKeystore.available = true;
    sysKeystore.data[SecureStoreProps.hivePwd.key] = 'A' * 43 + '=';
    File('${dir.path}/${LocalVault.encFileName}').writeAsStringSync('orphan');
    File('${dir.path}/${SqliteDb.fileName}').writeAsBytesSync(List.filled(4096, 1));

    final res = await LocalVault.probe(dir.path);
    expect(res, LocalVaultProbe.useSystem);
    expect(File('${dir.path}/${LocalVault.encFileName}').existsSync(), isFalse);
  });

  test('symlinks at vault or database paths are rejected', () async {
    if (!LocalVault.supportsPosixChmod) return;
    final decoy = File('${dir.path}/decoy.txt')..writeAsStringSync('decoy');
    Link('${dir.path}/${LocalVault.keyfileName}').createSync(decoy.path);

    await expectLater(
      LocalVault.probe(dir.path),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.permissionFailed,
        ),
      ),
    );
  });

  test('interrupted 1B -> 1A leaves both files: 1A wins and cleans up stale keyfile on unlock', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    await LocalVault.enableKeyfile();
    final keyBackup = File('${dir.path}/${LocalVault.keyfileName}').readAsBytesSync();
    await LocalVault.enablePassphrase('crash-recovery-pass');

    File('${dir.path}/${LocalVault.keyfileName}').writeAsBytesSync(keyBackup);

    final reprobe = await LocalVault.probe(dir.path);
    expect(reprobe, LocalVaultProbe.needsPassphraseUnlock);
    await LocalVault.unlockWithPassphrase('crash-recovery-pass');
    expect(File('${dir.path}/${LocalVault.keyfileName}').existsSync(), isFalse);
  });

  test('archiveAndReset requires closed DB, archives sidecars including -journal, and resets cleanly', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    SqliteDb.openEphemeral();
    await LocalVault.enablePassphrase('forget-me-passphrase');
    await SqliteDb.persistEphemeralToDisk(dir.path);

    await expectLater(LocalVault.archiveAndReset(dir.path), throwsStateError);

    await SqliteDb.close();
    File('${dir.path}/${SqliteDb.fileName}-journal').writeAsStringSync('j');

    final aside = await LocalVault.archiveAndReset(dir.path);
    expect(File(aside).existsSync(), isTrue);
    expect(File('${dir.path}/${SqliteDb.fileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${SqliteDb.fileName}-journal').existsSync(), isFalse);
    expect(File('${dir.path}/${LocalVault.encFileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${LocalVault.passphraseKeyFileName}').existsSync(), isFalse);
    expect(LocalVault.mode, LocalVaultMode.ephemeral);
  });

  test('isKeystoreUnavailableError detects Linux, Android, Apple, and Windows keystore errors', () {
    expect(
      LocalVault.isKeystoreUnavailableError(
        PlatformException(
          code: 'Libsecret error',
          message:
              'secret_service_get_sync: The name org.freedesktop.secrets was not provided by any .service files',
        ),
      ),
      isTrue,
    );
    expect(
      LocalVault.isKeystoreUnavailableError(
        PlatformException(code: 'Exception', message: 'javax.crypto.AEADBadTagException'),
      ),
      isTrue,
    );
    expect(
      LocalVault.isKeystoreUnavailableError(
        PlatformException(code: 'SecError', message: 'OSStatus -34018 errSecMissingEntitlement'),
      ),
      isTrue,
    );
    expect(
      LocalVault.isKeystoreUnavailableError(
        PlatformException(code: 'WinError', message: 'CryptUnprotectData failed'),
      ),
      isTrue,
    );
    expect(
      LocalVault.isKeystoreUnavailableError(StateError('unrelated')),
      isFalse,
    );
  });

  test('SqliteDb.open rejects ephemeral vault before openEphemeral is called', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    expect(LocalVault.isEphemeral, isTrue);
    await expectLater(SqliteDb.open(dir.path), throwsStateError);
  });

  test('SqliteDb.close cleans up ephemeral handle even when promotion fails', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    SqliteDb.openEphemeral();
    await LocalVault.enableKeyfile();
    final gate = Completer<void>();
    final failing = SqliteDb.persistEphemeralToDisk(
      dir.path,
      prepareSchema: (_) async {
        await gate.future;
        throw StateError('simulated schema failure');
      },
    );
    final closeFuture = SqliteDb.close();
    gate.complete();
    await expectLater(failing, throwsStateError);
    await closeFuture;
    expect(SqliteDb.isOpen, isFalse);
    expect(SqliteDb.isEphemeral, isFalse);
  });

  test('system -> passphrase migration rejects missing hivePwd when store.db exists', () async {
    sysKeystore.available = true;
    File('${dir.path}/${SqliteDb.fileName}').writeAsBytesSync(List.filled(4096, 1));
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.useSystem);

    await expectLater(
      LocalVault.enablePassphrase('missing-dek-passphrase'),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.migrationFailed,
        ),
      ),
    );
    expect(LocalVault.mode, LocalVaultMode.system);
    expect(File('${dir.path}/${LocalVault.passphraseKeyFileName}').existsSync(), isFalse);
  });

  test('cross-directory switch rejects system -> local migration to different dir and normalizes trailing slash', () async {
    sysKeystore.available = true;
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.useSystem);
    final otherDir = Directory.systemTemp.createTempSync('local_vault_other2_');
    addTearDown(() {
      if (otherDir.existsSync()) otherDir.deleteSync(recursive: true);
    });

    await expectLater(
      LocalVault.enablePassphrase('different-dir-pass', dir: otherDir.path),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.invalidState,
        ),
      ),
    );
    await LocalVault.enablePassphrase('same-dir-normalized', dir: '${dir.path}/.');
    expect(LocalVault.mode, LocalVaultMode.passphrase);
  });

  test('symlink traversal /active/link/.. pointing elsewhere is rejected on upgrade', () async {
    if (!LocalVault.supportsPosixChmod) return;
    final otherDir = Directory.systemTemp.createTempSync('local_vault_sym_other_');
    final otherChild = Directory('${otherDir.path}/child')..createSync();
    addTearDown(() {
      if (otherDir.existsSync()) otherDir.deleteSync(recursive: true);
    });
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    await LocalVault.enableKeyfile();

    Link('${dir.path}/escape_link').createSync(otherChild.path);
    await expectLater(
      LocalVault.enablePassphrase(
        'symlink-escape-pass',
        dir: '${dir.path}/escape_link/..',
      ),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.invalidState,
        ),
      ),
    );
    expect(LocalVault.mode, LocalVaultMode.keyfile);
    expect(File('${otherDir.path}/${LocalVault.passphraseKeyFileName}').existsSync(), isFalse);
  });

  test('persistEphemeralToDisk rejects omitted source columns and preserves destination column defaults', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    final memDb = SqliteDb.openEphemeral();
    memDb.execute('CREATE TABLE items (id TEXT PRIMARY KEY, note TEXT);');
    memDb.execute("INSERT INTO items (id, note) VALUES ('1', 'important');");
    await LocalVault.enableKeyfile();

    await expectLater(
      SqliteDb.persistEphemeralToDisk(
        dir.path,
        prepareSchema: (db) async {
          db.execute('CREATE TABLE items (id TEXT PRIMARY KEY);');
        },
      ),
      throwsStateError,
    );
    expect(SqliteDb.isEphemeral, isTrue);

    await SqliteDb.persistEphemeralToDisk(
      dir.path,
      prepareSchema: (db) async {
        db.execute(
          "CREATE TABLE items (id TEXT PRIMARY KEY, note TEXT, label TEXT DEFAULT 'new');",
        );
      },
    );
    final row = SqliteDb.instance.select('SELECT id, note, label FROM items;').single;
    expect(row['id'], '1');
    expect(row['note'], 'important');
    expect(row['label'], 'new');
  });

  test('archiveAndReset rejects while SqliteDb promotion is in flight', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    SqliteDb.openEphemeral();
    await LocalVault.enableKeyfile();
    final gate = Completer<void>();
    final promoting = SqliteDb.persistEphemeralToDisk(
      dir.path,
      prepareSchema: (_) => gate.future,
    );
    expect(SqliteDb.isOpening, isTrue);
    await expectLater(LocalVault.archiveAndReset(dir.path), throwsStateError);
    gate.complete();
    await promoting;
  });

  test('cross-directory switch is rejected for an active local vault', () async {
    final otherDir = Directory.systemTemp.createTempSync('local_vault_other_');
    addTearDown(() {
      if (otherDir.existsSync()) otherDir.deleteSync(recursive: true);
    });
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    await LocalVault.enableKeyfile();
    await expectLater(
      LocalVault.enablePassphrase('cross-dir-passphrase', dir: otherDir.path),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.invalidState,
        ),
      ),
    );
    expect(LocalVault.mode, LocalVaultMode.keyfile);
    expect(LocalVault.status.value.vaultDir, dir.resolveSymbolicLinksSync());
  });

  test('failed probe on another directory preserves previously active vault directory', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    await LocalVault.enableKeyfile();
    await SecureStore.storage.write(key: 'kept', value: 'yes');

    final brokenDir = Directory.systemTemp.createTempSync('local_vault_broken_');
    addTearDown(() {
      if (brokenDir.existsSync()) brokenDir.deleteSync(recursive: true);
    });
    File('${brokenDir.path}/${LocalVault.keyfileName}').writeAsStringSync('not-a-valid-age-key');

    await expectLater(
      LocalVault.probe(brokenDir.path),
      throwsA(
        isA<LocalVaultException>().having(
          (e) => e.kind,
          'kind',
          LocalVaultErrorKind.corruptedVault,
        ),
      ),
    );
    await SecureStore.storage.write(key: 'after_fail', value: 'ok');
    expect(File('${brokenDir.path}/${LocalVault.encFileName}').existsSync(), isFalse);
    expect(await SecureStore.storage.read(key: 'after_fail'), 'ok');
  });

  test('queued local storage write during migrateToSystem forwards to system keystore', () async {
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.freshNoKeystore);
    await LocalVault.enableKeyfile();
    await SecureStore.storage.write(key: 'existing', value: 'v1');

    sysKeystore.available = true;
    final migFuture = LocalVault.migrateToSystem();
    final queuedWrite = SecureStore.storage.write(key: 'concurrent', value: 'v2');
    await Future.wait([migFuture, queuedWrite]);

    expect(LocalVault.mode, LocalVaultMode.system);
    expect(sysKeystore.data['existing'], 'v1');
    expect(sysKeystore.data['concurrent'], 'v2');
    expect(File('${dir.path}/${LocalVault.encFileName}').existsSync(), isFalse);
  });

  test('concurrent write during system -> passphrase migration is preserved in vault.enc', () async {
    sysKeystore.available = true;
    sysKeystore.data['seed'] = 'from-keystore';
    expect(await LocalVault.probe(dir.path), LocalVaultProbe.useSystem);

    final migFuture = LocalVault.enablePassphrase('system-to-1a-pass');
    await Future<void>.delayed(Duration.zero);
    final concurrentWrite = SecureStore.storage.write(key: 'in_flight', value: 'kept');
    await Future.wait([migFuture, concurrentWrite]);

    expect(LocalVault.mode, LocalVaultMode.passphrase);
    expect(await SecureStore.storage.read(key: 'seed'), 'from-keystore');
    expect(await SecureStore.storage.read(key: 'in_flight'), 'kept');
  });
}
