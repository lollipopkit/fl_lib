// A reflective test is named `test_what_it_is`.
// ignore_for_file: non_constant_identifier_names

import 'package:fl_lib_lints/src/raw.dart';
import 'package:fl_lib_lints/src/raw_fix.dart';
import 'package:test/test.dart';
import 'package:test_reflective_loader/test_reflective_loader.dart';

import 'rule_test_base.dart';

void main() {
  defineReflectiveSuite(() {
    defineReflectiveTests(AvoidRawWidgetTest);
    defineReflectiveTests(AvoidRawDialogTest);
    defineReflectiveTests(AvoidMaterialPageRouteTest);
  });
}

@reflectiveTest
class AvoidRawWidgetTest extends FlRuleTest {
  @override
  void setUp() {
    rule = AvoidRawWidget();
    super.setUp();
  }

  Future<void> test_constructor() => expectReported(
    "Widget f() => const Card(child: Text(''));",
    ['Card'],
  );

  Future<void> test_named_constructor() => expectReported(
    "Widget f() => IconButton.filled(icon: Text(''), onPressed: null);",
    ['IconButton.filled'],
  );

  Future<void> test_type_arguments() => expectReported(
    'Widget f() => ValueListenableBuilder<int>(listenable: 0, builder: 0);',
    ['ValueListenableBuilder<int>'],
  );

  Future<void> test_tear_off() =>
      expectReported('final make = Card.new;', ['Card.new']);

  Future<void> test_dot_shorthand() => expectReported(
    "IconButton f() => .filled(icon: Text(''), onPressed: null);",
    ['filled'],
  );

  /// By what it resolves to, whatever it is called here.
  Future<void> test_alias() => expectReported(
    'Widget f() => Panel();\ntypedef Panel = Card;',
    ['Panel'],
  );

  Future<void> test_flutters_own_material() => assertDiagnostics(
    "import 'package:flutter/material.dart';\nWidget f() => Card();",
    [lint(54, 4)],
  );

  Future<void> test_message() => assertDiagnostics(
    '${FlRuleTest.imports}Widget f() => Card();',
    [
      lint(
        FlRuleTest.imports.length + 14,
        4,
        messageContainsAll: ["'Card'"],
        correctionContains: 'CardX',
      ),
    ],
  );

  /// One of the same name that is not Flutter's.
  Future<void> test_own_class_of_the_name() => assertNoDiagnostics(
    'class Card {}\nfinal card = Card();',
  );

  /// The type, or a style, is not the widget.
  Future<void> test_type_and_static_member() => expectClean(
    'bool f(Widget w) => w is IconButton;\nfinal style = IconButton.styleFrom();',
  );

  Future<void> test_subclass() =>
      expectClean('class Panel extends Card {}\nfinal panel = Panel();');

  Future<void> test_spinner() => expectReported(
    'final a = CircularProgressIndicator(value: null);',
    ['CircularProgressIndicator'],
  );

  /// `SizedLoading` has no way to say how far.
  Future<void> test_gauge() => expectClean(
    'Widget f(double? done) => CircularProgressIndicator(value: done);',
  );

  Future<void> test_field() => expectReported(
    'final a = TextField(decoration: InputDecoration());',
    ['TextField'],
  );

  /// What fl_lib has the bare decoration for.
  Future<void> test_bare_field() =>
      expectClean('final a = TextField(decoration: bareInputDecoration());');

  Future<void> test_dropdown_form_field() => expectReported(
    'Widget f() => DropdownButtonFormField<int>();',
    ['DropdownButtonFormField<int>'],
  );

  Future<void> test_in_a_test_is_left_alone() async {
    final file = newFile(
      '$testPackageRootPath/test/some_test.dart',
      '${FlRuleTest.imports}Widget f() => Card();',
    );
    await assertDiagnosticsInFile(file.path, []);
  }

  Future<void> test_fix() async {
    expect(
      await _fixed('''
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
Widget f(void Function() go) => IconButton(icon: const Text(''), tooltip: 'go', onPressed: go);
'''),
      '''
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
Widget f(void Function() go) => Btn.icon(icon: const Text(''), text: 'go', onTap: go);
''',
    );
  }

  Future<void> test_fix_imports_fl_lib() async {
    expect(
      await _fixed('''
import 'package:material_ui/material_ui.dart' as m;

m.Widget f() => const m.Card(child: m.Text(''));
'''),
      '''
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart' as m;

m.Widget f() => const CardX(child: m.Text(''));
''',
    );
  }

  /// `CardX` has no shape of its own.
  Future<void> test_no_fix_for_an_argument_without_a_place() async {
    expect(
      await _fixed(
        '${FlRuleTest.imports}Widget f() => Card(shape: 0, child: Text(""));',
      ),
      isNull,
    );
  }

  Future<void> test_no_fix_for_a_named_constructor() async {
    expect(
      await _fixed(
        '${FlRuleTest.imports}Widget f() => IconButton.filled(icon: Text(""), onPressed: null);',
      ),
      isNull,
    );
  }

  Future<void> test_no_fix_when_required_argument_is_missing() async {
    expect(
      await _fixed('${FlRuleTest.imports}Widget f() => Card(color: 0);'),
      isNull,
    );
  }

  Future<void> test_no_fix_when_non_nullable_argument_is_nullable() async {
    expect(
      await _fixed(
        '${FlRuleTest.imports}Widget f(Widget? child) => Card(child: child);',
      ),
      isNull,
    );
    expect(
      await _fixed(
        '${FlRuleTest.imports}Widget f<T extends Widget?>(T child) => Card(child: child);',
      ),
      isNull,
    );
    expect(
      await _fixed(
        '${FlRuleTest.imports}Widget f(String? tip) => IconButton(icon: Text(""), tooltip: tip, onPressed: null);',
      ),
      isNull,
    );
    expect(
      await _fixed(
        '${FlRuleTest.imports}Widget f() => AppBar(scrolledUnderElevation: null);',
      ),
      isNull,
    );
    expect(
      await _fixed(
        '${FlRuleTest.imports}Widget f(Object? tint) => AppBar(surfaceTintColor: tint);',
      ),
      isNull,
    );
  }

  Future<void> test_fix_updates_show_combinator_and_prefixed_import() async {
    expect(
      await _fixed('''
import 'package:fl_lib/fl_lib.dart' show Toast;
import 'package:material_ui/material_ui.dart';
final _ = Toast();
Widget f() => const Card(child: Text(''));
'''),
      '''
import 'package:fl_lib/fl_lib.dart' show CardX, Toast;
import 'package:material_ui/material_ui.dart';
final _ = Toast();
Widget f() => const CardX(child: Text(''));
''',
    );
    expect(
      await _fixed('''
import 'package:fl_lib/fl_lib.dart' as fl;
import 'package:material_ui/material_ui.dart';
final _ = fl.Toast();
Widget f() => const Card(child: Text(''));
'''),
      '''
import 'package:fl_lib/fl_lib.dart' as fl;
import 'package:material_ui/material_ui.dart';
final _ = fl.Toast();
Widget f() => const fl.CardX(child: Text(''));
''',
    );
    expect(
      await _fixed('''
import 'package:fl_lib/fl_lib.dart' hide CardX;
import 'package:material_ui/material_ui.dart';
final _ = Toast();
Widget f() => const Card(child: Text(''));
'''),
      '''
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
final _ = Toast();
Widget f() => const CardX(child: Text(''));
''',
    );
  }

  Future<String?> _fixed(String code) => fixed(
    code,
    ({required context}) => UseReplacement(rawWidgets, context: context),
  );
}

@reflectiveTest
class AvoidRawDialogTest extends FlRuleTest {
  @override
  void setUp() {
    rule = AvoidRawDialog();
    super.setUp();
  }

  Future<void> test_function_and_widget() => expectReported(
    'void f() => showDialog<void>(builder: () => AlertDialog());',
    ['showDialog', 'AlertDialog'],
  );

  Future<void> test_snack_bar() =>
      expectReported('final bar = SnackBar();', ['SnackBar']);

  Future<void> test_own_function_of_the_name() => assertNoDiagnostics(
    'void showDialog() {}\nvoid f() => showDialog();',
  );
}

@reflectiveTest
class AvoidMaterialPageRouteTest extends FlRuleTest {
  @override
  void setUp() {
    rule = AvoidMaterialPageRoute();
    super.setUp();
  }

  Future<void> test_route() => expectReported(
    'final route = MaterialPageRoute<int>(builder: 0);',
    ['MaterialPageRoute<int>'],
  );

  Future<void> test_replacement() =>
      expectClean('final route = AppPageRoute<int>(builder: 0);');

  Future<void> test_fix_keeps_the_type_arguments() async {
    const route = '${FlRuleTest.imports}final route = ';
    expect(
      await fixed(
        '${route}MaterialPageRoute<int>(builder: 0);',
        ({required context}) => UseReplacement(rawRoutes, context: context),
      ),
      '${route}AppPageRoute<int>(builder: 0);',
    );
  }
}
