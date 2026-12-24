import 'dart:ui' as ui;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The fade over a row that runs off its place.
void main() {
  final fade = find.byType(EdgeFadeScroll);

  /// The offscreen layer the row is masked in, null where it is not.
  Object? mask(WidgetTester tester) => tester.renderObject(fade).debugLayer;

  const ink = Color(0xFF336699);

  /// A row of [itemWidth] squares in a place [width]x[height].
  Widget row({
    double width = 400,
    double height = 60,
    double itemWidth = 300,
    double fade = EdgeFadeScroll.defaultFade,
    bool reverse = false,
    TextDirection textDirection = TextDirection.ltr,
    Color? fadeColor,
    ScrollController? controller,
    Widget? child,
  }) => Directionality(
    textDirection: textDirection,
    child: Center(
      child: RepaintBoundary(
        child: SizedBox(
          width: width,
          height: height,
          child: EdgeFadeRow(
            fade: fade,
            reverse: reverse,
            fadeColor: fadeColor,
            controller: controller,
            child:
                child ??
                Row(
                  children: [
                    for (var i = 0; i < 4; i++)
                      Container(width: itemWidth, height: height, color: ink),
                  ],
                ),
          ),
        ),
      ),
    ),
  );

  Future<void> scrollTo(WidgetTester tester, double offset) async {
    tester.state<ScrollableState>(find.byType(Scrollable)).position.jumpTo(
      offset,
    );
    await tester.pump();
  }

  /// The colours at the left end, in the middle and at the right end.
  Future<List<Color>> ends(WidgetTester tester) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.ancestor(of: fade, matching: find.byType(RepaintBoundary)).first,
    );
    return (await tester.runAsync(() async {
      final image = await boundary.toImage();
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      ))!;
      final rowY = image.height ~/ 2;
      Color at(int x) {
        final i = (rowY * image.width + x) * 4;
        return Color.fromARGB(
          bytes.getUint8(i + 3),
          bytes.getUint8(i),
          bytes.getUint8(i + 1),
          bytes.getUint8(i + 2),
        );
      }

      final colors = [at(0), at(image.width ~/ 2), at(image.width - 1)];
      image.dispose();
      return colors;
    }))!;
  }

  /// Which ends are faded: (left, right).
  Future<(bool, bool)> faded(WidgetTester tester) async {
    final [left, middle, right] = await ends(tester);
    expect(middle.a, 1, reason: 'the middle is never faded');
    return (left.a < 0.3, right.a < 0.3);
  }

  testWidgets('a row that fits is not masked at all', (tester) async {
    await tester.pumpWidget(row(itemWidth: 60));

    // Not a mask that happens to be transparent: the mask is a `saveLayer`,
    // and a row with nothing off either end should not pay for one.
    expect(mask(tester), isNull);
  });

  testWidgets('a wider row is masked from its first frame', (tester) async {
    await tester.pumpWidget(row());

    expect(mask(tester), isA<ShaderMaskLayer>());
    expect(await faded(tester), (false, true));
  });

  testWidgets('the fade follows the scroll to each end', (tester) async {
    await tester.pumpWidget(row());

    await scrollTo(tester, 400);
    expect(await faded(tester), (true, true));

    await scrollTo(tester, 800);
    expect(await faded(tester), (true, false));
  });

  testWidgets('a reversed row fades the end it runs off', (tester) async {
    await tester.pumpWidget(row(reverse: true));
    expect(await faded(tester), (true, false));

    await scrollTo(tester, 800);
    expect(await faded(tester), (false, true));
  });

  testWidgets('right to left, a row starts at the right', (tester) async {
    await tester.pumpWidget(row(textDirection: TextDirection.rtl));
    expect(await faded(tester), (true, false));

    await tester.pumpWidget(
      row(textDirection: TextDirection.rtl, reverse: true),
    );
    await tester.pump();
    expect(await faded(tester), (false, true));
  });

  testWidgets('a row that grows or shrinks takes the mask and drops it', (
    tester,
  ) async {
    await tester.pumpWidget(row(itemWidth: 60));
    expect(mask(tester), isNull);

    // Nobody scrolled. What the row holds decides whether it runs off.
    await tester.pumpWidget(row());
    await tester.pump();
    expect(mask(tester), isNotNull);

    await tester.pumpWidget(row(itemWidth: 60));
    await tester.pump();
    expect(mask(tester), isNull);
  });

  testWidgets('a child that grows by itself keeps its state', (tester) async {
    final key = GlobalKey<_GrowingState>();
    var made = 0;
    Widget growing() =>
        row(child: _Growing(key: key, onInit: () => made++));
    await tester.pumpWidget(growing());
    expect(mask(tester), isNull);

    key.currentState!.width = 900;
    await tester.pump();
    await tester.pump();
    expect(mask(tester), isNotNull);

    key.currentState!.width = 100;
    await tester.pump();
    await tester.pump();
    expect(mask(tester), isNull);
    expect(made, 1);
  });

  testWidgets('scrolling builds nothing', (tester) async {
    var built = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 400,
            height: 60,
            child: EdgeFadeScroll(
              builder: (_, controller) {
                built++;
                return ListView.builder(
                  controller: controller,
                  scrollDirection: Axis.horizontal,
                  itemCount: 4,
                  itemBuilder: (_, _) => const SizedBox(width: 300),
                );
              },
            ),
          ),
        ),
      ),
    );
    await scrollTo(tester, 100);
    await scrollTo(tester, 800);

    expect(mask(tester), isNotNull);
    expect(built, 1);
  });

  testWidgets('over one opaque colour the ends are painted, not masked', (
    tester,
  ) async {
    const ground = Color(0xFFFFFFFF);
    await tester.pumpWidget(row(fadeColor: ground));
    await scrollTo(tester, 400);

    expect(mask(tester), isNull);
    final [left, middle, right] = await ends(tester);
    expect(middle, ink);
    for (final end in [left, right]) {
      expect(end.a, 1);
      expect(end.r, greaterThan(0.9), reason: 'the ground covers the ink');
    }
  });

  testWidgets('a translucent colour cannot cover, so the row is masked', (
    tester,
  ) async {
    await tester.pumpWidget(row(fadeColor: const Color(0x80FFFFFF)));
    expect(mask(tester), isNotNull);

    // And one that turns opaque takes the mask away.
    await tester.pumpWidget(row(fadeColor: const Color(0xFFFFFFFF)));
    expect(mask(tester), isNull);
  });

  testWidgets('a controller of the caller scrolls the row and outlives it', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(row(controller: controller));

    controller.jumpTo(800);
    await tester.pump();
    expect(await faded(tester), (true, false));

    // Taken away, the row reads one of its own again.
    await tester.pumpWidget(row());
    expect(controller.hasClients, isFalse);
    expect(mask(tester), isNotNull);

    await tester.pumpWidget(const SizedBox());
    // Throws once disposed.
    controller.addListener(() {});
  });

  testWidgets('a line of tags wider than its place fades', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Center(
            child: SizedBox(
              width: 200,
              height: TagSwitcher.kTagBtnHeight,
              child: TagSwitcher(
                tags: {for (var i = 0; i < 9; i++) 'group-$i'}.vn,
                initTag: TagSwitcher.kDefaultTag,
                onTagChanged: (_) {},
                singleLine: true,
              ),
            ),
          ),
        ),
      ),
    );

    expect(mask(tester), isNotNull);
  });

  testWidgets('zero fade or empty bounds skips masking', (tester) async {
    await tester.pumpWidget(row(fade: 0));
    expect(mask(tester), isNull);

    await tester.pumpWidget(row(width: 0));
    expect(mask(tester), isNull);

    await tester.pumpWidget(row(height: 0));
    expect(mask(tester), isNull);
  });

  testWidgets('the unfaded edge stays opaque to the outermost pixel', (
    tester,
  ) async {
    await tester.pumpWidget(row());
    final [startLeft, _, _] = await ends(tester);
    expect(startLeft.a, 1);

    await scrollTo(tester, 800);
    final [_, _, endRight] = await ends(tester);
    expect(endRight.a, 1);
  });

  test('negative or NaN fade is rejected', () {
    expect(
      () => EdgeFadeRow(fade: -1, child: const SizedBox()),
      throwsAssertionError,
    );
    expect(
      () => EdgeFadeRow(fade: double.nan, child: const SizedBox()),
      throwsAssertionError,
    );
    expect(
      () => EdgeFadeScroll(
        fade: -1,
        builder: (_, _) => const SizedBox(),
      ),
      throwsAssertionError,
    );
    expect(
      () => EdgeFadeScroll(
        fade: double.nan,
        builder: (_, _) => const SizedBox(),
      ),
      throwsAssertionError,
    );
  });
}

class _Growing extends StatefulWidget {
  const _Growing({super.key, required this.onInit});

  final VoidCallback onInit;

  @override
  State<_Growing> createState() => _GrowingState();
}

class _GrowingState extends State<_Growing> {
  double _width = 100;
  set width(double value) => setState(() => _width = value);

  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => SizedBox(width: _width, height: 60);
}
