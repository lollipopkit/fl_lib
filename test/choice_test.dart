import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Finder _chip(String label) => find.widgetWithText(ChoiceChip, label);

void main() {
  testWidgets('ChoiceWidget single-select respects clearable=false and true', (
    tester,
  ) async {
    var selected = <String>['a'];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) => ChoiceWidget<String>(
              items: const ['a', 'b', 'c'],
              selected: selected,
              clearable: false,
              onChanged: (next) => setState(() => selected = next),
            ),
          ),
        ),
      ),
    );

    // Tapping already-selected item with clearable=false keeps it selected.
    await tester.tap(_chip('a'));
    await tester.pump();
    expect(selected, ['a']);

    // Selecting another item switches selection.
    await tester.tap(_chip('b'));
    await tester.pump();
    expect(selected, ['b']);

    // With clearable=true, tapping selected item clears selection.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) => ChoiceWidget<String>(
              items: const ['a', 'b', 'c'],
              selected: selected,
              clearable: true,
              onChanged: (next) => setState(() => selected = next),
            ),
          ),
        ),
      ),
    );
    await tester.tap(_chip('b'));
    await tester.pump();
    expect(selected, isEmpty);
  });

  testWidgets('ChoiceWidget multi-select respects clearable=false and true', (
    tester,
  ) async {
    var selected = <String>['a'];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) => ChoiceWidget<String>(
              items: const ['a', 'b', 'c'],
              selected: selected,
              multi: true,
              clearable: false,
              onChanged: (next) => setState(() => selected = next),
            ),
          ),
        ),
      ),
    );

    // Cannot clear the last item when clearable=false.
    await tester.tap(_chip('a'));
    await tester.pump();
    expect(selected, ['a']);

    // Can add a second item and then remove the first.
    await tester.tap(_chip('b'));
    await tester.pump();
    expect(selected, ['a', 'b']);

    await tester.tap(_chip('a'));
    await tester.pump();
    expect(selected, ['b']);

    // Still cannot remove the last remaining item when clearable=false.
    await tester.tap(_chip('b'));
    await tester.pump();
    expect(selected, ['b']);

    // With clearable=true, tapping the last selected item clears selection.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) => ChoiceWidget<String>(
              items: const ['a', 'b', 'c'],
              selected: selected,
              multi: true,
              clearable: true,
              onChanged: (next) => setState(() => selected = next),
            ),
          ),
        ),
      ),
    );
    await tester.tap(_chip('b'));
    await tester.pump();
    expect(selected, isEmpty);
  });

  testWidgets('deduplicates initial values and normalizes single-select', (
    tester,
  ) async {
    var selected = <String>['a', 'a'];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) => ChoiceWidget<String>(
              items: const ['a', 'b'],
              selected: selected,
              multi: true,
              clearable: false,
              onChanged: (next) => setState(() => selected = next),
            ),
          ),
        ),
      ),
    );

    // Duplicate ['a', 'a'] collapses to unique ['a'], so clearable=false holds.
    await tester.tap(_chip('a'));
    await tester.pump();
    expect(selected, ['a', 'a']);

    // Switching to clearable=true clears 'a' in a single tap.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) => ChoiceWidget<String>(
              items: const ['a', 'b'],
              selected: selected,
              multi: true,
              clearable: true,
              onChanged: (next) => setState(() => selected = next),
            ),
          ),
        ),
      ),
    );
    await tester.tap(_chip('a'));
    await tester.pump();
    expect(selected, isEmpty);
  });

  testWidgets('reconciles in-place mutations and parent-rejected changes', (
    tester,
  ) async {
    final mutableSelected = <String>['a'];
    var rejectChanges = false;
    late StateSetter outerSetState;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) {
              outerSetState = setState;
              return ChoiceWidget<String>(
                items: const ['a', 'b'],
                selected: mutableSelected,
                onChanged: (next) {
                  if (rejectChanges) {
                    setState(() {});
                    return;
                  }
                  setState(() {
                    mutableSelected
                      ..clear()
                      ..addAll(next);
                  });
                },
              );
            },
          ),
        ),
      ),
    );

    // Parent mutates `mutableSelected` in place and rebuilds.
    outerSetState(() {
      mutableSelected
        ..clear()
        ..add('b');
    });
    await tester.pump();
    expect(tester.widget<ChoiceChip>(_chip('a')).selected, isFalse);
    expect(tester.widget<ChoiceChip>(_chip('b')).selected, isTrue);

    // Parent rejects a tap and rebuilds with the unchanged selection.
    rejectChanges = true;
    await tester.tap(_chip('a'));
    await tester.pump();
    expect(tester.widget<ChoiceChip>(_chip('a')).selected, isFalse);
    expect(tester.widget<ChoiceChip>(_chip('b')).selected, isTrue);
  });

  testWidgets('uncontrolled Choice preserves internal state across rebuilds', (
    tester,
  ) async {
    final notifier = ValueNotifier<int>(0);
    addTearDown(notifier.dispose);
    String? tapped;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: notifier,
            builder: (_, _, _) => Choice<String>(
              multiple: false,
              clearable: false,
              value: const ['a'],
              builder: (state, _) => Row(
                children: [
                  ChoiceChipX<String>(
                    label: 'a',
                    state: state,
                    value: 'a',
                    onSelected: (v, _) => tapped = v,
                  ),
                  ChoiceChipX<String>(
                    label: 'b',
                    state: state,
                    value: 'b',
                    onSelected: (v, _) => tapped = v,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(_chip('b'));
    await tester.pump();
    expect(tapped, 'b');

    // Unrelated parent rebuild with identical initial value keeps 'b' selected.
    notifier.value = 1;
    await tester.pump();
    expect(tester.widget<ChoiceChip>(_chip('a')).selected, isFalse);
    expect(tester.widget<ChoiceChip>(_chip('b')).selected, isTrue);
  });

  testWidgets('TagSwitcher switches active tag and notifies callback', (
    tester,
  ) async {
    final tags = ValueNotifier<Set<String>>({'prod', 'dev'});
    addTearDown(tags.dispose);
    String? active;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TagSwitcher(
            tags: tags,
            onTagChanged: (t) => active = t,
          ),
        ),
      ),
    );

    await tester.tap(_chip('#prod'));
    await tester.pump();
    expect(active, 'prod');
    expect(tester.widget<ChoiceChip>(_chip('#prod')).selected, isTrue);
  });

  test('ChoiceController applies back-to-back toggles before rebuild', () {
    final emitted = <List<String>>[];
    final ctrl = ChoiceController<String>(
      value: const [],
      multiple: true,
      clearable: true,
      onChange: emitted.add,
    );

    ctrl.onSelected('a')(true);
    ctrl.onSelected('b')(true);

    expect(ctrl.value, ['a', 'b']);
    expect(emitted, [
      ['a'],
      ['a', 'b'],
    ]);
  });
}
