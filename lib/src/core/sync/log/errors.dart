import 'package:fl_lib/src/rust/api/sync_engine.dart';

/// The backup password here does not open the sync key of [id]'s remote:
/// another device sealed it with another one. Nothing syncs there meanwhile.
final class SyncPasswordMismatch implements Exception {
  const SyncPasswordMismatch(this.id);

  /// The key file's ([SyncKeyFile.id]).
  final String id;

  @override
  String toString() => 'The backup password does not open the sync key of $id';
}

/// A secret key other than the one the person was shown came here (from
/// iCloud Keychain, say) before theirs was stored: [held], kept. Replacing it
/// is theirs to confirm.
final class SyncSecretKeyChanged implements Exception {
  const SyncSecretKeyChanged(this.held);

  final String held;

  @override
  String toString() => 'Another secret key is held here now';
}

/// No key file is there yet beside what was synced with one: it may only not
/// have arrived. Tried again at the next sync.
final class SyncKeyNotHere implements Exception {
  const SyncKeyNotHere(this.id);

  final String id;

  @override
  String toString() => 'The sync key of $id is not here yet';
}

/// No backup password here: nothing is sealed or opened without one.
final class SyncPasswordMissing implements Exception {
  const SyncPasswordMissing();

  @override
  String toString() => 'No backup password';
}

/// The remote sync key exists, but this device has no client-side secret key.
final class SyncSecretKeyMissing implements Exception {
  const SyncSecretKeyMissing();

  @override
  String toString() => 'No sync secret key';
}

/// A remote payload or server reply failed authentication or rollback checks.
final class SyncUntrusted implements Exception {
  const SyncUntrusted(this.detail);

  final String detail;

  @override
  String toString() => 'Untrusted sync data: $detail';
}

/// A batch written by a newer build, in a format this one does not read: the
/// log is not read past it until this build is updated.
final class SyncLogTooNew implements Exception {
  const SyncLogTooNew(this.version);

  final String version;

  @override
  String toString() => 'SyncLogTooNew: batch version $version';
}

/// LK Cloud refused the request: [reason] is homebase's (`sync_quota`,
/// `sync_daily_limit`, `sync_unavailable`, …).
final class SyncRefused implements Exception {
  const SyncRefused(this.reason);

  final String reason;

  @override
  String toString() => 'LK Cloud refused the sync: $reason';
}

/// What the engine could not do otherwise: the store out of reach, a file no
/// key here opens, the host's own failure.
final class SyncError implements Exception {
  const SyncError(this.kind, this.detail);

  final SyncEngineErrorKind kind;
  final String detail;

  @override
  String toString() => 'Sync ${kind.name}: $detail';
}

/// [e], an engine error, as the exception it says.
Object syncException(SyncEngineError e) => switch (e.kind) {
  SyncEngineErrorKind.passwordMismatch => SyncPasswordMismatch(e.detail),
  SyncEngineErrorKind.keyNotHere => SyncKeyNotHere(e.detail),
  SyncEngineErrorKind.passwordMissing => const SyncPasswordMissing(),
  SyncEngineErrorKind.secretKeyMissing => const SyncSecretKeyMissing(),
  SyncEngineErrorKind.secretKeyChanged => SyncSecretKeyChanged(e.detail),
  SyncEngineErrorKind.untrusted => SyncUntrusted(e.detail),
  SyncEngineErrorKind.tooNew => SyncLogTooNew(e.detail),
  SyncEngineErrorKind.refused => SyncRefused(e.detail),
  _ => SyncError(e.kind, e.detail),
};

/// [run], its engine errors thrown as [syncException]s.
Future<T> syncCall<T>(Future<T> Function() run) async {
  try {
    return await run();
  } on SyncEngineError catch (e, s) {
    Error.throwWithStackTrace(syncException(e), s);
  }
}
