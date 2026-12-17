import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const prop = PrefPropDefault<String>('loose_constraint_store_field', 'val');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    await prop.set('val');
  });

  testWidgets('StoreField stays shrink-wrapped in ListTile.trailing while busy', (
    tester,
  ) async {
    final gate = Completer<void>();
    var callbackStarted = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            child: ListTile(
              title: const Text('Delay'),
              trailing: StoreField<String>(
                prop: prop,
                label: 'Delay',
                callback: (_) {
                  callbackStarted = true;
                  return gate.future;
                },
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('val'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'next');
    await tester.tap(find.text(libL10n.ok));
    // Let the sheet exit transition complete so _openEditSheet resolves and enters isBusy.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();

    expect(callbackStarted, isTrue);
    expect(find.byType(SizedLoading), findsOneWidget);
    expect(tester.takeException(), isNull);
    final trailingSize = tester.getSize(find.byType(StoreField<String>));
    expect(trailingSize.width, lessThan(200));

    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('StoreField busy state works in unbounded Row and IntrinsicWidth', (
    tester,
  ) async {
    final gate = Completer<void>();
    var callbackStarted = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              const Expanded(child: Text('Label')),
              IntrinsicWidth(
                child: StoreField<String>(
                  prop: prop,
                  label: 'Delay',
                  callback: (_) {
                    callbackStarted = true;
                    return gate.future;
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );

    await tester.tap(find.text('val'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'next2');
    await tester.tap(find.text(libL10n.ok));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();

    expect(callbackStarted, isTrue);
    expect(find.byType(SizedLoading), findsOneWidget);
    expect(tester.takeException(), isNull);

    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('TipText shrink-wraps and supports narrow, unbounded, and intrinsic widths', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 320,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TipText('Font', 'Help'),
                ),
              ),
              SizedBox(
                width: 34,
                child: TipText('F', 'Help'),
              ),
              Row(
                children: [
                  Expanded(child: Text('Left')),
                  TipText('Unbounded', 'Help'),
                ],
              ),
              IntrinsicWidth(
                child: TipText('Intrinsic', 'Help'),
              ),
            ],
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(
      tester.getSize(find.byType(TipText).first).width,
      lessThan(200),
    );
  });

  testWidgets('Btn.column shrink-wraps vertically and forwards alignment/size', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: Align(
              alignment: Alignment.topLeft,
              child: Btn.column(
                text: 'Run',
                icon: const Icon(Icons.play_arrow),
                mainAxisAlignment: MainAxisAlignment.center,
                onTap: () {},
              ),
            ),
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(Btn)).height, lessThan(120));
    final col = tester.widget<Column>(
      find.descendant(of: find.byType(Btn), matching: find.byType(Column)),
    );
    expect(col.mainAxisSize, MainAxisSize.min);
    expect(col.mainAxisAlignment, MainAxisAlignment.center);
  });

  testWidgets('KvRow elides long values and works in unbounded Row with onTap', (
    tester,
  ) async {
    const longVal =
        'a_very_long_value_string_that_exceeds_available_row_width_by_far';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              SizedBox(
                width: 220,
                child: KvRow(k: 'Host', v: longVal, onTap: () {}),
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: KvRow(k: 'Host', v: 'short', onTap: () {}),
              ),
            ],
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.text(longVal)).width, lessThan(220));
  });

  testWidgets('SessionTabBar sheet leading Center keeps shrink-wrapped height', (
    tester,
  ) async {
    Future<void> check(IconData? leadingIcon) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SessionTabBar(
              names: const ['Home', 'Box'],
              index: 1,
              leadingIcon: leadingIcon,
              leadingActions: const [],
              sessionActions: const [],
              onTap: (_) {},
              onClose: (_) {},
            ),
          ),
        ),
      );
      await tester.tap(find.text('Box'));
      await tester.pumpAndSettle();

      final homeTile = find.ancestor(
        of: find.text('Home'),
        matching: find.byType(ListTile),
      );
      expect(homeTile, findsOneWidget);
      final leadingCenter = find.descendant(
        of: homeTile,
        matching: find.byWidgetPredicate(
          (w) => w is Center && w.heightFactor == 1,
        ),
      );
      expect(leadingCenter, findsOneWidget);
      expect(tester.getSize(leadingCenter).height, lessThanOrEqualTo(24));
      expect(tester.takeException(), isNull);
    }

    await check(Icons.home);
    await tester.tap(find.text('Home'));
    await tester.pumpAndSettle();
    await check(null);
  });
}
