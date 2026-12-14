import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// [SecureStoreProps.migrateLegacyPrefs]: secrets older builds kept in
/// preferences.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    // One instance for the run: the mock's reset does not reach it.
    for (final key in const [
      'gist_dropped',
      'github_token',
      'gist_id',
      'gist_sync',
      'webdav_pwd',
    ]) {
      await PrefStore.shared.remove(key, updateLastUpdateTsOnRemove: false);
    }
    FlutterSecureStorage.setMockInitialValues({});
    SecureProp.resetRateLimits();
  });

  test('a WebDAV password moves to the vault and leaves preferences', () async {
    await PrefStore.shared.set('webdav_pwd', 'secret');
    await SecureStoreProps.migrateLegacyPrefs();
    expect(await SecureStoreProps.webdavPwd.read(), 'secret');
    expect(PrefStore.shared.get<String>('webdav_pwd'), isNull);
  });

  test("what the retired Gist sync kept is removed, the vault's token too", () async {
    await PrefStore.shared.set('github_token', 'plain');
    await PrefStore.shared.set('gist_id', 'g1');
    await PrefStore.shared.set('gist_sync', true);
    await const SecureProp('githubToken').write('vaulted');

    await SecureStoreProps.migrateLegacyPrefs();

    expect(PrefStore.shared.get<String>('github_token'), isNull);
    expect(PrefStore.shared.get<String>('gist_id'), isNull);
    expect(PrefStore.shared.get<bool>('gist_sync'), isNull);
    expect(
      PrefStore.shared.keys(),
      isNot(containsAll(['github_token', 'gist_id', 'gist_sync'])),
    );
    expect(PrefStore.shared.get<bool>('gist_dropped'), isTrue);
    expect(await const SecureProp('githubToken').read(), isNull);

    // An untimestamped legacy backup cannot resurrect retired Gist keys.
    final changed = await Mergeable.mergeStore(
      backupData: const <String, Object?>{
        'github_token': 'plain',
        'gist_id': 'g1',
        'gist_sync': true,
      },
      store: PrefStore.shared,
      force: false,
    );
    expect(changed, isFalse);
    expect(PrefStore.shared.get<String>('github_token'), isNull);
    expect(PrefStore.shared.get<String>('gist_id'), isNull);
    expect(PrefStore.shared.get<bool>('gist_sync'), isNull);
  });
}
