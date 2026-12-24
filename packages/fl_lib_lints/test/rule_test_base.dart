import 'package:analysis_server_plugin/edit/dart/correction_producer.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer_plugin/protocol/protocol_common.dart' show SourceEdit;
import 'package:analyzer_plugin/utilities/change_builder/change_builder_core.dart';
import 'package:analyzer_testing/analysis_rule/analysis_rule.dart';
import 'package:test/test.dart';

/// Resolves against stubs of Flutter, of Material on its own and of fl_lib,
/// with what the rules look at.
abstract class FlRuleTest extends AnalysisRuleTest {
  /// The imports every test starts with, before [app]'s code.
  static const imports = '''
// ignore_for_file: unused_import
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
''';

  @override
  void setUp() {
    newPackage('flutter')
      ..addFile('lib/widgets.dart', r'''
class Key {}
class BuildContext {}
abstract class Widget { const Widget({Key? key}); }
enum Axis { horizontal, vertical }
class SingleChildScrollView extends Widget {
  const SingleChildScrollView({super.key, Axis scrollDirection = Axis.vertical, bool reverse = false, Object? padding, Object? physics, Widget? child});
}
class Row extends Widget { const Row({super.key, List<Widget> children = const []}); }
class Padding extends Widget { const Padding({super.key, Object? padding, Widget? child}); }
class Text extends Widget { const Text(String text, {super.key}); }
class ValueListenableBuilder<T> extends Widget {
  const ValueListenableBuilder({super.key, required Object listenable, required Object builder});
}
''')
      ..addFile('lib/material.dart', _material);
    newPackage('material_ui').addFile('lib/material_ui.dart', _material);
    newPackage('fl_lib').addFile('lib/fl_lib.dart', r'''
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart';
InputDecoration bareInputDecoration() => const InputDecoration();
class Btn extends Widget {
  const Btn.icon({super.key, required Widget icon, String text = '', Object? onTap});
}
class CardX extends Widget { const CardX({super.key, required Widget child, Object? color, Object? margin}); }
class CustomAppBar extends Widget {
  const CustomAppBar({super.key, Widget? title, double scrolledUnderElevation = 0, Object surfaceTintColor = 0});
}
class Toast {}
class AppPageRoute<T> { AppPageRoute({required Object builder}); }
class SegmentedTabs<T> extends Widget { const SegmentedTabs({super.key, List<T> segments = const []}); }
class ChoiceChipX<T> extends Widget { const ChoiceChipX({super.key}); }
class EdgeFadeRow extends Widget {
  const EdgeFadeRow({super.key, bool reverse = false, Object? padding, required Widget child});
}
class EdgeFadeScroll extends Widget {
  const EdgeFadeScroll({super.key, required Widget Function(BuildContext, Object) builder});
}
''');
    super.setUp();
  }

  static const _material = r'''
export 'package:flutter/widgets.dart';
import 'package:flutter/widgets.dart';
class Card extends Widget { const Card({super.key, Object? color, Object? shape, Widget? child}); }
class AppBar extends Widget {
  const AppBar({super.key, Widget? title, double? scrolledUnderElevation, Object? surfaceTintColor});
}
class DropdownButtonFormField<T> extends Widget {
  const DropdownButtonFormField({super.key, T? initialValue});
}
class IconButton extends Widget {
  const IconButton({super.key, required Widget icon, String? tooltip, Object? style, required void Function()? onPressed});
  const IconButton.filled({super.key, required Widget icon, required void Function()? onPressed});
  static Object styleFrom() => 0;
}
class ChoiceChip extends Widget { const ChoiceChip({super.key, required Widget label}); }
class InputDecoration { const InputDecoration(); }
class TextField extends Widget { const TextField({super.key, InputDecoration? decoration}); }
class CircularProgressIndicator extends Widget { const CircularProgressIndicator({super.key, double? value}); }
class AlertDialog extends Widget { const AlertDialog({super.key}); }
class SnackBar extends Widget { const SnackBar({super.key, Widget? content}); }
Future<T?> showDialog<T>({required Object builder}) async => null;
class MaterialPageRoute<T> { MaterialPageRoute({required Object builder}); }
''';

  /// Asserts that [code], in an app's `lib/`, is reported at each of [at]: a
  /// piece of the code, by its first place in it.
  Future<void> expectReported(String code, List<String> at) async {
    final content = '$imports$code';
    await assertDiagnostics(content, [
      for (final text in at) lint(_offsetOf(content, text), text.length),
    ]);
  }

  static int _offsetOf(String content, String text) {
    final offset = content.indexOf(text, imports.length);
    expect(offset, isNonNegative, reason: '"$text" is not in the code');
    return offset;
  }

  Future<void> expectClean(String code) => assertNoDiagnostics('$imports$code');

  /// What [code] is after the fix for its one diagnostic, null without one.
  ///
  /// `analyzer_testing` has nothing for the fixes of a plugin, so the producer
  /// is run here as the server runs it: over the library as resolved.
  Future<String?> fixed(
    String code,
    ResolvedCorrectionProducer Function({
      required CorrectionProducerContext context,
    })
    fix,
  ) async {
    final file = newFile(testFile.path, code);
    final unit = await resolveFile(file.path);
    final library = await unit.session.getResolvedLibrary(file.path);
    final diagnostic = unit.diagnostics.singleWhere(
      (diagnostic) => diagnostic.diagnosticCode == rule.diagnosticCodes.single,
    );
    final producer = fix(
      context: CorrectionProducerContext.createResolved(
        libraryResult: library as ResolvedLibraryResult,
        unitResult: unit,
        diagnostic: diagnostic,
        selectionOffset: diagnostic.offset,
        selectionLength: diagnostic.length,
      ),
    );
    final builder = ChangeBuilder(session: unit.session);
    await producer.compute(builder);
    final edits = builder.sourceChange.edits;
    if (edits.isEmpty) return null;
    return SourceEdit.applySequence(code, edits.single.edits);
  }
}
