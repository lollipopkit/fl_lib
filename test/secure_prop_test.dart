import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late _Vault synced;
  late _Vault local;
  late SecureProp prop;

  setUp(() {
    SecureProp.resetRateLimits();
    SecureProp.legacyApart = true;
    synced = _Vault();
    local = _Vault();
    prop = SecureProp('pwd', storage: synced, legacy: local);
  });

  tearDown(() => SecureProp.legacyApart = null);

  test('a device-only value is read, not copied to the synced store', () async {
    local.values['pwd'] = 'old';
    expect(await prop.read(), 'old');
    expect(synced.values, isEmpty, reason: 'another device may have a newer one on its way');
  });

  test('the synced value wins', () async {
    synced.values['pwd'] = 'new';
    local.values['pwd'] = 'old';
    expect(await prop.read(), 'new');
  });

  test('a write moves it, and clearing does not bring the old one back', () async {
    local.values['pwd'] = 'old';
    await prop.write('new');
    expect(synced.values, {'pwd': 'new'});
    expect(local.values, isEmpty);

    await prop.write(null);
    expect(await prop.read(), isNull);
  });

  test('a value the synced store refuses, with none there, is kept on this device', () async {
    synced.failWrites = true;
    await prop.write('new');
    expect(local.values, {'pwd': 'new'});
    expect(await prop.read(), 'new');
  });

  test('a refused write over a synced value changes nothing, and says so', () async {
    synced.values['pwd'] = 'old';
    synced.failWrites = true;
    await expectLater(prop.write('new'), throwsStateError);
    expect(synced.values, {'pwd': 'old'}, reason: 'removed there is removed on every device');
    expect(local.values, isEmpty);
    expect(await prop.read(), 'old');
  });

  test('in the synced store only when it is there', () async {
    expect(await prop.inSyncedStore(), isFalse);
    local.values['pwd'] = 'old';
    expect(await prop.inSyncedStore(), isFalse, reason: 'this device only');
    await prop.write('new');
    expect(await prop.inSyncedStore(), isTrue);
    SecureProp.legacyApart = false;
    expect(await prop.inSyncedStore(), isFalse, reason: 'one store underneath');
  });

  test('in the device-only store only when only there', () async {
    expect(await prop.inLegacyOnly(), isFalse);
    local.values['pwd'] = 'old';
    expect(await prop.inLegacyOnly(), isTrue);
    await prop.write('new');
    expect(await prop.inLegacyOnly(), isFalse);
    SecureProp.legacyApart = false;
    local.values['pwd'] = 'x';
    expect(await prop.inLegacyOnly(), isFalse, reason: 'one store underneath');
  });

  test('a synced store that cannot be read falls back to this device', () async {
    synced.failWrites = synced.failReads = true;
    await prop.write('new');
    expect(await prop.read(), 'new');
  });

  test('a device-only copy that cannot be removed does not fail the write', () async {
    local.values['pwd'] = 'old';
    local.failDeletes = true;
    await prop.write('new');
    expect(await prop.read(), 'new');
  });

  test('removed here: the synced copy other devices read stays', () async {
    synced.values['pwd'] = 'shared';
    local.values['pwd'] = 'mine';
    expect(await prop.removeHere(), isTrue);
    expect(synced.values, {'pwd': 'shared'});
    expect(local.values, isEmpty);
    expect(await prop.removeHere(), isTrue);

    synced.values.clear();
    local.values['pwd'] = 'mine';
    expect(await prop.removeHere(), isFalse, reason: 'none stays');
    expect(local.values, isEmpty);

    // Unknown there: kept hidden, as if it stayed.
    synced.failReads = true;
    expect(await prop.removeHere(), isTrue);
    synced.failReads = false;

    SecureProp.legacyApart = false;
    synced.values['pwd'] = 'one store';
    expect(await prop.removeHere(), isFalse);
    expect(synced.values, isEmpty, reason: 'on this device only');
  });

  test('removed here with no device-only store: iCloud Keychain keeps it', () async {
    const prop = SecureProp('trust', storage: SecureStore.synced);
    FlutterSecureStorage.setMockInitialValues({'trust': 'shared'});
    expect(await prop.removeHere(), isTrue);
    expect(await prop.read(limited: false), 'shared');
  });

  test('a strict one says the synced store failing rather than answering or writing on this device', () async {
    prop = SecureProp('pwd', storage: synced, legacy: local, strict: true);
    local.values['pwd'] = 'mine';
    synced
      ..failReads = true
      ..failWrites = true;
    await expectLater(prop.read(), throwsStateError);
    await expectLater(prop.write('made'), throwsStateError);
    expect(local.values, {'pwd': 'mine'}, reason: 'what iCloud Keychain holds is not known');

    // A build never entitled to it: this device's store is the one.
    synced.error = PlatformException(code: 'Unexpected security result code', details: -34018);
    expect(await prop.read(), 'mine');
    await prop.write('made');
    expect(local.values, {'pwd': 'made'});
  });

  test('one store underneath: a write is not deleted after it', () async {
    SecureProp.legacyApart = false;
    final same = _Vault();
    prop = SecureProp('pwd', storage: same, legacy: same);
    await prop.write('new');
    expect(await prop.read(), 'new');
  });
}

final class _Vault implements FlutterSecureStorage {
  final values = <String, String>{};
  var failReads = false;
  var failWrites = false;
  var failDeletes = false;

  /// What a failing read or write throws.
  Object error = StateError('keychain');

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failReads) throw error;
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failWrites) throw error;
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failDeletes) throw StateError('keychain');
    values.remove(key);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

