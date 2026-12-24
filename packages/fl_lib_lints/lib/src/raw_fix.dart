import 'package:analysis_server_plugin/edit/dart/correction_producer.dart';
import 'package:analysis_server_plugin/edit/dart/dart_fix_kind_priority.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/element/type_system.dart';
import 'package:analyzer_plugin/utilities/change_builder/change_builder_core.dart';
import 'package:analyzer_plugin/utilities/change_builder/change_builder_dart.dart';
import 'package:analyzer_plugin/utilities/fixes/fixes.dart';
import 'package:analyzer_plugin/utilities/range_factory.dart';

import 'elements.dart';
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
    final element = call.constructorName.element?.enclosingElement;
    if (element == null || !element.isRaw || type.element != element) return;
    final replacement = table[element.name];
    final constructor = replacement?.constructor;
    if (replacement == null || constructor == null) return;

    final names = <NamedArgument, String>{};
    final present = <String>{};
    for (final argument in call.argumentList.arguments) {
      if (argument is! NamedArgument) return;
      final rawName = argument.name.lexeme;
      final name = replacement.arguments[rawName];
      if (name == null) return;
      if (replacement.nonNullableArguments.contains(rawName) &&
          !isNonNullableExpression(typeSystem, argument.argumentExpression)) {
        return;
      }
      present.add(rawName);
      names[argument] = name;
    }
    if (!replacement.requiredArguments.every(present.contains)) return;

    _constructor = constructor;
    await builder.addDartFileEdit(file, (builder) {
      final target = builder.qualifyFlLib(constructor);
      builder.addSimpleReplacement(
        range.startEnd(type.importPrefix ?? type.name, type.name),
        target,
      );
      names.forEach((argument, name) {
        if (argument.name.lexeme == name) return;
        builder.addSimpleReplacement(range.token(argument.name), name);
      });
    });
  }
}

/// Whether [expression] has a known, strictly non-nullable static type.
bool isNonNullableExpression(TypeSystem typeSystem, Expression expression) {
  final type = expression.staticType;
  return type != null && typeSystem.isNonNullable(type);
}

extension FlLibImport on DartFileEditBuilder {
  /// Ensures fl_lib is imported for [constructor] and returns its qualified name.
  String qualifyFlLib(String constructor) {
    final result = importLibraryElement(
      Uri.parse('package:fl_lib/fl_lib.dart'),
      showName: constructor.split('.').first,
    );
    return switch (result.prefix) {
      final prefix? => '$prefix.$constructor',
      null => constructor,
    };
  }
}
