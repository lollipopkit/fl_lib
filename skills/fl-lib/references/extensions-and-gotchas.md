# Extensions, Models, Removed APIs & Maintenance

## 1. Key Extensions

### `BuildContext` (`ctx/common.dart`, `ctx/color.dart`, `ctx/l10n.dart`, `ctx/motion.dart`)
- Navigation: `context.popSheet([result])` (root navigator; falls back to `SheetX.topSheet` if unmounted), `context.pop([result])` (checks `canPop`), `context.canPop`, `context.route`, `context.stillOnPage`.
- Theme & media: `context.theme`, `context.isDark` (`theme.brightness == Brightness.dark`), `context.mediaQuery`, `context.windowSize` (`MediaQuery.sizeOf`), `context.isRTL`, `context.libL10n`, `context.setLibL10n()`.
- Motion: `context.motion(Duration full)` (100ms when animations disabled), `context.reduceMotion`.
- Responsive: `context.responsiveBreakpoints`, `context.isMobile`, `context.isDesktop` (do not use for two-pane splits — use `AdaptivePanes.kSplitWidth`).
- **Caveat on `context.colors.bg` / `.text`**: backed by `DynColor` (`BrightnessRelated`), which calls `MediaQuery.platformBrightnessOf(context)` (OS brightness, ignoring in-app `ThemeMode`). Prefer `Theme.of(context).colorScheme`.
- State mixins/extensions: `contextSafe`, `setStateSafe(() {})`, `refSafe` (on `ConsumerState`).

### `Widget` (`widget.dart`, `secondary_tap.dart`)
- `.cardx` -> `CardX(child: this)`
- `.paddingAll(v)`, `.paddingSymmetric({horizontal, vertical})`, `.paddingOnly(...)`, `.expanded({flex})`, `.center()`, `.align(...)`, `.sized({width, height})`, `.sliver()`.
- `.onSecondary(void Function(Offset at)?)` & `asSecondary(VoidCallback?)` — right-click / secondary-tap on `onSecondaryTapUp` across all platforms (including iPad trackpad & Android mouse), `excludeFromSemantics: true`.
- **Caveat on `.tap(...)`**: throttles `onTap` with a shared global default ID (`'default'`, 377ms) — tapping two different `.tap` widgets within 377ms drops the second tap. Also hardcodes `BorderRadius.circular(17)` when `clip: true` (vs `CardX`'s 13px). Use `InkWell` or `Btn` when exact radius or independent tap handling matters.

### Reactive Nodes (`obj.dart`, `rnode.dart`)
- `val.vn` -> `VNode<T>` (extends `RNode implements ValueNotifier<T>`), `nvn<T>()` -> `VNode<T?>(null)`.
- `valueListenable.listenVal((v) => ...)` -> `ValBuilder<T>`; `rnode.listen(() => ...)` -> `ListenBuilder`.
- **Caveats**:
  - `.vn` allocates a new `VNode` on every access — store in a `final` field, never call inside `build()`.
  - `VNode.value = x` **always** notifies listeners (no `==` short-circuit, unlike Flutter `ValueNotifier`).
  - `RNode.notify()` iterates `_listeners` directly — do not add/remove listeners inside a listener callback.

### Data & Formatting Extensions
- `NumX` / `BigIntX` / `IntX`: `.bytes2Str`, `.kb2Str`, `.secondsToDuration()`, `.tsToDateTime` (> 1e12 ms, else s).
- `String`: `.selfNotEmptyOrNull`, `.capitalize`, `.uint8List` (UTF-8 encode), `.fromColorHex*`, `.launchUrl()`, `.joinPath(...)`, `.getFileName({withoutExtension})`, `.parseDateTime()`, `.parseTimestamp()` (ms), `.imageProvider` / `.getImageProvider(...)`.
  - **Caveats**: `.isUrl` only checks `Uri.tryParse != null` (accepts plain words); `"1".parseNum<double>()` returns `null` on native Dart; `RandomStr.generate` ignores `lowerCase`/`charsSet` params.
- `DateTime` / `Duration`: `.hourMinute`, `.ymd()`, `.hms()`, `.hm()`, `.ymdhms()`, `.toAgoStr`, `DateTimeX.timestamp`.
  - **Caveat**: `DateTime.simple()` compares only `day == yesterday.day` without checking month/year — avoid for dates older than a few days.
- `ListX` / `IterX` / `OrderX`:
  - `.joinWith(sep, [self = true])` and `.combine(other, [self = true])` **mutate in place by default** — pass `self: false` on immutable/fixed lists.
  - `.firstOrNull`, `.lastOrNull`, `.firstWhereOrNull`, `.lastWhereOrNull`, `.nullOrEmpty` (conflicts with `package:collection` if both imported).
  - `OrderX`: `.move(oldIdx, newIdx, {property, onMove})`, `.moveByItem(...)`, `.reorder(...)`.
- `ColorX`: `.toHex`, `.toHexRGB`, `.alpha255`/`.red255`/`.green255`/`.blue255`, `.isBrightColor`, `+`/`-` brightness shift.
- `LocaleX`: `.code`, `.nativeName`, `'zh_CN'.toLocale`.
- `FileX` / `Uint8ListX`: `file.mimeType`, `bytes.string`, `bytes.md5Sum`, `bytes.save({compress})`.
- `ThemeDataX`: `.toAmoled` (preserves child theme radii/padding, keeps `bottomSheetTheme` opaque black).

## 2. Models & Mixins

- `FnRes<T> = (T? v, Object? e)` with `.ok`, `.map`, `Resx.tryCatch`, `Resx.tryCatchSync`.
- `Err<T extends Enum>` — value-equality error base class (`(runtimeType, type, message)`).
- `AfterLayoutMixin` — runs `afterFirstLayout(context)` after first frame if `mounted`.
- Avoid `GlobalRef` (single global slot, cleared when any mixed-in widget disposes) and `AsyncQueue` (accepts already-started `FutureOr` and stalls permanently if a task throws).

## 3. Removed or Deprecated APIs (Do Not Use)

| API | Status | Replacement |
| --- | --- | --- |
| `showRoundDialog`, `showLoadingDialog`, `showPwdDialog`, `showPickDialog` | **Removed** | `showSheet`, `showLoadingSheet`, `showPwdSheet`, `showPickSheet` |
| `Split`, `SplitViewNavigator` | **Removed** | `AdaptivePanes`, `PaneScope`, `NestedNavigator` |
| `Turnstile`, `MultiList`, `kOuterPadding` | **Removed** | `MasonryList` / `PageColumns` |
| `context.showSnackBar*` | **Deprecated** | `Toast.show` / `.success` / `.error` / `.warn` |
| `PopupMenu<T>` | **Legacy (TODO remove)** | `ContextMenuButton` / `showContextMenu` |
| `PromptSheet` | **Legacy alias** | `SheetScaffold` |
| `HiveStore` | **Legacy (TODO remove)** | `SqliteStore` / `SqliteDb` |
| `Cryptor` (`LKFL_ENC`) | **Legacy read-compat** | `AgeCryptor` |
| `PrefProps.webdavPwd`, `bakPwd` | **Deprecated/legacy** | `SecureStoreProps.*` |

Note: `AdaptiveReorderableList<T>` still exists and is exported.

## 4. Maintaining `fl_lib` Itself

- **Exports**: Maintain `lib/fl_lib.dart` directly, preserving manual `show`/`hide` exports (`src/core/lkc/auth.dart hide LkcIdp`, `src/rust/api/*.dart`) and `src/view/component_styles.dart`.
- **Theme exports**: Edit `lib/theme.dart` for `src/theme/**`.
- **Optional scanner package**: `packages/fl_lib_scan/` (`BarcodeScannerPage`); if consumed via `git:` instead of a submodule, pin both `fl_lib` and `fl_lib_scan` to the same 40-char commit SHA.
- **Lints**: `packages/fl_lib_lints/` (`analysis_server_plugin`). A component that replaces a raw widget gets a row in `SKILL.md`'s replacement map and an entry in `lib/src/raw.dart`; `dart test` there compares the two. Its `analyzer` constraint moves with the Dart SDK.
- **Codegen & checks**:
  - Localization: edit `lib/generated/l10n/source/app_*.arb`, then run `flutter gen-l10n`.
  - Freezed / Riverpod / JSON: `dart run build_runner build --delete-conflicting-outputs`.
  - Rust FFI: configured in `flutter_rust_bridge.yaml` (`rust/ffi/` -> `lib/src/rust/`).
  - Verify with `flutter analyze` and `flutter test`.
