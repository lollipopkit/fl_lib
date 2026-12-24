import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/error/error.dart';

import 'elements.dart';

/// What to use for something raw.
final class Replacement {
  const Replacement(
    this.use, {
    this.constructor,
    this.arguments = const {},
    this.requiredArguments = const {},
    this.nonNullableArguments = const {},
    this.unless,
  });

  /// As said in the message.
  final String use;

  /// The constructor that takes the raw one's place as it is written, where the
  /// change is that mechanical.
  final String? constructor;

  /// The raw constructor's arguments that [constructor] has, by the name they
  /// have there. A call with any other is not rewritten.
  final Map<String, String> arguments;

  /// Raw argument names that must be present in the call because the
  /// replacement requires them.
  final Set<String> requiredArguments;

  /// Raw argument names whose value must be statically non-nullable in the
  /// replacement even though the raw constructor accepts `null`.
  final Set<String> nonNullableArguments;

  /// Whether a call with these arguments is for something [use] does not do.
  final bool Function(ArgumentList arguments)? unless;
}

/// A ring that says how far something is, which is not a wait.
bool _isGauge(ArgumentList arguments) => switch (arguments['value']) {
  null || NullLiteral() => false,
  _ => true,
};

/// A field drawn into a surface of its own, with fl_lib's decoration for that.
bool _isBare(ArgumentList arguments) => switch (arguments['decoration']) {
  MethodInvocation(:final methodName) =>
    methodName.name == 'bareInputDecoration' &&
        (methodName.element?.isFlLib ?? false),
  _ => false,
};

/// Reports what [table] names: a class by the constructor calls and tear-offs
/// of it, a top-level function by its calls.
///
/// A subclass is not reported: what it is for is its own.
sealed class RawRule extends AnalysisRule {
  RawRule({
    required LintCode code,
    required super.description,
    required this.table,
  }) : _code = code,
       super(name: code.lowerCaseName);

  /// The replacements by the name of the class or the function, which is
  /// Flutter's: one of the same name from elsewhere is not meant.
  final Map<String, Replacement> table;

  final LintCode _code;

  @override
  LintCode get diagnosticCode => _code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (!context.inApp) return;
    final visitor = _RawVisitor(this);
    registry
      ..addInstanceCreationExpression(this, visitor)
      ..addDotShorthandConstructorInvocation(this, visitor)
      ..addConstructorReference(this, visitor)
      ..addMethodInvocation(this, visitor);
  }
}

class _RawVisitor extends SimpleAstVisitor<void> {
  _RawVisitor(this.rule);

  final RawRule rule;

  void _check(AstNode node, Element? element, [ArgumentList? arguments]) {
    if (element == null || !element.isRaw) return;
    final replacement = rule.table[element.name];
    if (replacement == null) return;
    if (arguments != null && (replacement.unless?.call(arguments) ?? false)) {
      return;
    }
    rule.reportAtNode(node, arguments: [element.name!, replacement.use]);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      _check(
        node.constructorName,
        node.constructorName.element?.enclosingElement,
        node.argumentList,
      );

  @override
  void visitConstructorReference(ConstructorReference node) =>
      _check(node.constructorName, node.constructorName.element?.enclosingElement);

  @override
  void visitDotShorthandConstructorInvocation(
    DotShorthandConstructorInvocation node,
  ) => _check(
    node.constructorName,
    node.element?.enclosingElement,
    node.argumentList,
  );

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final element = node.methodName.element;
    if (element is TopLevelFunctionElement) _check(node.methodName, element);
  }
}

/// The widgets of the `fl-lib` skill's replacement map, which is where a new
/// one is added too (`test/skill_test.dart` compares the two).
const rawWidgets = {
  'AppBar': Replacement(
    'CustomAppBar or SwitcherBar',
    constructor: 'CustomAppBar',
    arguments: {
      'key': 'key',
      'title': 'title',
      'actions': 'actions',
      'centerTitle': 'centerTitle',
      'leading': 'leading',
      'backgroundColor': 'backgroundColor',
      'bottom': 'bottom',
      'scrolledUnderElevation': 'scrolledUnderElevation',
      'surfaceTintColor': 'surfaceTintColor',
    },
    nonNullableArguments: {'scrolledUnderElevation', 'surfaceTintColor'},
  ),
  'Card': Replacement(
    'CardX',
    constructor: 'CardX',
    arguments: {
      'key': 'key',
      'child': 'child',
      'color': 'color',
      'margin': 'margin',
    },
    requiredArguments: {'child'},
    nonNullableArguments: {'child'},
  ),
  'CircularProgressIndicator': Replacement(
    'SizedLoading with SizedLoading.circularBuilder',
    unless: _isGauge,
  ),
  'DropdownButton': Replacement('InputDropdown'),
  'DropdownButtonFormField': Replacement('InputDropdown'),
  'DropdownMenu': Replacement('InputDropdown'),
  'ExpansionTile': Replacement('ExpandTile or ExpandableTile'),
  'IconButton': Replacement(
    'Btn.icon',
    constructor: 'Btn.icon',
    arguments: {
      'key': 'key',
      'icon': 'icon',
      'tooltip': 'text',
      'onPressed': 'onTap',
    },
    requiredArguments: {'icon', 'onPressed'},
    nonNullableArguments: {'tooltip'},
  ),
  'PopupMenuButton': Replacement('ContextMenuButton or showContextMenu'),
  'SegmentedButton': Replacement('SegmentedTabs'),
  'Switch': Replacement(
    'SwitchX',
    constructor: 'SwitchX',
    arguments: {'key': 'key', 'value': 'value', 'onChanged': 'onChanged'},
    requiredArguments: {'value', 'onChanged'},
  ),
  'SwitchListTile': Replacement('ListTile with a SwitchX or StoreSwitch'),
  'TextButton': Replacement('Btn.text, Btn.row, Btn.ok or Btn.cancel'),
  'TextField': Replacement('Input', unless: _isBare),
  'TextFormField': Replacement('Input'),
  'ValueListenableBuilder': Replacement('listenVal or ValBuilder'),
};

/// A raw widget where fl_lib has a component for it.
class AvoidRawWidget extends RawRule {
  AvoidRawWidget()
    : super(
        code: code,
        description: 'Use the fl_lib component instead of the raw widget.',
        table: rawWidgets,
      );

  static const code = LintCode(
    'avoid_raw_widget',
    "'{0}' is replaced by a component of fl_lib.",
    correctionMessage: 'Try using {1}.',
  );
}

const _sheet = Replacement(
  'context.showSheet, showRowsSheet or showResizableSheet',
);

/// What asks or tells in the middle of the window, or over its bottom edge.
const rawDialogs = {
  'AlertDialog': _sheet,
  'Dialog': _sheet,
  'SimpleDialog': _sheet,
  'showAdaptiveDialog': _sheet,
  'showDialog': _sheet,
  'showGeneralDialog': _sheet,
  'SnackBar': Replacement('Toast.show, .success, .error, .warn or .info'),
};

/// A Material dialog or snack bar, where the apps have sheets and toasts.
class AvoidRawDialog extends RawRule {
  AvoidRawDialog()
    : super(
        code: code,
        description: 'Use a sheet or a toast instead of a dialog or a snack bar.',
        table: rawDialogs,
      );

  static const code = LintCode(
    'avoid_raw_dialog',
    "'{0}' is replaced by a sheet or a toast of fl_lib.",
    correctionMessage: 'Try using {1}.',
  );
}

const rawRoutes = {
  'MaterialPage': Replacement(
    'AppPage',
    constructor: 'AppPage',
    arguments: {
      'key': 'key',
      'child': 'child',
      'maintainState': 'maintainState',
      'fullscreenDialog': 'fullscreenDialog',
      'allowSnapshotting': 'allowSnapshotting',
      'canPop': 'canPop',
      'onPopInvoked': 'onPopInvoked',
      'name': 'name',
      'arguments': 'arguments',
      'restorationId': 'restorationId',
    },
    requiredArguments: {'child'},
  ),
  'MaterialPageRoute': Replacement(
    'AppRoute or AppPageRoute',
    constructor: 'AppPageRoute',
    arguments: {
      'builder': 'builder',
      'settings': 'settings',
      'requestFocus': 'requestFocus',
      'maintainState': 'maintainState',
      'fullscreenDialog': 'fullscreenDialog',
      'allowSnapshotting': 'allowSnapshotting',
      'barrierDismissible': 'barrierDismissible',
      'traversalEdgeBehavior': 'traversalEdgeBehavior',
      'directionalTraversalEdgeBehavior': 'directionalTraversalEdgeBehavior',
    },
    requiredArguments: {'builder'},
  ),
};

/// Material's own page route, which a predictive back pops in every navigator
/// at once.
class AvoidMaterialPageRoute extends RawRule {
  AvoidMaterialPageRoute()
    : super(
        code: code,
        description: 'Use the page route of fl_lib, which leaves a predictive back to the page on screen.',
        table: rawRoutes,
      );

  static const code = LintCode(
    'avoid_material_page_route',
    "A predictive back pops every '{0}' at once, on screen or not.",
    correctionMessage: 'Try using {1}.',
  );
}
