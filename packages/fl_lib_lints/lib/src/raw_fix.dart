import 'package:analysis_server_plugin/edit/dart/correction_producer.dart';
import 'package:analysis_server_plugin/edit/dart/dart_fix_kind_priority.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer_plugin/utilities/change_builder/change_builder_core.dart';
import 'package:analyzer_plugin/utilities/change_builder/change_builder_dart.dart';
import 'package:analyzer_plugin/utilities/fixes/fixes.dart';
import 'package:analyzer_plugin/utilities/range_factory.dart';

import 'raw.dart';

/// Writes the replacement in the raw constructor's place, where the table has
/// one for every argument of the call.
class UseReplacement extends ResolvedCorrectionProducer {
  UseReplacement(this.table, {required super.context});

  final Map<String, Replacement> table;

  String _constructor = '';

  @override
  CorrectionApplicability get applicability =>
      CorrectionApplicability.singleLocation;

  @override
  FixKind get fixKind => const FixKind(
    'fl_lib_lints.fix.useReplacement',
    DartFixKindPriority.standard,
    "Replace with '{0}'",
  );

  @override
  List<String> get fixArguments => [_constructor];

  @override
  Future<void> compute(ChangeBuilder builder) async {
    final call = node.thisOrAncestorOfType<InstanceCreationExpression>();
    // Asked at the name alone: anywhere else the nearest call is another one.
    if (call == null || !range.node(call.constructorName).covers(range.node(node))) {
      return;
    }
    // A named constructor is another widget (`Switch.adaptive`).
    if (call.constructorName.name != null) return;

    final type = call.constructorName.type;
    final replacement = table[type.element?.name];
    final constructor = replacement?.constructor;
    if (replacement == null || constructor == null) return;

    final names = <NamedArgument, String>{};
    for (final argument in call.argumentList.arguments) {
      if (argument is! NamedArgument) return;
      final name = replacement.arguments[argument.name.lexeme];
      if (name == null) return;
      names[argument] = name;
    }

    _constructor = constructor;
    await builder.addDartFileEdit(file, (builder) {
      builder.addSimpleReplacement(
        range.startEnd(type.importPrefix ?? type.name, type.name),
        constructor,
      );
      names.forEach((argument, name) {
        if (argument.name.lexeme == name) return;
        builder.addSimpleReplacement(range.token(argument.name), name);
      });
      builder.importFlLib();
    });
  }
}

extension FlLibImport on DartFileEditBuilder {
  /// Imports fl_lib where it is not yet.
  void importFlLib() {
    final uri = Uri.parse('package:fl_lib/fl_lib.dart');
    if (!importsLibrary(uri)) importLibrary(uri);
  }
}
