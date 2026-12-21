import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fl_lib/src/theme/icon_pack.dart';
import 'package:fl_lib/src/theme/package.dart';
import 'package:fl_lib/src/theme/repo.dart';
import 'package:fl_lib/src/theme/sort.dart';

import 'package:fl_lib/src/theme/view/store/preview.dart';
import 'package:fl_lib/src/theme/view/store/rows.dart';
import 'package:fl_lib/src/theme/host.dart';

/// What the theme catalog offers, and what this device has.
///
/// One list, not two. A theme installed from the catalog is the theme the
/// catalog lists, so drawing them apart drew `Aurora` twice and left the reader
/// to work out that the two were one; a row that names the theme and says what
/// is true of it — in use, on this device, or only in the store — is the same
/// information with the cross-reference done. See [ThemeRow].
///
/// The catalog is kept between runs, so opening the page shows themes rather
/// than a spinner, and refreshing is something the user asks for instead of
/// something the page needs before it is usable. What is on screen when nothing
/// has been read yet is what this device has.
/// How old the cached catalog has to be before opening the page reads it
/// again.
///
/// The page is opened over and over — it is a row in settings and a row in the
/// preset sheet — and reading the catalog is one request per repository on it.
/// The catalog changes when somebody publishes a theme, which is not a thing
/// that happens twice in five minutes, so a second visit in that window is
/// meant to show what the first one already read. Refreshing by hand is always
/// available, from the bar and by pulling the list.
const _autoRefreshAfter = Duration(minutes: 5);

/// How long a row's preview takes to open or close.
const _expandDuration = Duration(milliseconds: 250);

/// Where a theme fetched only to be previewed is installed: apart from the
/// user's themes, and removed when the page closes.
///
/// The system's temporary directory: `Paths.cache` is only set for an app that
/// asks `Paths.init` for it, and this one does not.
String get _previewRoot =>
    Paths.temp.joinPath('${ThemeHost.current.appName}_theme_preview');

final class ThemeStorePage extends StatefulWidget {
  const ThemeStorePage({super.key});

  static const route = AppRouteNoArg(
    page: ThemeStorePage.new,
    path: '/theme_store',
  );

  @override
  State<ThemeStorePage> createState() => _ThemeStorePageState();
}

final class _ThemeStorePageState extends State<ThemeStorePage> {
  late final _setting = ThemeHost.settings;

  ThemeStore _store = const ThemeStore();

  /// Which list is on screen: themes, or icon packs.
  ThemeListingKind _kind = ThemeListingKind.theme;

  /// What this device has of [_kind].
  List<ThemeInstallation> _installed = const [];
  bool _busy = false;

  /// Set when the last refresh produced nothing, and cleared by one that did.
  /// A failure is drawn on the caption rather than over the list, since a
  /// catalog that could not be read still leaves the themes already here.
  String? _failure;

  /// What a row is waiting on, by the identity of what it applies to. Either
  /// action blocks the page, so only one row is ever in this state.
  String? _working;

  /// The rows whose preview is open, by [ThemeRow.key]. Closed by default: a
  /// preview is a whole themed screen, built only for the rows looked at.
  final _expanded = <String>{};

  /// Packages fetched to preview a theme this device does not have, by the
  /// package's digest — two repositories can offer one id and version with
  /// different bytes — each installed in a directory of its own under
  /// [_previewRoot], apart from the user's themes and from one another.
  /// Kept for the page's life so reopening a row is instant.
  final _previews = <String, Future<ThemeInstallation>>{};

  /// The query, and whether the bar is a field.
  final _search = InlineSearchController();

  /// How the list is ordered, held here as well as in the setting so a choice
  /// in the sheet redraws without a second read.
  late ThemeSort _sort = ThemeSort.fromStored(_setting.themeStoreSort.fetch());

  /// The builders and actions below are extensions, which are not the class and
  /// cannot reach its `setState`.
  void _rebuild(VoidCallback update) {
    if (mounted) setState(update);
  }

  @override
  void initState() {
    super.initState();
    _installed = _listInstalled();
    ThemePackages.installedChanged.addListener(_readInstalled);
    _store = _readCache();
    // The cache is on screen from the first frame; this only brings it up to
    // date, so a launch with no network still shows the themes there were, and
    // a visit a moment after the last one does not read the catalog again.
    if (_store.staleAsOf(DateTime.now(), _autoRefreshAfter)) {
      Future.microtask(_refresh);
    }
  }

  /// What this device has, read again after any install or removal — including
  /// one this page did not make, like a bundled theme installed after launch.
  void _readInstalled() {
    if (mounted) setState(() => _installed = _listInstalled());
  }

  List<ThemeInstallation> _listInstalled() => switch (_kind) {
    ThemeListingKind.theme => _listInstalledThemes(),
    ThemeListingKind.icons => ThemeIconPacks.listInstalled(),
  };

  List<ThemePackage> _listInstalledThemes() {
    final activeId = _setting.appThemePackage.fetch();
    final activeVariant = ThemePackages.variantOf(
      _setting.appThemePreset.fetch(),
    );
    return [
      for (final pkg in ThemePackages.listInstalled())
        if (pkg.installationId == activeId &&
            activeVariant != null &&
            pkg.variant?.key != activeVariant &&
            pkg.variants.any((v) => v.key == activeVariant))
          ThemePackages.installed(pkg.installationId, variant: activeVariant) ??
              pkg
        else
          pkg,
    ];
  }

  @override
  void dispose() {
    ThemePackages.installedChanged.removeListener(_readInstalled);
    _search.dispose();
    // What was fetched only to be looked at: nothing reads it after the page.
    unawaited(
      Directory(_previewRoot)
          .delete(recursive: true)
          .then<void>((_) {}, onError: (_) {}),
    );
    super.dispose();
  }

  /// The catalog as the last run left it, or an empty one.
  ///
  /// A cache that cannot be read is dropped rather than reported: it is a copy
  /// of something the network still has, and the refresh already on its way is
  /// the answer to it having gone stale.
  ThemeStore _readCache() {
    try {
      return ThemeStore.fromJson(_setting.themeStoreCache.fetch()) ??
          const ThemeStore();
    } catch (e, stack) {
      Loggers.app.warning('Reading the theme store cache', e, stack);
      return const ThemeStore();
    }
  }

  Future<void> _saveCache(ThemeStore store) async {
    try {
      await _setting.themeStoreCache.set(store.toJson());
    } catch (e, stack) {
      // Not a failed refresh: the catalog was read and is on screen. It only
      // means the next launch reads it from the network again.
      Loggers.app.warning('Writing the theme store cache', e, stack);
    }
  }

  Future<void> _refresh() async {
    setState(() => _busy = true);
    try {
      final store = await ThemeRepos.store(ThemeHost.current.catalogUrl ?? '');
      if (!mounted) return;
      // A read that comes back with no repository is not an answer: every way
      // the catalog can fail reports itself by leaving the list empty, and
      // showing that would replace the themes on screen with none of them and
      // call it an empty catalog.
      if (store.repos.isEmpty) return _fail(libL10n.themeStoreRefreshFailed);
      await _saveCache(store);
      if (!mounted) return;
      setState(() {
        _store = store;
        _failure = null;
      });
    } catch (e, stack) {
      Loggers.app.warning('Reading the theme store', e, stack);
      if (mounted) _fail(libL10n.themeStoreRefreshFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Reports a refresh that produced nothing.
  ///
  /// With themes already on screen the caption under the bar is what says so,
  /// and a dialog over them would only interrupt; with none, the message is the
  /// whole page.
  void _fail(String message) {
    setState(() => _failure = message);
    Toast.error(message);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // The bar is the field while a search is on, as on every other list in
      // the app that searches.
      appBar: CustomAppBar(
        title: InlineSearchBar(
          controller: _search,
          hint: libL10n.theme,
          child: Text(libL10n.appearanceThemeStore),
        ),
        actions: [
          Btn.icon(
            text: libL10n.search,
            icon: const Icon(Icons.search, size: 18),
            onTap: _search.start,
          ),
          Btn.icon(
            text: libL10n.sort,
            icon: Icon(_sortIcon(_sort), size: 18),
            onTap: _showSortSheet,
          ),
          if (_busy)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 11),
              child: SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else
            Btn.icon(
              text: libL10n.refresh,
              icon: const Icon(Icons.refresh, size: 18),
              onTap: _refresh,
            ),
        ],
      ),
      body: _buildBody(),
    );
  }
}

// --- Widget builders ---

extension on _ThemeStorePageState {
  Widget _buildBody() {
    return ListenableBuilder(
      listenable: _search,
      builder: (context, _) {
        final rows = buildThemeRows(
          installed: _installed,
          items: [
            for (final item in _store.items)
              if (item.listing.kind == _kind) item,
          ],
          activeInstallationId: switch (_kind) {
            ThemeListingKind.theme => _setting.appThemePackage.fetch(),
            ThemeListingKind.icons => _setting.appIconPack.fetch(),
          },
          query: _search.needle,
          sort: _sort,
        );
        // Nothing read and nothing on this device: the first read is still out,
        // or it came back empty and said why. Either way there is no list to
        // draw, so the page is the answer rather than a caption on one.
        if (rows.isEmpty && _store.fetchedAt == null) {
          if (_failure case final failure?) return _issueBody(failure);
          return const Center(child: UIs.centerLoading);
        }
        return RefreshIndicator(onRefresh: _refresh, child: _buildList(rows));
      },
    );
  }

  /// The list, in one column the width of a settings form.
  ///
  /// A row here is a name, a description and a row of facts, and on a wide
  /// window a full-bleed list puts its title against one edge and its buttons
  /// against the other. The page is opened from settings, where the content is
  /// capped the same way, so going full-bleed after it reads as a different
  /// app.
  ///
  /// The list itself is the full width and only its padding centres the
  /// column, so a wheel or a drag anywhere on the page scrolls it — not only
  /// over the column in the middle.
  Widget _buildList(List<ThemeRow> rows) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final side = math.max(
          7.0,
          (constraints.maxWidth - PageColumns.columnWidth) / 2 + 7,
        );
        return ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(side, 7, side, 27),
          children: [
            _buildKinds(),
            _buildCaption(),
            if (rows.isEmpty)
              _buildEmpty()
            else ...[
              for (final row in rows)
                KeyedSubtree(key: ValueKey(row.key), child: _row(row)),
              _buildFooter(),
            ],
          ],
        );
      },
    );
  }

  /// Themes or icon packs: two lists, since a pack is chosen apart from the
  /// theme and a row of either does something different.
  Widget _buildKinds() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(3, 3, 3, 7),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SegmentedTabs<ThemeListingKind>(
          segments: [
            SegmentedTab(
              value: ThemeListingKind.theme,
              label: libL10n.themeStoreThemes,
              icon: Icons.palette_outlined,
            ),
            SegmentedTab(
              value: ThemeListingKind.icons,
              label: libL10n.themeStoreIconPacks,
              icon: Icons.interests_outlined,
            ),
          ],
          selected: _kind,
          onSelected: (kind) => _rebuild(() {
            _kind = kind;
            _expanded.clear();
            _installed = _listInstalled();
          }),
        ),
      ),
    );
  }

  /// What the catalog behind the list is, and how long ago it was read.
  ///
  /// The page is usable without a refresh, so this is the only thing that says
  /// how old what is on screen is: a theme's version and repository are on its
  /// own row, and a catalog nobody has re-read otherwise looks like a fresh one.
  Widget _buildCaption() {
    final fetchedAt = _store.fetchedAt;
    final text =
        _failure ??
        (fetchedAt == null ? null : _updatedAgo(fetchedAt));
    if (text == null) return UIs.placeholder;
    return Padding(
      padding: const EdgeInsets.fromLTRB(3, 3, 3, 9),
      child: Text(
        text,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.right,
        style: UIs.text12Grey,
      ),
    );
  }

  /// How long ago the catalog was read.
  ///
  /// The minute is spelled out rather than taken from `toAgoStr`, whose
  /// "just now" is a sentence of its own and reads as "updated Just now" under
  /// a verb.
  String _updatedAgo(DateTime fetchedAt) {
    final elapsed = DateTime.now().difference(fetchedAt);
    if (elapsed < const Duration(minutes: 1)) {
      return libL10n.themeStoreUpdatedJustNow;
    }
    return libL10n.themeStoreUpdatedFmt(fetchedAt.toAgoStr());
  }

  /// What the end of the list says.
  ///
  /// Every theme the catalog carries is in the list by the time this is at the
  /// bottom of it, so what is left to say is that the list is not the only way
  /// these are made. A link rather than an address: the document is long and
  /// the reason to open it is to read it.
  ///
  /// The celebration is drawn here rather than carried by the string, so that
  /// the translations say what the sentence says and nothing else.
  Widget _buildFooter() {
    final doc = ThemeHost.current.packageDocUrl;
    if (doc == null) return UIs.placeholder;
    return Padding(
      padding: const EdgeInsets.fromLTRB(3, 21, 3, 9),
      child: SimpleMarkdown(data: '🎉 ${libL10n.themeStoreMakeOwnFmt(doc)}'),
    );
  }

  Widget _buildEmpty() {
    // Two different empties, and the way out of each is different: a query that
    // matched nothing is cleared in the bar, and a store with nothing in it is
    // refreshed from the bar.
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 27),
      child: _search.active
          ? EmptyMark(icon: Icons.search_off, label: _search.text.text)
          : EmptyMark(icon: Icons.storefront_outlined, label: libL10n.empty),
    );
  }

  Widget _issueBody(String failure) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.65,
          child: PageIssueView(
            title: libL10n.fail,
            explain: failure,
            icon: Icons.storefront_outlined,
            onRetry: _refresh,
          ),
        ),
      ],
    );
  }

  /// One theme.
  ///
  /// What the row can do is what is true of it: tapping installs a theme the
  /// catalog has and this device does not, switches to one it does, and does
  /// nothing to the one already on. The catalog's description and version stay
  /// on the row after an install — they are as true of the installed copy, and
  /// a second row saying them again is what the page used to do.
  Widget _row(ThemeRow row) {
    final release = row.item?.release;
    final facts = [
      if (row.item case final item?) item.repo,
      if (release != null) 'v${release.version}',
      if (release?.size case final size?) size.bytes2Str,
    ].join(' · ');
    final description =
        row.item?.listing.description
            .resolve(Localizations.maybeLocaleOf(context))
            .trim() ??
        '';
    final subtitle = [
      if (description.isNotEmpty) description,
      if (facts.isNotEmpty) facts,
      // A theme imported from a file has neither: the manifest id is the only
      // thing that says which theme the row is.
      if (description.isEmpty && facts.isEmpty) row.id,
    ].join('\n');

    final busy = _working == row.key;
    final scheme = Theme.of(context).colorScheme;
    final tile = ListTile(
      title: Text(row.name),
      subtitle: Text(subtitle, maxLines: 3, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (row.inUse) Icon(Icons.check, size: 18, color: scheme.primary),
          if (row.installed != null || (row.item?.installable ?? false))
            // The whole button turns, which is the chevron turning: it is
            // round.
            AnimatedRotation(
              turns: _expanded.contains(row.key) ? 0.5 : 0,
              duration: context.motion(_expandDuration),
              curve: Curves.easeOutCubic,
              child: Btn.icon(
                text: libL10n.preview,
                icon: const Icon(Icons.expand_more, size: 18),
                onTap: () => _rebuild(() {
                  if (!_expanded.remove(row.key)) _expanded.add(row.key);
                }),
              ),
            ),
          if (busy)
            const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else ...[
            if (row.updatable)
              Btn.icon(
                text: libL10n.update,
                icon: const Icon(Icons.system_update_alt, size: 18),
                onTap: () => _update(row.item!),
              ),
            ?_trailingAction(row),
          ],
        ],
      ),
      onTap: busy || row.inUse
          ? null
          : switch ((row.installed, row.item)) {
              (final installed?, _) => () => _apply(installed),
              (_, final item?) => () => _install(item),
              _ => null,
            },
    );
    return _withVariants(row, tile, busy);
  }

  Widget? _trailingAction(ThemeRow row) => switch ((row.installed, row.item)) {
    (final installed?, _) => Btn.icon(
      text: libL10n.delete,
      icon: const Icon(Icons.delete_outline, size: 18),
      onTap: () => _delete(installed),
    ),
    (_, final item?) => Btn.icon(
      text: libL10n.appearanceThemeInstall,
      icon: const Icon(Icons.file_download_outlined, size: 18),
      onTap: () => _install(item),
    ),
    _ => null,
  };

  /// [tile], and under it the package's variants and the row's preview.
  Widget _withVariants(ThemeRow row, Widget tile, bool busy) {
    final theme = row.installed;
    final hasInlineVariants =
        theme is ThemePackage && theme.variants.length > 1;
    // The variant in use, or — for a package not in use — the one tapping the
    // row applies. Validate against the installed variants so a removed or
    // out-of-sync preset key falls back cleanly to the first variant.
    final storedVariant = hasInlineVariants
        ? (row.inUse
              ? ThemePackages.variantOf(_setting.appThemePreset.fetch())
              : theme.variant?.key)
        : null;
    final activeVariant = hasInlineVariants
        ? (theme.variants.any((v) => v.key == storedVariant)
              ? storedVariant!
              : theme.variants.first.key)
        : null;
    // A package of several themes: one chip each, and picking one applies it.
    // The variants are known once the package is on this device; before, the
    // row installs it and the first variant is what it applies.
    // Built only while open, and animated both ways: the preview is kept
    // through the closing animation and dropped after it.
    final preview = AnimatedSwitcher(
      duration: context.motion(_expandDuration),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) => SizeTransition(
        sizeFactor: animation,
        alignment: Alignment.topCenter,
        child: FadeTransition(opacity: animation, child: child),
      ),
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.topCenter,
        children: [...previous, ?current],
      ),
      child: _expanded.contains(row.key)
          ? Padding(
              key: const ValueKey(true),
              padding: const EdgeInsets.fromLTRB(13, 0, 13, 13),
              child: _preview(row, showVariants: !hasInlineVariants),
            )
          : const SizedBox(key: ValueKey(false), width: double.infinity),
    );
    if (!hasInlineVariants) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [tile, preview],
      ).cardx;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        tile,
        Padding(
          padding: const EdgeInsets.fromLTRB(13, 0, 13, 11),
          child: Align(
            alignment: Alignment.centerLeft,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SegmentedTabs<String>(
                segments: [
                  for (final variant in theme.variants)
                    SegmentedTab(value: variant.key, label: variant.name),
                ],
                selected: activeVariant!,
                onSelected: (key) {
                  if (busy) return;
                  _applyVariant(
                    theme,
                    theme.variants.firstWhere((v) => v.key == key),
                  );
                },
              ),
            ),
          ),
        ),
        preview,
      ],
    ).cardx;
  }

  /// The open row's preview: the installed package, or one fetched for the
  /// purpose — checked against the listing's digest like any install.
  Widget _preview(ThemeRow row, {bool showVariants = true}) {
    if (row.installed case final installed?) {
      return _previewOf(installed, showVariants: showVariants);
    }
    final item = row.item!;
    // A release without a digest is refused by the install before anything
    // is fetched, so its key only has to be its own.
    final key =
        item.release!.sha256 ??
        '${item.repo}\n${item.listing.id}@${item.release!.version}';
    final root = _previewRoot.joinPath(
      item.release!.sha256 ?? 'unverifiable',
    );
    final future = _previews.putIfAbsent(
      key,
      () => ThemeRepos.install(item, rootDirectory: root),
    );
    return FutureBuilder<ThemeInstallation>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.data case final installed?) {
          return _previewOf(
            installed,
            rootDirectory: root,
            showVariants: showVariants,
          );
        }
        if (snapshot.hasError) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 13),
            child: Row(
              children: [
                Expanded(child: Text(libL10n.fail, style: UIs.text12Grey)),
                Btn.icon(
                  text: libL10n.retry,
                  icon: const Icon(Icons.refresh, size: 18),
                  onTap: () => _rebuild(
                    () => _previews.remove(key),
                  ),
                ),
              ],
            ),
          );
        }
        return const SizedBox(height: 120, child: UIs.centerLoading);
      },
    );
  }

  Widget _previewOf(
    ThemeInstallation installed, {
    String? rootDirectory,
    bool showVariants = true,
  }) => switch (installed) {
    final ThemePackage theme => ThemeStorePreview(
      theme: theme,
      rootDirectory: rootDirectory,
      showVariants: showVariants,
    ),
    final ThemeIconPack pack => ThemeIconPackPreview(pack: pack),
  };
}

// --- The bar's sort ---

extension on _ThemeStorePageState {
  Future<void> _showSortSheet() async {
    final sort = await showRowsSheet<ThemeSort>(
      context,
      rows: (ctx) => [
        for (final option in ThemeSort.values)
          SheetChoiceTile(
            title: _sortLabel(option),
            icon: _sortIcon(option),
            selected: option == _sort,
            onTap: () => Navigator.of(ctx).pop(option),
          ),
      ],
    );
    if (sort == null || sort == _sort || !mounted) return;
    _setting.themeStoreSort.put(sort.name);
    _rebuild(() => _sort = sort);
  }

  /// `(A-Z)` and its reverse are not translated, for the reason the server
  /// list's sort labels give: alphabetical order reads as A-Z in any language.
  String _sortLabel(ThemeSort sort) => switch (sort) {
    ThemeSort.inUse => libL10n.themeStoreSortInUse,
    ThemeSort.nameAsc => '${libL10n.sortByName} (A-Z)',
    ThemeSort.nameDesc => '${libL10n.sortByName} (Z-A)',
  };

  IconData _sortIcon(ThemeSort sort) => switch (sort) {
    ThemeSort.inUse => Icons.vertical_align_top,
    ThemeSort.nameAsc => Icons.sort_by_alpha,
    ThemeSort.nameDesc => Icons.sort,
  };
}

// --- Actions ---

extension on _ThemeStorePageState {
  Future<void> _install(ThemeStoreItem item) async {
    if (!item.installable) {
      Toast.error(libL10n.appearanceThemeNeedsNewerApp(item.newestVersion ?? ''));
      return;
    }
    final (theme, error) = await context.showLoadingSheet<ThemeInstallation>(
      // No timeout: this waits on a download, and a slow link is not a reason
      // to call it failed.
      timeout: null,
      fn: () => ThemeRepos.install(item),
    );
    if (!mounted) return;
    if (theme == null) {
      // The dialog reported it; there is nothing to add about a download that
      // did not arrive.
      Loggers.app.warning('Installing ${item.label} failed: $error');
      return;
    }
    _apply(theme);
    Toast.show(libL10n.success);
  }

  /// Installs the store's version over the one on this device. The theme in
  /// use stays in use, now drawn from the new version; one that is not in use
  /// is not applied — updating is not choosing.
  Future<void> _update(ThemeStoreItem item) async {
    final (theme, error) = await context.showLoadingSheet<ThemeInstallation>(
      timeout: null,
      fn: () => ThemeRepos.install(item),
    );
    if (!mounted) return;
    if (theme == null) {
      Loggers.app.warning('Updating ${item.label} failed: $error');
      return;
    }
    _rebuild(() => _installed = _listInstalled());
    unawaited(RNodes.app.notify());
    Toast.show(libL10n.success);
  }

  Future<void> _delete(ThemeInstallation theme) async {
    final confirmed = await context.showSheet<bool>(
      title: libL10n.delete,
      child: Text(switch (theme) {
        ThemePackage() => libL10n.themeStoreDeleteTheme(theme.name),
        ThemeIconPack() => libL10n.themeStoreDeleteIconPack(theme.name),
      }),
      actions: Btnx.cancelRedOk,
    );
    if (confirmed != true || !mounted) return;

    _rebuild(() => _working = theme.installationId);
    var removed = false;
    try {
      removed = await switch (theme) {
        ThemePackage() => ThemePackages.remove(theme.installationId),
        ThemeIconPack() => ThemeIconPacks.remove(theme.installationId),
      };
    } catch (e) {
      // A directory that cannot be deleted — a lock, a permission — is a
      // failure the row reports like any other, and never a spinner left on it.
      Loggers.app.warning('Removing ${theme.name} failed: $e');
    } finally {
      if (mounted) {
        _rebuild(() {
          _working = null;
          _installed = _listInstalled();
        });
      }
    }
    if (!mounted) return;
    if (!removed) {
      Toast.error(libL10n.fail);
      return;
    }
    // Removing the theme in use put the app back on the default, so the frame
    // it is drawing is one whose files are gone.
    unawaited(RNodes.app.notify());
    Toast.show(libL10n.success);
  }

  void _applyVariant(ThemePackage theme, ThemeVariant variant) {
    final chosen = ThemePackages.installed(
      theme.installationId,
      variant: variant.key,
    );
    if (chosen == null) {
      Toast.error(libL10n.appearanceInvalidTheme);
      return;
    }
    _apply(chosen);
  }

  /// Applies a theme, or draws an icon pack over the theme in use.
  void _apply(ThemeInstallation installed) {
    switch (installed) {
      case final ThemePackage theme:
        ThemePackages.apply(theme);
      case final ThemeIconPack pack:
        ThemeIconPacks.select(pack);
    }
    _rebuild(() => _installed = _listInstalled());
    RNodes.app.notify();
  }
}
