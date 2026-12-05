import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:fl_lib/src/core/logger.dart';
import 'package:fl_lib/src/core/store/secure.dart';
import 'package:fl_lib/src/rust/api/team.dart';

/// Outcome of [LkcAccountKeyStore.putIfNotOlder].
enum LkcAccountKeyPutStatus { written, stale, cancelled }

/// The account key kept on this device: in the synced keychain, per
/// account, with a device-local marker hiding a copy other devices still
/// read. Every reader and writer of it goes through here, each change one
/// at a time per account.
abstract final class LkcAccountKeyStore {
  static SecureProp _prop(String uid) =>
      SecureProp('lkcAccountKey.$uid', storage: SecureStore.synced, legacy: SecureStore.storage);

  /// Device-local: [_prop] cleared here while the copy in iCloud Keychain
  /// stays for the person's other devices; not read here until written again.
  static SecureProp _hidden(String uid) => SecureProp('lkcAccountKeyHidden.$uid');

  static final _changes = <String, Future<void>>{};

  /// Per account: how many key creations are under way here, and how many
  /// creation start/end events have occurred.
  static final _creating = <String, int>{};
  static final _creationEvents = <String, int>{};

  /// [make], which may make [uid]'s key file: a passphrase record is kept
  /// while it runs ([creationsSince]).
  static Future<T> creating<T>(String uid, Future<T> Function() make) async {
    _creationEvents[uid] = (_creationEvents[uid] ?? 0) + 1;
    _creating[uid] = (_creating[uid] ?? 0) + 1;
    try {
      return await make();
    } finally {
      final left = _creating[uid]! - 1;
      if (left == 0) {
        _creating.remove(uid);
      } else {
        _creating[uid] = left;
      }
      // Also advance on completion so a creation already in flight at `mark`
      // that finishes before `creationsSince` is still detected.
      _creationEvents[uid] = (_creationEvents[uid] ?? 0) + 1;
    }
  }

  /// A mark of [uid]'s creations so far, for [creationsSince].
  static int creationsMark(String uid) => _creationEvents[uid] ?? 0;

  /// Whether a creation of [uid]'s key file is under way, or started or
  /// finished after [mark]: a file found missing before may be there now.
  static bool creationsSince(String uid, int mark) => _creating.containsKey(uid) || creationsMark(uid) != mark;

  static Future<T> _serial<T>(String uid, Future<T> Function() f) {
    final run = (_changes[uid] ?? Future.value()).then((_) => f());
    _changes[uid] = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// Fail-closed hidden marker written when the synced keychain copy cannot be
  /// read during [clearHere]. Stays hidden until explicitly unlocked and
  /// rewritten on this device (via [put], [putIfNotOlder], or [keep]).
  static const _hiddenUnknown = '1';

  static String _fingerprint(String text) => 'sha256:${sha256.convert(utf8.encode(text))}';

  /// The key of [uid] kept here; null when there is none or it cannot be
  /// read, which a key read from the file then replaces.
  static Future<LkcAccountKey?> held(String uid) => _serial(uid, () => _heldUnlocked(uid));

  static Future<LkcAccountKey?> _storedUnlocked(String uid) async {
    final text = await _prop(uid).read(limited: false);
    if (text == null || text.isEmpty) return null;
    try {
      final key = LkcAccountKey.fromText(text: text);
      return key.userId() == uid ? key : null;
    } catch (e) {
      Loggers.app.warning('Ignoring unreadable cached account key', e);
      return null;
    }
  }

  static Future<({LkcAccountKey? stored, LkcAccountKey? visible})> _readStateUnlocked(String uid) async {
    final hidden = await _hidden(uid).read(limited: false);
    final text = await _prop(uid).read(limited: false);
    if (text == null || text.isEmpty) return (stored: null, visible: null);
    final LkcAccountKey key;
    try {
      key = LkcAccountKey.fromText(text: text);
    } catch (e) {
      Loggers.app.warning('Ignoring unreadable cached account key', e);
      return (stored: null, visible: null);
    }
    if (key.userId() != uid) return (stored: null, visible: null);
    final isHidden = hidden == _hiddenUnknown || (hidden != null && hidden == _fingerprint(text));
    if (isHidden) return (stored: key, visible: null);
    if (hidden != null) {
      await _hidden(uid).write(null, limited: false);
    }
    return (stored: key, visible: key);
  }

  static Future<LkcAccountKey?> _heldUnlocked(String uid) async {
    final hidden = await _hidden(uid).read(limited: false);
    if (hidden == _hiddenUnknown) return null;
    final text = await _prop(uid).read(limited: false);
    if (text == null || text.isEmpty) return null;
    if (hidden != null && hidden == _fingerprint(text)) return null;
    final LkcAccountKey key;
    try {
      key = LkcAccountKey.fromText(text: text);
    } catch (e) {
      Loggers.app.warning('Ignoring unreadable cached account key', e);
      return null;
    }
    if (key.userId() != uid) return null;
    if (hidden != null) {
      await _hidden(uid).write(null, limited: false);
    }
    return key;
  }

  /// [key] kept here, unless the one stored is newer (one [key] does not
  /// follow), even when hidden locally: what is visibly held after, or null
  /// when hidden or when [stillValid] says no once read.
  static Future<LkcAccountKey?> keep(
    String uid,
    LkcAccountKey key, {
    required bool Function() stillValid,
    FutureOr<void> Function()? afterRead,
  }) => _serial(uid, () async {
    final state = await _readStateUnlocked(uid);
    await afterRead?.call();
    if (!stillValid()) return null;
    if (state.stored != null) {
      if (state.visible != null) {
        if (!key.follows(earlier: state.stored!)) return state.visible;
      } else if (state.stored!.follows(earlier: key) && !key.follows(earlier: state.stored!)) {
        return null;
      }
    }
    await _write(uid, key);
    return key;
  });

  /// [key], opened from the account's key file or made there now, in place
  /// of whatever is held: after any change begun before, none between.
  /// False, nothing written, when [stillValid] says no by then.
  static Future<bool> put(String uid, LkcAccountKey key, {required bool Function() stillValid}) => _serial(uid, () async {
    if (!stillValid()) return false;
    await _write(uid, key);
    return true;
  });

  /// Like [put], checking any synced key stored for [uid] even when hidden
  /// locally. Refuses to overwrite a strictly newer descendant (leaving both
  /// the synced key and any local hidden marker untouched so the caller
  /// requires a fresh unlock), while accepting an equal, newer, or unrelated
  /// key.
  static Future<LkcAccountKeyPutStatus> putIfNotOlder(
    String uid,
    LkcAccountKey key, {
    required bool Function() stillValid,
  }) => _serial(uid, () async {
    final stored = await _storedUnlocked(uid);
    if (!stillValid()) return LkcAccountKeyPutStatus.cancelled;
    if (stored != null && stored.follows(earlier: key) && !key.follows(earlier: stored)) {
      return LkcAccountKeyPutStatus.stale;
    }
    await _write(uid, key);
    return LkcAccountKeyPutStatus.written;
  });

  static Future<void> _write(String uid, LkcAccountKey key) async {
    await _prop(uid).write(key.toText(), limited: false);
    await _hidden(uid).write(null, limited: false);
  }

  /// The account key kept here goes; one other devices read stays.
  /// Hidden here only while a copy stays there (or may: it could not be
  /// read), so one another device writes later is read. When the synced store
  /// is unreadable, writes [_hiddenUnknown] (fail-closed) so a subsequent
  /// explicit unlock on this device is required before trusting cached state.
  static Future<void> clearHere(String uid) => _serial(uid, () async {
    final result = await _prop(uid).removeHereReturningSynced();
    if (!result.present) {
      await _hidden(uid).write(null, limited: false);
      return;
    }
    final remaining = result.value;
    if (remaining == null) {
      await _hidden(uid).write(_hiddenUnknown, limited: false);
      return;
    }
    if (remaining.isEmpty) {
      await _hidden(uid).write(null, limited: false);
      return;
    }
    await _hidden(uid).write(_fingerprint(remaining), limited: false);
  });
}
