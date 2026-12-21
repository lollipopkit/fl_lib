/// The theme store's preview: the theme the app would draw, built only for a
/// row that is opened, with its variants and brightnesses to look through.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:toml/toml.dart';

import 'helper.dart';

void main() {
  // The theme is built as the app builds it, which reads the user's fonts.
  setUp(() async {
    await openTestThemeStore();
  });
  tearDown(() async {
    await closeTestThemeStore();
  });

  testWidgets('draws the variant and brightness picked', (tester) async {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('theme-store-preview-'),
    ))!;
    addTearDown(() => root.deleteSync(recursive: true));
    final manifest = TomlDocument.fromMap({
      'id': 'test.pride',
      'name': 'Pride',
      'modes': ['light', 'dark'],
      'schema': {'min': 3, 'max': 3},
      'variants': {
        'trans': {
          'name': 'Trans',
          'colors': {
            'palette': {
              'light': {'primary': 0xFF1F74A8},
              'dark': {'primary': 0xFF5BCEFA},
            },
          },
        },
        'rainbow': {
          'name': 'Rainbow',
          'colors': {
            'palette': {
              'light': {'primary': 0xFF1F49D6},
            },
          },
        },
      },
    }).toString();
    final theme = (await tester.runAsync(
      () => ThemePackages.installAssets({
        'manifest.toml': Uint8List.fromList(utf8.encode(manifest)),
      }, rootDirectory: root.path),
    ))!;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ThemeStorePreview(theme: theme, rootDirectory: root.path),
          ),
        ),
      ),
    );

    Color button() {
      final material = tester.widget<Material>(
        find.descendant(
          of: find.byType(FilledButton),
          matching: find.byType(Material),
        ),
      );
      return material.color!;
    }

    expect(button(), const Color(0xFF1F74A8), reason: 'the first variant');

    await tester.tap(find.text('Rainbow'));
    await tester.pump();
    expect(button(), const Color(0xFF1F49D6));

    await tester.tap(find.text('Trans'));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.dark_mode_outlined));
    await tester.pump();
    expect(button(), const Color(0xFF5BCEFA), reason: 'the dark palette');
  });

  testWidgets(
    'hides duplicate variant bar when showVariants is false and syncs external variant updates',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('theme-store-preview-sync-'),
      ))!;
      addTearDown(() => root.deleteSync(recursive: true));
      final manifest = TomlDocument.fromMap({
        'id': 'test.gruvbox',
        'name': 'Gruvbox',
        'modes': ['light', 'dark'],
        'schema': {'min': 3, 'max': 3},
        'variants': {
          'green': {
            'name': 'Green',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF79740E},
              },
            },
          },
          'blue': {
            'name': 'Blue',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF076678},
              },
            },
          },
        },
      }).toString();
      final green = (await tester.runAsync(
        () => ThemePackages.installAssets({
          'manifest.toml': Uint8List.fromList(utf8.encode(manifest)),
        }, rootDirectory: root.path),
      ))!;
      final blue = ThemePackages.installed(
        green.installationId,
        variant: 'blue',
        rootDirectory: root.path,
      )!;

      Widget wrap(ThemePackage pkg) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ThemeStorePreview(
              theme: pkg,
              rootDirectory: root.path,
              showVariants: false,
            ),
          ),
        ),
      );

      Color button() => tester
          .widget<Material>(
            find.descendant(
              of: find.byType(FilledButton),
              matching: find.byType(Material),
            ),
          )
          .color!;

      await tester.pumpWidget(wrap(green));
      expect(find.text('Green'), findsNothing);
      expect(find.text('Blue'), findsNothing);
      expect(find.byIcon(Icons.light_mode_outlined), findsOneWidget);
      expect(button(), const Color(0xFF79740E));

      await tester.pumpWidget(wrap(blue));
      await tester.pump();
      expect(button(), const Color(0xFF076678));

      // Switching from showVariants: true (internally picked blue) to
      // showVariants: false (parent passes green) resyncs to green.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ThemeStorePreview(
                theme: green,
                rootDirectory: root.path,
                showVariants: true,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Blue'));
      await tester.pump();
      expect(button(), const Color(0xFF076678));

      await tester.pumpWidget(wrap(green));
      await tester.pump();
      expect(button(), const Color(0xFF79740E));
    },
  );

  testWidgets(
    'scrolls many long variant names horizontally on narrow screens without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('theme-store-preview-many-'),
      ))!;
      addTearDown(() => root.deleteSync(recursive: true));
      final manifest = TomlDocument.fromMap({
        'id': 'test.material',
        'name': 'Gruvbox Material',
        'modes': ['light', 'dark'],
        'schema': {'min': 3, 'max': 3},
        'variants': {
          'med_green': {
            'name': 'Medium Green',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF6C782E},
              },
            },
          },
          'med_blue': {
            'name': 'Medium Blue',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF45707A},
              },
            },
          },
          'hard_green': {
            'name': 'Hard Green',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF5A6522},
              },
            },
          },
          'hard_blue': {
            'name': 'Hard Blue',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF355C66},
              },
            },
          },
          'soft_green': {
            'name': 'Soft Green',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF7B873A},
              },
            },
          },
          'soft_blue': {
            'name': 'Soft Blue',
            'colors': {
              'palette': {
                'light': {'primary': 0xFF56838D},
              },
            },
          },
        },
      }).toString();
      final theme = (await tester.runAsync(
        () => ThemePackages.installAssets({
          'manifest.toml': Uint8List.fromList(utf8.encode(manifest)),
        }, rootDirectory: root.path),
      ))!;

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
            child: Scaffold(
              body: SingleChildScrollView(
                child: ThemeStorePreview(theme: theme, rootDirectory: root.path),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('Soft Blue'));
      await tester.tap(find.text('Soft Blue'));
      await tester.pump();
      final btnColor = tester
          .widget<Material>(
            find.descendant(
              of: find.byType(FilledButton),
              matching: find.byType(Material),
            ),
          )
          .color;
      expect(btnColor, const Color(0xFF56838D));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'strips host bottom safe-area inset so preview NavigationBar and action row are not clipped',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
      tester.view.viewPadding = const FakeViewPadding(top: 59, bottom: 34);
      addTearDown(tester.view.reset);

      final prevHost = ThemeHost.current;
      ThemeHost.init(
        ThemeHost(
          store: prevHost.store,
          appName: 'ServerBox',
          icons: prevHost.icons,
          preview: ThemePreviewContent(
            body: (_, _) => const [
              Card(child: SizedBox(height: 64)),
              Card(child: SizedBox(height: 64)),
              ListTile(title: Text('ssh web-01')),
            ],
            tabs: const [
              ('server', Icons.dns_outlined),
              ('ssh', Icons.terminal),
            ],
          ),
        ),
      );
      addTearDown(() => ThemeHost.init(prevHost));

      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('theme-store-preview-inset-'),
      ))!;
      addTearDown(() => root.deleteSync(recursive: true));
      final manifest = TomlDocument.fromMap({
        'id': 'test.inset',
        'name': 'Inset',
        'modes': ['light'],
        'schema': {'min': 3, 'max': 3},
      }).toString();
      final theme = (await tester.runAsync(
        () => ThemePackages.installAssets({
          'manifest.toml': Uint8List.fromList(utf8.encode(manifest)),
        }, rootDirectory: root.path),
      ))!;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ThemeStorePreview(theme: theme, rootDirectory: root.path),
            ),
          ),
        ),
      );
      await tester.pump();

      final navRect = tester.getRect(find.byType(NavigationBar));
      final okRect = tester.getRect(find.byType(FilledButton));
      // NavigationBar must stay at its 62pt height without the 34pt device inset,
      // and the action button row must sit completely above the NavigationBar.
      expect(navRect.height, 62);
      expect(okRect.bottom, lessThanOrEqualTo(navRect.top));
      expect(tester.takeException(), isNull);
    },
  );
}
