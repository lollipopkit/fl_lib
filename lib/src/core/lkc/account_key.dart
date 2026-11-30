import 'package:fl_lib/src/core/store/secure.dart';

/// The account key kept on this device: in the synced keychain, per
/// account, with a device-local marker hiding a copy other devices still
/// read. Every reader and writer of it goes through here.
abstract final class LkcAccountKeyStore {
  static SecureProp _prop(String uid) =>
      SecureProp('lkcAccountKey.$uid', storage: SecureStore.synced, legacy: SecureStore.storage);

  /// Device-local: [_prop] cleared here while the copy in iCloud Keychain
  /// stays for the person's other devices; not read here until written again.
  static SecureProp _hidden(String uid) => SecureProp('lkcAccountKeyHidden.$uid');

  static Future<String?> read(String uid) async {
    if (await _hidden(uid).read(limited: false) != null) return null;
    return _prop(uid).read(limited: false);
  }

  static Future<void> write(String uid, String text) async {
    await _prop(uid).write(text, limited: false);
    await _hidden(uid).write(null, limited: false);
  }

  /// The account key kept here goes; one other devices read stays.
  /// Hidden here only while a copy stays there (or may: it could not be
  /// read), so one another device writes later is read.
  static Future<void> clearHere(String uid) async {
    if (await _prop(uid).removeHere()) {
      await _hidden(uid).write('1', limited: false);
    }
  }
}
