import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Drop-in replacement for [AnimatedSize] that resumes interrupted size
/// transitions after [RenderObject.detach] / [RenderObject.attach] cycles.
///
/// Flutter's [RenderAnimatedSize.detach] stops its internal controller, while
/// [RenderAnimatedSize.attach] ignores [RenderAnimatedSizeState.stable]. A
/// widget detached mid-transition (e.g. inside a `PageView` keep-alive bucket
/// or a `GlobalKey` reparent) therefore stays frozen at its intermediate size
/// until an unrelated ancestor layout happens to touch it.
class AnimatedSizeX extends StatefulWidget {
  const AnimatedSizeX({
    super.key,
    this.child,
    this.alignment = Alignment.center,
    this.curve = Curves.linear,
    required this.duration,
    this.reverseDuration,
    this.clipBehavior = Clip.hardEdge,
    this.onEnd,
  });

  final Widget? child;
  final AlignmentGeometry alignment;
  final Curve curve;
  final Duration duration;
  final Duration? reverseDuration;
  final Clip clipBehavior;
  final VoidCallback? onEnd;

  @override
  State<AnimatedSizeX> createState() => _AnimatedSizeXState();
}

class _AnimatedSizeXState extends State<AnimatedSizeX>
    with SingleTickerProviderStateMixin {
  @override
  Widget build(BuildContext context) {
    return _AnimatedSizeX(
      alignment: widget.alignment,
      curve: widget.curve,
      duration: widget.duration,
      reverseDuration: widget.reverseDuration,
      vsync: this,
      clipBehavior: widget.clipBehavior,
      onEnd: widget.onEnd,
      child: widget.child,
    );
  }
}

class _AnimatedSizeX extends SingleChildRenderObjectWidget {
  const _AnimatedSizeX({
    super.child,
    this.alignment = Alignment.center,
    this.curve = Curves.linear,
    required this.duration,
    this.reverseDuration,
    required this.vsync,
    this.clipBehavior = Clip.hardEdge,
    this.onEnd,
  });

  final AlignmentGeometry alignment;
  final Curve curve;
  final Duration duration;
  final Duration? reverseDuration;
  final TickerProvider vsync;
  final Clip clipBehavior;
  final VoidCallback? onEnd;

  @override
  _RenderAnimatedSizeX createRenderObject(BuildContext context) {
    return _RenderAnimatedSizeX(
      alignment: alignment,
      duration: duration,
      reverseDuration: reverseDuration,
      curve: curve,
      vsync: vsync,
      textDirection: Directionality.maybeOf(context),
      clipBehavior: clipBehavior,
      onEnd: onEnd,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderAnimatedSizeX renderObject,
  ) {
    renderObject
      ..alignment = alignment
      ..duration = duration
      ..reverseDuration = reverseDuration
      ..curve = curve
      ..vsync = vsync
      ..textDirection = Directionality.maybeOf(context)
      ..clipBehavior = clipBehavior
      ..onEnd = onEnd;
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder properties) {
    super.debugFillProperties(properties);
    properties.add(
      DiagnosticsProperty<AlignmentGeometry>(
        'alignment',
        alignment,
        defaultValue: Alignment.center,
      ),
    );
    properties.add(IntProperty('duration', duration.inMilliseconds, unit: 'ms'));
    properties.add(
      IntProperty(
        'reverseDuration',
        reverseDuration?.inMilliseconds,
        unit: 'ms',
        defaultValue: null,
      ),
    );
  }
}

class _RenderAnimatedSizeX extends RenderAnimatedSize {
  _RenderAnimatedSizeX({
    required super.vsync,
    required super.duration,
    super.reverseDuration,
    super.curve,
    super.alignment,
    super.textDirection,
    super.clipBehavior,
    super.onEnd,
  });

  bool _resumeOnAttach = false;

  @override
  void detach() {
    if (isAnimating) _resumeOnAttach = true;
    super.detach();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    if (_resumeOnAttach ||
        (hasSize &&
            child != null &&
            child!.hasSize &&
            size != constraints.constrain(child!.size))) {
      markNeedsLayout();
    }
  }

  @override
  void performLayout() {
    _resumeOnAttach = false;
    super.performLayout();
  }
}
