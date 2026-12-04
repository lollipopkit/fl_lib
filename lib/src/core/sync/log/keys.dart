import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/src/core/store/iface.dart';
import 'package:fl_lib/src/core/store/secure.dart';
import 'package:fl_lib/src/core/sync/log/errors.dart';
import 'package:fl_lib/src/core/sync/log/host.dart';
import 'package:fl_lib/src/rust/api/lkc.dart';
import 'package:fl_lib/src/rust/api/sync_engine.dart';
import 'package:fl_lib/src/rust/api/sync_engine.dart' as rust_sync;
import 'package:flutter/foundation.dart';

/// Where a remote's sync key is kept beside what it seals: `identity.age`.
abstract interface class SyncKeyFile {
  /// Which keys these are in the synced keychain (`syncIdentity.<id>`).
  String get id;

  /// The file and its version, null when there is none.
  Future<({Uint8List body, String version})?> read();

  /// [body] as the file if it is still at [ifVersion] (none there for null):
  /// its new version, null when it is not.
  Future<String?> write(Uint8List body, {required String? ifVersion});

  /// Whether a file may be made where none is read.
  Future<bool> canCreate();
}

/// The app's sync keys, one per remote, each opened with the backup password
/// here (`fl_sync_engine::key`). The keys are kept in the synced keychain;
/// each key file's epoch and a password change waiting to be sealed, on this
/// device.
abstract final class SyncKeyring {
  static SyncKeys? _keys;

  /// The key files the backup password here does not open. Nothing syncs to
  /// their remotes meanwhile.
  static final passwordMismatch = ValueNotifier<Set<String>>(const {});

  /// Whether a remote key file could not be opened because this device has no
  /// client-side secret key yet.
  static final secretKeyMissing = ValueNotifier<bool>(false);

  /// Set when this device auto-generates a new client-side secret key so the
  /// UI can prompt the user once to back it up.
  static final secretKeyGenerated = ValueNotifier<String?>(null);

  /// Optional policy gate controlling whether background sync may auto-generate
  /// a new secret key when none is stored yet. Defaults to allowed when null.
  static bool Function()? allowAutoGenerateSecretKey;

  /// Generates a fresh 128-bit client-side secret key (`S1-XXXXX-…`).
  static String generateSecretKey() => rust_sync.generateSecretKey();

  /// Validates and canonicalizes a user-entered or scanned secret key; null if
  /// the format or checksum is invalid.
  static String? normalizeSecretKey(String input) => rust_sync.normalizeSecretKey(input: input);

  /// Derives the combined `age scrypt` passphrase from [password] and
  /// [secretKey]; null if [secretKey] is invalid.
  static String? derivePassphrase(String password, String secretKey) =>
      rust_sync.deriveSyncPassphrase(password: password, secretKey: secretKey);

  static String? _label;
  static (bool, String?) _lastLkcAccount = (false, null);

  /// [label] begins the key file's comment line (`ServerBox sync key`). Once,
  /// at launch. The keys are made when first asked for: without fl_lib's
  /// Rust, asking fails and the app runs on.
  static void init({required String label}) => _label ??= label;

  static SyncKeys get _ring {
    var keys = _keys;
    if (keys == null) {
      final label = _label ?? (throw StateError('SyncKeyring.init was not called'));
      keys = SyncKeys(label: label, secrets: _secrets);
      if (_lastLkcAccount.$1) {
        keys.syncLkcAccount(account: _lastLkcAccount.$2);
      }
      _keys = keys;
    }
    return keys;
  }

  static Future<T> _said<T>(Future<T> Function() run) async {
    try {
      // The keys read the slots only once an import made without them is in.
      for (var barrier = _importing; barrier != null; barrier = _importing) {
        await barrier;
      }
      return await syncCall(run);
    } finally {
      _syncNotifiers();
    }
  }

  /// The LK Cloud account whose account key is sealed with a secret key this
  /// device does not hold; cleared on account change, sign-out, [release],
  /// [forget], or [recheck].
  static String? _accountKeySealedFor;

  static void _syncNotifiers() {
    final ring = _keys;
    final mismatchNow = ring == null ? const <String>{} : ring.mismatch().toSet();
    if (!setEquals(mismatchNow, passwordMismatch.value)) passwordMismatch.value = mismatchNow;
    final missingNow = _accountKeySealedFor != null || (ring != null && ring.secretKeyMissing().isNotEmpty);
    if (missingNow != secretKeyMissing.value) secretKeyMissing.value = missingNow;
  }

  /// The key of [account] on LK Cloud. Without [create] (a restore, nothing
  /// synced), none is made where there is none: [SyncKeyNotHere].
  static Future<SyncKeyHandle> ofLkc(LkcSync sync, String account, {bool create = true}) =>
      _said(() => _ring.ofLkc(lkc: sync, account: account, create: create));

  /// The key beside a folder's segments.
  static Future<SyncKeyHandle> ofFiles(SyncKeyFile file, {bool create = true}) =>
      _said(() => _ring.ofFiles(id: file.id, create: create, file: (method, args, bytes) => _file(file, method, args, bytes)));

  /// One at a time: storing a secret key, and making one for LK Cloud's
  /// account key until it is kept, so neither replaces the other halfway.
  static Future<void> _secretKeyLock = Future.value();

  static Future<T> withSecretKeyLock<T>(Future<T> Function() f) {
    final run = _secretKeyLock.then((_) => f());
    _secretKeyLock = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// Orders the writes to the secret key's slots (held, staged, the write
  /// intents) the keys make through [_secrets] with an import made before
  /// they exist: that one checks and writes with none between.
  static Future<void> _slotLock = Future.value();

  /// An import or pre-init slot mutation made before the keys exist, until it
  /// is in: every call to the keys waits for it ([_said]), so none made
  /// meanwhile reads a slot before it is written.
  static int _importingCount = 0;
  static Completer<void>? _importingDone;
  static Future<void>? get _importing => _importingDone?.future;

  static Future<T> _withImportingBarrier<T>(Future<T> Function() f) async {
    _importingCount++;
    _importingDone ??= Completer<void>();
    try {
      return await f();
    } finally {
      _importingCount--;
      if (_importingCount == 0) {
        final done = _importingDone;
        _importingDone = null;
        done?.complete();
      }
    }
  }

  static Future<T> _withSlotLock<T>(Future<T> Function() f) {
    final run = _slotLock.then((_) => f());
    _slotLock = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// [key] as this device's secret key, entered or imported by the person;
  /// validated and normalized before either import path modifies secure
  /// storage; [recheck] after. Coordinates with Rust key-file writes across
  /// the full remote-write lifecycle and rejects conflicting imports when a
  /// staged secret key has already committed to a remote.
  ///
  /// [replacing] is the key the person was shown as held here (null: none)
  /// when they chose [key]: another held by then (from iCloud Keychain, say)
  /// is never replaced unasked, [SyncSecretKeyChanged] says which.
  @visibleForTesting
  static void Function()? debugOnStoreSecretKeyEnter;

  static Future<void> storeSecretKey(String key, {required String? replacing}) async {
    final canonical = normalizeSecretKey(key);
    if (canonical == null) {
      throw ArgumentError('Invalid sync secret key', 'key');
    }
    final shown = replacing == null || replacing.trim().isEmpty ? null : (normalizeSecretKey(replacing) ?? replacing.trim());
    return withSecretKeyLock(() => _storeSecretKeyUnlocked(canonical, shown));
  }

  /// Like [storeSecretKey], running [prepare] under [withSecretKeyLock] after
  /// validating [key] and checking [replacing] against the currently held key,
  /// before persisting [key].
  static Future<void> storeSecretKeyAfter(
    String key, {
    required String? replacing,
    required Future<void> Function(String canonical) prepare,
  }) async {
    final canonical = normalizeSecretKey(key);
    if (canonical == null) {
      throw ArgumentError('Invalid sync secret key', 'key');
    }
    final shown = replacing == null || replacing.trim().isEmpty ? null : (normalizeSecretKey(replacing) ?? replacing.trim());
    return withSecretKeyLock(() async {
      _checkHeld(await _heldSecretKey(), canonical, shown);
      await prepare(canonical);
      await _storeSecretKeyUnlocked(canonical, shown);
    });
  }

  static Future<void> _storeSecretKeyUnlocked(String canonical, String? shown) async {
    debugOnStoreSecretKeyEnter?.call();
    if (ready) {
      // Checked as it is written, under the lock of every write of the slots.
      await _said(() => _ring.storeSecretKey(key: canonical, replacing: shown));
      return;
    }
    // No keys here yet ([init] not called): checked against the slots as
    // they are when written, none of the keys' reads or writes between
    // (an [init] meanwhile makes them, and they wait).
    var delegateToRing = false;
    await _withImportingBarrier(() => _withSlotLock(() async {
      if (ready) {
        delegateToRing = true;
        return;
      }
      await _importWithoutKeys(canonical, shown);
    }));
    if (delegateToRing) {
      await _said(() => _ring.storeSecretKey(key: canonical, replacing: shown));
    }
  }

  /// Returns the persisted external account-key write intent, if any.
  static Future<({String key, Set<String> owners, bool unowned})?> externalAccountKeyIntent() async {
    final pending = _decoded(await _pendingProp.storage.read(key: _pendingProp.key));
    final raw = pending['ext-intent:lkc-account-key'];
    if (raw is! String) return null;
    final decoded = _decoded(raw);
    final pwd = decoded['pwd'];
    if (pwd is! String || pwd.isEmpty) return null;
    final key = normalizeSecretKey(pwd);
    if (key == null) return null;
    final rawOwners = decoded['owners'];
    final hasOwnersField = rawOwners is List;
    final owners = <String>{
      if (hasOwnersField)
        for (final o in rawOwners)
          if (o is String && o.isNotEmpty) o,
    };
    final hasUnownedField = decoded['unowned'] is bool;
    final unowned = decoded['unowned'] == true || (!hasOwnersField && !hasUnownedField);
    if (owners.isEmpty && !unowned) return null;
    return (key: key, owners: owners, unowned: unowned);
  }

  /// Optional test hook awaited inside [clearExternalAccountKeyIntentWithoutKeys]
  /// once it has read the pending slot.
  @visibleForTesting
  static Future<void> Function()? debugDuringClearExternalIntent;

  /// Clears verified external account-key intent entries for [account] directly
  /// from durable storage when [ready] is false (before [SyncKeys] is
  /// initialized), delegating to [_ring] if initialized meanwhile.
  static Future<void> clearExternalAccountKeyIntentWithoutKeys(
    String candidate, {
    required String account,
  }) async {
    final canonical = normalizeSecretKey(candidate);
    if (canonical == null || account.isEmpty) return;
    if (ready) {
      await clearExternalSecretKeyCommit(canonical, account: account);
      return;
    }
    var delegateToRing = false;
    await _withImportingBarrier(() => _withSlotLock(() async {
      if (ready) {
        delegateToRing = true;
        return;
      }
      final pending = Map<String, Object?>.of(_decoded(await _pendingProp.storage.read(key: _pendingProp.key)));
      await debugDuringClearExternalIntent?.call();
      final raw = pending['ext-intent:lkc-account-key'];
      if (raw is! String) return;
      final decoded = _decoded(raw);
      final pwd = decoded['pwd'];
      if (pwd is! String || normalizeSecretKey(pwd) != canonical) return;
      final rawOwners = decoded['owners'];
      final owners = <String>{
        if (rawOwners is List)
          for (final o in rawOwners)
            if (o is String && o.isNotEmpty) o,
      };
      if (!owners.remove(account)) return;
      final unowned = decoded['unowned'] == true;
      if (owners.isEmpty && !unowned) {
        pending.remove('ext-intent:lkc-account-key');
      } else {
        final sortedOwners = owners.toList()..sort();
        pending['ext-intent:lkc-account-key'] = jsonEncode({
          'epoch': 0,
          'pwd': canonical,
          'owners': sortedOwners,
          'unowned': unowned,
        });
      }
      await _pendingProp.storage.write(
        key: _pendingProp.key,
        value: pending.isEmpty ? null : jsonEncode(pending),
      );
    }));
    if (delegateToRing) {
      await clearExternalSecretKeyCommit(canonical, account: account);
    }
  }

  /// [current], held now, is [canonical] or the one [shown]: else another
  /// came meanwhile.
  static void _checkHeld(String? current, String canonical, String? shown) {
    if (current != null && current != canonical && current != shown) throw SyncSecretKeyChanged(current);
  }

  static Future<String?> _heldSecretKey() async {
    final raw = await SecureStoreProps.syncSecretKey.read(limited: false);
    return raw == null || raw.trim().isEmpty ? null : (normalizeSecretKey(raw) ?? raw.trim());
  }

  /// Optional test hook awaited inside an import made before the keys
  /// exist, once it has read the slots.
  @visibleForTesting
  static Future<void> Function()? debugDuringImport;

  static Future<void> _importWithoutKeys(String canonical, String? shown) async {
    final initial = await _heldSecretKey();
    await debugDuringImport?.call();
    _checkHeld(initial, canonical, shown);
    final pending = _decoded(await _pendingProp.storage.read(key: _pendingProp.key));
    final extIntentRaw = pending['ext-intent:lkc-account-key'];
    if (extIntentRaw != null) {
      String? protected;
      if (extIntentRaw is String) {
        final decoded = _decoded(extIntentRaw);
        final pwd = decoded['pwd'];
        if (pwd is String && pwd.isNotEmpty) {
          protected = normalizeSecretKey(pwd);
        }
      }
      if (protected != canonical) {
        throw StateError('A secret key has an unresolved external write intent; refusing conflicting import');
      }
    }
    final stagedRaw = await _pendingSecretKeyProp.read(limited: false);
    final staged = stagedRaw == null || stagedRaw.trim().isEmpty
        ? null
        : (normalizeSecretKey(stagedRaw) ?? stagedRaw.trim());
    // Re-read immediately before writing (with no intervening awaits) to catch
    // any key synced from iCloud Keychain during the reads above. Note that
    // `flutter_secure_storage` / Apple Keychain lacks an atomic CAS primitive.
    final current = await _heldSecretKey();
    _checkHeld(current, canonical, shown);
    final replacingDifferentKey =
        (current != null && current != canonical) ||
        (staged != null && staged != canonical);
    if (replacingDifferentKey && pending.keys.any((k) => k.startsWith('intent:'))) {
      throw StateError('A secret key has an unresolved remote write intent; refusing conflicting import');
    }
    if (staged != null && staged != canonical) {
      // Left by an earlier run (keys made since wait for this): one a remote
      // holds stays.
      if (current == null && _decoded(_epochsProp.get()).keys.any((k) => k.startsWith('2fa:'))) {
        throw StateError('A staged secret key has a committed remote write; refusing conflicting import');
      }
    }
    await SecureStoreProps.syncSecretKey.write(canonical, limited: false);
    await _pendingSecretKeyProp.write(null, limited: false);
  }

  /// Whether [account]'s key file on LK Cloud ([sync]'s `identity.age`) is
  /// sealed with a secret key, read only: one to import here. Said through
  /// [secretKeyMissing].
  static Future<bool> lkcSealedWithSecretKey(LkcSync sync, String account) {
    final SyncKeys ring;
    final (BigInt, BigInt) probeGens;
    try {
      ring = _ring;
      probeGens = ring.registerLkcProbe(account: account);
    } on SyncEngineError catch (e) {
      return Future.error(syncException(e));
    }
    return _said(
      () => ring.lkcSealedWithSecretKey(
        lkc: sync,
        account: account,
        expectedSwitchGen: probeGens.$1,
        expectedIdGen: probeGens.$2,
      ),
    );
  }

  /// [account]'s LK Cloud account key is sealed with a secret key this device
  /// does not hold: said through [secretKeyMissing] until [recheck] or an
  /// account change / sign-out.
  static void accountKeySealed(String account) {
    _accountKeySealedFor = account;
    _syncNotifiers();
  }

  /// Whether [account]'s LK Cloud account key is sealed with a secret key
  /// this device does not hold ([accountKeySealed]).
  static bool accountKeySealedFor(String account) => _accountKeySealedFor == account;

  /// Clears [_accountKeySealedFor] when signed out (`account == null`) or when
  /// it was recorded for [account].
  static void clearAccountKeySealed([String? account]) {
    if (_accountKeySealedFor == null) return;
    if (account == null || _accountKeySealedFor == account) {
      _accountKeySealedFor = null;
      _syncNotifiers();
    }
  }

  /// Updates the active LK Cloud account, invalidating any in-flight
  /// missing-key probe for a previous LK Cloud account and clearing only that
  /// previous account's missing-key status while preserving folder remotes and
  /// [account].
  static void syncLkcAccount(String? account) {
    if (_accountKeySealedFor != null && _accountKeySealedFor != account) {
      _accountKeySealedFor = null;
    }
    _lastLkcAccount = (true, account);
    _keys?.syncLkcAccount(account: account);
    _syncNotifiers();
  }

  /// The secret key currently staged in the pending slot, if any (read only).
  static Future<String?> pendingSecretKey() async {
    if (ready) {
      return _said(() => _ring.pendingSecretKey());
    }
    final staged = await _pendingSecretKeyProp.read(limited: false);
    return staged == null || staged.isEmpty ? null : staged;
  }

  /// The secret key LK Cloud's account key is first sealed with: the one
  /// held, else one staged for it, made now where [allowAutoGenerateSecretKey]
  /// lets; null when none may be made, also in an app that syncs no keys
  /// ([init] not called). [commitSecretKey] once the account key holds it.
  static Future<String?> secretKeyCandidate() async {
    if (!ready) return null;
    return _said(() => _ring.secretKeyCandidate());
  }

  /// Whether the app syncs keys here ([init] called).
  static bool get ready => _keys != null || _label != null;

  /// [candidate] ([secretKeyCandidate]) as this device's secret key, settling
  /// [stageId] when given (or a crash-recovered intent for [account] when
  /// [stageId] is omitted).
  static Future<void> commitSecretKey(String candidate, {String? stageId, String? account}) =>
      _said(() => _ring.commitSecretKey(candidate: candidate, stageId: stageId, account: account));

  /// Optional test hook invoked right after [stageExternalSecretKeyCommit]
  /// records a new external stage.
  @visibleForTesting
  static void Function(String stageId)? debugOnExternalStage;

  /// Marks [candidate] as having an in-flight external remote commit for
  /// [account] so a conflicting import cannot erase it if a post-write step
  /// fails, returning its unique stage identity.
  static Future<String> stageExternalSecretKeyCommit(String candidate, {String? account}) async {
    final stageId = await _said(() => _ring.stageExternalSecretKeyCommit(candidate: candidate, account: account));
    debugOnExternalStage?.call(stageId);
    return stageId;
  }

  /// Clears the external commit marker for [candidate] identified by [stageId]
  /// (or a crash-recovered intent for [account] when omitted) when the remote
  /// write is confirmed not to have committed.
  static Future<void> clearExternalSecretKeyCommit(String candidate, {String? stageId, String? account}) =>
      _said(() => _ring.clearExternalSecretKeyCommit(candidate: candidate, stageId: stageId, account: account));

  /// [id]'s remote is not synced here any more: read again next time.
  static void release(String id) {
    if (_accountKeySealedFor == id) _accountKeySealedFor = null;
    // None opened yet: nothing to release.
    _keys?.release(id: id);
    _syncNotifiers();
    if (_keys == null) {
      passwordMismatch.value = {...passwordMismatch.value}..remove(id);
    }
  }

  /// [id]'s remote is gone from this device: what it knew of its file goes.
  static Future<void> forget(String id) {
    if (_accountKeySealedFor == id) _accountKeySealedFor = null;
    return _said(() => _ring.forget(id: id));
  }

  /// Removes [id] from this device's keyring and deletes its kept X25519
  /// identities from secure storage so the next sync generates a fresh key.
  static Future<void> wipe(String id) async {
    // Forget first so `forget_gen` advances under the ring lock (stopping any
    // in-flight `use_identities` from writing old keys back) and local epochs,
    // pending state, and pending writes are cleared even if synced-keychain
    // deletion throws.
    await forget(id);
    await _kept(id).write(null, limited: false);
    await _setKeptHidden(id, false);
  }

  /// Before the backup password here changes from [previous].
  static Future<void> passwordChanged(String? previous) => _said(() => _ring.passwordChanged(previous: previous));

  /// Every key in use checked again now: the password or the secret key here
  /// changed.
  static Future<void> recheck() {
    _accountKeySealedFor = null;
    return _said(() => _ring.recheck());
  }

  /// Runs [run] against a key handle and reconciles [passwordMismatch].
  static Future<T> syncMismatch<T>(Future<T> Function() run) => _said(run);

  /// [sealed] opened with a key of a sync on here.
  static Future<Uint8List> openAny(Uint8List sealed) => _said(() => _ring.openAny(sealed: sealed));

  /// [sealed] opened with any key this device keeps: a synced backup picked
  /// to restore.
  static Future<Uint8List> openKept(Uint8List sealed) => _said(() => _ring.openKept(sealed: sealed));

  /// Whether [data] is sealed to a key; one sealed with a password otherwise,
  /// or not at all.
  static bool sealedToKey(List<int> data) {
    if (data.length < _keySealed.length) return false;
    for (var i = 0; i < _keySealed.length; i++) {
      if (data[i] != _keySealed[i]) return false;
    }
    return true;
  }

  static final _keySealed = utf8.encode('age-encryption.org/v1\n-> X25519 ');

  static Future<SyncReply> _file(SyncKeyFile file, String method, String args, Uint8List? bytes) => switch (method) {
    'keyFile.read' => syncReply(file.read, bytes: (r) => r?.body, json: (r) => r?.version),
    'keyFile.write' => syncReply(() => file.write(bytes ?? Uint8List(0), ifVersion: jsonDecode(args) as String?)),
    'keyFile.canCreate' => syncReply(file.canCreate),
    _ => Future.value(SyncReply(json: '', error: 'no such call: $method', errorKind: 'host')),
  };

  /// The keys of [id], one per line, the newest first: beside the backup
  /// password, so another Apple device of the person's has them.
  static SecureProp _kept(String id) => SecureProp('syncIdentity.$id', storage: SecureStore.synced, legacy: SecureStore.storage);

  /// The remotes forgotten here whose keys stay in iCloud Keychain for the
  /// person's other devices: not read here until written again (JSON list).
  /// Device local. Key is permanent.
  static const _keptHiddenProp = PrefProp<String>('sync_key_kept_hidden');

  static Set<String> _keptHidden() {
    final raw = _keptHiddenProp.get();
    if (raw == null) return {};
    try {
      return {...(jsonDecode(raw) as List).cast<String>()};
    } on Object {
      return {};
    }
  }

  static Future<void> _setKeptHidden(String id, bool hidden) async {
    final all = _keptHidden();
    if (!(hidden ? all.add(id) : all.remove(id))) return;
    all.isEmpty ? await _keptHiddenProp.remove() : await _keptHiddenProp.set(jsonEncode(all.toList()));
  }

  static Future<String?> _readKept(String id) async =>
      _keptHidden().contains(id) ? null : _kept(id).read(limited: false);

  /// [identities] as [id]'s keys; none: forgotten here, the copy other
  /// devices read kept.
  static Future<void> _writeKept(String id, String identities) async {
    if (identities.isNotEmpty) {
      await _kept(id).write(identities, limited: false);
      return _setKeptHidden(id, false);
    }
    await _setKeptHidden(id, await _kept(id).removeHere());
  }

  /// Each key file's epoch as this device last opened it (JSON). Device
  /// local. Key is permanent.
  static const _epochsProp = PrefProp<String>('sync_key_epochs');

  /// The password each key file is still sealed with after a change here
  /// (JSON). On this device only, until the file is sealed again. Key is
  /// permanent.
  static const _pendingProp = SecureProp('syncKeyPending');

  /// Device-local staging slot for a candidate secret key generated before
  /// committing a remote key file.
  static const _pendingSecretKeyProp = SecureProp('syncSecretKeyPending');

  static Future<SyncReply> _secrets(String method, String args, Uint8List? _) {
    final a = args.isEmpty ? null : jsonDecode(args);
    return switch (method) {
      // Unlimited: a sync is not a user asking.
      'secrets.password' => syncReply(() async {
        final pwd = await SecureStoreProps.bakPwd.read(limited: false);
        return pwd == null || pwd.isEmpty ? null : pwd;
      }),
      'secrets.secretKey' => syncReply(() async {
        final key = await SecureStoreProps.syncSecretKey.read(limited: false);
        return key == null || key.isEmpty ? null : key;
      }),
      'secrets.setSecretKey' => syncReply(() => _withSlotLock(() async {
        final key = a as String;
        await SecureStoreProps.syncSecretKey.write(key, limited: false);
        secretKeyGenerated.value = key;
      })),
      'secrets.importSecretKey' => syncReply(() => _withSlotLock(() async {
        final key = a as String;
        await SecureStoreProps.syncSecretKey.write(key, limited: false);
      })),
      'secrets.pendingSecretKey' => syncReply(() async {
        final key = await _pendingSecretKeyProp.read(limited: false);
        return key == null || key.isEmpty ? null : key;
      }),
      'secrets.setPendingSecretKey' => syncReply(() => _withSlotLock(() async {
        final key = a as String?;
        final staging = key == null || key.isEmpty ? null : key;
        // One imported since the keys looked: they look again, sealing nothing.
        final held = await _heldSecretKey();
        if (staging != null && held != null && held != staging) {
          throw StateError('A secret key was imported meanwhile');
        }
        await _pendingSecretKeyProp.write(staging, limited: false);
      })),
      'secrets.allowAutoGenerate' => syncReply(() async => allowAutoGenerateSecretKey?.call() ?? true),
      'secrets.kept' => syncReply(() => _readKept(a as String)),
      'secrets.setKept' => syncReply(() => _writeKept((a as Map)['id'] as String, a['identities'] as String)),
      'secrets.epochs' => syncReply(() => _decoded(_epochsProp.get())),
      'secrets.setEpochs' => syncReply(() async {
        final all = a as Map;
        all.isEmpty ? await _epochsProp.remove() : await _epochsProp.set(jsonEncode(all));
      }),
      'secrets.pending' => syncReply(() async => _decoded(await _pendingProp.storage.read(key: _pendingProp.key))),
      'secrets.setPending' => syncReply(() => _withSlotLock(() {
        final all = a as Map;
        return _pendingProp.storage.write(key: _pendingProp.key, value: all.isEmpty ? null : jsonEncode(all));
      })),
      _ => Future.value(SyncReply(json: '', error: 'no such call: $method', errorKind: 'host')),
    };
  }

  static Map<String, Object?> _decoded(String? raw) {
    if (raw == null) return const {};
    try {
      return switch (jsonDecode(raw)) {
        final Map<String, Object?> m => m,
        _ => const {},
      };
    } on FormatException {
      return const {};
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _keys = null;
    _label = null;
    passwordMismatch.value = const {};
    secretKeyMissing.value = false;
    secretKeyGenerated.value = null;
    allowAutoGenerateSecretKey = null;
    debugOnExternalStage = null;
    debugOnStoreSecretKeyEnter = null;
    debugDuringImport = null;
    debugDuringClearExternalIntent = null;
    _accountKeySealedFor = null;
    _lastLkcAccount = (false, null);
    _secretKeyLock = Future.value();
    _slotLock = Future.value();
    _importingCount = 0;
    _importingDone = null;
  }
}
