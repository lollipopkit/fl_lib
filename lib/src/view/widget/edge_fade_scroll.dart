import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// A row of controls that scrolls sideways and fades at whichever end has more
/// behind it: tabs, filters, chips, keys.
///
/// What a horizontal `SingleChildScrollView` around such a row should be. One
/// that needs a scroll view of another kind takes [EdgeFadeScroll].
class EdgeFadeRow extends StatelessWidget {
  const EdgeFadeRow({
    super.key,
    required this.child,
    this.padding,
    this.reverse = false,
    this.controller,
    this.fade = EdgeFadeScroll.defaultFade,
    this.fadeColor,
  }) : assert(fade >= 0);

  /// Laid out at its own width, so a `Row` in it takes no `Expanded`.
  final Widget child;

  /// Scrolls with [child].
  final EdgeInsetsGeometry? padding;

  /// Starts at the far end, for a row kept against the end of its place.
  final bool reverse;

  /// See [EdgeFadeScroll.controller].
  final ScrollController? controller;

  /// See [EdgeFadeScroll.fade].
  final double fade;

  /// See [EdgeFadeScroll.fadeColor].
  final Color? fadeColor;

  @override
  Widget build(BuildContext context) {
    return EdgeFadeScroll(
      controller: controller,
      fade: fade,
      fadeColor: fadeColor,
      builder: (_, controller) => SingleChildScrollView(
        controller: controller,
        scrollDirection: Axis.horizontal,
        reverse: reverse,
        padding: padding,
        child: child,
      ),
    );
  }
}

/// A horizontal scroll view that fades whichever end still has content behind
/// it.
///
/// A row that ends at its viewport's edge reads as a row that ends, so one cut
/// off there says nothing of what is past it.
///
/// The fade is alpha rather than a colour, as what is behind the row is
/// sometimes the page and sometimes a bar's own surface, unless [fadeColor]
/// names it.
///
/// The fade is painted, never built: the scroll view keeps its state and its
/// place in the tree while the fade comes and goes, and scrolling rebuilds
/// nothing.
class EdgeFadeScroll extends StatefulWidget {
  const EdgeFadeScroll({
    super.key,
    required this.builder,
    this.controller,
    this.fade = defaultFade,
    this.fadeColor,
  }) : assert(fade >= 0);

  /// Wide enough that what is fading reads as something continuing, narrow
  /// enough that it is not mistaken for the row being dim.
  static const defaultFade = 32.0;

  /// Builds the scroll view, which takes the controller it is given: the fade
  /// reads its position.
  final Widget Function(BuildContext context, ScrollController controller)
  builder;

  /// The controller to use, for a caller that scrolls the row itself. One is
  /// made (and disposed) here otherwise.
  final ScrollController? controller;

  /// How much of an end the fade covers when a row runs off it. Never more
  /// than is hidden there, so a row at its end is not dimmed.
  final double fade;

  /// The colour behind the row, where it is one opaque colour: the ends are
  /// then painted over with it, which costs no offscreen layer. A translucent
  /// one is ignored, as what it covers would show through.
  final Color? fadeColor;

  @override
  State<EdgeFadeScroll> createState() => _EdgeFadeScrollState();
}

class _EdgeFadeScrollState extends State<EdgeFadeScroll> {
  ScrollController? _own;

  ScrollController get _controller =>
      widget.controller ?? (_own ??= ScrollController());

  @override
  void dispose() {
    _own?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final fadeColor = widget.fadeColor;
    // A row also gets longer, or its place narrower, with nobody scrolling,
    // which the controller does not tell.
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        if (notification.depth == 0) {
          (context.findRenderObject() as _RenderEdgeFade?)?.follow();
        }
        return false;
      },
      child: _EdgeFade(
        controller: _controller,
        fade: widget.fade,
        cover: fadeColor != null && fadeColor.a >= 1 ? fadeColor : null,
        child: widget.builder(context, _controller),
      ),
    );
  }
}

class _EdgeFade extends SingleChildRenderObjectWidget {
  const _EdgeFade({
    required this.controller,
    required this.fade,
    required this.cover,
    required super.child,
  });

  final ScrollController controller;
  final double fade;
  final Color? cover;

  @override
  _RenderEdgeFade createRenderObject(BuildContext context) =>
      _RenderEdgeFade(controller: controller, fade: fade, cover: cover);

  @override
  void updateRenderObject(BuildContext context, _RenderEdgeFade renderObject) {
    renderObject
      ..controller = controller
      ..fade = fade
      ..cover = cover;
  }
}

class _RenderEdgeFade extends RenderProxyBox {
  _RenderEdgeFade({
    required this._controller,
    required this._fade,
    required this._cover,
  });

  static const _opaque = Color(0xFF000000);
  static const _clear = Color(0x00000000);

  ScrollController _controller;
  set controller(ScrollController value) {
    if (_controller == value) return;
    if (attached) {
      _controller.removeListener(follow);
      value.addListener(follow);
    }
    _controller = value;
    markNeedsPaint();
  }

  double _fade;
  set fade(double value) {
    if (_fade == value) return;
    if ((_fade > 0) != (value > 0)) markNeedsCompositingBitsUpdate();
    _fade = value;
    markNeedsPaint();
  }

  /// What the ends are painted over with; masked without one.
  Color? _cover;
  set cover(Color? value) {
    if (_cover == value) return;
    if ((_cover == null) != (value == null)) markNeedsCompositingBitsUpdate();
    _cover = value;
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller.addListener(follow);
  }

  @override
  void detach() {
    _controller.removeListener(follow);
    super.detach();
  }

  // Said before the row is laid out, so before it is known whether it is
  // masked at all. A row that is not pushes no layer.
  @override
  bool get alwaysNeedsCompositing => child != null && _cover == null && _fade > 0;

  /// The [_widths] last painted.
  (double, double)? _painted;

  /// Paints again once the scroll has changed the fade, which most of a scroll
  /// between the two ends does not.
  void follow() {
    if (hasSize && _widths != _painted) markNeedsPaint();
  }

  /// How wide the fade is at the left and at the right, in whole pixels.
  (double, double) get _widths {
    if (!(_fade > 0) || size.isEmpty) return (0, 0);
    if (_controller.positions.length != 1) return (0, 0);
    final position = _controller.position;
    if (!position.hasPixels || !position.hasContentDimensions) return (0, 0);
    assert(position.axis == Axis.horizontal);
    final most = math.min(_fade, size.width / 2);
    final before = position.extentBefore.roundToDouble().clamp(0.0, most);
    final after = position.extentAfter.roundToDouble().clamp(0.0, most);
    // By the way the row runs, which `reverse` turns as well as the text
    // direction.
    return position.axisDirection == AxisDirection.left
        ? (after, before)
        : (before, after);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final (left, right) = _painted = _widths;
    final cover = _cover;
    if (cover != null || (left == 0 && right == 0)) {
      // No mask rather than one that does nothing: it is a `saveLayer`.
      layer = null;
      super.paint(context, offset);
      if (cover == null) return;
      final rect = offset & size;
      _paintCover(
        context,
        Rect.fromLTWH(rect.left, rect.top, left, rect.height),
        [cover, cover.withValues(alpha: 0)],
      );
      _paintCover(
        context,
        Rect.fromLTWH(rect.right - right, rect.top, right, rect.height),
        [cover.withValues(alpha: 0), cover],
      );
      return;
    }
    final mask = (layer as ShaderMaskLayer?) ?? ShaderMaskLayer();
    layer = mask
      ..shader = _mask(left, right)
      ..maskRect = offset & size
      ..blendMode = BlendMode.dstIn;
    context.pushLayer(mask, super.paint, offset);
    assert(() {
      mask.debugCreator = debugCreator;
      return true;
    }());
  }

  void _paintCover(PaintingContext context, Rect rect, List<Color> colors) {
    if (rect.isEmpty) return;
    context.canvas.drawRect(
      rect,
      Paint()..shader = LinearGradient(colors: colors).createShader(rect),
    );
  }

  Shader? _shader;
  (Size, double, double)? _shaderFor;

  Shader _mask(double left, double right) {
    final key = (size, left, right);
    if (_shader case final shader? when _shaderFor == key) return shader;
    _shaderFor = key;
    return _shader = LinearGradient(
      colors: [
        left > 0 ? _clear : _opaque,
        _opaque,
        _opaque,
        right > 0 ? _clear : _opaque,
      ],
      stops: [0, left / size.width, 1 - right / size.width, 1],
    ).createShader(Offset.zero & size);
  }
}
