import 'package:material_ui/material_ui.dart';
import 'package:fl_lib/src/theme/icon_pack.dart';
import 'package:fl_lib/src/theme/package.dart';
import 'package:fl_lib/src/theme/style.dart';

import 'package:fl_lib/src/theme/view/package_image.dart';
import 'package:fl_lib/src/theme/host.dart';

/// A package image tinted like an icon, with the built-in glyph as fallback:
/// the chosen icon pack's, else the theme's. Untinted where the app says so
/// ([ThemeIcons.untinted]).
///
/// When [fallbackKeys] is provided, the first key among `[keyName, ...fallbackKeys]`
/// that resolves to an active package image is used within a single listener
/// instead of nesting multiple [ThemeIconAsset] widgets.
class ThemeIconAsset extends StatelessWidget {
  const ThemeIconAsset({
    required this.keyName,
    required this.fallback,
    this.fallbackKeys = const [],
    super.key,
  });

  final String keyName;
  final List<String> fallbackKeys;
  final Widget fallback;

  static Object? _cachedSettings;
  static Listenable? _cachedListenable;

  static Listenable _listenable() {
    final settings = ThemeHost.settings;
    if (!identical(_cachedSettings, settings) || _cachedListenable == null) {
      _cachedSettings = settings;
      _cachedListenable = Listenable.merge([
        settings.appThemePackage.listenable(),
        // A variant of the same package changes the preset and not the package,
        // and its icon colors can differ.
        settings.appThemePreset.listenable(),
        settings.appIconPack.listenable(),
        ThemePackages.preview,
        ThemeIconPacks.preview,
      ]);
    }
    return _cachedListenable!;
  }

  Widget _buildResolved(
    BuildContext context,
    IconThemeData iconTheme,
    ColorScheme scheme,
    List<(String, String)> matches,
    int index,
  ) {
    if (index >= matches.length) return fallback;
    final (matchedKey, path) = matches[index];
    return PackageImage(
      path: path,
      size: iconTheme.size ?? 24,
      // A package that names a color for this icon overrides the one the
      // ambient icon theme would give it; without one it follows that theme,
      // which is what every icon did before a package could say otherwise.
      color:
          ThemePackages.activeIconColor(matchedKey, scheme) ??
          (ThemeHost.current.icons.tints(matchedKey)
              ? iconTheme.color ?? scheme.onSurface
              : null),
      fallback: _buildResolved(context, iconTheme, scheme, matches, index + 1),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _listenable(),
    builder: (context, _) {
      List<(String, String)>? matches;
      if (ThemePackages.activeIconPath(keyName) case final path?) {
        (matches ??= []).add((keyName, path));
      }
      for (final key in fallbackKeys) {
        if (ThemePackages.activeIconPath(key) case final path?) {
          (matches ??= []).add((key, path));
        }
      }
      if (matches == null) return fallback;
      final iconTheme = IconTheme.of(context);
      final scheme = Theme.of(context).colorScheme;
      return _buildResolved(context, iconTheme, scheme, matches, 0);
    },
  );
}

/// Resolves shared navigation symbols through the active in-app icon family.
/// Symbols without a semantic counterpart keep their original glyph.
class ThemedIcon extends StatelessWidget {
  const ThemedIcon(this.icon, {super.key, this.size, this.color});

  final IconData icon;
  final double? size;
  final Color? color;

  static Object? _cachedSettings;
  static Listenable? _cachedListenable;

  static Listenable _listenable() {
    final settings = ThemeHost.settings;
    if (!identical(_cachedSettings, settings) || _cachedListenable == null) {
      _cachedSettings = settings;
      _cachedListenable = Listenable.merge([
        settings.appIconStyle.listenable(),
        ThemePackages.preview,
      ]);
    }
    return _cachedListenable!;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _listenable(),
      builder: (context, _) {
        final symbol = ThemeHost.current.icons.symbols[icon];
        final selected =
            (ThemePackages.preview.value?.iconStyle ??
                    ThemeHost.settings.appIconStyle.fetch()) ==
                IconStyle.mingcute
            ? (symbol?.mingcute ?? icon)
            : icon;
        final fallback = Icon(selected, size: size, color: color);
        final key = symbol?.iconKey;
        if (key == null) return fallback;
        return IconTheme.merge(
          data: IconThemeData(size: size, color: color),
          child: ThemeIconAsset(keyName: key, fallback: fallback),
        );
      },
    );
  }
}
