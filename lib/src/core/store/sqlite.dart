part of 'iface.dart';

final class _VaultWriteException implements Exception {
  const _VaultWriteException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The 32 random bytes every encrypted store on this device is keyed with.
///
/// One secret for the whole app, held by the platform's vault. It is read
/// through [SecureStoreProps.hivePwd] — the name is what shipped installs have
/// in their keychain, and renaming the entry would orphan every existing key.
///
/// TODO: rename to a neutral key once no install can still be on Hive, which
/// is the same moment [HiveStore] can be deleted.
abstract final class _StoreSecret {
  /// Where installs older than [SecureStoreProps] kept the key.
  static const _legacyPrefKey = 'hive_key';

  /// Reads the key, generating one when there is none and [generate] is set.
  ///
  /// Returns the raw bytes rather than the stored base64, because the caller
  /// wants bytes and the encoding is an artifact of the vault taking strings.
  /// Null when the vault has no key and [generate] is false: a database that
  /// exists was written with a key, and making a new one would overwrite it
  /// if the vault is only unavailable this once (a keyring not yet unlocked).
  static Future<Uint8List?> read({required bool generate}) async {
    final existing = await _stored();
    if (existing != null) return existing;
    if (!generate) return null;

    // `Random.secure()` rather than a counter or a hash of anything on the
    // device: this is the only thing standing between a copied `.db` file and
    // its contents.
    final generated = Uint8List.fromList(
      List<int>.generate(32, (_) => Random.secure().nextInt(256)),
    );
    await SecureStoreProps.hivePwd.write(
      base64UrlEncode(generated),
      limited: false,
    );

    // Read back rather than returning `generated`: a write that silently did
    // not land would otherwise produce a database nothing can ever open again.
    final confirmed = await _stored();
    if (confirmed == null) {
      throw StateError('Failed to persist the store encryption key');
    }
    return confirmed;
  }

  static Uint8List? _decodeKey(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final bytes = base64Url.decode(raw);
      return bytes.length == 32 ? bytes : null;
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List?> _stored() async {
    final fromVault = await SecureStoreProps.hivePwd.read(limited: false);
    final vaultBytes = _decodeKey(fromVault);
    if (vaultBytes != null) {
      return vaultBytes;
    }

    // Installs that predate the vault kept it in preferences. Move it across
    // on sight, so this branch stops being reachable for that device.
    String? fromPrefs;
    Uint8List? prefBytes;
    for (final key in const [_legacyPrefKey, 'flutter.$_legacyPrefKey']) {
      final candidate = PrefStore.shared.get<String>(key);
      final decoded = _decodeKey(candidate);
      if (decoded != null) {
        fromPrefs = candidate;
        prefBytes = decoded;
        break;
      }
    }
    if (fromPrefs == null || prefBytes == null) return null;
    await SecureStoreProps.hivePwd.write(fromPrefs, limited: false);
    // Verified before trusting the vault copy; legacy removal still waits until
    // [SqliteDb._open] proves the database actually opens with this key.
    if (await SecureStoreProps.hivePwd.read(limited: false) != fromPrefs) {
      throw const _VaultWriteException(
        'Failed to persist the migrated store encryption key',
      );
    }
    return prefBytes;
  }

  /// Removes plaintext copies of the database master key left in preferences
  /// by older builds. Call only after [SqliteDb._open] has opened the database
  /// with the vault key so a mismatched vault entry never discards a working
  /// legacy copy.
  ///
  /// TODO: remove with [HiveStore], once no install can still hold the key in
  /// preferences.
  static Future<void> removeLegacy() async {
    try {
      final existing = PrefStore.shared.keys();
      for (final key in const [_legacyPrefKey, 'flutter.$_legacyPrefKey']) {
        if (!existing.contains(key)) continue;
        await PrefStore.shared.remove(key, updateLastUpdateTsOnRemove: false);
      }
    } catch (e) {
      Loggers.store.warning('Removing legacy store key from preferences', e);
    }
  }
}

/// Why [SqliteDb.open] could not read the file it found.
enum StoreUnreadableReason {
  /// The vault holds no key, and the file exists. The platform keystore lost
  /// it — reset by the system, or the app's data copied to this device
  /// without it — or cannot be read right now (a keyring not yet unlocked).
  /// No key is made, so a later attempt can still find the old one.
  keyLost,

  /// The vault's key does not open the file: it was written with another key,
  /// or it is damaged. SQLite cannot tell these apart.
  keyRejected,

  /// The file exists, and reading its key from the vault failed. On Android
  /// the plugin's key pair may have been replaced, which leaves the key it
  /// wrapped unreadable for good (flutter_secure_storage#1298), or the
  /// Keystore failed this once. No key is made; only [SecureStore.reset]
  /// gets the vault working again.
  vaultFailed,
}

/// [SqliteDb.open] found a file that its key does not open.
///
/// Thrown rather than recovered from here: whether to start empty is the
/// app's decision, and so is telling the user. [SqliteDb.setAside] moves the
/// file out of the way for the next [SqliteDb.open].
final class StoreUnreadableException implements Exception {
  const StoreUnreadableException(this.reason, this.path, this.cause, [this.file = '']);

  final StoreUnreadableReason reason;

  /// The file that did not open.
  final String path;

  /// What SQLite said for [StoreUnreadableReason.keyRejected], what the vault
  /// threw for [StoreUnreadableReason.vaultFailed]; null for
  /// [StoreUnreadableReason.keyLost], which is decided before the file is
  /// opened.
  final Object? cause;

  /// What the file and its sidecars looked like — see [describe].
  final String file;

  @override
  String toString() =>
      'StoreUnreadableException(${reason.name}, $path)${cause == null ? '' : ': $cause'}\n$file';

  /// Size, first page and sidecars of the database at [path].
  ///
  /// A wrong key and a damaged first page are both `SQLITE_NOTADB`; a zeroed,
  /// truncated or plaintext file is told apart here.
  static String describe(String path) {
    String one(String suffix) {
      final f = File('$path$suffix');
      if (!f.existsSync()) return '${suffix.isEmpty ? 'db' : suffix}=none';
      final stat = f.statSync();
      return '${suffix.isEmpty ? 'db' : suffix}=${stat.size}B@${stat.modified.toIso8601String()}';
    }

    try {
      final raf = File(path).openSync();
      final List<int> head;
      try {
        head = raf.readSync(4096);
      } finally {
        raf.closeSync();
      }
      final kind = head.every((b) => b == 0)
          ? 'zero'
          : String.fromCharCodes(head.take(16)) == 'SQLite format 3\x00'
          ? 'plain'
          : 'opaque';
      return '${one('')} ${one('-wal')} ${one('-shm')} page1=$kind';
    } catch (e) {
      return 'unavailable: $e';
    }
  }
}

/// The single encrypted database file behind every [SqliteStore].
///
/// One file for all stores rather than one per store: they are opened together
/// at launch and rewritten together by a backup restore, and one connection is
/// what lets that be a single transaction. The `store` column keeps them apart.
abstract final class SqliteDb {
  /// Name on disk. Beside the `.hive` files it replaces, so the two are found
  /// and copied together by a sandbox import and by anyone reading a bug
  /// report.
  static const fileName = 'store.db';

  /// Cipher scheme, named rather than defaulted.
  ///
  /// ChaCha20-Poly1305 is SQLite3MultipleCiphers' own default today. Naming it
  /// means a future release changing that default cannot silently change what
  /// new databases on new installs are encrypted with — existing files record
  /// their scheme in the header and are unaffected either way.
  static const _cipher = 'chacha20';

  static Database? _db;
  static Future<Database>? _opening;
  static bool _ephemeral = false;

  /// The open database.
  ///
  /// Throws when [open] has not completed. Every caller reaches this through
  /// `SqliteStore.init`, so arriving early is a wiring bug rather than a state
  /// worth recovering from.
  static Database get instance {
    final db = _db;
    if (db == null) throw StateError('SqliteDb.open() has not completed');
    return db;
  }

  static bool get isOpen => _db != null;

  /// Whether an [open] or [persistEphemeralToDisk] call is currently in flight.
  static bool get isOpening => _opening != null;

  /// Whether the open database is an in-memory ephemeral session (e.g., a
  /// fresh launch without an available OS keystore).
  static bool get isEphemeral => _db != null && _ephemeral;

  /// Full path of the file, or `null` before it is opened.
  static String? get path => _path;
  static String? _path;

  /// Opens, keys and migrates the database at [dir].
  ///
  /// Concurrent callers share one attempt: `Stores.init` opens every store at
  /// once through `Future.wait`, and two of them racing to key the same file
  /// would make it a coin flip which connection the app ends up holding.
  static Future<Database> open(String dir) {
    if (_ephemeral || LocalVault.isEphemeral) {
      return Future.error(
        StateError(
          'Cannot open a persistent database while ephemeral mode is active; call openEphemeral, persistEphemeralToDisk, or close first',
        ),
      );
    }
    final db = _db;
    if (db != null) return Future.value(db);
    return _opening ??= _open(dir).whenComplete(() => _opening = null);
  }

  static Future<Database> _open(String dir) async {
    final path = dir.joinPath(fileName);
    // Asked before `sqlite3.open`, which creates it. An empty file holds
    // nothing a key was ever used on.
    final file = File(path);
    final existed = file.existsSync() && file.lengthSync() > 0;
    final Uint8List? key;
    try {
      key = await _StoreSecret.read(generate: !existed);
    } on Exception catch (e) {
      // No file: nothing to protect, and the vault's own error says more.
      if (!existed) rethrow;
      throw StoreUnreadableException(
        StoreUnreadableReason.vaultFailed,
        path,
        e,
        StoreUnreadableException.describe(path),
      );
    }
    if (key == null) {
      throw StoreUnreadableException(
        StoreUnreadableReason.keyLost,
        path,
        null,
        StoreUnreadableException.describe(path),
      );
    }
    // A first read that fails on I/O is retried on a new connection, a few
    // times over a few seconds: the file is fine, and something else has it
    // for a moment. On Windows that is a scanner or a sync tool mapping
    // `-shm` while it is truncated, and SQLite before 3.54.0 failed on it
    // with SQLITE_IOERR_TRUNCATE (lollipopkit/flutter_server_box#1860).
    // Never a reason to set it aside.
    var delay = const Duration(milliseconds: 50);
    late Database db;
    try {
      for (var attempt = 1; ; attempt++) {
        try {
          db = _openKeyed(path, key);
          break;
        } on SqliteException catch (e) {
          final transient =
              e.resultCode == SqlError.SQLITE_IOERR ||
              e.resultCode == SqlError.SQLITE_BUSY;
          if (!transient || attempt >= _openAttempts) rethrow;
          Loggers.store.warning('Opening the database, attempt $attempt', e);
          await Future<void>.delayed(delay);
          delay *= 2;
        }
      }
    } finally {
      key.fillRange(0, key.length, 0);
    }

    _db = db;
    _path = path;
    _ephemeral = false;
    await _StoreSecret.removeLegacy();
    return db;
  }

  /// 50 ms doubling: about 3 s before the error is the app's.
  static const _openAttempts = 7;

  /// A connection to [path], keyed, read once, and set up; closed again on
  /// any failure.
  static Database _openKeyed(String path, Uint8List key) {
    final db = sqlite3.open(path);

    try {
      // Before the key, and both before anything reads a page: the scheme
      // decides how `PRAGMA key` is interpreted.
      db.execute("PRAGMA cipher = '$_cipher';");

      // Raw key, not a passphrase. The bytes are already 32 bytes of CSPRNG
      // output, so the PBKDF2 pass a quoted string would trigger costs a
      // launch delay and adds nothing. The `x'..'` literal is the only syntax
      // SQLite3MultipleCiphers accepts for this.
      db.execute('PRAGMA key = "x\'${_hex(key)}\'";');

      // The first statement that actually reads a page, and so the first that
      // can fail on a wrong key. Doing it here means a bad key surfaces as a
      // failure to open rather than as an empty store.
      try {
        db.select('SELECT count(*) FROM sqlite_master;');
      } on SqliteException catch (e) {
        if (e.resultCode != SqlError.SQLITE_NOTADB) rethrow;
        throw StoreUnreadableException(
          StoreUnreadableReason.keyRejected,
          path,
          e,
          StoreUnreadableException.describe(path),
        );
      }

      db.execute('PRAGMA journal_mode = WAL;');
      // Deliberate WAL trade-off: NORMAL preserves database integrity and
      // app-crash durability while avoiding an fsync on every commit (only an
      // OS crash or sudden power loss can roll back the latest un-checkpointed
      // WAL transaction).
      db.execute('PRAGMA synchronous = NORMAL;');
      db.execute('PRAGMA foreign_keys = ON;');
      db.execute('''
CREATE TABLE IF NOT EXISTS kv (
  store      TEXT    NOT NULL,
  key        TEXT    NOT NULL,
  value      TEXT    NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (store, key)
) WITHOUT ROWID;
''');
    } catch (_) {
      db.close();
      rethrow;
    }

    return db;
  }

  /// Moves the file at [path] and its sidecars aside, so the next [open]
  /// starts an empty one, and returns where it went.
  ///
  /// Renamed rather than deleted: the key may yet turn up — a keychain
  /// restored, a device migrated back — and the file is the only copy.
  static String setAside(String path) {
    if (_db != null || _opening != null) {
      throw StateError('SqliteDb is open or opening');
    }
    final aside = '$path.unreadable-${DateTime.now().millisecondsSinceEpoch}';
    // The sidecars keep their suffix, so `<aside>-wal` still belongs to it.
    // All or none: a WAL can hold committed pages, and one left behind would
    // be read into the empty database the next `open` creates.
    final moved = <String>[];
    try {
      for (final suffix in const ['', '-wal', '-shm', '-journal']) {
        final file = File('$path$suffix');
        if (!file.existsSync()) continue;
        file.renameSync('$aside$suffix');
        moved.add(suffix);
      }
    } catch (_) {
      for (final suffix in moved.reversed) {
        File('$aside$suffix').renameSync('$path$suffix');
      }
      rethrow;
    }
    return aside;
  }

  /// Opens an in-memory database for a fresh launch when the system keystore
  /// is unavailable, before the user picks a persistent vault backend.
  ///
  /// Enables `PRAGMA foreign_keys = ON` so table invariants match the on-disk
  /// database until [persistEphemeralToDisk] promotes it.
  static Database openEphemeral() {
    if (_db != null || _opening != null) {
      throw StateError('SqliteDb is already open or opening');
    }
    final db = sqlite3.openInMemory();
    db.execute('PRAGMA foreign_keys = ON;');
    db.execute('''
CREATE TABLE IF NOT EXISTS kv (
  store      TEXT    NOT NULL,
  key        TEXT    NOT NULL,
  value      TEXT    NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (store, key)
) WITHOUT ROWID;
''');
    _db = db;
    _path = null;
    _ephemeral = true;
    return db;
  }

  /// Promotes an open ephemeral in-memory database into an encrypted on-disk
  /// `store.db` in [dir] without restarting the app.
  ///
  /// Call only after a persistent [SecureStore] backend (1A passphrase, 1B
  /// keyfile, or system keyring) is active and unlocked. [prepareSchema]
  /// creates app-specific tables (e.g., Drift DDL) on the staged encrypted
  /// database before rows are copied across inside a single transaction; the
  /// staged file is checkpointed and atomically renamed to `store.db` before
  /// the final connection is opened and swapped in.
  static Future<Database> persistEphemeralToDisk(
    String dir, {
    Future<void> Function(Database db)? prepareSchema,
  }) {
    if (LocalVault.isEphemeral || LocalVault.isLocked) {
      return Future.error(
        StateError(
          'Cannot persist ephemeral database while vault is ephemeral or locked',
        ),
      );
    }
    if (_db == null || !_ephemeral) {
      return Future.error(StateError('SqliteDb is not in an ephemeral session'));
    }
    if (_opening != null) {
      return Future.error(
        StateError('SqliteDb is currently opening or promoting'),
      );
    }
    final future = _persistEphemeralToDisk(dir, prepareSchema: prepareSchema);
    _opening = future.whenComplete(() => _opening = null);
    return _opening!;
  }

  static Future<Database> _persistEphemeralToDisk(
    String dir, {
    Future<void> Function(Database db)? prepareSchema,
  }) async {
    final oldDb = _db;
    if (oldDb == null || !_ephemeral) {
      throw StateError('SqliteDb is not in an ephemeral session');
    }

    Directory(dir).createSync(recursive: true);
    final path = dir.joinPath(fileName);
    final targetType = FileSystemEntity.typeSync(path, followLinks: false);
    if (targetType == FileSystemEntityType.link ||
        (targetType != FileSystemEntityType.notFound &&
            targetType != FileSystemEntityType.file)) {
      throw StateError('Refusing non-regular database target at $path ($targetType)');
    }
    if (targetType == FileSystemEntityType.file && File(path).lengthSync() > 0) {
      throw StateError('Refusing to overwrite existing database at $path');
    }

    final key = await _StoreSecret.read(generate: true);
    if (key == null) {
      throw StateError('Failed to obtain store encryption key');
    }

    final nonce = Random.secure().nextInt(1 << 30);
    final stagePath =
        '$path.promoting-${DateTime.now().millisecondsSinceEpoch}-$nonce';
    Database? stageDb;
    Database? newDb;
    var renamedTarget = false;

    void deleteWithSidecars(String base) {
      for (final suffix in const ['', '-wal', '-shm', '-journal']) {
        final f = File('$base$suffix');
        if (FileSystemEntity.typeSync(f.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }
    }

    try {
      stageDb = _openKeyed(stagePath, key);
      if (prepareSchema != null) {
        await prepareSchema(stageDb);
      }

      // Copy user_version if set on the in-memory database.
      final verRows = oldDb.select('PRAGMA user_version;');
      if (verRows.isNotEmpty) {
        final uv = verRows.first.values.first;
        if (uv is int && uv > 0) {
          stageDb.execute('PRAGMA user_version = $uv;');
        }
      }

      final tables = oldDb
          .select(
            r"SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\';",
          )
          .map((r) => r['name'] as String)
          .toList();
      final destTables = stageDb
          .select(
            r"SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\';",
          )
          .map((r) => r['name'] as String)
          .toSet();

      // Reject if any populated source table is missing from target schema.
      for (final table in tables) {
        if (destTables.contains(table)) continue;
        if (table.contains('\x00')) {
          throw StateError('Invalid table identifier containing NUL byte');
        }
        final escaped = '"${table.replaceAll('"', '""')}"';
        final count =
            oldDb.select('SELECT count(*) AS c FROM $escaped;').first['c'] as int;
        if (count > 0) {
          throw StateError(
            'Populated table "$table" ($count rows) is missing from destination schema',
          );
        }
      }

      final hasSrcSeq = oldDb
          .select(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence';",
          )
          .isNotEmpty;
      final hasDstSeq = stageDb
          .select(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence';",
          )
          .isNotEmpty;

      stageDb.execute('PRAGMA foreign_keys = OFF;');
      var inTx = false;
      try {
        stageDb.execute('BEGIN IMMEDIATE;');
        inTx = true;
        // Temporarily drop destination triggers so bulk snapshot copy does not
        // re-run side-effecting AFTER/BEFORE triggers; restore before COMMIT.
        final dstTriggers = stageDb
            .select(
              "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND sql IS NOT NULL;",
            )
            .map((r) => (name: r['name'] as String, sql: r['sql'] as String))
            .toList();
        for (final trig in dstTriggers) {
          if (trig.name.contains('\x00')) {
            throw StateError('Invalid trigger identifier containing NUL byte');
          }
          final escapedTrig = '"${trig.name.replaceAll('"', '""')}"';
          stageDb.execute('DROP TRIGGER IF EXISTS $escapedTrig;');
        }
        final copiedTables = <String>{};
        for (final table in tables) {
          if (!destTables.contains(table)) continue;
          copiedTables.add(table);
          if (table.contains('\x00')) {
            throw StateError('Invalid table identifier containing NUL byte');
          }
          final escaped = '"${table.replaceAll('"', '""')}"';
          // Clear before skipping empty tables so seeded defaults are not
          // resurrected if the user emptied the table during the session.
          stageDb.execute('DELETE FROM $escaped;');
          // Discover regular writable columns (`hidden = 0`) on both source
          // and destination: reject if destination would silently discard any
          // ordinary source column, and copy only the intersection so
          // generated columns are excluded and destination-only columns keep
          // their schema DEFAULT values.
          final srcCols = oldDb
              .select(
                'SELECT name FROM pragma_table_xinfo(?) WHERE hidden = 0 ORDER BY cid;',
                [table],
              )
              .map((r) => r['name'] as String)
              .toList();
          final dstCols = stageDb
              .select(
                'SELECT name FROM pragma_table_xinfo(?) WHERE hidden = 0 ORDER BY cid;',
                [table],
              )
              .map((r) => r['name'] as String)
              .toList();
          final dstColSet = dstCols.toSet();
          for (final c in srcCols) {
            if (!dstColSet.contains(c)) {
              throw StateError(
                'Source column "$c" of table "$table" is missing from destination schema',
              );
            }
          }
          final srcColSet = srcCols.toSet();
          final copyCols = [
            for (final c in dstCols)
              if (srcColSet.contains(c)) c,
          ];
          if (copyCols.isEmpty) continue;
          for (final c in copyCols) {
            if (c.contains('\x00')) {
              throw StateError('Invalid column identifier containing NUL byte');
            }
          }
          final colList = copyCols
              .map((c) => '"${c.replaceAll('"', '""')}"')
              .join(', ');
          final rows = oldDb.select('SELECT $colList FROM $escaped;');
          if (rows.isEmpty) continue;
          final placeholders = List.filled(copyCols.length, '?').join(', ');
          final stmt = stageDb.prepare(
            'INSERT INTO $escaped ($colList) VALUES ($placeholders);',
          );
          try {
            for (final row in rows) {
              stmt.execute(row.values);
            }
          } finally {
            stmt.close();
          }
        }
        if (hasDstSeq && copiedTables.isNotEmpty) {
          // Only update sqlite_sequence rows for tables copied from source so
          // destination-only AUTOINCREMENT tables keep their sequence history.
          final srcSeqMap = <String, Object?>{};
          if (hasSrcSeq) {
            for (final row in oldDb.select('SELECT name, seq FROM sqlite_sequence;')) {
              srcSeqMap[row['name'] as String] = row['seq'];
            }
          }
          final delStmt = stageDb.prepare(
            'DELETE FROM sqlite_sequence WHERE name = ?;',
          );
          final insStmt = stageDb.prepare(
            'INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?);',
          );
          try {
            for (final table in copiedTables) {
              delStmt.execute([table]);
              if (srcSeqMap.containsKey(table)) {
                insStmt.execute([table, srcSeqMap[table]]);
              }
            }
          } finally {
            delStmt.close();
            insStmt.close();
          }
        }
        for (final trig in dstTriggers) {
          stageDb.execute(trig.sql);
        }
        stageDb.execute('COMMIT;');
        inTx = false;
      } catch (_) {
        if (inTx) {
          try {
            stageDb.execute('ROLLBACK;');
          } catch (_) {}
        }
        rethrow;
      } finally {
        stageDb.execute('PRAGMA foreign_keys = ON;');
      }

      final fkViolations = stageDb.select('PRAGMA foreign_key_check;');
      if (fkViolations.isNotEmpty) {
        throw StateError(
          'Foreign key violations after persisting ephemeral database: $fkViolations',
        );
      }

      // Fold WAL into the main staged file so atomic rename delivers one
      // self-contained encrypted database file.
      stageDb.execute('PRAGMA wal_checkpoint(TRUNCATE);');
      stageDb.close();
      stageDb = null;
      for (final suffix in const ['-wal', '-shm', '-journal']) {
        final f = File('$stagePath$suffix');
        if (FileSystemEntity.typeSync(f.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }

      // Re-verify target before atomic swap and clean any stale sidecars next
      // to a 0-byte placeholder.
      final recheckType = FileSystemEntity.typeSync(path, followLinks: false);
      if (recheckType == FileSystemEntityType.link ||
          (recheckType == FileSystemEntityType.file &&
              File(path).lengthSync() > 0)) {
        throw StateError('Target database appeared concurrently at $path');
      }
      for (final suffix in const ['-wal', '-shm', '-journal']) {
        final f = File('$path$suffix');
        if (FileSystemEntity.typeSync(f.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }

      File(stagePath).renameSync(path);
      renamedTarget = true;

      // Re-open the committed file with the persisted key to prove readability.
      newDb = _openKeyed(path, key);
    } catch (_) {
      stageDb?.close();
      newDb?.close();
      deleteWithSidecars(stagePath);
      if (renamedTarget) deleteWithSidecars(path);
      rethrow;
    } finally {
      key.fillRange(0, key.length, 0);
    }

    SqliteStore._disposeStatements(oldDb);
    SqliteStore.invalidateAllCaches();
    _db = newDb;
    _path = path;
    _ephemeral = false;
    oldDb.close();
    await _StoreSecret.removeLegacy();
    return newDb;
  }

  /// Opens an unencrypted in-memory database, for tests.
  ///
  /// No key: a test that has to reach the platform vault is a test that cannot
  /// run on a bare CI machine.
  @visibleForTesting
  static Database openInMemory() {
    if (_db != null || _opening != null) {
      throw StateError('SqliteDb is already open or opening');
    }
    final db = sqlite3.openInMemory();
    db.execute('''
CREATE TABLE IF NOT EXISTS kv (
  store      TEXT    NOT NULL,
  key        TEXT    NOT NULL,
  value      TEXT    NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (store, key)
) WITHOUT ROWID;
''');
    _db = db;
    _path = null;
    _ephemeral = false;
    return db;
  }

  static Future<void> close() async {
    final opening = _opening;
    if (opening != null) {
      try {
        await opening;
      } catch (_) {}
    }
    final db = _db;
    if (db != null) {
      SqliteStore._disposeStatements(db);
      db.close();
    }
    _db = null;
    _path = null;
    _ephemeral = false;
  }

  /// Rewrites the file without its free pages.
  ///
  /// What `box.compact()` was for, except that it is one call for the whole
  /// app rather than one per store — there is one file now.
  static void vacuum() => instance.execute('VACUUM;');

  /// Size of the database on disk, or 0 before it is opened or in memory.
  static Future<int> size() async {
    final path = _path;
    if (path == null) return 0;
    final file = File(path);
    if (!await file.exists()) return 0;

    // The WAL holds committed pages that have not been checkpointed back, so
    // the main file alone understates what the app is actually using.
    var total = await file.length();
    for (final suffix in const ['-wal', '-shm']) {
      final side = File('$path$suffix');
      if (await side.exists()) total += await side.length();
    }
    return total;
  }

  static String _hex(Uint8List bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}

/// The store of SQLite.
///
/// It implements [KvStore]. Values are JSON, so what comes back out of [get] is
/// what `jsonDecode` produces — a `Map`, a `List` or a primitive — and the
/// `fromObj` hook every caller already passes is what turns it back into a
/// model. That is the same path [HiveStore] used for anything without a
/// `TypeAdapter`, now the only path.
class SqliteStore extends KvStore {
  /// Constructor.
  SqliteStore(
    String name, {
    super.lastUpdateTsKey,
    super.updateLastUpdateTsOnClear,
    super.updateLastUpdateTsOnRemove,
    super.updateLastUpdateTsOnSet,
  }) : super(name: name) {
    _stores.add(WeakReference(this));
  }

  static final _stores = <WeakReference<SqliteStore>>{};

  static void _disposeStatements(Database db) {
    for (final reference in _stores.toList()) {
      final store = reference.target;
      if (store == null) {
        _stores.remove(reference);
        continue;
      }
      if (!identical(store._stmtsFor, db)) continue;
      for (final statement in store._stmts.values) {
        statement.close();
      }
      store._stmts.clear();
      store._stmtsFor = null;
    }
    if (identical(_sharedCacheDb, db)) {
      _sharedCacheDb = null;
      _sharedCaches.clear();
    }
  }

  Database get _db => SqliteDb.instance;

  final _listeners = _StoreListenerManager();

  /// Statements kept across calls, rebuilt when the database changes under
  /// them.
  ///
  /// Preparing one is most of what a read costs — measured at 5.5us per read
  /// against 0.8us for a statement that is reused — and a property read happens
  /// inside `build`, where under Hive it was a lookup in an in-memory map.
  ///
  /// Rebuilt rather than disposed on change: sqlite3 disposes a database's
  /// statements along with it, so the old ones are already gone and disposing
  /// them a second time would throw. A store outlives any number of
  /// open/close cycles, which is why this cannot assume one database for ever.
  /// Sentinel marking a key confirmed absent in SQLite so repeated reads of
  /// unset optional settings do not hit FFI + ChaCha20 decryption every frame.
  static const _kAbsent = Object();

  /// Monotonic generation bumped on transaction rollback or direct SQL writes
  /// to `kv` so every [SqliteStore] drops stale entries automatically.
  static int _cacheGeneration = 0;

  /// Current cache generation, exposed for auxiliary SQLite stores that keep
  /// in-memory caches and must invalidate on rollback or global invalidation.
  static int get cacheGeneration => _cacheGeneration;

  /// Process-wide cache shared across all [SqliteStore] instances that address
  /// the same `(Database, store.name)` pair — so a migration or helper holding
  /// a fresh `SqliteStore('setting')` never leaves `Stores.setting` stale.
  static Database? _sharedCacheDb;
  static int _sharedCacheGen = -1;
  static final Map<String, Map<String, Object?>> _sharedCaches = {};

  /// Invalidates in-memory caches across all [SqliteStore] instances.
  ///
  /// Call after writing or deleting rows in `kv` via raw SQL outside
  /// [SqliteStore] methods (for example during schema migrations or restore).
  static void invalidateAllCaches() {
    _cacheGeneration++;
    _sharedCaches.clear();
  }

  Map<String, Object?> _ensureCache() {
    final db = _db;
    if (!identical(db, _sharedCacheDb) || _sharedCacheGen != _cacheGeneration) {
      _sharedCaches.clear();
      _sharedCacheDb = db;
      _sharedCacheGen = _cacheGeneration;
    }
    return _sharedCaches.putIfAbsent(name, () => {});
  }

  /// Stores [encoded] JSON or an immutable scalar directly so collections are
  /// freshly decoded per read (preventing caller mutation from poisoning the
  /// cache) while booleans, numbers, and strings avoid `json.decode` entirely.
  static Object? _cacheEntryForDecoded(Object? decoded, String encoded) =>
      decoded == null ||
          decoded is bool ||
          decoded is int ||
          decoded is double ||
          decoded is String
      ? decoded
      : _CachedJson(encoded);

  final Map<String, PreparedStatement> _stmts = {};
  Database? _stmtsFor;

  PreparedStatement _stmt(String sql) {
    final db = _db;
    if (!identical(db, _stmtsFor)) {
      _stmts.clear();
      _stmtsFor = db;
    }
    return _stmts[sql] ??= db.prepare(sql);
  }

  static const _sqlGet = 'SELECT value FROM kv WHERE store = ? AND key = ?;';
  static const _sqlSet =
      'INSERT INTO kv (store, key, value, updated_at) VALUES (?, ?, ?, ?) '
      'ON CONFLICT (store, key) DO UPDATE SET '
      'value = excluded.value, updated_at = excluded.updated_at;';
  static const _sqlKeys = 'SELECT key FROM kv WHERE store = ?;';
  static const _sqlAll = 'SELECT key, value FROM kv WHERE store = ?;';
  static const _sqlRemove = 'DELETE FROM kv WHERE store = ? AND key = ?;';

  /// Opens the shared database, if it is not open yet.
  ///
  /// **Await this once before constructing or initialising anything that reads
  /// the database**, rather than relying on a store's own [init] to do it as a
  /// side effect. A store that touches [SqliteDb.instance] synchronously — one
  /// creating its own tables, say — cannot be started in the same
  /// `Future.wait` batch as the stores that are still opening the file: the
  /// batch's elements are all *invoked* before any of them is awaited, so it
  /// would reach a database that is still null.
  ///
  /// [dir] defaults to [Paths.storeDir], where the boxes were too.
  static Future<void> openDatabase({String? dir}) async {
    if (SqliteDb.isOpen) return;
    final path = dir ?? await Paths.storeDir;
    await SqliteDb.open(path);
  }

  /// Kept so a store can still be brought up on its own.
  ///
  /// Does nothing beyond [openDatabase]: a K-V store owns no schema of its
  /// own, every row of every store lives in the one `kv` table.
  Future<void> init({String? dir}) => openDatabase(dir: dir);

  @override
  T? get<T extends Object>(String key, {StoreFromObj<T>? fromObj}) {
    final cache = _ensureCache();
    final Object? val;
    if (cache.containsKey(key)) {
      final entry = cache[key];
      if (identical(entry, _kAbsent)) return null;
      if (entry is _CachedJson) {
        try {
          val = json.decode(entry.raw);
        } catch (e) {
          dprintWarn('get("$key")', 'stored value is not JSON: $e');
          return null;
        }
      } else {
        val = entry;
      }
    } else {
      final rows = _stmt(_sqlGet).select([name, key]);
      if (rows.isEmpty) {
        cache[key] = _kAbsent;
        return null;
      }
      final raw = rows.first['value'] as String;
      try {
        val = json.decode(raw);
      } catch (e) {
        dprintWarn('get("$key")', 'stored value is not JSON: $e');
        return null;
      }
      cache[key] = _cacheEntryForDecoded(val, raw);
    }

    if (val is T) return val;
    if (val == null) return null;

    if (fromObj != null) {
      try {
        final converted = fromObj(val);
        if (converted is T) return converted;
      } catch (_) {
        dprintWarn('get("$key")', 'fromObj failed for key "$key"');
      }
    }

    dprintWarn('get("$key")', 'is: ${val.runtimeType}');
    return null;
  }

  @override
  bool set<T extends Object>(
    String key,
    T val, {
    StoreToObj<T>? toObj,
    bool? updateLastUpdateTsOnSet,
  }) {
    final shouldRecord = updateLastUpdateTsOnSet ?? this.updateLastUpdateTsOnSet;
    return _setSingle(
      key,
      val,
      toObj: toObj,
      recordEdit: shouldRecord,
      stampLastUpdateTs: shouldRecord,
    );
  }

  bool _setSingle<T extends Object>(
    String key,
    T val, {
    StoreToObj<T>? toObj,
    required bool recordEdit,
    required bool stampLastUpdateTs,
    bool notify = true,
  }) {
    final Object? raw;
    if (toObj != null) {
      raw = toObj(val);
      if (raw == null) {
        dprintWarn('set("$key")', 'toObj returned null');
        return false;
      }
    } else {
      raw = val;
    }

    final String encoded;
    try {
      encoded = json.encode(raw, toEncodable: _toEncodable);
    } catch (e) {
      dprintWarn('set("$key")', 'not JSON-encodable (${raw.runtimeType}): $e');
      return false;
    }

    try {
      _write(
        () {
          _stmt(_sqlSet).execute([name, key, encoded, SyncClock.now()]);
          // Publish cache immediately after SQL mutation and before `_edited`
          // so hook-driven reads see the new value and nested writes remain
          // authoritative. Transaction rollback invalidates caches in `transact`.
          _ensureCache()[key] = _cacheEntryForDecoded(raw, encoded);
        },
        recordEdit ? {key: encoded} : const {},
      );
    } catch (e) {
      dprintWarn('set("$key")', 'write failed: $e');
      return false;
    }

    if (stampLastUpdateTs) updateLastUpdateTs(key: key);
    if (notify) _listeners.notify(key);
    return true;
  }

  /// Runs [write] and reports [edits] to [KvStore.onEdit] as one transaction:
  /// an edit is in the store only once it is recorded, and a failed record
  /// undoes the write.
  void _write(void Function() write, Map<String, String?> edits) {
    if (edits.isEmpty || KvStore.onEdit == null) return write();
    transact(() {
      write();
      edits.forEach(_edited);
    });
  }

  @override
  bool setAll<T extends Object>(
    Map<String, T> map, {
    StoreToObj<T>? toObj,
    bool? updateLastUpdateTsOnSet,
  }) {
    if (map.isEmpty) return true;
    final shouldRecord = updateLastUpdateTsOnSet ?? this.updateLastUpdateTsOnSet;
    if (map.length == 1) {
      final entry = map.entries.first;
      return set(
        entry.key,
        entry.value,
        toObj: toObj,
        updateLastUpdateTsOnSet: shouldRecord,
      );
    }
    final writtenKeys = <String>[];
    final ok = transact(() {
      for (final entry in map.entries) {
        final res = _setSingle(
          entry.key,
          entry.value,
          toObj: toObj,
          recordEdit: shouldRecord,
          stampLastUpdateTs: false,
          notify: false,
        );
        if (!res) {
          dprintWarn('setAll()', 'failed to set ${entry.key}');
          return false;
        }
        writtenKeys.add(entry.key);
      }
      return true;
    });
    if (writtenKeys.isNotEmpty) {
      if (shouldRecord) {
        final ts = SyncClock.now();
        updateLastUpdateTsOf({for (final k in writtenKeys) k: ts});
      }
      // Deliver notifications only after the savepoint has been released so
      // rolled-back writes never notify, while committed earlier entries in a
      // partial batch still notify.
      writtenKeys.forEach(_listeners.notify);
    }
    return ok;
  }

  @override
  Set<String> keys({
    bool includeInternalKeys = StoreDefaults.defaultIncludeInternalKeys,
  }) {
    final rows = _stmt(_sqlKeys).select([name]);
    final set_ = <String>{};
    for (final row in rows) {
      final key = row['key'] as String;
      if (!includeInternalKeys && isInternalKey(key)) continue;
      set_.add(key);
    }
    return set_;
  }

  @override
  bool remove(String key, {bool? updateLastUpdateTsOnRemove}) {
    updateLastUpdateTsOnRemove ??= this.updateLastUpdateTsOnRemove;
    try {
      _write(
        () {
          _stmt(_sqlRemove).execute([name, key]);
          _ensureCache()[key] = _kAbsent;
        },
        updateLastUpdateTsOnRemove ? {key: null} : const {},
      );
    } catch (e) {
      dprintWarn('remove("$key")', 'write failed: $e');
      return false;
    }
    if (updateLastUpdateTsOnRemove) updateLastUpdateTs(key: key);
    _listeners.notify(key);
    return true;
  }

  /// Empties the store of everything the user put in it.
  ///
  /// Internal keys stay. They are this build's own bookkeeping — which
  /// migrations have run, when each key last changed — and none of it is what
  /// somebody means by "clear this". `lastUpdateTs` was already being read out
  /// and put back for that reason; the rule is the same for every internal key,
  /// and applying it to only one of them is what let a "delete all settings"
  /// erase a migration's "already done" marker and have it run a second time
  /// over the data that replaced it.
  @override
  Future<bool> clear({bool? updateLastUpdateTsOnClear}) =>
      _serializeLastUpdateTsMutation(() async {
        final cleared = keys();
        final shouldUpdateLastUpdateTs =
            updateLastUpdateTsOnClear ?? this.updateLastUpdateTsOnClear;
        if (cleared.isNotEmpty) {
          // By key rather than one predicate: `_` is a wildcard in `LIKE`, and
          // the internal prefixes both start with one.
          final placeholders = List.filled(cleared.length, '?').join(', ');
          // Recorded with the delete, before any await: a `set` of a cleared
          // key in between is then recorded after its removal, not before.
          try {
            _write(
              () {
                _db.execute(
                  'DELETE FROM kv WHERE store = ? AND key IN ($placeholders);',
                  [name, ...cleared],
                );
                final cache = _ensureCache();
                for (final key in cleared) {
                  cache[key] = _kAbsent;
                }
              },
              shouldUpdateLastUpdateTs ? {for (final key in cleared) key: null} : const {},
            );
          } catch (e) {
            dprintWarn('clear()', 'write failed: $e');
            return false;
          }
          cleared.forEach(_listeners.notify);
        }

        if (shouldUpdateLastUpdateTs &&
            !await _updateLastUpdateTs(key: null)) {
          return false;
        }
        return true;
      });

  /// One query for the whole store.
  ///
  /// The base class reads each key in turn, which was free over a Hive box and
  /// is a prepared-statement round trip each here.
  @override
  Map<String, Object?> getAllMap({
    bool includeInternalKeys = StoreDefaults.defaultIncludeInternalKeys,
  }) {
    final rows = _stmt(_sqlAll).select([name]);
    final map = <String, Object?>{};
    for (final row in rows) {
      final key = row['key'] as String;
      if (!includeInternalKeys && isInternalKey(key)) continue;
      try {
        map[key] = json.decode(row['value'] as String);
      } catch (e) {
        dprintWarn('getAllMap()', 'stored value for "$key" is not JSON: $e');
      }
    }
    return map;
  }

  @override
  Map<String, T> getAllMapTyped<T extends Object>({
    bool includeInternalKeys = StoreDefaults.defaultIncludeInternalKeys,
    StoreFromObj<T>? fromStr,
  }) {
    final keys = this.keys(includeInternalKeys: includeInternalKeys);
    final map = <String, T>{};
    for (final key in keys) {
      final val = get(key);
      if (val is T) {
        map[key] = val;
        continue;
      }
      if (val is String) {
        try {
          final converted = fromStr?.call(val);
          if (converted is T) {
            map[key] = converted;
            continue;
          }
        } catch (e) {
          dprintWarn('getAllMapTyped()', 'convert `$key`: $e');
        }
      }
    }
    return map;
  }

  /// Runs [body] as one transaction.
  ///
  /// Every write is otherwise its own commit, which for a bulk one — restoring
  /// a backup, importing a device's data — means a durability barrier per key
  /// and a half-applied result if the process dies part way. This is the reason
  /// the stores share one database file, so it is worth actually using.
  ///
  /// Not reentrant: SQLite has no nested transactions without savepoints, and
  /// nothing here needs them.
  static int _transactDepth = 0;

  static T transact<T>(T Function() body) {
    final db = SqliteDb.instance;
    // Savepoints rather than `BEGIN`/`COMMIT`, so this nests. The outermost
    // one starts a transaction and releasing it commits, which is the same
    // thing `BEGIN`/`COMMIT` did — but an inner call is now a nested unit
    // instead of "cannot start a transaction within a transaction". Without
    // that, anything wanting to be atomic could only be used where no caller
    // had already opened a transaction, which is not a property a store method
    // can know about itself.
    final name = 'fl_tx_${_transactDepth++}';
    db.execute('SAVEPOINT $name;');
    try {
      final result = body();
      db.execute('RELEASE $name;');
      return result;
    } catch (_) {
      try {
        db.execute('ROLLBACK TO $name;');
        // `ROLLBACK TO` undoes the work but leaves the savepoint standing.
        db.execute('RELEASE $name;');
      } catch (_) {
        // Some errors make SQLite roll the whole transaction back on their
        // own, taking the savepoint with it. Nothing left to undo.
      }
      invalidateAllCaches();
      rethrow;
    } finally {
      _transactDepth--;
    }
  }

  /// The keys written in this store, as they are written.
  ///
  /// Only writes that went through this store: it is the store that reports
  /// them, not the database. Nothing else can reach the rows, so that is every
  /// write — but it is worth knowing which of the two this is.
  Stream<String> watch() => _listeners.stream;

  /// Tells [keys]' listeners they changed after dropping any cached entries
  /// for those keys: for rows written to `kv` outside this store (a merge's
  /// own SQL).
  void notifyKeys(Iterable<String> keys) {
    final list = keys.toList(growable: false);
    if (list.isEmpty) return;
    final cache = _sharedCaches[name];
    if (cache != null) {
      for (final key in list) {
        cache.remove(key);
      }
    }
    list.forEach(_listeners.notify);
  }

  /// A property of the [SqliteStore].
  SqliteProp<T> property<T extends Object>(
    String key, {
    T? defaultValue,
    bool updateLastModified = true,
    StoreFromObj<T>? fromObj,
    StoreToObj<T>? toObj,
  }) {
    return SqliteProp<T>(
      this,
      key,
      updateLastUpdateTsOnSetProp: updateLastModified,
      fromObj: fromObj,
      toObj: toObj,
    );
  }

  SqlitePropDefault<T> propertyDefault<T extends Object>(
    String key,
    T defaultValue, {
    bool updateLastModified = StoreDefaults.defaultUpdateLastUpdateTs,
    StoreFromObj<T>? fromObj,
    StoreToObj<T>? toObj,
  }) {
    return SqlitePropDefault<T>(
      this,
      key,
      defaultValue,
      updateLastUpdateTsOnSetProp: updateLastModified,
      fromObj: fromObj,
      toObj: toObj,
    );
  }

  SqlitePropDefault<List<T>> listProperty<T extends Object>(
    String key, {
    List<T> defaultValue = const [],
    bool updateLastModified = StoreDefaults.defaultUpdateLastUpdateTs,
    StoreFromObj<List<T>>? fromObj,
    StoreToObj<List<T>>? toObj,
  }) {
    return SqlitePropDefault<List<T>>(
      this,
      key,
      defaultValue,
      updateLastUpdateTsOnSetProp: updateLastModified,
      fromObj: fromObj ?? (obj) => List<T>.from(obj as Iterable),
      toObj: toObj,
    );
  }

  /// Turns the values `jsonEncode` cannot take on its own into ones it can.
  ///
  /// Enums by name rather than index: an index silently changes meaning when a
  /// case is inserted, and these values outlive the build that wrote them.
  /// Everything else falls through to `toJson()`, which is what `jsonEncode`
  /// would have called anyway.
  static Object? _toEncodable(Object? value) {
    if (value is Enum) return value.name;
    return (value as dynamic).toJson();
  }
}

/// A property of the [SqliteStore].
class SqliteProp<T extends Object> extends StoreProp<T> {
  @override
  final SqliteStore store;

  SqliteProp(
    this.store,
    super.key, {
    super.updateLastUpdateTsOnSetProp,
    super.fromObj,
    super.toObj,
  });

  /// {@template sqlite_store_fn_backward_compatibility}
  /// It's preserved for backward compatibility.
  /// {@endtemplate}
  T? fetch() => get();

  /// {@macro sqlite_store_fn_backward_compatibility}
  void put(T value) => set(value);

  void delete() => remove();

  @override
  ValueListenable<T?> listenable() => SqlitePropListenable<T>(this, key);
}

final class SqlitePropDefault<T extends Object> extends StorePropDefault<T>
    implements SqliteProp<T> {
  @override
  final SqliteStore store;

  SqlitePropDefault(
    this.store,
    super.key,
    super.defaultValue, {
    super.updateLastUpdateTsOnSetProp,
    super.fromObj,
    super.toObj,
  });

  @override
  ValueListenable<T> listenable() =>
      SqlitePropDefaultListenable<T>(this, key, defaultValue);

  @override
  T fetch() => get();

  @override
  void put(T value) => set(value);

  @override
  void delete() => remove();
}

/// Fans one store's writes out to the widgets watching individual keys.
///
/// Hive had `box.watch()` to subscribe to; SQLite has no change feed, so the
/// store reports its own writes. That makes this exact rather than eventual —
/// and it also means a write that bypasses [SqliteStore] is invisible here,
/// which is why nothing outside the store is given the [Database].
class _StoreListenerManager {
  final Map<String, Set<VoidCallback>> _keyListeners = {};

  StreamController<String>? _all;

  /// Every key written in this store, for watchers that care that *something*
  /// changed rather than about one key. What `box.watch()` was.
  Stream<String> get stream => (_all ??= StreamController<String>.broadcast())
      .stream;

  void notify(String key) {
    _all?.add(key);

    final callbacks = _keyListeners[key];
    if (callbacks == null) return;
    // Over a copy: a callback is allowed to remove itself, and several do.
    // One that throws is reported, as a ChangeNotifier's is: the write is
    // done, and the others are still told of it.
    for (final callback in List<VoidCallback>.of(callbacks)) {
      try {
        callback();
      } catch (e, s) {
        FlutterError.reportError(FlutterErrorDetails(exception: e, stack: s, library: 'fl_lib store', context: ErrorDescription('telling a listener of "$key"')));
      }
    }
  }

  void addListener(String key, VoidCallback listener) {
    _keyListeners.putIfAbsent(key, () => {}).add(listener);
  }

  void removeListener(String key, VoidCallback listener) {
    final callbacks = _keyListeners[key];
    if (callbacks == null) return;
    callbacks.remove(listener);
    if (callbacks.isEmpty) _keyListeners.remove(key);
  }
}

class _CachedJson {
  const _CachedJson(this.raw);
  final String raw;
}

class SqlitePropListenable<T extends Object> extends ValueListenable<T?> {
  SqlitePropListenable(this.prop, this.key);

  final SqliteProp<T> prop;
  final String key;

  @override
  void addListener(VoidCallback listener) =>
      prop.store._listeners.addListener(key, listener);

  @override
  void removeListener(VoidCallback listener) =>
      prop.store._listeners.removeListener(key, listener);

  @override
  T? get value => prop.get();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other.runtimeType == runtimeType &&
          other is SqlitePropListenable<T> &&
          identical(other.prop.store, prop.store) &&
          other.key == key &&
          other.prop.fromObj == prop.fromObj;

  @override
  int get hashCode =>
      Object.hash(runtimeType, identityHashCode(prop.store), key, prop.fromObj);
}

class SqlitePropDefaultListenable<T extends Object> extends ValueListenable<T> {
  SqlitePropDefaultListenable(this.prop, this.key, this.defaultValue);

  final SqlitePropDefault<T> prop;
  final String key;
  T defaultValue;

  @override
  void addListener(VoidCallback listener) =>
      prop.store._listeners.addListener(key, listener);

  @override
  void removeListener(VoidCallback listener) =>
      prop.store._listeners.removeListener(key, listener);

  @override
  T get value => prop.get();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other.runtimeType == runtimeType &&
          other is SqlitePropDefaultListenable<T> &&
          identical(other.prop.store, prop.store) &&
          other.key == key &&
          other.defaultValue == defaultValue &&
          other.prop.fromObj == prop.fromObj;

  @override
  int get hashCode => Object.hash(
    runtimeType,
    identityHashCode(prop.store),
    key,
    defaultValue,
    prop.fromObj,
  );
}
