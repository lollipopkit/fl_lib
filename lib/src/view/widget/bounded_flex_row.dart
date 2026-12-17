import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// A horizontal [Flex] whose [Flexible] children shrink inside bounded widths
/// and fall back to plain non-flexible sizing when laid out under unbounded
/// horizontal constraints (for example beside an [Expanded] in another [Row]).
///
/// Unlike a [LayoutBuilder] switching between two rows, this keeps intrinsic
/// size queries working for dialogs, tables, and [IntrinsicWidth].
final class BoundedFlexRow extends Flex {
  const BoundedFlexRow({
    super.key,
    super.mainAxisAlignment,
    super.mainAxisSize,
    super.crossAxisAlignment,
    super.children,
  }) : super(direction: Axis.horizontal);

  @override
  RenderFlex createRenderObject(BuildContext context) => _RenderBoundedFlexRow(
    direction: direction,
    mainAxisAlignment: mainAxisAlignment,
    mainAxisSize: mainAxisSize,
    crossAxisAlignment: crossAxisAlignment,
    textDirection: getEffectiveTextDirection(context),
    verticalDirection: verticalDirection,
    textBaseline: textBaseline,
    clipBehavior: clipBehavior,
    spacing: spacing,
  );
}

final class _RenderBoundedFlexRow extends RenderFlex {
  _RenderBoundedFlexRow({
    super.direction,
    super.mainAxisAlignment,
    super.mainAxisSize,
    super.crossAxisAlignment,
    super.textDirection,
    super.verticalDirection,
    super.textBaseline,
    super.clipBehavior,
    super.spacing,
  });

  @override
  void performLayout() {
    if (constraints.hasBoundedWidth) return super.performLayout();
    _withoutFlex(super.performLayout);
  }

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) {
    if (constraints.hasBoundedWidth) return super.computeDryLayout(constraints);
    return _withoutFlex(() => super.computeDryLayout(constraints));
  }

  /// Runs [body] with every child's flex cleared, and puts it back after —
  /// within the one layout, so nothing outside ever sees it changed.
  T _withoutFlex<T>(T Function() body) {
    final saved = <FlexParentData, int?>{};
    var child = firstChild;
    while (child != null) {
      final data = child.parentData! as FlexParentData;
      saved[data] = data.flex;
      data.flex = null;
      child = data.nextSibling;
    }
    try {
      return body();
    } finally {
      saved.forEach((data, flex) => data.flex = flex);
    }
  }
}
