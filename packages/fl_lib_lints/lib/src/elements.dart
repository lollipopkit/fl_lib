import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/element/element.dart';

/// Where the raw widgets are declared: Flutter, and Material on its own since
/// it left the framework.
const _raw = {'flutter', 'material_ui'};

/// fl_lib is built from the raw widgets it replaces.
const _exempt = {'fl_lib', 'fl_lib_scan'};

extension ElementPackage on Element {
  /// The package that declares it, null for one that no package does.
  String? get package {
    final uri = library?.uri;
    return uri != null && uri.isScheme('package') ? uri.pathSegments.first : null;
  }

  bool get isRaw => _raw.contains(package);

  bool get isFlLib => package == 'fl_lib';
}

extension NamedValue on ArgumentList {
  /// The value of the argument called [name].
  Expression? operator [](String name) {
    for (final argument in arguments) {
      if (argument is NamedArgument && argument.name.lexeme == name) {
        return argument.argumentExpression;
      }
    }
    return null;
  }
}

extension RuleScope on RuleContext {
  /// Whether an app's own code is being read. A test builds raw widgets to have
  /// something around what it tests.
  bool get inApp => !isInTestDirectory && !_exempt.contains(libraryElement?.package);
}
