# Widgets, Sheets, Toast & Built-in Pages

## 1. Bottom Sheet Architecture

`fl_lib` replaces Material `showDialog` / `AlertDialog` with a unified sheet stack (`SheetStack` + `SheetRoute`).

### How `SheetStack` Works
- `showSheet`, `showRowsSheet`, and `showResizableSheet(standalone: false)` share `SheetStack.front`.
- Opening a sheet while one is already visible pushes a new `SheetPage` onto the same `SheetRoute` (keeping prior pages alive via `Offstage` + `TickerMode(enabled: false)` + `ExcludeFocus` so text inputs and scroll offsets survive).
- On desktop (`macOS`/`Windows`/`Linux`), `SheetRoute.floats(context)` renders a centered floating card (`maxWidth: 640`, `margin: 12`, rounded on all 4 corners). On mobile, it docks to the bottom with `SafeArea(top: false)`.
- Every sheet `Future` resolves **after** the page leaves the tree / route finishes exiting, while an absorbing barrier blocks stray taps. In widget tests, pump past the exit transition before awaiting the returned `Future`.
- Only pass `standalone: true` to `showResizableSheet` when a genuinely independent second modal route is required.

### Sheet Entrypoints (`BuildContext` extension `SheetX`)
- `context.showSheet<T>({title, header, child, actions, dismissible = true, titleMaxLines, contentPadding, actionsPadding, titleBuilder, childBuilder, actionsBuilder, onShown})`
  - Always targets the root navigator. Close with `context.popSheet([result])`.
  - Use `onShown: (VoidCallback close) { ... }` when async code needs to dismiss only its own page without closing a sheet pushed on top of it.
- `context.showLoadingSheet<T>({required Future<T> Function() fn, bool dismissible = false, bool showErr = true, onErr, Duration? timeout = const Duration(seconds: 17)})` -> `Future<FnRes<T>>`
  - Timeout pauses automatically if `fn` opens another sheet (e.g. password/confirm prompt) on top and resumes after that page closes.
- `context.showInputSheet({title, initial, label, hint, icon, type, obscureText = false, maxLines = 1, minLines})` -> `Future<String?>`
- `context.showPwdSheet({title, label, id, remember = true})` -> `Future<String?>` (in-memory cache by `id`)
- `context.showPickSheet<T>({title, required items, display, avatar, multi = true, initial, clearable = false, actions, addOkBtn = true, showLoading, ascend})` -> `Future<List<T>?>`
- `context.showPickSingleSheet<T>(...)` -> `Future<T?>`
- `context.showPickWithTagSheet<T>({title, required itemsBuilder, required tags, ...})` -> `Future<List<T>?>`
- `context.showErrSheet([e, s, operation])`
- `context.showImportSheet({required title, Map<String, dynamic>? modelDef})` -> `Future<Uint8List?>` (file / URL+headers / clipboard / schema preview)
- `context.showMigrationSheet(String tip)` -> `Future<bool?>`

### Sheet Scaffolds & Tiles
- `showResizableSheet<T>(context, {required builder, showGrip = true, isDismissible = true, standalone = false, restLimit = 0.6, ...})`
  - Three detents: dismissed / content-fitted (capped at `restLimit` of above-keyboard height) / fullscreen.
  - Handles `MediaQuery.viewInsetsOf(context).bottom` outside — do **not** pad for keyboard or cap height manually inside.
  - If the child draws its own card surface and corners, pass `showGrip: false, backgroundColor: Colors.transparent` and place `const SheetGrip()` inside.
- `SheetScaffold({title, header, child, actions, ...})` (`restLimit = 0.9`, `OverflowBar` for actions). Avoid deprecated alias `PromptSheet`.
- `SheetScaffold.rows({title, header, required rows, actions, ...})` / `showRowsSheet<T>(context, {required rows, title, header, actions})` — compact scrolling choice list with Up/Down arrow key traversal (yields to focused `EditableText`).
- `SheetChoiceTile({required title, required selected, required onTap, icon, leading, subtitle, action, onFocusChange, autofocus = false})` — always shows `Icons.check` when selected.
- `DisposeWith({required List<ChangeNotifier> notifiers, required child})` — disposes `TextEditingController`/`FocusNode` when the sheet element actually unmounts.

## 2. Toast (Replaces `SnackBar`)

Mount `ToastHost(child: child)` inside `MaterialApp.builder`. Do not use `ScaffoldMessenger` or deprecated `context.showSnackBar*`.

```dart
Toast.show('Saved');
Toast.success('Connected', tag: 'conn');
Toast.error('Failed', body: err.toString(), duration: Duration.zero);
Toast.warn('Low disk', action: ToastAction('Clean', onTap: _clean));
Toast.dismiss('conn');
Toast.dismissAll();
```

- `tag`: replaces an existing toast with the same tag instead of stacking.
- `duration: Duration.zero`: stays until dismissed.
- `body`: collapsed to 1 line, expands on tap, long-press copies `copyText ?? '$title\n\n$body'`.
- Multiple toasts form a collapsible pile and avoid desktop caption bars and `WindowControls.zones`.
- Configure globally via `ToastConfig` or theme via `ComponentStyles.toast`.

## 3. Interactive & Form Widgets

### `Btn`, `Btnx`, `CountDownBtn`
- `Btn.icon({required Widget icon, String text = '', onTap, padding, onLongTap})` — `InkWell` + `Tooltip(message: text)` + `IconTheme.merge(color: scheme.onSurfaceVariant)`. Accepts any `Widget` (e.g. `Badge`) as `icon`.
- `Btn.row({required text, required icon, onTap, gap, textStyle, padding, mainAxisAlignment, mainAxisSize, borderRadius, onLongTap})` — single-line ellipsis, safe in unbounded widths via `_BoundedFlexRow`, 0.38 opacity when disabled.
- `Btn.tile({required text, required icon, ...})` — full-width card-like row (allows label wrapping).
- `Btn.text({required text, onTap, textStyle, padding, onLongTap})` / `Btn.elevated({required text, icon, ...})` / `Btn.column(...)`.
- `Btn.ok({onTap, bool red = false})` pops `true` by default; `Btn.cancel({onTap})` pops `null` (safe for any `Route<T>`).
- `Btnx.ok`, `Btnx.okRed`, `Btnx.oks`, `Btnx.okReds`, `Btnx.cancelOk`, `Btnx.cancelRedOk` are dynamic getters tracking `l10n`.
- All `Btn` variants wire `.onSecondary(asSecondary(onLongTap))` automatically.
- `CountDownBtn({required onTap, int seconds = 3, text, afterColor})` — disables tap until countdown completes.

### `SwitchX`, `StoreSwitch`, `StoreField`
- `SwitchX({required value, required onChanged, double height = 25})` — compact scaled switch without M3 extra padding; put inside `ListTile.trailing` and wire `ListTile.onTap: () => onChanged(!value)`.
- `StoreSwitch({required StorePropDefault<bool> prop, callback, validator})` / `prop.switchWidget(...)` — reactive `SwitchX` with async `validator`/`callback` loading state.
- `StoreField<T>({required prop, label, hint, maxLength, maxLines = 1, noWrap = false, tapToEdit = true, ...})` / `prop.fieldWidget(...)` — supports `String`, `int`, `double`; `tapToEdit: true` opens a sheet editor, `false` renders inline `Input`.

### `Input` & `InputDropdown<T>`
- `Input({controller, label, hint, icon, obscureText = false, suffix, errorText, maxLines = 1, minLines, noWrap = false, onChanged, onSubmitted, onReveal, autoCorrect = false, suggestion, ...})`
  - Wraps in `CardX` + `Padding(horizontal: 13, vertical: 3)` unless `noWrap: true`.
  - Leading `icon` (24px) + 13px gap matches `ListTile(contentPadding: EdgeInsets.symmetric(horizontal: 13), minLeadingWidth: 24, horizontalTitleGap: 13)` so switches and inputs share one left text edge.
  - `obscureText: true` adds a compact eye toggle and supports async `onReveal` gate; cannot be combined with `suffix != null`.
- `InputDropdown<T>({required value, required items, required itemText, onChanged, label, icon, noWrap = false})` — identical form geometry to `Input`, opens `showContextMenu`.

### `EdgeFadeRow` / `EdgeFadeScroll`
- `EdgeFadeRow({required child, EdgeInsetsGeometry? padding, bool reverse = false, ScrollController? controller, double fade = 32, Color? fadeColor})`: a row of controls that scrolls sideways and fades at whichever end has more behind it, by the way it runs (RTL and `reverse` included).
- `EdgeFadeScroll({required builder, controller, fade, fadeColor})`: the same around a scroll view of another kind; `builder(context, controller)` has to give it the controller.
- `fadeColor`: only where the row is over one opaque colour, whose ends are then painted instead of masked (no `saveLayer`).
- The fade is painted, not built: the child keeps its state while it comes and goes. In a test: `tester.renderObject(find.byType(EdgeFadeScroll)).debugLayer` is null where nothing is faded.

### `SegmentedTabs<T>`
- `SegmentedTabs<T>({required segments, required selected, required onSelected, bool expand = false, bool collapse = false, Color? trackColor})`
  - Every `SegmentedTab.value` must be unique.
  - `expand` and `collapse` are mutually exclusive.
  - Supports nested `SegmentedTab.sub: SegmentedSub<S>` and automatic icon-only fallback with `Tooltip` when tight.

### Context Menus, Search, Tags & Pickers
- `ContextMenuAction({required text, required onTap, icon, note, destructive = false, checked, enabled = true, trailing})` — menu dismisses **before** calling `onTap`.
- `showContextMenu(context, actions, {title, header, Offset? at})` — popover at `at` (e.g. from `.onSecondary` or `contextMenuAnchorBelow(context)`), or sheet when `at == null`.
- `ContextMenuButton({required actions, child, tooltip, enabled = true, header})` + `ContextMenuButton.value(Widget label)`. (Prefer over deprecated `PopupMenu`.)
- `InlineSearchController` + `InlineSearchBar` + `InlineSearchField` — in-place list filtering (`controller.needle`, remember to `dispose()`).
- `TagSwitcher` (`PreferredSizeWidget`, height 45, `kDefaultTag = ''`), `TagTile`, `TagChip`, `showTagEditor` / `TagEditor`.
- `ChoiceWidget<T>` / `ChoiceChipX<T>`, `ColorPicker`.

## 4. Cards, Collapsibles, Loading, Hairlines & Content

- `CardX({required child, color, radius, clipBehavior = Clip.hardEdge, margin})` / `widget.cardx` — default radius `13`, `elevation: 0`.
- `CardTile({required title, subtitle, icon, leading, trailing, onTap, onLongPress, onSecondaryTap})` — full-width list tile card matching narrow `SideBarTile`.
- `ExpandableTile({required title, required children, leading, summary, initiallyExpanded = false, maintainState = false, expandedColor, padding, onExpansionChanged})` — card header that reveals sibling cards below; `summary` displays only while closed.
- `ExpandTile` — borderless `ExpansionTile` with children inside the tile.
- `Reveal({required open, required children, duration, curve, reverseCurve})` — headless animated expand/collapse; unmounts children when closed.
- `SizedLoading(size, {padding = 7, valueColor, builder = SizedLoading.linearBuilder})` — presets `.small`(25), `.medium`(45), `.large`(65); pass `builder: SizedLoading.circularBuilder` for a circular spinner.
- `Hairline.thickness` (`1.0`), `Hairline.color(context)`, `Hairline.of(scheme)`, `Hairline.activeColor(context)`.
- `Frosted({required child, shape = StadiumBorder(), color, sigma = 20})` — blurred surface for floating controls.
- `BetaTag({text = 'Beta', tip, height = 15})`, `TipText(text, tip, {isMarkdown})`, `TipButton(tip)`, `CenterGreyTitle(text)`, `TwoLineText({up, down, mark})`, `KvRow`, `DashedBorder`, `ErrorView.es(e, s)`, `SimpleMarkdown(data:, loadImages: false /* for untrusted text */)`, `ImageCard`, `ImgCompare`, `QrView`, `QrShareBtn`, `GuideOverlay.show`, `OverlayWidget`.
- `ValBuilder<T>` / `ListenBuilder` / `PreferredSizeListenBuilder`, `FutureWidget<T>`.

## 5. `UIs` Constants & Built-in Pages

- `UIs`: text styles `text11`/`12`/`13`/`15` (+ `Bold`/`Grey`), `text18`, `text27`, `textGrey`, `textRed`; gaps `height7`/`13`/`77`, `width7`/`13`, `placeholder`; widths `columnWidth = 330.0`, `pageColumnWidth = 495.0`; `roundRectCardPadding`, `dot()`, `centerLoading`, `smallLinearLoading`.
- Built-in pages (all expose static `route`):
  - `DebugPage` (`/debug`), `EditorPage` (`/editor`, `re_editor`), `PlainEditPage` (`/plain_edit`, `PopGuard`), `KvEditor` (`/kv_editor`), `JsonListEditor` (`/json_list_editor`), `FileViewPage` (`/file_view`), `ImagePage` (`/image`), `IntroPage` (`/intro`), `LocalAuthPage` (`/local_auth`), `SearchPage<T>`, `LkcAccountPage` (`/lkc/account`), `LkcFilesPage`, `LkcTeamsPage`.
  - Optional sub-package `fl_lib_scan`: `BarcodeScannerPage` (`/barcode_scan`).
