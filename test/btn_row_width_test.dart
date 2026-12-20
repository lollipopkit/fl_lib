import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// [Btn.row] and [Btn.elevated]'s labels shrink to an ellipsis where width is
/// bounded, and are laid out whole where it is not — beside an [Expanded], in
/// a dialog — instead of failing the flex assertion there.
void main() {
  Future<void> pump(WidgetTester tester, Widget child) => tester.pumpWidget(
    MaterialApp(home: Scaffold(body: Center(child: child))),
  );

  Widget button() => Btn.row(
    text: 'A label long enough to need the whole row and more',
    icon: const Icon(Icons.add),
    onTap: () {},
  );

  testWidgets('beside an Expanded, where its width is unbounded', (
    tester,
  ) async {
    await pump(
      tester,
      Row(children: [const Expanded(child: Text('What this is')), button()]),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('in an intrinsic width, as a dialog lays it out', (
    tester,
  ) async {
    await pump(tester, IntrinsicWidth(child: button()));
    expect(tester.takeException(), isNull);
  });

  testWidgets('its dry baseline is the one it lays out with, unbounded', (
    tester,
  ) async {
    await pump(
      tester,
      Row(children: [const Expanded(child: Text('What this is')), button()]),
    );
    final row = tester.renderObject<RenderFlex>(
      find
          .descendant(
            of: find.byType(Btn),
            matching: find.byWidgetPredicate((w) => w is Flex),
          )
          .first,
    );
    expect(row.constraints.hasBoundedWidth, isFalse);
    // Read outside a layout, which only an intrinsics check may.
    RenderObject.debugCheckingIntrinsics = true;
    final double? laidOut;
    try {
      laidOut = row.getDistanceToBaseline(TextBaseline.alphabetic);
    } finally {
      RenderObject.debugCheckingIntrinsics = false;
    }
    expect(laidOut, isNotNull);
    expect(row.getDryBaseline(row.constraints, TextBaseline.alphabetic), laidOut);
    expect(row.getDryLayout(row.constraints), row.size);
  });

  testWidgets('in a narrow box, ends in an ellipsis', (tester) async {
    await pump(tester, SizedBox(width: 120, child: button()));
    expect(tester.takeException(), isNull);
    final label = tester.widget<Text>(
      find.text('A label long enough to need the whole row and more'),
    );
    expect(label.overflow, TextOverflow.ellipsis);
    expect(
      tester.getSize(find.byType(Btn)).width,
      lessThanOrEqualTo(120),
    );
  });

  testWidgets('Btn.elevated with icon truncates inside narrow box and handles unbounded width', (
    tester,
  ) async {
    for (final size in const [MainAxisSize.min, MainAxisSize.max]) {
      Widget elevated() => Btn.elevated(
        text: 'A label long enough to need the whole row and more',
        icon: const Icon(Icons.terminal),
        mainAxisSize: size,
        onTap: () {},
      );

      await pump(tester, SizedBox(width: 140, child: elevated()));
      expect(tester.takeException(), isNull);
      final label = tester.widget<Text>(
        find.text('A label long enough to need the whole row and more'),
      );
      expect(label.maxLines, 1);
      expect(label.overflow, TextOverflow.ellipsis);
      expect(
        tester.getSize(find.byType(ElevatedButton)).width,
        lessThanOrEqualTo(140),
      );

      await pump(
        tester,
        Row(children: [const Expanded(child: Text('Title')), elevated()]),
      );
      expect(tester.takeException(), isNull);

      await pump(tester, IntrinsicWidth(child: elevated()));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('Btn.row and Btn.elevated keep icon on the start side under RTL', (
    tester,
  ) async {
    await pump(
      tester,
      Directionality(
        textDirection: TextDirection.rtl,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Btn.row(
              text: 'Row',
              icon: const Icon(Icons.add),
              onTap: () {},
            ),
            Btn.elevated(
              text: 'Elevated',
              icon: const Icon(Icons.terminal),
              mainAxisSize: MainAxisSize.min,
              onTap: () {},
            ),
          ],
        ),
      ),
    );

    expect(
      tester.getCenter(find.byIcon(Icons.add)).dx,
      greaterThan(tester.getCenter(find.text('Row')).dx),
    );
    expect(
      tester.getCenter(find.byIcon(Icons.terminal)).dx,
      greaterThan(tester.getCenter(find.text('Elevated')).dx),
    );
  });
}
