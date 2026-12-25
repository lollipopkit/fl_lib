import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('root CustomAppBar without leading keeps default 16pt title inset', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(appBar: CustomAppBar(title: Text('Root'))),
      ),
    );
    await tester.pump();
    expect(
      tester.getTopLeft(find.text('Root')).dx,
      NavigationToolbar.kMiddleSpacing,
    );
  });

  testWidgets('pushed route CustomAppBar tightens back-button-to-title spacing', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      appBar: CustomAppBar(title: Text('Detail')),
                    ),
                  ),
                );
              },
              child: const Text('Go'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Go'));
    await tester.pumpAndSettle();
    expect(find.byType(BackButton), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Detail')).dx,
      kMinInteractiveDimension,
    );
  });

  testWidgets('explicit leading and drawer CustomAppBar tighten title spacing', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          appBar: CustomAppBar(leading: BackButton(), title: Text('Explicit')),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester.getTopLeft(find.text('Explicit')).dx,
      kMinInteractiveDimension,
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          drawer: Drawer(),
          appBar: CustomAppBar(title: Text('DrawerPage')),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester.getTopLeft(find.text('DrawerPage')).dx,
      kMinInteractiveDimension,
    );
  });

  testWidgets('explicit CustomAppBar and AppBarTheme spacing overrides win', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          appBar: CustomAppBar(
            leading: BackButton(),
            leadingWidth: 60,
            titleSpacing: 10,
            title: Text('Custom'),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.getTopLeft(find.text('Custom')).dx, 70);

    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        theme: ThemeData(
          appBarTheme: const AppBarTheme(leadingWidth: 52, titleSpacing: 8),
        ),
        home: const Scaffold(
          appBar: CustomAppBar(leading: BackButton(), title: Text('Themed')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('Themed')).dx, 60);
  });

  testWidgets('compact leading spacing preserves trailing margin for long titles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const longTitle =
        'Very Long Page Title That Must Ellipsize Before Screen Edge';
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          appBar: CustomAppBar(
            leading: BackButton(),
            title: Text(longTitle),
          ),
        ),
      ),
    );
    await tester.pump();
    final titleRectNoActions = tester.getRect(find.text(longTitle));
    expect(titleRectNoActions.left, kMinInteractiveDimension);
    expect(
      titleRectNoActions.right,
      lessThanOrEqualTo(320 - NavigationToolbar.kMiddleSpacing),
    );

    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: Scaffold(
          appBar: CustomAppBar(
            leading: const BackButton(),
            title: const Text(longTitle),
            actions: [
              TextButton(onPressed: () {}, child: const Text('Save')),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    final titleRectWithAction = tester.getRect(find.text(longTitle));
    final actionRect = tester.getRect(find.byType(TextButton));
    expect(titleRectWithAction.left, kMinInteractiveDimension);
    expect(actionRect.left - titleRectWithAction.right, greaterThanOrEqualTo(8));
  });

  testWidgets('fullscreenDialog, PaneScope closeDetail, and RTL tighten spacing cleanly', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    fullscreenDialog: true,
                    builder: (_) => const Scaffold(
                      appBar: CustomAppBar(title: Text('Dialog')),
                    ),
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(CloseButton), findsOneWidget);
    expect(tester.getTopLeft(find.text('Dialog')).dx, kMinInteractiveDimension);

    // RTL: leading sits on the right, title sits immediately left of 48pt leading,
    // and keeps trailing (left-edge) margin for long titles.
    const rtlTitle = 'عنوان طويل جداً لاختبار الهوامش في شريط التطبيق';
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: const Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            appBar: CustomAppBar(
              leading: BackButton(),
              title: Text(rtlTitle),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final rtlRect = tester.getRect(find.text(rtlTitle));
    expect(rtlRect.right, closeTo(320 - kMinInteractiveDimension, 0.5));
    expect(rtlRect.left, greaterThanOrEqualTo(NavigationToolbar.kMiddleSpacing));

    // PaneScope: detail pane root with closeDetail tightens spacing, while
    // a sibling pane outside the detail navigator keeps the default 16pt inset.
    final paneNavKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: PaneScope(
          navigatorKey: paneNavKey,
          split: true,
          closeDetail: () {},
          child: Navigator(
            key: paneNavKey,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(
                appBar: CustomAppBar(title: Text('PaneDetail')),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(BackButton), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('PaneDetail')).dx,
      kMinInteractiveDimension,
    );

    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: PaneScope(
          navigatorKey: GlobalKey<NavigatorState>(),
          split: true,
          closeDetail: () {},
          child: const Scaffold(
            appBar: CustomAppBar(title: Text('PaneList')),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester.getTopLeft(find.text('PaneList')).dx,
      NavigationToolbar.kMiddleSpacing,
    );

    // Centered titles retain symmetric 16pt margins on both sides.
    const centeredLong =
        'Very Long Centered Title That Keeps Symmetric Margins';
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: const Scaffold(
          appBar: CustomAppBar(
            leading: BackButton(),
            centerTitle: true,
            title: Text(centeredLong),
          ),
        ),
      ),
    );
    await tester.pump();
    final centeredRect = tester.getRect(find.text(centeredLong));
    expect(
      centeredRect.left,
      kMinInteractiveDimension + NavigationToolbar.kMiddleSpacing,
    );
    expect(
      centeredRect.right,
      lessThanOrEqualTo(320 - NavigationToolbar.kMiddleSpacing),
    );
  });
}
