# Layout, Adaptive Panes, Routing & Theme

## 1. Adaptive Two-Pane Layouts

Use `AdaptivePanes.kSplitWidth` (`800.0`) as the single split breakpoint. Do not invent ad-hoc 600px breakpoints or use `ResponsiveBreakpoints` to decide pane splitting.

- **`AdaptivePanes.detail`**:
  - Master list on the left (`listWidth = 220`, `minListWidth = 160`, `maxListWidth = 520`), detail `NestedNavigator` on the right (`detailBuilder`, `detailId`, `onCloseDetail`).
  - Wraps the tree in `PaneScope` (`PaneScope.isSplit(context)`, `PaneScope.isInPane(context)`, `PaneScope.navigatorOf(context)`, `PaneScope.closeDetailOf(context)`).
  - Narrow width keeps only the list; caller pushes detail routes.
  - Dragging `PaneDivider` past `minListWidth - 48` collapses the list without flipping `isSplit` (preserves child state). Dragging right > 24pt expands it again.
- **`AdaptivePanes.surface`**:
  - Live stateful right surface (terminal, SFTP, editor) kept alive across width changes via `ValueKey('adaptive_panes.content')`.
  - Narrow width keeps the surface visible and lets the caller open the list in a sheet/bar. Does **not** create `PaneScope` or `NestedNavigator`.
- **`PaneDivider({required onDrag, onDragEnd})`**: 13pt hit width with 1px centered `Hairline` that highlights in `primary` on hover/drag.
- **`PaneCollapseHandle`**: 18x44 pill handle supporting tap-to-collapse and horizontal drag-to-resize.
- **`EmptyPane({required icon, title, label, action})`** (opaque scaffold bg, for routes) vs **`EmptyMark`** (transparent, for inline regions).
- **`PageIssueView({required title, explain, detail, onRetry, suggestion})`**: full-page failure view with selectable `detail` and optional recovery suggestion above retry.

## 2. Routing, Back Gestures & Unsaved Guards

- **Typed routes**:
  - `AppRoute<Ret, Arg extends Object>` — optional `args` (`go(context, {args, target})`).
  - `AppRouteArg<Ret, Arg extends Object>` — required positional `args` (`go(context, args, {target})`).
  - `AppRouteNoArg<Ret>` — no args (`go(context, {target})`).
  - `NavTarget` (`nearest` / `root` / `pane`) + `NavTargetScope(target:, child:)`. Root-targeted routes are automatically wrapped in `VirtualWindowFrame`; nested pane routes are not.
- **`AppPageRoute<T>` & `AppPage<T>`**: mix in `OnScreenPopGestureRoute` so predictive back gestures only fire for the active on-screen route.
- **`BackScope(enabled:, child:)`**: set `enabled: false` on hidden tabs or inactive panes so back gestures ignore them.
- **`PopGuard({required enabled, required Future<bool> Function() confirm, required child})`**:
  - Intercepts back navigation and `PaneScope.closeDetail`.
  - Use `PopGuard.confirmLeave(navigator, stays: ...)` / `PopGuard.leave(...)` / `navigator.popUntilGuarded(stays)` when switching away from dirty routes programmatically.
- **`SwipeBackPageTransitionsBuilder`**: left-edge predictive back gesture on iOS/macOS without Cupertino transitions.
- **`ExitConfirm({required child, required onPop})`**: double-back within 2s with `Toast.show(..., tag: 'exit_confirm')`.

## 3. Multi-Column & Animated Lists

- **`PageColumns`**: row-major reading/form columns (`UIs.pageColumnWidth = 495`, max 3 columns, preserves field order; needs bounded height).
- **`MasonryList` / `MasonryList.builder`**: staggered grid (`UIs.columnWidth = 330`, max 10 columns, spacing accounts for `CardX` 4pt margin).
- **`AnimatedMasonry`** + `MasonryMemory`: eager dynamic waterfall with smooth reflow and single-card expansion (`expandedKey`); **every child requires a `Key`**.
- **`AnimatedColumn`** + `AnimatedChildren`: eager animated column for filtered lists with collapsible separators; **every child requires a `Key`**.
- **`AdaptiveReorderableList<T>`** (`.builder` / `.separated`): multi-column long-press reorderable list (`itemKey` required).

## 4. Bars, Multi-Session Tabs & Sidebars

- **`CustomAppBar`**: 46pt height, `scrolledUnderElevation: 0`, auto-inserts a `BackButton` wired to `PaneScope.closeDetailOf(context)` at the root of a detail pane, wraps in `WindowControlsInset`.
- **`SwitcherBar` & `BarAction`**: 40pt narrow-mode top bar with `leading` (`SwitcherBar.back`), `switcher` (min 104pt), `search: InlineSearchController`, and overflow-aware `actions` (auto-collapses excess `BarAction`s into a trailing `⋮` `ContextMenuButton`). Reuse the same `BarAction` list in wide toolbars via `.button()` or menus via `.menuItem(anchor)`.
- **`SessionTabsController<T>` / `SessionTabsView<T>` / `SessionTabBar` / `SessionSwitcherLabel`**: multi-session live tab management with deduplicated names, per-session `FocusNode` & `visible` notifier, and `showRowsSheet` switcher.
- **`SessionSideBar` / `SideBarList` / `SideBarSection` / `SideBarTile` / `SideBarActions`**: wide-pane sidebar; `SideBarTile` reserves an 11pt left indicator bar (`live: true`, `liveColor`) and accepts `onMenu: ContextMenuOpener` (wires trailing `⋮`, long-press, and right-click together).

## 5. Motion, Scroll & Desktop Window Chrome

- **Motion**: `context.motion(full)` shrinks to `Durations.short2` (100ms) under `reduceMotion`; `FadeIn`, `Hover`, `SlideTransitionX`, `AutoHide` (never pass `GlobalKey`, use `AutoHideController`), `HideOnScroll` / `HideOnScroll.driven`, `OverlayFlight.launch`.
- **Desktop window**: `VirtualWindowFrame` + `WindowFrameConfig.setShowCaption(bool)` (caption bar on Windows/Linux, `DragToMoveArea` on macOS).
- **Window & corner insets**: mount `WindowCornerInsets` at app root and wrap custom toolbars/sidebars in `WindowControlsInset(axis:, safeArea:)` to avoid iPadOS floating window controls and fold hinges (`WindowControls.zones`).

## 6. Theme System (`package:fl_lib/theme.dart`)

Separate import for apps that support theme packages, icon packs, and custom backgrounds:

1. Mix `ThemeSettings` into the app's `SqliteStore` settings class (persisted keys are fixed).
2. Call `ThemeHost.init(ThemeHost(store:, appName:, icons:, ...))` during startup.
3. Build `ThemeData` via `buildAppTheme(AppThemeSource.current(), seed: ..., brightness: ...)`:
   - Sets M3, unified radii, `Hairline.of` `dividerTheme`, `Icons.chevron_left` back icon, `shrinkWrap` `switchTheme`, 19pt default icon size, compact 44pt `ListTileTheme` (`horizontalTitleGap: 13`, `minLeadingWidth: 0`), and `ComponentStyles` (`SearchFieldStyle`, `SegmentedStyle`, `SidebarStyle`, `ToastStyle`).
   - Automatically switches to transparent scaffold/appBar and `AppPageTransitions.backgrounded` when a wallpaper/gradient background is active.
4. Wrap pages/app with `AppBackground(child: ...)` (and optionally `ThemeSplashGate`).
5. Settings & store UI: `ThemeAppearance` (`themeRows()`, `fontRows()`), `ThemeModeTile`, `ThemeStorePage` (`/theme_store`), `ThemedIcon`, `PackageImage`.
6. Helpers in `component_styles.dart`: `ComponentStyles.of(context)`, `themeBorderSide(color, width)` (returns `BorderSide.none` when `width <= 0`), `bareInputDecoration(...)`.
