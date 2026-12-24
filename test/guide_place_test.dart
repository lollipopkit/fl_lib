import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// Where [GuideView] puts its card.
///
/// It picked the widest margin around the spot without asking whether the
/// card fit in it. A spot covering nearly the whole window — a remote
/// desktop's canvas, with a toolbar above and a navigation bar below — left
/// every margin thinner than the card, and it overflowed out of the strip
/// under the navigation bar with its text cut off.
void main() {
  const size = Size(800, 1200);
  const body = 'One finger moves the pointer like a touchpad.';

  Future<void> pump(WidgetTester tester, Rect spot) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        supportedLocales: LibLocalizations.supportedLocales,
        home: GuideView(
          steps: [GuideStep(title: 'Touchpad', body: body, spot: spot)],
          step: 0,
          onStep: (_) {},
          onDone: () {},
        ),
      ),
    );
  }

  Rect card(WidgetTester tester) => tester.getRect(
    find.ancestor(of: find.text(body), matching: find.byType(Material)).first,
  );

  testWidgets('a spot with no room around it gets the card over it', (
    tester,
  ) async {
    await pump(tester, const Rect.fromLTWH(0, 60, 800, 1060));

    expect(tester.takeException(), isNull);
    final rect = card(tester);
    expect((Offset.zero & size).contains(rect.topLeft), isTrue);
    expect(rect.bottom, lessThanOrEqualTo(size.height));
    // At the bottom, where a spot-less guide puts it.
    expect(rect.bottom, greaterThan(size.height / 2));
  });

  testWidgets('a small spot keeps the card beside it', (tester) async {
    const spot = Rect.fromLTWH(700, 20, 40, 40);
    await pump(tester, spot);

    expect(tester.takeException(), isNull);
    final rect = card(tester);
    expect(rect.overlaps(spot.inflate(6)), isFalse);
    expect(rect.top, greaterThanOrEqualTo(spot.bottom));
  });

  testWidgets('an open keyboard is no room for the card', (tester) async {
    tester.view.viewInsets = const FakeViewPadding(bottom: 700);
    // A bar over the keyboard, whose larger margin is the one below it.
    const bar = Rect.fromLTWH(0, 300, 800, 42);
    await pump(tester, bar);

    expect(tester.takeException(), isNull);
    expect(card(tester).bottom, lessThanOrEqualTo(size.height - 700));
  });

  testWidgets('short of room, the text scrolls and the button stays', (
    tester,
  ) async {
    Future<void> check(Rect? spot, double bottom) async {
      var done = 0;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [LibLocalizations.delegate],
          supportedLocales: LibLocalizations.supportedLocales,
          home: GuideView(
            steps: [GuideStep(title: 'Keys', body: body * 6, spot: spot)],
            step: 0,
            onStep: (_) {},
            onDone: () => done++,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final button = find.byType(TextButton);
      expect(tester.getRect(button).bottom, lessThanOrEqualTo(bottom));
      await tester.tap(button);
      expect(done, 1);
    }

    // A phone on its side, the keyboard up and a bar over it.
    tester.view.physicalSize = const Size(874, 402);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 209);
    addTearDown(tester.view.reset);
    await check(const Rect.fromLTWH(0, 151, 874, 42), 402 - 209);

    tester.view.viewInsets = FakeViewPadding.zero;
    for (final height in [190.0, 110.0]) {
      tester.view.physicalSize = Size(874, height);
      await check(null, height);
    }
  });

  testWidgets('a step starts at its top, wherever the last was left', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 190);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> show(int step) => tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        supportedLocales: LibLocalizations.supportedLocales,
        home: GuideView(
          steps: [GuideStep(body: body * 6), GuideStep(body: body * 6)],
          step: step,
          onStep: (_) {},
          onDone: () {},
        ),
      ),
    );
    double offset() =>
        tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels;

    await show(0);
    await tester.drag(find.byType(Scrollable), const Offset(0, -60));
    await tester.pump();
    expect(offset(), greaterThan(0));
    await show(1);
    expect(offset(), 0);
  });
}
