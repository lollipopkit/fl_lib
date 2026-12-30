import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ConfigurableLinuxKeyringPlatform extends TestFlutterSecureStoragePlatform {
  _ConfigurableLinuxKeyringPlatform() : super({});

  bool available = false;
  bool locked = false;
  int readCalls = 0;
  String? failWriteKey;
  bool emptyStringReadsAsNull = true;

  void _check() {
    if (locked) {
      throw PlatformException(
        code: 'KeyringLocked',
        message: 'Default keyring collection is locked',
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

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    readCalls++;
    _check();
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
    _check();
    if (failWriteKey == key) {
      throw PlatformException(code: 'StorageError', message: 'Simulated write fail');
    }
    return super.write(key: key, value: value, options: options);
  }

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) {
    _check();
    return super.readAll(options: options);
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) {
    _check();
    return super.delete(key: key, options: options);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _ConfigurableLinuxKeyringPlatform sysKeyring;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('linux_vault_test');
    sysKeyring = _ConfigurableLinuxKeyringPlatform();
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    SecureProp.resetRateLimits();
    await LinuxVault.resetForTest();
    LinuxVault.linuxOverride = true;
    LinuxVault.systemPlatformOverride = sysKeyring;
    FlutterSecureStoragePlatform.instance = sysKeyring;
  });

  tearDown(() async {
    await SqliteDb.close();
    await LinuxVault.resetForTest();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('fresh install without keyring probes freshNoKeyring and enters ephemeral', () async {
    final res = await LinuxVault.probe(dir.path);
    expect(res, LinuxVaultProbe.freshNoKeyring);
    expect(LinuxVault.mode, LinuxVaultMode.ephemeral);
    expect(LinuxVault.isEphemeral, isTrue);
    expect(LinuxVault.status.value.keyringState, LinuxKeyringState.unavailable);

    // Ephemeral SecureStore works in memory without touching disk.
    await SecureStore.storage.write(key: 'temp_secret', value: 'hello');
    expect(await SecureStore.storage.read(key: 'temp_secret'), 'hello');
    expect(File('${dir.path}/${LinuxVault.encFileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${LinuxVault.passphraseKeyFileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${LinuxVault.keyfileName}').existsSync(), isFalse);
  });

  test('KeyringLocked is distinguished from missing org.freedesktop.secrets', () async {
    sysKeyring.locked = true;
    final res = await LinuxVault.probe(dir.path);
    expect(res, LinuxVaultProbe.freshNoKeyring);
    expect(LinuxVault.status.value.keyringState, LinuxKeyringState.locked);
    expect(
      LinuxVault.isKeyringLockedError(
        PlatformException(code: 'KeyringLocked', message: 'locked'),
      ),
      isTrue,
    );
  });

  test('existing store.db without local vault and missing keyring refuses downgrade', () async {
    final dbFile = File('${dir.path}/${SqliteDb.fileName}');
    dbFile.writeAsBytesSync(List.filled(4096, 0x42));

    final res = await LinuxVault.probe(dir.path);
    expect(res, LinuxVaultProbe.existingDbKeyringUnavailable);
    expect(LinuxVault.mode, LinuxVaultMode.keyring);
    expect(LinuxVault.isEphemeral, isFalse);
    expect(dbFile.readAsBytesSync().length, 4096);
  });

  test('Mode 1A: ephemeral -> passphrase, persist DB, lock, wrong pwd, unlock, rotate pwd, 0600 tightening', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);

    // Open ephemeral DB and write settings + custom table row + emptied table.
    final memDb = SqliteDb.openEphemeral();
    expect(SqliteDb.isEphemeral, isTrue);
    memDb.execute('CREATE TABLE items (id TEXT PRIMARY KEY, title TEXT NOT NULL);');
    memDb.execute("INSERT INTO items (id, title) VALUES ('1', 'prod-hk');");
    memDb.execute('CREATE TABLE cleared (id TEXT PRIMARY KEY);');
    memDb.execute('PRAGMA user_version = 7;');
    final kv = SqliteStore('setting');
    kv.set('theme', 'dark');
    await SecureStore.storage.write(key: 'custom_token', value: 'tok-123');

    // Cannot promote while vault is still ephemeral.
    await expectLater(
      SqliteDb.persistEphemeralToDisk(dir.path),
      throwsStateError,
    );

    // Reject short passphrase (including multi-byte emojis < 8 runes).
    await expectLater(LinuxVault.enablePassphrase('short'), throwsArgumentError);
    await expectLater(LinuxVault.enablePassphrase('🔑🔑🔑🔑'), throwsArgumentError);

    // Enable 1A passphrase and promote ephemeral DB to encrypted store.db.
    await LinuxVault.enablePassphrase('serverbox-passphrase-1');
    expect(LinuxVault.mode, LinuxVaultMode.passphrase);
    expect(LinuxVault.isLocked, isFalse);

    // Cannot bypass changePassphrase by calling enablePassphrase again.
    await expectLater(
      LinuxVault.enablePassphrase('bypass-passphrase-9'),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.invalidState,
        ),
      ),
    );

    // Missing populated table rejects promotion and leaves ephemeral DB open.
    await expectLater(
      SqliteDb.persistEphemeralToDisk(dir.path),
      throwsStateError,
    );
    expect(SqliteDb.isEphemeral, isTrue);
    expect(File('${dir.path}/${SqliteDb.fileName}').existsSync(), isFalse);

    // Overlapping promotions are rejected cleanly.
    final gate = Completer<void>();
    final first = SqliteDb.persistEphemeralToDisk(
      dir.path,
      prepareSchema: (db) async {
        await gate.future;
        db.execute('CREATE TABLE IF NOT EXISTS items (id TEXT PRIMARY KEY, title TEXT NOT NULL);');
        db.execute('CREATE TABLE IF NOT EXISTS cleared (id TEXT PRIMARY KEY);');
        // Seed a row that must NOT survive because ephemeral `cleared` is empty.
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

    // Verify 0600 permissions on POSIX.
    if (Platform.isLinux || Platform.isMacOS) {
      final idMode = File('${dir.path}/${LinuxVault.passphraseKeyFileName}').statSync().mode & 0xFFF;
      final encMode = File('${dir.path}/${LinuxVault.encFileName}').statSync().mode & 0xFFF;
      expect(idMode, 0x180);
      expect(encMode, 0x180);
    }

    // Verify promoted data survives and cleared table did not resurrect seeds.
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

    // Lock clears secrets and blocks reads.
    await LinuxVault.lock();
    expect(LinuxVault.isLocked, isTrue);
    await expectLater(
      SecureStore.storage.read(key: 'custom_token'),
      throwsA(
        isA<LinuxVaultException>().having((e) => e.kind, 'kind', LinuxVaultErrorKind.vaultLocked),
      ),
    );

    // Wrong passphrase fails with WrongPasswordException.
    await expectLater(
      LinuxVault.unlockWithPassphrase('wrong-passphrase'),
      throwsA(isA<WrongPasswordException>()),
    );
    expect(LinuxVault.isLocked, isTrue);

    // Correct passphrase unlocks and restores all entries.
    await LinuxVault.unlockWithPassphrase('serverbox-passphrase-1');
    expect(LinuxVault.isLocked, isFalse);
    expect(await SecureStore.storage.read(key: 'custom_token'), 'tok-123');

    // Rotate passphrase (old must verify; DEK & store.db untouched).
    await expectLater(
      LinuxVault.changePassphrase(
        currentPassphrase: 'wrong-old',
        newPassphrase: 'new-passphrase-2',
      ),
      throwsA(isA<WrongPasswordException>()),
    );
    await LinuxVault.changePassphrase(
      currentPassphrase: 'serverbox-passphrase-1',
      newPassphrase: 'new-passphrase-2',
    );

    // Widen Mode 1A vault.id.age to 0644 and simulate cold relaunch.
    await SqliteDb.close();
    final passFile = File('${dir.path}/${LinuxVault.passphraseKeyFileName}');
    if (Platform.isLinux || Platform.isMacOS) {
      Process.runSync('chmod', ['0644', passFile.path]);
    }
    final callsBeforeProbe = sysKeyring.readCalls;
    final reprobe = await LinuxVault.probe(dir.path);
    expect(reprobe, LinuxVaultProbe.needsPassphraseUnlock);
    // Booting local Mode 1A must NOT poke system keyring (no OS unlock popup).
    expect(sysKeyring.readCalls, callsBeforeProbe);
    expect(LinuxVault.isLocked, isTrue);
    if (Platform.isLinux || Platform.isMacOS) {
      expect(LinuxVault.status.value.keyfilePermissionsTightened, isTrue);
      expect(passFile.statSync().mode & 0xFFF, 0x180);
    }

    await expectLater(
      LinuxVault.unlockWithPassphrase('serverbox-passphrase-1'),
      throwsA(isA<WrongPasswordException>()),
    );
    await LinuxVault.unlockWithPassphrase('new-passphrase-2');
    expect(await SecureStoreProps.hivePwd.read(limited: false), dekBefore);
    await SqliteDb.open(dir.path);
    expect(kv.get<String>('theme'), 'dark');
  });

  test('Mode 1B: keyfile auto-unlock without keyring popup, tightens perms, upgrades 1B<->1A, migrates to keyring with empty values & rollback', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    SqliteDb.openEphemeral();

    await LinuxVault.enableKeyfile();
    expect(LinuxVault.mode, LinuxVaultMode.keyfile);
    expect(File('${dir.path}/${LinuxVault.keyfileName}').existsSync(), isTrue);
    await SqliteDb.persistEphemeralToDisk(dir.path);
    await SecureStore.storage.write(key: 'api_key', value: 'secret-value');
    await SecureStore.storage.write(key: 'empty_val', value: '');
    final dek = await SecureStoreProps.hivePwd.read(limited: false);
    expect(dek, isNotNull);

    // Widen permissions artificially and simulate restart.
    await SqliteDb.close();
    final keyFile = File('${dir.path}/${LinuxVault.keyfileName}');
    if (Platform.isLinux || Platform.isMacOS) {
      Process.runSync('chmod', ['0644', keyFile.path]);
    }

    sysKeyring.available = true;
    final callsBeforeProbe = sysKeyring.readCalls;
    final reprobe = await LinuxVault.probe(dir.path);
    expect(reprobe, LinuxVaultProbe.readyKeyfile);
    // Booting 1B does not touch system keyring until explicitly rechecked.
    expect(sysKeyring.readCalls, callsBeforeProbe);
    expect(LinuxVault.status.value.keyringState, LinuxKeyringState.unknown);
    if (Platform.isLinux || Platform.isMacOS) {
      expect(LinuxVault.status.value.keyfilePermissionsTightened, isTrue);
      expect(keyFile.statSync().mode & 0xFFF, 0x180);
    }

    // Explicit recheck detects newly available system keyring.
    expect(await LinuxVault.recheckKeyring(), isTrue);
    expect(LinuxVault.isKeyringAvailable, isTrue);

    // Upgrade 1B -> 1A removes vault.key and keeps exact DEK.
    await LinuxVault.enablePassphrase('upgraded-passphrase');
    expect(LinuxVault.mode, LinuxVaultMode.passphrase);
    expect(keyFile.existsSync(), isFalse);
    expect(File('${dir.path}/${LinuxVault.passphraseKeyFileName}').existsSync(), isTrue);
    expect(await SecureStoreProps.hivePwd.read(limited: false), dek);

    // Downgrade 1A -> 1B removes vault.id.age and keeps exact DEK.
    await LinuxVault.enableKeyfile();
    expect(LinuxVault.mode, LinuxVaultMode.keyfile);
    expect(File('${dir.path}/${LinuxVault.passphraseKeyFileName}').existsSync(), isFalse);
    expect(keyFile.existsSync(), isTrue);
    expect(await SecureStoreProps.hivePwd.read(limited: false), dek);

    // Simulate mid-migration write failure: rolls back written keyring keys and keeps local vault intact.
    sysKeyring.failWriteKey = 'api_key';
    await expectLater(
      LinuxVault.migrateToKeyring(),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.migrationFailed,
        ),
      ),
    );
    expect(LinuxVault.mode, LinuxVaultMode.keyfile);
    expect(keyFile.existsSync(), isTrue);
    expect(sysKeyring.data, isEmpty);

    // Clear simulated failure: migration succeeds even with an empty-string entry.
    sysKeyring.failWriteKey = null;
    await LinuxVault.migrateToKeyring();
    expect(LinuxVault.mode, LinuxVaultMode.keyring);
    expect(keyFile.existsSync(), isFalse);
    expect(File('${dir.path}/${LinuxVault.encFileName}').existsSync(), isFalse);
    expect(sysKeyring.data['api_key'], 'secret-value');
    expect(sysKeyring.data['hivePwd'], dek);

    // Database still opens with migrated keyring DEK.
    await SqliteDb.open(dir.path);
    expect(SqliteDb.isOpen, isTrue);
  });

  test('orphaned vault.enc after interrupted migrateToKeyring auto-recovers when keyring holds hivePwd', () async {
    sysKeyring.available = true;
    sysKeyring.data[SecureStoreProps.hivePwd.key] = 'A' * 43 + '=';
    File('${dir.path}/${LinuxVault.encFileName}').writeAsStringSync('orphan');
    File('${dir.path}/${SqliteDb.fileName}').writeAsBytesSync(List.filled(4096, 1));

    final res = await LinuxVault.probe(dir.path);
    expect(res, LinuxVaultProbe.useKeyring);
    expect(File('${dir.path}/${LinuxVault.encFileName}').existsSync(), isFalse);
  });

  test('symlinks at vault or database paths are rejected', () async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    final decoy = File('${dir.path}/decoy.txt')..writeAsStringSync('decoy');
    Link('${dir.path}/${LinuxVault.keyfileName}').createSync(decoy.path);

    await expectLater(
      LinuxVault.probe(dir.path),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.permissionFailed,
        ),
      ),
    );
  });

  test('interrupted 1B -> 1A leaves both files: 1A wins and cleans up stale keyfile on unlock', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    await LinuxVault.enableKeyfile();
    final keyBackup = File('${dir.path}/${LinuxVault.keyfileName}').readAsBytesSync();
    await LinuxVault.enablePassphrase('crash-recovery-pass');

    // Simulate crash that left vault.key behind next to vault.id.age.
    File('${dir.path}/${LinuxVault.keyfileName}').writeAsBytesSync(keyBackup);

    final reprobe = await LinuxVault.probe(dir.path);
    expect(reprobe, LinuxVaultProbe.needsPassphraseUnlock);
    await LinuxVault.unlockWithPassphrase('crash-recovery-pass');
    expect(File('${dir.path}/${LinuxVault.keyfileName}').existsSync(), isFalse);
  });

  test('archiveAndReset requires closed DB, archives sidecars including -journal, and resets cleanly', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    SqliteDb.openEphemeral();
    await LinuxVault.enablePassphrase('forget-me-passphrase');
    await SqliteDb.persistEphemeralToDisk(dir.path);

    // Refuses while SqliteDb is open.
    await expectLater(LinuxVault.archiveAndReset(dir.path), throwsStateError);

    await SqliteDb.close();
    File('${dir.path}/${SqliteDb.fileName}-journal').writeAsStringSync('j');

    final aside = await LinuxVault.archiveAndReset(dir.path);
    expect(File(aside).existsSync(), isTrue);
    expect(File('${dir.path}/${SqliteDb.fileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${SqliteDb.fileName}-journal').existsSync(), isFalse);
    expect(File('${dir.path}/${LinuxVault.encFileName}').existsSync(), isFalse);
    expect(File('${dir.path}/${LinuxVault.passphraseKeyFileName}').existsSync(), isFalse);
    expect(LinuxVault.mode, LinuxVaultMode.ephemeral);
  });

  test('isKeyringUnavailableError detects libsecret and D-Bus Secret Service errors', () {
    expect(
      LinuxVault.isKeyringUnavailableError(
        PlatformException(
          code: 'Libsecret error',
          message:
              'secret_service_get_sync: The name org.freedesktop.secrets was not provided by any .service files',
        ),
      ),
      isTrue,
    );
    expect(
      LinuxVault.isKeyringUnavailableError(
        PlatformException(code: 'other', message: 'Cannot autolaunch D-Bus without X11'),
      ),
      isTrue,
    );
    expect(
      LinuxVault.isKeyringUnavailableError(StateError('unrelated')),
      isFalse,
    );
  });

  test('SqliteDb.open rejects ephemeral vault before openEphemeral is called', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    expect(LinuxVault.isEphemeral, isTrue);
    await expectLater(SqliteDb.open(dir.path), throwsStateError);
  });

  test('SqliteDb.close cleans up ephemeral handle even when promotion fails', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    SqliteDb.openEphemeral();
    await LinuxVault.enableKeyfile();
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

  test('keyring -> passphrase migration rejects missing hivePwd when store.db exists', () async {
    sysKeyring.available = true;
    File('${dir.path}/${SqliteDb.fileName}').writeAsBytesSync(List.filled(4096, 1));
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.useKeyring);

    await expectLater(
      LinuxVault.enablePassphrase('missing-dek-passphrase'),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.migrationFailed,
        ),
      ),
    );
    expect(LinuxVault.mode, LinuxVaultMode.keyring);
    expect(File('${dir.path}/${LinuxVault.passphraseKeyFileName}').existsSync(), isFalse);
  });

  test('cross-directory switch rejects keyring -> local migration to different dir and normalizes trailing slash', () async {
    sysKeyring.available = true;
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.useKeyring);
    final otherDir = Directory.systemTemp.createTempSync('linux_vault_other2_');
    addTearDown(() {
      if (otherDir.existsSync()) otherDir.deleteSync(recursive: true);
    });

    await expectLater(
      LinuxVault.enablePassphrase('different-dir-pass', dir: otherDir.path),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.invalidState,
        ),
      ),
    );
    // Same directory with trailing slash / dot segment succeeds.
    await LinuxVault.enablePassphrase('same-dir-normalized', dir: '${dir.path}/.');
    expect(LinuxVault.mode, LinuxVaultMode.passphrase);
  });

  test('symlink traversal /active/link/.. pointing elsewhere is rejected on upgrade', () async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    final otherDir = Directory.systemTemp.createTempSync('linux_vault_sym_other_');
    final otherChild = Directory('${otherDir.path}/child')..createSync();
    addTearDown(() {
      if (otherDir.existsSync()) otherDir.deleteSync(recursive: true);
    });
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    await LinuxVault.enableKeyfile();

    Link('${dir.path}/escape_link').createSync(otherChild.path);
    await expectLater(
      LinuxVault.enablePassphrase(
        'symlink-escape-pass',
        dir: '${dir.path}/escape_link/..',
      ),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.invalidState,
        ),
      ),
    );
    expect(LinuxVault.mode, LinuxVaultMode.keyfile);
    expect(File('${otherDir.path}/${LinuxVault.passphraseKeyFileName}').existsSync(), isFalse);
  });

  test('persistEphemeralToDisk rejects omitted source columns and preserves destination column defaults', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    final memDb = SqliteDb.openEphemeral();
    memDb.execute('CREATE TABLE items (id TEXT PRIMARY KEY, note TEXT);');
    memDb.execute("INSERT INTO items (id, note) VALUES ('1', 'important');");
    await LinuxVault.enableKeyfile();

    // Destination missing ordinary source column `note` must fail and retain ephemeral DB.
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

    // Destination adding a new defaulted column preserves the DEFAULT value.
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
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    SqliteDb.openEphemeral();
    await LinuxVault.enableKeyfile();
    final gate = Completer<void>();
    final promoting = SqliteDb.persistEphemeralToDisk(
      dir.path,
      prepareSchema: (_) => gate.future,
    );
    expect(SqliteDb.isOpening, isTrue);
    await expectLater(LinuxVault.archiveAndReset(dir.path), throwsStateError);
    gate.complete();
    await promoting;
  });

  test('cross-directory switch is rejected for an active local vault', () async {
    final otherDir = Directory.systemTemp.createTempSync('linux_vault_other_');
    addTearDown(() {
      if (otherDir.existsSync()) otherDir.deleteSync(recursive: true);
    });
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    await LinuxVault.enableKeyfile();
    await expectLater(
      LinuxVault.enablePassphrase('cross-dir-passphrase', dir: otherDir.path),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.invalidState,
        ),
      ),
    );
    expect(LinuxVault.mode, LinuxVaultMode.keyfile);
    expect(LinuxVault.status.value.vaultDir, dir.resolveSymbolicLinksSync());
  });

  test('failed probe on another directory preserves previously active vault directory', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    await LinuxVault.enableKeyfile();
    await SecureStore.storage.write(key: 'kept', value: 'yes');

    final brokenDir = Directory.systemTemp.createTempSync('linux_vault_broken_');
    addTearDown(() {
      if (brokenDir.existsSync()) brokenDir.deleteSync(recursive: true);
    });
    File('${brokenDir.path}/${LinuxVault.keyfileName}').writeAsStringSync('not-a-valid-age-key');

    await expectLater(
      LinuxVault.probe(brokenDir.path),
      throwsA(
        isA<LinuxVaultException>().having(
          (e) => e.kind,
          'kind',
          LinuxVaultErrorKind.corruptedVault,
        ),
      ),
    );
    // Subsequent local writes still target the original directory, not brokenDir.
    await SecureStore.storage.write(key: 'after_fail', value: 'ok');
    expect(File('${brokenDir.path}/${LinuxVault.encFileName}').existsSync(), isFalse);
    expect(await SecureStore.storage.read(key: 'after_fail'), 'ok');
  });

  test('queued local storage write during migrateToKeyring forwards to system keyring', () async {
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.freshNoKeyring);
    await LinuxVault.enableKeyfile();
    await SecureStore.storage.write(key: 'existing', value: 'v1');

    sysKeyring.available = true;
    final migFuture = LinuxVault.migrateToKeyring();
    // Queue a write on the still-installed local platform while migration runs.
    final queuedWrite = SecureStore.storage.write(key: 'concurrent', value: 'v2');
    await Future.wait([migFuture, queuedWrite]);

    expect(LinuxVault.mode, LinuxVaultMode.keyring);
    expect(sysKeyring.data['existing'], 'v1');
    expect(sysKeyring.data['concurrent'], 'v2');
    expect(File('${dir.path}/${LinuxVault.encFileName}').existsSync(), isFalse);
  });

  test('concurrent write during keyring -> passphrase migration is preserved in vault.enc', () async {
    sysKeyring.available = true;
    sysKeyring.data['seed'] = 'from-keyring';
    expect(await LinuxVault.probe(dir.path), LinuxVaultProbe.useKeyring);

    final migFuture = LinuxVault.enablePassphrase('keyring-to-1a-pass');
    // Runs after `_installLocalPlatform()` inside the first async turn.
    await Future<void>.delayed(Duration.zero);
    final concurrentWrite = SecureStore.storage.write(key: 'in_flight', value: 'kept');
    await Future.wait([migFuture, concurrentWrite]);

    expect(LinuxVault.mode, LinuxVaultMode.passphrase);
    expect(await SecureStore.storage.read(key: 'seed'), 'from-keyring');
    expect(await SecureStore.storage.read(key: 'in_flight'), 'kept');
  });
}
