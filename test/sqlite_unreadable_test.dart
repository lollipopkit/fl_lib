import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

/// A vault whose every read throws, as Android's does once its key pair no
/// longer unwraps the stored key (ServerBox #1784).
class _FailingVault extends TestFlutterSecureStoragePlatform {
  _FailingVault() : super({});

  final deleteAllOptions = <Map<String, String>>[];

  @override
  Future<String?> read({required String key, required Map<String, String> options}) =>
      throw PlatformException(code: 'Exception encountered', message: 'Failed to unwrap key');

  @override
  Future<void> deleteAll({required Map<String, String> options}) {
    deleteAllOptions.add(options);
    return super.deleteAll(options: options);
  }
}

class _DroppingWriteVault extends TestFlutterSecureStoragePlatform {
  _DroppingWriteVault() : super({});

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    // Simulate a platform keystore that silently drops the write.
  }
}

/// `SqliteDb.open` on a file its key does not open (ServerBox #1780).
///
/// The SQLite under test has no cipher, so the "wrong key" is a file that is
/// not a database at all: SQLite answers both with `SQLITE_NOTADB`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late File db;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('sqlite_unreadable');
    db = File('${dir.path}/${SqliteDb.fileName}');
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    FlutterSecureStorage.setMockInitialValues({});
    SecureProp.resetRateLimits();
  });

  tearDown(() async {
    await SqliteDb.close();
    for (final key in const ['hive_key', 'flutter.hive_key']) {
      await PrefStore.shared.remove(key, updateLastUpdateTsOnRemove: false);
    }
    dir.deleteSync(recursive: true);
  });

  void writeGarbage() => db.writeAsBytesSync(List.filled(4096, 0x5a));

  Future<StoreUnreadableException> openFails() async {
    try {
      await SqliteDb.open(dir.path);
    } on StoreUnreadableException catch (e) {
      return e;
    }
    fail('open succeeded');
  }

  test('a file with no key in the vault is keyLost, and no key is made', () async {
    writeGarbage();
    final e = await openFails();
    expect(e.reason, StoreUnreadableReason.keyLost);
    expect(e.path, db.path);
    expect(e.cause, isNull);
    expect(SqliteDb.isOpen, isFalse);
    expect(await SecureStoreProps.hivePwd.read(), isNull);
  });

  test('an empty file with no key opens as a first launch', () async {
    db.writeAsBytesSync([]);
    await SqliteDb.open(dir.path);
    expect(SqliteDb.isOpen, isTrue);
    expect(await SecureStoreProps.hivePwd.read(), isNotNull);
  });

  test('a file the stored key does not open is keyRejected', () async {
    await SecureStoreProps.hivePwd.write('A' * 43 + '=');
    writeGarbage();
    expect((await openFails()).reason, StoreUnreadableReason.keyRejected);
  });

  test('the exception describes the file', () async {
    await SecureStoreProps.hivePwd.write('A' * 43 + '=');
    writeGarbage();
    final e = await openFails();
    expect(e.file, contains('db=4096B@'));
    expect(e.file, contains('page1=opaque'));
    expect('$e', contains(e.file));
  });

  test('describe tells a zeroed file and a plaintext one apart', () {
    db.writeAsBytesSync(List.filled(8192, 0));
    expect(StoreUnreadableException.describe(db.path), contains('page1=zero'));
    db.writeAsBytesSync([...'SQLite format 3\x00'.codeUnits, ...List.filled(100, 1)]);
    File('${db.path}-wal').writeAsBytesSync([1, 2]);
    final s = StoreUnreadableException.describe(db.path);
    expect(s, contains('page1=plain'));
    expect(s, contains('-wal=2B@'));
    expect(s, contains('-shm=none'));
  });

  test('a first launch opens', () async {
    await SqliteDb.open(dir.path);
    expect(SqliteDb.isOpen, isTrue);
  });

  test('setAside keeps the file and its sidecars, and open starts empty', () async {
    await SecureStoreProps.hivePwd.write('A' * 43 + '=');
    writeGarbage();
    final e = await openFails();
    // After the failed open, which drops an invalid `-wal` as it closes.
    File('${db.path}-wal').writeAsStringSync('wal');

    final aside = SqliteDb.setAside(e.path);
    expect(db.existsSync(), isFalse);
    expect(File(aside).lengthSync(), 4096);
    expect(File('$aside-wal').readAsStringSync(), 'wal');

    await SqliteDb.open(dir.path);
    expect(SqliteDb.isOpen, isTrue);
  });

  test('setAside refuses an open database', () async {
    await SqliteDb.open(dir.path);
    expect(() => SqliteDb.setAside(db.path), throwsStateError);
  });

  test('a file whose key the vault cannot read is vaultFailed, and no key is made', () async {
    writeGarbage();
    final vault = _FailingVault();
    FlutterSecureStoragePlatform.instance = vault;
    final e = await openFails();
    expect(e.reason, StoreUnreadableReason.vaultFailed);
    expect(e.path, db.path);
    expect(e.cause, isA<PlatformException>());
    expect(SqliteDb.isOpen, isFalse);
    expect(db.readAsBytesSync(), List.filled(4096, 0x5a));
    expect(vault.data, isEmpty);
  });

  test('a first launch with a vault that throws rethrows the vault\'s error', () async {
    FlutterSecureStoragePlatform.instance = _FailingVault();
    await expectLater(SqliteDb.open(dir.path), throwsA(isA<PlatformException>()));
  });

  test('SecureStore.reset lets the Android plugin reset', () async {
    final vault = _FailingVault();
    FlutterSecureStoragePlatform.instance = vault;
    await SecureStore.reset();
    expect(vault.deleteAllOptions.single['resetOnError'], 'true');
  });

  test('a first read that finds the file busy is tried again, and opens', () async {
    await SqliteDb.open(dir.path);
    await SqliteDb.close();

    // Another connection holding the file, as a scanner holds it on Windows
    // for a moment (ServerBox #1860).
    final holder = sqlite3.open(db.path)
      ..execute('PRAGMA locking_mode = EXCLUSIVE;')
      ..execute('BEGIN EXCLUSIVE;');
    final released = Future<void>.delayed(const Duration(milliseconds: 300), holder.close);

    await SqliteDb.open(dir.path);
    await released;
    expect(SqliteDb.isOpen, isTrue);
    expect(db.existsSync(), isTrue);
  });

  test('a file still busy after the retries is the caller\'s error, and kept', () async {
    await SqliteDb.open(dir.path);
    await SqliteDb.close();
    final holder = sqlite3.open(db.path)
      ..execute('PRAGMA locking_mode = EXCLUSIVE;')
      ..execute('BEGIN EXCLUSIVE;');
    addTearDown(holder.close);

    await expectLater(SqliteDb.open(dir.path), throwsA(isA<SqliteException>()));
    expect(SqliteDb.isOpen, isFalse);
    expect(db.existsSync(), isTrue);
  });

  group('the key an older build kept in preferences', () {
    const key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

    Future<void> legacy(String name) async {
      await PrefStore.shared.set(name, key);
    }

    Future<void> seedExistingDb(String legacyPrefName) async {
      await SecureStoreProps.hivePwd.write(key);
      final opened = await SqliteDb.open(dir.path);
      opened.execute(
        "INSERT INTO kv (store, key, value, updated_at) VALUES ('setting', 'sentinel', '\"ok\"', 1);",
      );
      await SqliteDb.close();
      FlutterSecureStorage.setMockInitialValues({});
      await legacy(legacyPrefName);
    }

    String? readSentinel(Database opened) {
      final rows = opened.select(
        "SELECT value FROM kv WHERE store = 'setting' AND key = 'sentinel';",
      );
      return rows.isEmpty ? null : rows.single['value'] as String?;
    }

    for (final name in ['hive_key', 'flutter.hive_key']) {
      test('moves to the vault and leaves preferences ($name)', () async {
        await seedExistingDb(name);
        final migrated = await SqliteDb.open(dir.path);
        expect(readSentinel(migrated), '"ok"');
        expect(await SecureStoreProps.hivePwd.read(), key);
        expect(PrefStore.shared.get<String>(name), isNull);

        await SqliteDb.close();
        final reopened = await SqliteDb.open(dir.path);
        expect(readSentinel(reopened), '"ok"');
      });
    }

    test('is removed when the vault already holds the key and open succeeds', () async {
      await seedExistingDb('hive_key');
      await SecureStoreProps.hivePwd.write(key);
      final opened = await SqliteDb.open(dir.path);
      expect(readSentinel(opened), '"ok"');
      expect(PrefStore.shared.get<String>('hive_key'), isNull);
    });

    test('is kept when the vault key does not open the database', () async {
      await legacy('hive_key');
      await SecureStoreProps.hivePwd.write('B' * 43 + '=');
      writeGarbage();
      expect((await openFails()).reason, StoreUnreadableReason.keyRejected);
      expect(PrefStore.shared.get<String>('hive_key'), key);
    });

    test('is kept when vault write fails to persist during migration', () async {
      await seedExistingDb('hive_key');
      FlutterSecureStoragePlatform.instance = _DroppingWriteVault();
      final e = await openFails();
      expect(e.reason, StoreUnreadableReason.vaultFailed);
      expect(PrefStore.shared.get<String>('hive_key'), key);
    });

    test('skips an empty hive_key and migrates flutter.hive_key', () async {
      await seedExistingDb('flutter.hive_key');
      await PrefStore.shared.set('hive_key', '');
      final opened = await SqliteDb.open(dir.path);
      expect(readSentinel(opened), '"ok"');
      expect(await SecureStoreProps.hivePwd.read(), key);
      expect(PrefStore.shared.get<String>('hive_key'), isNull);
      expect(PrefStore.shared.get<String>('flutter.hive_key'), isNull);
    });
  });
}
