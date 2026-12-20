import 'dart:ui';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('CountDownBtn disables button while counting and stops at zero', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();

    var tapped = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CountDownBtn(
            seconds: 2,
            text: 'Run',
            afterColor: Colors.red,
            onTap: () => tapped++,
          ),
        ),
      ),
    );

    expect(find.text('2 s'), findsOneWidget);
    expect(
      tester.widget<TextButton>(find.byType(TextButton)).onPressed,
      isNull,
    );
    expect(
      tester.getSemantics(find.byType(TextButton)).flagsCollection.isEnabled,
      Tristate.isFalse,
    );
    expect(tester.widget<Text>(find.text('2 s')).style?.color, isNull);
    await tester.tap(find.byType(TextButton));
    expect(tapped, 0);

    await tester.pump(const Duration(seconds: 1));
    expect(find.text('1 s'), findsOneWidget);
    expect(
      tester.widget<TextButton>(find.byType(TextButton)).onPressed,
      isNull,
    );

    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Run'), findsOneWidget);
    expect(
      tester.widget<TextButton>(find.byType(TextButton)).onPressed,
      isNotNull,
    );
    expect(
      tester.getSemantics(find.byType(TextButton)).flagsCollection.isEnabled,
      Tristate.isTrue,
    );
    expect(tester.widget<Text>(find.text('Run')).style?.color, Colors.red);

    // Extra ticks do not decrement below zero or reschedule timers.
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('Run'), findsOneWidget);
    await tester.tap(find.byType(TextButton));
    expect(tapped, 1);
    handle.dispose();
  });

  testWidgets('CountDownBtn handles zero, negative seconds, fallback label, and dispose', (
    tester,
  ) async {
    for (final initial in const [0, -1]) {
      var tapped = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CountDownBtn(
              seconds: initial,
              onTap: () => tapped++,
            ),
          ),
        ),
      );
      expect(find.text(libL10n.ok), findsOneWidget);
      expect(
        tester.widget<TextButton>(find.byType(TextButton)).onPressed,
        isNotNull,
      );
      await tester.tap(find.byType(TextButton));
      expect(tapped, 1);
    }

    // Disposing mid-countdown leaves no pending timer or exception.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CountDownBtn(seconds: 3, text: 'Go', onTap: () {}),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('CountDownBtn resets timer when seconds changes', (tester) async {
    Widget host(int seconds) => MaterialApp(
      home: Scaffold(
        body: CountDownBtn(seconds: seconds, text: 'Run', onTap: () {}),
      ),
    );

    await tester.pumpWidget(host(3));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('2 s'), findsOneWidget);

    await tester.pumpWidget(host(5));
    expect(find.text('5 s'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('4 s'), findsOneWidget);

    await tester.pumpWidget(host(0));
    expect(find.text('Run'), findsOneWidget);
    expect(
      tester.widget<TextButton>(find.byType(TextButton)).onPressed,
      isNotNull,
    );

    await tester.pumpWidget(host(2));
    expect(find.text('2 s'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Run'), findsOneWidget);
  });
}
