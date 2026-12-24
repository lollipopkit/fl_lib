// A reflective test is named `test_what_it_is`.
// ignore_for_file: non_constant_identifier_names

import 'package:fl_lib_lints/src/bare_scroll_row.dart';
import 'package:test/test.dart';
import 'package:test_reflective_loader/test_reflective_loader.dart';

import 'rule_test_base.dart';

void main() {
  defineReflectiveSuite(() {
    defineReflectiveTests(AvoidBareScrollRowTest);
  });
}

@reflectiveTest
class AvoidBareScrollRowTest extends FlRuleTest {
  @override
  void setUp() {
    rule = AvoidBareScrollRow();
    super.setUp();
  }

  static String _row(String child, {String direction = 'Axis.horizontal'}) =>
      'Widget f(bool on, List<int> all) => SingleChildScrollView(scrollDirection: $direction, child: $child);';

  Future<void> _reported(String child, {String direction = 'Axis.horizontal'}) =>
      expectReported(_row(child, direction: direction), ['SingleChildScrollView']);

  Future<void> test_tabs() => _reported('SegmentedTabs<int>()');

  Future<void> test_dot_shorthand() =>
      _reported('SegmentedTabs<int>()', direction: '.horizontal');

  Future<void> test_tabs_within_other_widgets() =>
      _reported('Padding(child: on ? SegmentedTabs<int>() : null)');

  Future<void> test_chips() =>
      _reported("Row(children: [ChoiceChip(label: Text(''))])");

  Future<void> test_chips_of_fl_lib() =>
      _reported('Row(children: [ChoiceChipX<int>()])');

  Future<void> test_chips_of_a_loop() => _reported(
    "Row(children: [for (final i in all) ...[if (on) Padding(child: ChoiceChip(label: Text('\$i')))]])",
  );

  Future<void> test_vertical() =>
      expectClean(_row('SegmentedTabs<int>()', direction: 'Axis.vertical'));

  Future<void> test_either_way() => expectClean(
    _row(
      'SegmentedTabs<int>()',
      direction: 'on ? Axis.horizontal : Axis.vertical',
    ),
  );

  /// Content that scrolls sideways: code, a log, a table.
  Future<void> test_content() => expectClean(_row("Text('')"));

  Future<void> test_row_of_text() =>
      expectClean(_row("Row(children: [Text(''), Text('')])"));

  Future<void> test_within_the_fade() => expectClean(
    'final row = EdgeFadeScroll(builder: (_, _) => SingleChildScrollView('
    'scrollDirection: Axis.horizontal, child: SegmentedTabs<int>()));',
  );

  Future<void> test_the_fading_row() =>
      expectClean('final row = EdgeFadeRow(child: SegmentedTabs<int>());');

  Future<void> test_fix() async {
    expect(
      await fixed('''
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
final row = SingleChildScrollView(
  scrollDirection: Axis.horizontal,
  padding: 0,
  child: SegmentedTabs<int>(),
);
''', UseEdgeFadeRow.new),
      '''
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
final row = EdgeFadeRow(
  padding: 0,
  child: SegmentedTabs<int>(),
);
''',
    );
  }

  Future<void> test_no_fix_for_an_argument_without_a_place() async {
    expect(
      await fixed(
        '${FlRuleTest.imports}final row = SingleChildScrollView(physics: 0, '
        'scrollDirection: Axis.horizontal, child: SegmentedTabs<int>());',
        UseEdgeFadeRow.new,
      ),
      isNull,
    );
  }

  Future<void> test_no_fix_when_child_is_nullable() async {
    expect(
      await fixed(
        '${FlRuleTest.imports}Widget f(bool on) => SingleChildScrollView('
        'scrollDirection: Axis.horizontal, '
        'child: on ? SegmentedTabs<int>() : null);',
        UseEdgeFadeRow.new,
      ),
      isNull,
    );
  }

  Future<void> test_fix_qualifies_prefixed_fl_lib() async {
    expect(
      await fixed('''
import 'package:fl_lib/fl_lib.dart' as fl;
import 'package:material_ui/material_ui.dart' as m;
final row = m.SingleChildScrollView(
  scrollDirection: m.Axis.horizontal,
  child: fl.SegmentedTabs<int>(),
);
''', UseEdgeFadeRow.new),
      '''
import 'package:fl_lib/fl_lib.dart' as fl;
import 'package:material_ui/material_ui.dart' as m;
final row = fl.EdgeFadeRow(
  child: fl.SegmentedTabs<int>(),
);
''',
    );
  }
}
