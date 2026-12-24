import 'package:analysis_server_plugin/edit/dart/correction_producer.dart';
import 'package:analysis_server_plugin/edit/dart/dart_fix_kind_priority.dart';
import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:analyzer/error/error.dart';
import 'package:analyzer_plugin/utilities/change_builder/change_builder_core.dart';
import 'package:analyzer_plugin/utilities/fixes/fixes.dart';
import 'package:analyzer_plugin/utilities/range_factory.dart';

import 'elements.dart';
import 'raw_fix.dart';

const _rawChips = {
  'ActionChip',
  'Chip',
  'ChoiceChip',
  'FilterChip',
  'InputChip',
  'RawChip',
};

const _flLibChips = {'ChoiceChipX', 'TagChip'};

/// Tabs or chips in a `SingleChildScrollView` that scrolls sideways, with
/// nothing to show that there is more past the edge.
///
/// What scrolls as content (code, a table, a drawing) is not reported.
class AvoidBareScrollRow extends AnalysisRule {
  AvoidBareScrollRow()
    : super(
        name: code.lowerCaseName,
        description: 'Fade the edges of a control row that scrolls sideways.',
      );

  static const code = LintCode(
    'avoid_bare_scroll_row',
    'Nothing shows that this row goes on past its edge.',
    correctionMessage: 'Try using EdgeFadeRow, or EdgeFadeScroll around another kind of scroll view.',
  );

  @override
  LintCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    if (context.inApp) registry.addInstanceCreationExpression(this, _Visitor(this));
  }
}

class _Visitor extends SimpleAstVisitor<void> {
  _Visitor(this.rule);

  final AvoidBareScrollRow rule;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final type = _widgetOf(node);
    if (type == null || !type.isRaw || type.name != 'SingleChildScrollView') {
      return;
    }
    if (!_isHorizontal(node.argumentList['scrollDirection'])) return;
    if (!_holdsControls(node.argumentList['child'])) return;
    // The fade's own scroll view, written out in its builder.
    final faded = node.thisOrAncestorMatching(
      (ancestor) =>
          ancestor is InstanceCreationExpression &&
          _isFlLib(_widgetOf(ancestor), const {'EdgeFadeScroll'}),
    );
    if (faded == null) rule.reportAtNode(node.constructorName);
  }

  static InterfaceElement? _widgetOf(Expression node) =>
      switch (node.staticType) {
        InterfaceType(:final element) => element,
        _ => null,
      };

  static bool _isFlLib(InterfaceElement? type, Set<String> names) =>
      type != null && type.isFlLib && names.contains(type.name);

  /// Whether [node] is written as `Axis.horizontal`. One decided elsewhere may
  /// be either.
  static bool _isHorizontal(Expression? node) {
    final element = switch (node) {
      PrefixedIdentifier(:final identifier) => identifier.element,
      PropertyAccess(:final propertyName) => propertyName.element,
      DotShorthandPropertyAccess(:final propertyName) => propertyName.element,
      _ => null,
    };
    final axis = element?.enclosingElement;
    return element?.name == 'horizontal' &&
        axis is EnumElement &&
        axis.name == 'Axis' &&
        axis.isRaw;
  }

  /// Whether [node] is tabs or a chip, or a widget around some.
  static bool _holdsControls(Expression? node) {
    if (node is ParenthesizedExpression) return _holdsControls(node.expression);
    if (node is ConditionalExpression) {
      return _holdsControls(node.thenExpression) ||
          _holdsControls(node.elseExpression);
    }
    if (node is! InstanceCreationExpression) return false;
    final type = _widgetOf(node);
    if (type == null) return false;
    if (type.isRaw && _rawChips.contains(type.name)) return true;
    if (_isFlLib(type, const {'SegmentedTabs', ..._flLibChips})) return true;
    return _holdsControls(node.argumentList['child']) ||
        switch (node.argumentList['children']) {
          ListLiteral(:final elements) => elements.any(_isControl),
          _ => false,
        };
  }

  static bool _isControl(CollectionElement? element) => switch (element) {
    Expression() => _holdsControls(element),
    ForElement(:final body) => _isControl(body),
    IfElement(:final thenElement, :final elseElement) =>
      _isControl(thenElement) || _isControl(elseElement),
    NullAwareElement(:final value) => _holdsControls(value),
    SpreadElement(expression: ListLiteral(:final elements)) =>
      elements.any(_isControl),
    _ => false,
  };
}

/// `SingleChildScrollView(scrollDirection: Axis.horizontal, ...)` to
/// `EdgeFadeRow(...)`.
class UseEdgeFadeRow extends ResolvedCorrectionProducer {
  UseEdgeFadeRow({required super.context});

  /// What `EdgeFadeRow` takes as well.
  static const _arguments = {'key', 'padding', 'reverse', 'controller', 'child'};

  @override
  CorrectionApplicability get applicability =>
      CorrectionApplicability.singleLocation;

  @override
  FixKind get fixKind => const FixKind(
    'fl_lib_lints.fix.useEdgeFadeRow',
    DartFixKindPriority.standard,
    "Replace with 'EdgeFadeRow'",
  );

  @override
  Future<void> compute(ChangeBuilder builder) async {
    final call = node.thisOrAncestorOfType<InstanceCreationExpression>();
    if (call == null || !range.node(call.constructorName).covers(range.node(node))) {
      return;
    }
    final arguments = call.argumentList.arguments;
    NamedArgument? direction;
    NamedArgument? child;
    for (final argument in arguments) {
      if (argument is! NamedArgument) return;
      final name = argument.name.lexeme;
      if (name == 'scrollDirection') {
        direction = argument;
      } else if (!_arguments.contains(name)) {
        return;
      } else if (name == 'child') {
        child = argument;
      }
    }
    if (direction == null || child == null) return;
    if (!isNonNullableExpression(typeSystem, child.argumentExpression)) return;

    await builder.addDartFileEdit(file, (builder) {
      final target = builder.qualifyFlLib('EdgeFadeRow');
      builder.addSimpleReplacement(
        range.node(call.constructorName),
        target,
      );
      builder.addDeletion(range.nodeInList(arguments, direction!));
    });
  }
}
