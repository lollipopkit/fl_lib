import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('ResponsiveBreakpointsData resolves default width tiers accurately', () {
    expect(ResponsiveBreakpointsData.fromWidth(-10).isMobile, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(double.nan).isMobile, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(0).isMobile, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(600).isMobile, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(600.5).isTablet, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(601).isTablet, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(1199).isTablet, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(1199.5).isDesktop, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(1200).isDesktop, isTrue);
    expect(ResponsiveBreakpointsData.fromWidth(5120).isDesktop, isTrue);
  });

  test('ResponsiveBreakpointsData sorts unsorted custom breakpoints and guards empty', () {
    expect(
      () => ResponsiveBreakpointsData.fromWidth(500, breakpoints: const []),
      throwsArgumentError,
    );

    final custom = [
      const Breakpoint(start: 800, end: 1200, name: DESKTOP),
      const Breakpoint(start: 0, end: 400, name: PHONE),
      const Breakpoint(start: 401, end: 799, name: TABLET),
    ];
    final phone = ResponsiveBreakpointsData.fromWidth(300, breakpoints: custom);
    expect(phone.isPhone, isTrue);
    expect(phone.equals(PHONE), isTrue);
    expect(phone.toString(), contains('PHONE'));

    // Above max end stays on largest start tier, not overwritten by smaller ones.
    final wide = ResponsiveBreakpointsData.fromWidth(1600, breakpoints: custom);
    expect(wide.isDesktop, isTrue);

    // Mutating caller list after construction must not affect frozen snapshot.
    custom.clear();
    expect(wide.breakpoints, hasLength(3));
  });

  testWidgets('ResponsivePoints.builder notifies only on breakpoint change', (
    tester,
  ) async {
    var builds = 0;
    late bool isMobile;
    late bool isDesktop;
    final widthNotifier = ValueNotifier<double>(500);
    addTearDown(widthNotifier.dispose);

    final leaf = Builder(
      builder: (context) {
        builds++;
        isMobile = context.isMobile;
        isDesktop = context.isDesktop;
        return const SizedBox.shrink();
      },
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder<double>(
          valueListenable: widthNotifier,
          builder: (_, width, _) => MediaQuery(
            data: MediaQueryData(size: Size(width, 800)),
            child: Builder(
              builder: (ctx) => ResponsivePoints.builder(ctx, leaf),
            ),
          ),
        ),
      ),
    );
    expect(builds, 1);
    expect(isMobile, isTrue);
    expect(isDesktop, isFalse);

    // Same breakpoint tier (500 -> 550): must not rebuild dependent leaf.
    widthNotifier.value = 550;
    await tester.pump();
    expect(builds, 1);

    // Crossing into tablet/desktop tier (550 -> 900): rebuilds dependent leaf.
    widthNotifier.value = 900;
    await tester.pump();
    expect(builds, 2);
    expect(isMobile, isFalse);
    expect(isDesktop, isTrue);

    // Crossing from tablet into desktop (900 -> 1400): rebuilds because
    // active Breakpoint changed from TABLET to DESKTOP.
    widthNotifier.value = 1400;
    await tester.pump();
    expect(builds, 3);
    expect(isDesktop, isTrue);
  });

  testWidgets('ResponsiveBreakpoints notifies when custom breakpoints list changes', (
    tester,
  ) async {
    var builds = 0;
    late bool isPhone;
    final bpNotifier = ValueNotifier<List<Breakpoint>>(
      const [
        Breakpoint(start: 0, end: 600, name: MOBILE),
        Breakpoint(start: 601, end: double.infinity, name: DESKTOP),
      ],
    );
    addTearDown(bpNotifier.dispose);

    final leaf = Builder(
      builder: (context) {
        builds++;
        isPhone = ResponsiveBreakpoints.of(context).isPhone;
        return const SizedBox.shrink();
      },
    );

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(500, 800)),
        child: ValueListenableBuilder<List<Breakpoint>>(
          valueListenable: bpNotifier,
          builder: (_, bps, _) => ResponsiveBreakpoints(
            breakpoints: bps,
            child: leaf,
          ),
        ),
      ),
    );
    expect(builds, 1);
    expect(isPhone, isFalse);

    bpNotifier.value = const [
      Breakpoint(start: 0, end: 600, name: PHONE),
      Breakpoint(start: 601, end: double.infinity, name: DESKTOP),
    ];
    await tester.pump();
    expect(builds, 2);
    expect(isPhone, isTrue);
  });

  testWidgets('ResponsiveBreakpoints.of falls back to MediaQuery without ancestor', (
    tester,
  ) async {
    late ResponsiveBreakpointsData data;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(480, 800)),
        child: Builder(
          builder: (context) {
            data = ResponsiveBreakpoints.of(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(data.isMobile, isTrue);
  });
}
