# Core, Startup, Storage, Sync, LKC & Platform Utils

## 1. Initialization Order

Simple apps with default paths can call `await Inits.initFlLibMain(appName: '...', bakName: '...')`, which runs:
1. `Logger.root` -> `DebugProvider.addLog` + `dprint`
2. `Paths.init(appName, bakName: bakName)`
3. `PrefStore.shared.init()`
4. `SecureStoreProps.migrateLegacyPrefs()`
5. `GistRs.initShared()` & `Webdav.initShared()`
6. `Hive.initFlutter()`

**Important**: `initFlLibMain` does **not** initialize `FlRust`, `SqliteStore`, `CrashLog`, `SyncKeyring`, or `SyncRecorder`. Also `Paths` fields are `static late final` — if your app passes custom `Paths.init(...)` arguments (`dirs`, `fileInUserDocuments`, `iosFilesApp`), do **not** call `initFlLibMain`; initialize manually in this exact order:

```dart
CrashLog.handleErrors();                                    // 1. Earliest possible
await Paths.init(appName, bakName: ..., dirs: ..., iosFilesApp: ...); // 2. Paths
await CrashLog.attach(logDir);                              // 3. Flush pending crash logs
Diag.install(LocalDiagnosticsSink());                       // 4. Diagnostics sink(s)
await PrefStore.shared.init();                              // 5. Prefs + legacy migration
await SecureStoreProps.migrateLegacyPrefs();
await FlRust.ensureInitialized();                           // 6. Shared Rust FFI (theme/lkc/sync)
await SqliteStore.openDatabase();                           // 7. Encrypted store.db
SyncTables.ensure();                                        // 8. Sync tables & recorder (outside tx)
SyncKeyring.init(label: appName);
SyncRecorder.install(syncedStores);
```

In `MaterialApp`:
- Add `LibLocalizations.delegate` to `localizationsDelegates`.
- Call `context.setLibL10n()` in the root widget (`didChangeDependencies` or `MaterialApp.builder`).
- Wrap the child in `ToastHost` (and `WindowCornerInsets` if using `WindowControls`).

## 2. Storage (`SqliteStore`, `PrefStore`, `SecureStore`)

All key-value stores extend `sealed class KvStore` (`get`, `set`, `setAll`, `keys`, `remove`, `clear`, `getAllMap`, `getAllMapTyped`, `lastUpdateTs`, `isDeviceLocalKey`, `isInternalKey`).

### `SqliteStore` & `SqliteDb` (Primary Encrypted Store)
- Single encrypted SQLite file `store.db` in `Paths.storeDir` using SQLite3MultipleCiphers (`chacha20`), 32-byte key stored in `SecureStoreProps.hivePwd`, WAL + `foreign_keys = ON`.
- Call `await SqliteStore.openDatabase()` once before constructing or reading stores/custom tables via `SqliteDb.instance`.
- **Synchronous reads and writes**: `get`/`set`/`setAll`/`keys`/`remove` return synchronously (`SqliteProp.put`/`delete` are `void`; `clear()` returns `Future<bool>`).
- JSON-encoded values (`Enum` auto-encodes via `.name`; objects via `.toJson()`).
- `SqliteStore.transact(() { ... })` supports nested transactions via `SAVEPOINT`.
- `KvStore.onEdit` fires inside SQLite transactions (used by `SyncRecorder`).
- Recovery helpers: `StoreUnreadableException` (`keyLost` / `keyRejected` / `vaultFailed`), `SqliteDb.setAside(path)`, `SqliteDb.openInMemory()` (tests), `SqliteDb.vacuum()`, `SqliteDb.size()`.

### `PrefStore`
- Singleton `PrefStore.shared` (`await PrefStore.shared.init(prefix: ...)`).
- Uses `AtomicFilePrefs` on Windows/Linux (temp file + flush + atomic rename; isolates corrupt JSON as `.corrupt-<ts>`).
- Properties: `PrefProp<T>` and `PrefPropDefault<T>` with `.listenable()`.
- Built-in `PrefProps`: `lastVer`, `imeSuggestions`, `webdavUrl`, `webdavUser`, `webdavSync`, `icloudSync`, `gistId`, `gistSync`, `syncAppSettings`. (`webdavPwd`, `githubToken`, `bakPwd` are legacy — use `SecureStoreProps`.)

### `SecureStore` & `SecureProp`
- `SecureStore.storage` — local device keychain (`resetOnError: false` on Android; `first_unlock_this_device` on Apple).
- `SecureStore.synced` — iCloud Keychain on Apple (`synchronizable: true`), local elsewhere.
- `SecureStoreProps`: `bakPwd` (`synced` + `legacy: storage`), `hivePwd` (also SQLite master key), `webdavPwd`, `githubToken`, `lkcToken`.
- `SecureProp.read({bool limited = true})` / `write(val, {bool limited = true})`:
  - **Rate limit pitfall**: default `limited: true` enforces 60 reads / 10 writes per 30s (`RateLimitExceededException`). Pass `limited: false` on background sync paths.
- `SecureStore.reset()` explicitly wipes corrupted Android Keystore entries.

### Legacy / Test Stores
- `HiveStore` — retained **only** for migrating legacy `.hive` boxes (`TODO` delete). Do not use for new data.
- `MockStore` — in-memory test stub (`listenable()` does not auto-emit on writes).

## 3. Sync & LK Cloud

### Operation-Log Sync (`sync/log.dart` + Rust `fl_sync_engine`)
- `SyncTables.ensure()` creates `sync_record`, `sync_state`, `sync_passed`.
- `SyncRecorder.install(stores)` hooks `KvStore.onEdit` and assigns a persisted device ID (call outside transactions).
- `SyncRecords` dispatches `SyncOp = ({String c, String id, String h, Object? d})` with LWW by HLC; register custom collections in `SyncRecords.kinds` and relational tables in `SyncRecords.tables`.
- `SyncGroups.define([...])` controls per-category sync toggles.
- `SyncKeyring`: X25519 identity in `SecureStore.synced`, wrapped remotely by `SecureStoreProps.bakPwd`; exposes `passwordMismatch` (`ValueNotifier<Set<String>>`), `ofLkc`, `ofFiles`, `passwordChanged`, `recheck`, `wipe`.
- Drivers:
  - `LkcLogSync` + `LkcSyncWatch` (real-time server log on LK Cloud; supports `sync`, `pull`, `rotateKey`, `reset`, `resetLocal`, `resetRemote`, `syncAndCompact`).
  - `FileLogSync` (segmented log over `WebdavSyncFiles` or `ICloudSyncFiles`).
- Errors mapped via `syncCall`: `SyncPasswordMismatch`, `SyncKeyNotHere`, `SyncPasswordMissing`, `SyncLogTooNew`, `SyncRefused`, `SyncError`.

### Snapshot Sync (`sync/base.dart`)
- `SyncIface<T extends Mergeable, I>` + `RemoteStorage<I>` (`Webdav`, `ICloud`, `GistRs`, `LkcRemoteStorage`) for full-snapshot backup/merge.

### `LkcClient` & `LkcTeamAccount`
- OIDC sign-in via `flutter_appauth` (iOS/Android/macOS) or loopback PKCE (Linux/Windows); Rust `LkcSession` owns all token refresh/revoke.
- `LkcClient`: reactive `user`, `entitlements`, `paywall`, `catalog`, `usage`; methods `init`, `refresh`, `signIn`, `signOut`, `sync(app)`, `teams()`, `registerDevice`, `openCheckout`, `openPortal`, object storage `files`/`upload`/`link`/`deleteFiles`, `conduitKey`, `uptimerCall`.
- `LkcTeamAccount(client)`: manages `lkcAccountKey.<uid>` and `lkcTeamTrust.<uid>` in `SecureStore.synced`.

## 4. Crypto, IDs, Diagnostics & Platform Utils

- **`AgeCryptor`** (preferred, Rust `rage`, off-main-isolate):
  - Passphrase: `AgeCryptor.encrypt(plain, passphrase)` (armored age), `AgeCryptor.decrypt(data, passphrase)` (reads armored/binary age + legacy `LKFL_ENC`; throws `WrongPasswordException` or `FormatException`).
  - X25519: `generateKey()`, `recipientOf(id)`, `encryptTo`, `decryptWith`, `decryptWithAny`.
  - Detection: `isEncrypted(bytes)`, `isEncryptedText(str)`.
- **`Cryptor`**: legacy synchronous AES-256-GCM + PBKDF2 (`LKFL_ENC`). Do not use for new writes.
- **IDs**: `SnowflakeLite.generate()` (base36), `ShortId.generate()` (64-char).
- **Diagnostics**: `Diag.install(sink)` (`LocalDiagnosticsSink`, `FanOutSink`), `Diag.crumb(DiagCategory.nav, ...)`, `Diag.error`, `Diag.tag`, `Diag.flush`. Guard expensive `data` maps with `if (Diag.enabled)`. `CrashLog.handleErrors()` + `CrashLog.attach(dir)` + `CrashLog.flush()`. `Redact.id/host/path/command/error` for public logs.
- **`Paths`**: `Paths.init(appName, {bakName, dirs, fileInUserDocuments = true, iosFilesApp = false})`. Accessing a `PathDir` excluded from `dirs` throws `LateInitializationError`. Call `Paths.ensureFile()` lazily so macOS `~/Documents` permission is not triggered at launch.
- **`Pfs` & platform flags**: `isAndroid`, `isIOS`, `isMacOS`, `isLinux`, `isWindows`, `isWeb`, `isMobile`, `isDesktop`; `Pfs.seperator` (note spelling), `Pfs.isMacSandboxed`, `Pfs.copy`, `Pfs.paste`, `Pfs.pickFile*`, `Pfs.share*`, `Pfs.revealPath`.
- **`CpuArch.current`** (sees through macOS Rosetta to real `arm64`), **`LocalAuth`** (`isAvail`, `go`, `goWithResult`), **`SystemBars.watch`** (iOS 27.1+ bar regions), **`SystemUIs`** (`initDesktopWindow`, `updateTitleBarStyle`, `setTransparentNavigationBar`, `switchStatusBar`), **`WindowStateListener`**.
- **Network / Updates / Misc**: `myDio` (no default timeout), `ProxyHttpOverrides.useSystemProxy()`, `AppUpdateIface.doUpdate` / `AppUpdate`, `DeepLinks`, `BoundedOutputStream` (zip-bomb guard), `Fns.throttle`, `KeyboardCtrlListener`, `FontUtils.loadFrom`, `ChineseThemeData.fixWindowsFont`, `LocaleUtil`, `BuildMode`, `Loggers` / `dprint` / `lprint`.
