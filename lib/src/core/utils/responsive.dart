import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Standard breakpoint names matching the layout tiers in [ResponsivePoints].
// ignore: constant_identifier_names
const String MOBILE = 'MOBILE';
// ignore: constant_identifier_names
const String PHONE = 'PHONE';
// ignore: constant_identifier_names
const String TABLET = 'TABLET';
// ignore: constant_identifier_names
const String DESKTOP = 'DESKTOP';

/// A width range (`[start, end]`) mapped to a named layout tier.
final class Breakpoint {
  const Breakpoint({required this.start, required this.end, this.name});

  final double start;
  final double end;
  final String? name;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is Breakpoint &&
          start == other.start &&
          end == other.end &&
          name == other.name;

  @override
  int get hashCode => Object.hash(start, end, name);

  @override
  String toString() => 'Breakpoint(start: $start, end: $end, name: $name)';
}

/// Active responsive breakpoint resolved from the current window width.
final class ResponsiveBreakpointsData {
  const ResponsiveBreakpointsData({
    required this.breakpoint,
    required this.breakpoints,
  });

  factory ResponsiveBreakpointsData.fromWidth(
    double width, {
    List<Breakpoint> breakpoints = ResponsivePoints.defaultBreakpoints,
  }) {
    if (breakpoints.isEmpty) {
      throw ArgumentError.value(breakpoints, 'breakpoints', 'must not be empty');
    }

    final List<Breakpoint> ordered;
    if (identical(breakpoints, ResponsivePoints.defaultBreakpoints)) {
      ordered = ResponsivePoints.defaultBreakpoints;
    } else {
      final copy = List<Breakpoint>.of(breakpoints)
        ..sort((a, b) {
          final byStart = a.start.compareTo(b.start);
          return byStart != 0 ? byStart : a.end.compareTo(b.end);
        });
      ordered = List<Breakpoint>.unmodifiable(copy);
    }

    Breakpoint matched = ordered.first;
    if (!width.isNaN && width >= ordered.first.start) {
      for (final bp in ordered) {
        if (width >= bp.start && width <= bp.end) {
          matched = bp;
          break;
        }
        if (width >= bp.start) {
          matched = bp;
        }
      }
    }

    return ResponsiveBreakpointsData(
      breakpoint: matched,
      breakpoints: ordered,
    );
  }

  final Breakpoint breakpoint;
  final List<Breakpoint> breakpoints;

  bool equals(String name) => breakpoint.name == name;

  bool get isMobile => equals(MOBILE);
  bool get isPhone => equals(PHONE);
  bool get isTablet => equals(TABLET);
  bool get isDesktop => equals(DESKTOP);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResponsiveBreakpointsData &&
          breakpoint == other.breakpoint &&
          listEquals(breakpoints, other.breakpoints);

  @override
  int get hashCode => Object.hash(breakpoint, Object.hashAll(breakpoints));

  @override
  String toString() =>
      'ResponsiveBreakpointsData(breakpoint: $breakpoint, breakpoints: $breakpoints)';
}

/// Provides [ResponsiveBreakpointsData] down the widget tree and notifies
/// dependents only when the active breakpoint tier changes.
class ResponsiveBreakpoints extends StatelessWidget {
  const ResponsiveBreakpoints({
    super.key,
    required this.child,
    this.breakpoints = ResponsivePoints.defaultBreakpoints,
  });

  final Widget child;
  final List<Breakpoint> breakpoints;

  static Widget builder({
    required Widget child,
    List<Breakpoint> breakpoints = ResponsivePoints.defaultBreakpoints,
  }) => ResponsiveBreakpoints(breakpoints: breakpoints, child: child);

  static ResponsiveBreakpointsData of(BuildContext context) {
    final inherited = context
        .dependOnInheritedWidgetOfExactType<_InheritedResponsiveBreakpoints>();
    if (inherited != null) return inherited.data;
    return ResponsiveBreakpointsData.fromWidth(
      MediaQuery.sizeOf(context).width,
    );
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return _InheritedResponsiveBreakpoints(
      data: ResponsiveBreakpointsData.fromWidth(
        width,
        breakpoints: breakpoints,
      ),
      child: child,
    );
  }
}

class _InheritedResponsiveBreakpoints extends InheritedWidget {
  const _InheritedResponsiveBreakpoints({
    required this.data,
    required super.child,
  });

  final ResponsiveBreakpointsData data;

  @override
  bool updateShouldNotify(_InheritedResponsiveBreakpoints oldWidget) =>
      data != oldWidget.data;
}

/// Utils for responsive layout breakpoints.
abstract final class ResponsivePoints {
  const ResponsivePoints._();

  /// Default breakpoints:
  /// - 0–600: MOBILE
  /// - 600–1199: TABLET
  /// - 1199+: DESKTOP
  static const List<Breakpoint> defaultBreakpoints = [
    Breakpoint(start: 0, end: 600, name: MOBILE),
    Breakpoint(start: 600, end: 1199, name: TABLET),
    Breakpoint(start: 1199, end: double.infinity, name: DESKTOP),
  ];

  /// Responsive breakpoints builder.
  static Widget builder(BuildContext context, Widget? child) =>
      ResponsiveBreakpoints.builder(
        child: child ?? UIs.placeholder,
        breakpoints: defaultBreakpoints,
      );
}
