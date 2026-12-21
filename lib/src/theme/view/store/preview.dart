import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fl_lib/src/theme/package.dart';
import 'package:fl_lib/src/theme/view/background.dart';
import 'package:fl_lib/src/theme/view/app_theme.dart';
import 'package:fl_lib/src/theme/view/package_image.dart';
import 'package:fl_lib/src/theme/host.dart';

/// A theme drawn with the app's own widgets, the way the app draws it once
/// applied: the theme [buildAppTheme] makes of the package, its background,
/// and a bar, cards, rows, a search pill, buttons and the navigation bar in
/// it.
///
/// Built only when a store row is opened, so a list of themes costs nothing
/// until one is looked at.
class ThemeStorePreview extends StatefulWidget {
  const ThemeStorePreview({
    super.key,
    required this.theme,
    this.rootDirectory,
    this.showVariants = true,
  });

  /// The package, as any of its variants.
  final ThemePackage theme;

  /// Where [theme] is installed, for reading its other variants; null for the
  /// app's own themes directory.
  final String? rootDirectory;

  /// Whether to render the package's variant switcher inside the preview.
  ///
  /// Set false when the enclosing store row already renders a variant bar for
  /// an installed package so the user does not see two identical rows.
  final bool showVariants;

  @override
  State<ThemeStorePreview> createState() => _ThemeStorePreviewState();
}

class _ThemeStorePreviewState extends State<ThemeStorePreview> {
  late ThemePackage _theme = widget.theme;
  Brightness? _brightness;

  @override
  void didUpdateWidget(covariant ThemeStorePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    final packageChanged =
        oldWidget.theme.installationId != widget.theme.installationId ||
        oldWidget.rootDirectory != widget.rootDirectory;
    final variantChanged =
        oldWidget.theme.variant?.key != widget.theme.variant?.key ||
        (!widget.showVariants &&
            _theme.variant?.key != widget.theme.variant?.key);
    if (packageChanged || variantChanged) {
      _theme = widget.theme;
      if (packageChanged || _theme.modes.length <= 1) {
        _brightness = null;
      }
    }
  }

  /// The brightness the preview starts in: the app's own, where the theme has
  /// it.
  Brightness _initialBrightness(BuildContext context) {
    final own = Theme.of(context).brightness;
    final modes = _theme.modes;
    if (modes.length == 1) {
      return modes.single == ThemeMode.dark ? Brightness.dark : Brightness.light;
    }
    return own;
  }

  void _pickVariant(ThemeVariant variant) {
    final next = ThemePackages.installed(
      _theme.installationId,
      variant: variant.key,
      rootDirectory: widget.rootDirectory,
    );
    if (next != null) setState(() => _theme = next);
  }

  @override
  Widget build(BuildContext context) {
    final brightness = _brightness ?? _initialBrightness(context);
    final both = _theme.modes.length > 1;
    final showVariantBar =
        widget.showVariants &&
        _theme.variant != null &&
        _theme.variants.length > 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showVariantBar || both)
          Padding(
            padding: const EdgeInsets.only(bottom: 9),
            child: Wrap(
              spacing: 9,
              runSpacing: 9,
              children: [
                if (showVariantBar)
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SegmentedTabs<ThemeVariant>(
                      segments: [
                        for (final variant in _theme.variants)
                          SegmentedTab(value: variant, label: variant.name),
                      ],
                      selected: _theme.variant!,
                      onSelected: _pickVariant,
                    ),
                  ),
                if (both)
                  SegmentedTabs<Brightness>(
                    segments: [
                      SegmentedTab(
                        value: Brightness.light,
                        label: libL10n.bright,
                        icon: Icons.light_mode_outlined,
                      ),
                      SegmentedTab(
                        value: Brightness.dark,
                        label: libL10n.dark,
                        icon: Icons.dark_mode_outlined,
                      ),
                    ],
                    selected: brightness,
                    onSelected: (value) => setState(() => _brightness = value),
                  ),
              ],
            ),
          ),
        // A picture of the app in these colours: its buttons do nothing, so a
        // screen reader is told what it is rather than walked through them.
        Semantics(
          image: true,
          label: libL10n.preview,
          excludeSemantics: true,
          child: _PreviewScreen(theme: _theme, brightness: brightness),
        ),
      ],
    );
  }
}

class _PreviewScreen extends StatelessWidget {
  const _PreviewScreen({required this.theme, required this.brightness});

  final ThemePackage theme;
  final Brightness brightness;

  @override
  Widget build(BuildContext context) {
    final data = buildAppTheme(
      AppThemeSource.of(theme),
      seed: Color(theme.seed),
      brightness: brightness,
    );
    final background = BackgroundLayer.of(theme);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      // Strip the host device's system safe-area insets (e.g. iOS home bar /
      // Android gesture bar) so the miniature NavigationBar does not pad itself
      // by 34pt and clip the preview content above it.
      child: MediaQuery.removePadding(
        context: context,
        removeTop: true,
        removeBottom: true,
        removeLeft: true,
        removeRight: true,
        child: Theme(
          data: data,
          child: Builder(
            builder: (context) {
              final scheme = Theme.of(context).colorScheme;
              final content = ThemeHost.current.preview;
              Widget icon(String key, IconData fallback) =>
                  _icon(context, key, fallback);
              return Material(
                color: background == null ? scheme.surface : Colors.transparent,
                child: Stack(
                  children: [
                    if (background case final bg?) Positioned.fill(child: bg),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        AppBar(
                          primary: false,
                          automaticallyImplyLeading: false,
                          title: Text(ThemeHost.current.appName),
                          actions: [
                            for (final (key, fallback)
                                in content?.actions ??
                                    const <(String, IconData)>[])
                              IconButton(
                                onPressed: () {},
                                icon: icon(key, fallback),
                              ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(7, 4, 7, 11),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              ...?content?.body(context, icon),
                              Padding(
                                padding: const EdgeInsets.fromLTRB(6, 7, 6, 0),
                                child: Row(
                                  children: [
                                    Expanded(child: _search(context)),
                                    UIs.width7,
                                    Flexible(
                                      flex: 0,
                                      child: TextButton(
                                        onPressed: () {},
                                        child: Text(
                                          libL10n.cancel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ),
                                    Flexible(
                                      flex: 0,
                                      child: FilledButton(
                                        onPressed: () {},
                                        child: Text(
                                          libL10n.ok,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        if ((content?.tabs.length ?? 0) > 1)
                          NavigationBar(
                            height: 62,
                            selectedIndex: 0,
                            labelBehavior:
                                NavigationDestinationLabelBehavior.alwaysHide,
                            destinations: [
                              for (final (key, fallback) in content!.tabs)
                                NavigationDestination(
                                  icon: _icon(context, 'tab.$key', fallback),
                                  selectedIcon: _icon(
                                    context,
                                    'tab.$key.selected',
                                    fallback,
                                    or: 'tab.$key',
                                  ),
                                  label: key,
                                ),
                            ],
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  /// The package's own image for [key], tinted as the app tints it, or the
  /// built-in glyph.
  Widget _icon(
    BuildContext context,
    String key,
    IconData fallback, {
    String? or,
  }) {
    final path = theme.iconPath(key) ?? (or == null ? null : theme.iconPath(or));
    final glyph = Icon(fallback);
    if (path == null) return glyph;
    final iconTheme = IconTheme.of(context);
    final scheme = Theme.of(context).colorScheme;
    return PackageImage(
      path: path,
      size: iconTheme.size ?? 24,
      color:
          theme.iconColor(key, scheme) ??
          iconTheme.color ??
          scheme.onSurface,
      fallback: glyph,
    );
  }

  Widget _search(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = ComponentStyles.of(context).search;
    return Container(
      constraints: BoxConstraints(minHeight: style.height ?? 34),
      padding:
          style.padding ??
          const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      decoration: ShapeDecoration(
        shape: style.shape(const StadiumBorder()),
        color: style.backgroundColor ?? scheme.surfaceContainerLow,
      ),
      child: Row(
        children: [
          Icon(Icons.search, size: 17, color: style.iconColor ?? scheme.outline),
          UIs.width7,
          Expanded(
            child: Text(
              libL10n.search,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                color: style.hintColor ?? scheme.outline,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// An icon pack's icons, each under its key, drawn as the app draws them in
/// the theme in use: a pack has no colors of its own to preview.
class ThemeIconPackPreview extends StatelessWidget {
  const ThemeIconPackPreview({super.key, required this.pack});

  final ThemeIconPack pack;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final icons = ThemeHost.current.icons;
    final keys = pack.iconFiles.keys.toList()..sort();
    return Semantics(
      image: true,
      label: libL10n.preview,
      excludeSemantics: true,
      child: Wrap(
        spacing: 7,
        runSpacing: 7,
        children: [
          for (final key in keys)
            SizedBox(
              width: 72,
              child: Column(
                children: [
                  PackageImage(
                    path: pack.iconPath(key)!,
                    size: 28,
                    color:
                        pack.iconColor(key, scheme) ??
                        (icons.tints(key) ? scheme.onSurface : null),
                  ),
                  UIs.height7,
                  Text(
                    key,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: UIs.text11Grey,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
