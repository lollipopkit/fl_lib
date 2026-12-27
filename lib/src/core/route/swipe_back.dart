import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Android's predictive back — the page shrinks and follows the finger, the
/// one below shows through — on a platform with no such system gesture: a
/// swipe from the edge that reading starts at drives it, the left one, or the
/// right one in a right-to-left language.
///
/// The swipe is turned into the events Android sends on
/// [SystemChannels.backGesture], so the gesture, the route and the
/// transition are [PredictiveBackPageTransitionsBuilder]'s own, not a copy of
/// them. For iOS and macOS, in place of Cupertino's transition; Android has
/// the real one.
class SwipeBackPageTransitionsBuilder extends PageTransitionsBuilder {
  const SwipeBackPageTransitionsBuilder({this.fallbackColor});

  /// See [PredictiveBackPageTransitionsBuilder.fallbackColor].
  final Color? fallbackColor;

  /// How far in from the edge a swipe may start, beyond the safe area.
  static const double edgeWidth = 20;

  /// A swipe let go past this part of the width goes back; short of it, the
  /// page returns.
  static const double commitFraction = 0.35;

  /// A fling faster than this (logical pixels a second) decides by its
  /// direction, however far it went.
  static const double flingVelocity = 700;

  PredictiveBackPageTransitionsBuilder get _inner =>
      PredictiveBackPageTransitionsBuilder(fallbackColor: fallbackColor);

  @override
  Duration get transitionDuration => _inner.transitionDuration;

  @override
  DelegatedTransitionBuilder? get delegatedTransition => _inner.delegatedTransition;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return _EdgeSwipe(
      route: route,
      child: _inner.buildTransitions(route, context, animation, secondaryAnimation, child),
    );
  }
}

/// The edge of a page that reading starts at, where a horizontal drag is a
/// back gesture.
class _EdgeSwipe extends StatefulWidget {
  const _EdgeSwipe({required this.route, required this.child});

  final PageRoute<dynamic> route;
  final Widget child;

  @override
  State<_EdgeSwipe> createState() => _EdgeSwipeState();
}

class _EdgeSwipeState extends State<_EdgeSwipe> {
  late final _drag = HorizontalDragGestureRecognizer(debugOwner: this)
    ..onStart = _onStart
    ..onUpdate = _onUpdate
    ..onEnd = _onEnd
    ..onCancel = _onCancel;

  /// A back gesture this drag started.
  var _active = false;
  var _rtl = false;
  var _dragAreaWidth = SwipeBackPageTransitionsBuilder.edgeWidth;
  var _gestureRtl = false;
  var _gestureDragAreaWidth = SwipeBackPageTransitionsBuilder.edgeWidth;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final safe = MediaQuery.paddingOf(context);
    _rtl = rtl;
    _dragAreaWidth = SwipeBackPageTransitionsBuilder.edgeWidth + (rtl ? safe.right : safe.left);
  }

  @override
  void dispose() {
    if (_active) _send('cancelBackGesture');
    _drag.dispose();
    super.dispose();
  }

  /// One of the calls Android makes on [SystemChannels.backGesture].
  static void _send(String method, [Map<String, Object?>? args]) {
    final data = SystemChannels.backGesture.codec.encodeMethodCall(MethodCall(method, args));
    ServicesBinding.instance.channelBuffers.push(SystemChannels.backGesture.name, data, (_) {});
  }

  /// [global] where the finger is, and [local] in the strip this listens on.
  Map<String, Object?> _event(Offset global, Offset local) => {
    'touchOffset': [global.dx, global.dy],
    'progress': _progress(local),
    'swipeEdge': (_gestureRtl ? SwipeEdge.right : SwipeEdge.left).index,
  };

  /// How much of the page the finger is over, from the edge it came from.
  double _progress(Offset local) {
    final width = context.size?.width ?? 0;
    if (width <= 0) return 0;
    return ((_gestureRtl ? _gestureDragAreaWidth - local.dx : local.dx) / width).clamp(0.0, 1.0);
  }

  void _onStart(DragStartDetails d) {
    final route = widget.route;
    // As the route's own detector decides: a back that would not go through
    // (a pop scope, an animation still running) is no gesture at all.
    if (!route.isCurrent || !route.popGestureEnabled) return;
    _active = true;
    _gestureRtl = _rtl;
    _gestureDragAreaWidth = _dragAreaWidth;
    _send('startBackGesture', _event(d.globalPosition, d.localPosition));
  }

  void _onUpdate(DragUpdateDetails d) {
    if (_active) _send('updateBackGestureProgress', _event(d.globalPosition, d.localPosition));
  }

  void _onEnd(DragEndDetails d) {
    if (!_active) return;
    _active = false;
    final v = d.velocity.pixelsPerSecond.dx * (_gestureRtl ? -1 : 1);
    final progress = _progress(d.localPosition);
    final commit = v.abs() >= SwipeBackPageTransitionsBuilder.flingVelocity
        ? v > 0
        : progress >= SwipeBackPageTransitionsBuilder.commitFraction;
    _send(commit ? 'commitBackGesture' : 'cancelBackGesture');
  }

  void _onCancel() {
    if (!_active) return;
    _active = false;
    _send('cancelBackGesture');
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        PositionedDirectional(
          start: 0,
          width: _dragAreaWidth,
          top: 0,
          bottom: 0,
          child: Listener(
            onPointerDown: (e) {
              if (widget.route.isCurrent && widget.route.popGestureEnabled) _drag.addPointer(e);
            },
            behavior: HitTestBehavior.translucent,
          ),
        ),
      ],
    );
  }
}
