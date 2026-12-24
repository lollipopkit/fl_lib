---
name: fl-lib
description: >-
  Use fl_lib (fllib) widgets, bottom sheets, adaptive panes, theme system,
  encrypted SQLite/Pref/Secure stores, log sync, LK Cloud, routing, diagnostics,
  and Dart/Flutter extensions in Flutter apps. Use whenever building or modifying
  UI, forms, dialogs/sheets, navigation, storage, sync, or theming in a project
  that depends on fl_lib, or when maintaining fl_lib itself.
---

# fl_lib

`fl_lib` (`https://github.com/lppcg/fl_lib`) is the shared Flutter UI, storage,
sync, theming, and platform foundation across lollipopkit apps (ServerBox,
Uptimer, FlareMo, GPTBox, etc.).

Prefer source files in the project's `fl_lib` checkout when checking an exact
constructor or recent change. Never fall back to raw Material widgets when
`fl_lib` ships a dedicated component.

## Entrypoints

- `package:fl_lib/fl_lib.dart` — core widgets, sheets, panes, stores, sync, LKC, utils, extensions, built-in pages.
- `package:fl_lib/theme.dart` — opt-in theme package system (`ThemeHost`, `ThemeSettings`, `buildAppTheme`, `AppBackground`, `ThemeStorePage`).
- `package:fl_lib_scan/fl_lib_scan.dart` (`packages/fl_lib_scan`) — optional barcode/QR scanner (`BarcodeScannerPage`), split out to avoid camera permissions in apps that do not scan.

## Material to `fl_lib` Replacement Map

Always prefer the right column in apps using `fl_lib`:

| Raw Material / Custom | Use `fl_lib` instead | Notes |
| --- | --- | --- |
| `Switch` / `SwitchListTile` | `SwitchX` (or `StoreSwitch`) inside `ListTile` | Compact 25pt height without M3 60x40 bloat; let `ListTile.onTap` handle row tap |
| `IconButton` | `Btn.icon(icon: ..., text: tooltip, onTap: ...)` | Consistent `Tooltip`, `onSurfaceVariant` tint, right-click support |
| `TextButton` / `TextButton.icon` | `Btn.text` / `Btn.row` / `Btn.ok` / `Btn.cancel` / `Btnx.*` | `Btn.row` handles unbounded widths safely; `Btn.cancel` pops `null` |
| `TextField` / `TextFormField` | `Input` (or `StoreField`) | Auto-wrapped in `CardX` (`noWrap: true` to disable); matches 44pt tile geometry. A `TextField` drawn into a surface of its own takes `bareInputDecoration(...)` |
| `DropdownButton` / `DropdownButtonFormField` / `DropdownMenu` | `InputDropdown<T>` | Shares `Input` geometry; opens `showContextMenu` |
| `ExpansionTile` | `ExpandTile` (inside card) or `ExpandableTile` (sibling cards) | See collapsible rule below; use `Reveal` for headless inline disclosure |
| `SegmentedButton` | `SegmentedTabs<T>` | Sliding `primaryContainer` thumb, optional `expand`, `collapse`, and nested `SegmentedSub` |
| `PopupMenuButton` | `ContextMenuButton` / `showContextMenu` | Popover at cursor on desktop (`at`), sheet on mobile; closes before running `onTap` |
| `showDialog` / `showAdaptiveDialog` / `showGeneralDialog` / `AlertDialog` / `SimpleDialog` / `Dialog` | `context.showSheet` / `showRowsSheet` / `showResizableSheet` | Never use centered Material dialogs; sheets stack in `SheetStack` and float on desktop |
| `SnackBar` / `ScaffoldMessenger` | `Toast.show` (`.success`/`.error`/`.warn`/`.info`) | Context-free, dedup via `tag`, piles cleanly; requires `ToastHost` in `MaterialApp.builder` |
| `CircularProgressIndicator` | `SizedLoading` (`builder: SizedLoading.circularBuilder`) | Default builder is linear; sizes `.small`(25) / `.medium`(45) / `.large`(65). A determinate ring (`value:`) stays raw |
| Custom divider alpha / width | `Hairline.color(context)` / `Hairline.thickness` / `PaneDivider` | Unified 1px hairline across seams, headers, and borders |
| `Card` | `CardX` or `widget.cardx` | 13px radius, `elevation: 0`, `Clip.hardEdge` |
| `AppBar` | `CustomAppBar` or `SwitcherBar` | Auto `PaneScope` close button + `WindowControlsInset` |
| `MaterialPageRoute` / `MaterialPage` | `AppRoute.go` / `AppPageRoute` / `AppPage` | A predictive back pops every raw one that is current in its own navigator, on screen or not |
| `ValueListenableBuilder` | `listenable.listenVal((v) => ...)` / `ValBuilder` | Concise reactive rebuilds (`RNode` uses `.listen(() => ...)`) |

**A row of controls that scrolls sideways** (tabs, filters, chips, keys) is an `EdgeFadeRow(child: ..., padding: ...)`, never a bare horizontal `SingleChildScrollView`: it fades at whichever end has more behind it. One that needs another scroll view (`ListView.builder`, `ReorderableListView`) builds it in an `EdgeFadeScroll`. Not for content that scrolls sideways: code, logs, tables, drawings.

Primary CTAs like `FilledButton.icon` / `FilledButton.tonalIcon` and standard `ListTile` rows (paired with `SwitchX`) remain idiomatic alongside `fl_lib`.

### Checked by `fl_lib_lints`

`packages/fl_lib_lints` reports the raw widgets above in the IDE and in `flutter analyze`. An app turns the rules on one by one in its **root** `analysis_options.yaml` (a relative `path` starts at that file; restart the analysis server after a change):

```yaml
plugins:
  fl_lib_lints:
    path: packages/fl_lib/packages/fl_lib_lints
    diagnostics:
      avoid_raw_widget: true
      avoid_raw_dialog: true
      avoid_material_page_route: true
      avoid_bare_scroll_row: true
```

Where a raw widget is meant, say why above `// ignore: fl_lib_lints/<rule>`. Tests and fl_lib itself are not checked. A new row in the map comes with its entry in `packages/fl_lib_lints/lib/src/raw.dart` (`test/skill_test.dart` there compares the two).

## Reference Guide

Load only the reference file matching the task:

- **Widgets, Sheets, Toast, Forms, Built-in Pages, `UIs`** → read [references/widgets-and-sheets.md](references/widgets-and-sheets.md)
- **Adaptive Panes, Routing, Multi-column Lists, Bars, Desktop Window, `theme.dart`** → read [references/layout-and-theme.md](references/layout-and-theme.md)
- **App Startup, `Paths`, `SqliteStore`/`PrefStore`/`SecureStore`, Log Sync, LKC, `AgeCryptor`, Diagnostics, Platform Utils** → read [references/core-storage-sync.md](references/core-storage-sync.md)
- **Extensions, `RNode`/`VNode`, Models, Removed/Deprecated APIs, Maintaining `fl_lib`** → read [references/extensions-and-gotchas.md](references/extensions-and-gotchas.md)

## High-Frequency Rules & Pitfalls

1. **Closing sheets**: Always close sheets with `context.popSheet([result])`, never `context.pop()` using a page context behind the sheet. For self-closing sheets (progress/loading), use the `onShown: (close) { ... }` callback so you only remove your own page from `SheetStack`.
2. **Controllers inside sheets**: Wrap any `TextEditingController` or `FocusNode` created for a sheet in `DisposeWith(notifiers: [...], child: ...)` so it is disposed after the exit transition finishes rather than crashing mid-animation.
3. **`Btn` `onTap` semantics**: Omitting `onTap` pops `popVal` (`true` for `Btn.ok`, `null` for others). Passing a custom `onTap` disables auto-pop — call `context.popSheet()` yourself if needed. Pass `onTap: null` explicitly to disable a button.
4. **Choosing the right collapsible**:
   - `ExpandableTile`: form section where the header is a `CardX` and `children` unroll below as sibling `CardX` / `Input` cards (summary shown only while closed; `children` not built while closed).
   - `ExpandTile`: borderless `ExpansionTile` whose `children` live inside the same container/card.
   - `Reveal`: no header card at all; pure inline animated show/hide that unmounts children when closed.
5. **Storage & crypto defaults**:
   - Use `SqliteStore` (`await SqliteStore.openDatabase()` first) for encrypted app data, `PrefStore.shared` for lightweight prefs, and `SecureStore` / `SecureProp` for secrets. `HiveStore` is legacy/migration-only.
   - Use `AgeCryptor` (Rust `rage`) for new encryption. `Cryptor` (`LKFL_ENC`) is legacy read-compat only.
   - `SecureProp.read` / `write` applies a 30s rate limit by default (`limited: true`); pass `limited: false` in background sync paths.
6. **Dark mode & reactive gotchas**:
   - `context.isDark` checks `Theme.of(context).brightness` (follows in-app `ThemeMode`); `context.colors.*` / `DynColor.resolve` checks OS `platformBrightnessOf` and ignores manual `ThemeMode`.
   - `.vn` allocates a new `VNode` every call (never call inside `build()`), and `VNode.value = x` notifies listeners even when `x == oldValue`.
7. **Maintaining `fl_lib` itself**:
   - Maintain `lib/fl_lib.dart` directly when adding/removing public APIs, preserving explicit `show`/`hide` clauses (e.g. `src/core/lkc/auth.dart hide LkcIdp`, `src/rust/api/*.dart`).
   - Check `l10n.yaml`, run `flutter gen-l10n` after ARB edits, and run `flutter analyze` + `flutter test`.
