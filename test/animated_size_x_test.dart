import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'resumes growing and shrinking after PageView KeepAlive detach/attach',
    (tester) async {
      final growExpanded = ValueNotifier(false);
      final shrinkExpanded = ValueNotifier(true);
      final pageCtrl = PageController();
      addTearDown(growExpanded.dispose);
      addTearDown(shrinkExpanded.dispose);
      addTearDown(pageCtrl.dispose);

      var growEnds = 0;
      var shrinkEnds = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 800,
              child: PageView(
                controller: pageCtrl,
                children: [
                  _KeepAliveHost(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          key: const ValueKey('grow'),
                          width: 180,
                          child: ValueListenableBuilder<bool>(
                            valueListenable: growExpanded,
                            builder: (_, expanded, _) => AnimatedSizeX(
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.fastEaseInToSlowEaseOut,
                              alignment: Alignment.topCenter,
                              onEnd: () => growEnds++,
                              child: SizedBox(height: expanded ? 94 : 56),
                            ),
                          ),
                        ),
                        SizedBox(
                          key: const ValueKey('shrink'),
                          width: 180,
                          child: ValueListenableBuilder<bool>(
                            valueListenable: shrinkExpanded,
                            builder: (_, expanded, _) => AnimatedSizeX(
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.fastEaseInToSlowEaseOut,
                              alignment: Alignment.topCenter,
                              onEnd: () => shrinkEnds++,
                              child: SizedBox(height: expanded ? 94 : 56),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Center(child: Text('Other Tab')),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final growFinder = find.descendant(
        of: find.byKey(const ValueKey('grow')),
        matching: find.byType(AnimatedSizeX),
      );
      final shrinkFinder = find.descendant(
        of: find.byKey(const ValueKey('shrink')),
        matching: find.byType(AnimatedSizeX),
      );
      expect(tester.getSize(growFinder).height, 56);
      expect(tester.getSize(shrinkFinder).height, 94);

      // Trigger both directions and advance 1 frame into RenderAnimatedSizeState.stable.
      growExpanded.value = true;
      shrinkExpanded.value = false;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 8));

      final growRo = tester.renderObject<RenderAnimatedSize>(growFinder);
      final shrinkRo = tester.renderObject<RenderAnimatedSize>(shrinkFinder);
      expect(growRo.state, RenderAnimatedSizeState.stable);
      expect(shrinkRo.state, RenderAnimatedSizeState.stable);
      expect(growRo.size.height, greaterThan(56));
      expect(growRo.size.height, lessThan(94));
      expect(shrinkRo.size.height, greaterThan(56));
      expect(shrinkRo.size.height, lessThan(94));

      // Leave tab (KeepAlive bucket detach/attach), stay for several frames, then return.
      pageCtrl.jumpToPage(1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      pageCtrl.jumpToPage(0);
      await tester.pumpAndSettle();

      expect(tester.getSize(growFinder).height, 94);
      expect(tester.getSize(shrinkFinder).height, 56);
      expect(growEnds, 1);
      expect(shrinkEnds, 1);

      // A subsequent detach/attach after completion must not fire onEnd again.
      pageCtrl.jumpToPage(1);
      await tester.pump();
      pageCtrl.jumpToPage(0);
      await tester.pumpAndSettle();

      expect(tester.getSize(growFinder).height, 94);
      expect(tester.getSize(shrinkFinder).height, 56);
      expect(growEnds, 1);
      expect(shrinkEnds, 1);
    },
  );

  testWidgets(
    'resumes after GlobalKey reparent while TickerMode stays muted, then re-enables later',
    (tester) async {
      final expandedVN = ValueNotifier(false);
      addTearDown(expandedVN.dispose);
      final gk = GlobalKey();
      var tickers = false;
      var wrapped = true;
      var ends = 0;
      late StateSetter setState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, ss) {
                setState = ss;
                final card = KeyedSubtree(
                  key: gk,
                  child: SizedBox(
                    width: 180,
                    child: ValueListenableBuilder<bool>(
                      valueListenable: expandedVN,
                      builder: (_, expanded, _) => AnimatedSizeX(
                        duration: const Duration(milliseconds: 300),
                        alignment: Alignment.topCenter,
                        onEnd: () => ends++,
                        child: SizedBox(height: expanded ? 94 : 56),
                      ),
                    ),
                  ),
                );
                return TickerMode(
                  enabled: tickers,
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: wrapped
                        ? Padding(padding: EdgeInsets.zero, child: card)
                        : card,
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // Start resize while TickerMode is off, then drive into stable state.
      expandedVN.value = true;
      await tester.pump();
      final ro = tester.renderObject<RenderAnimatedSize>(
        find.byType(AnimatedSizeX),
      );
      ro.markNeedsLayout();
      await tester.pump();
      expect(ro.state, RenderAnimatedSizeState.stable);
      expect(ro.size.height, 56);
      expect(ends, 0);

      // Reparent while tickers remain muted across frames.
      setState(() => wrapped = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(ro.size.height, 56);
      expect(ends, 0);

      // Re-enable tickers on a later frame; animation must resume and finish.
      setState(() => tickers = true);
      await tester.pumpAndSettle();

      expect(tester.getSize(find.byType(AnimatedSizeX)).height, 94);
      expect(ends, 1);
    },
  );

  testWidgets(
    'resumes across consecutive detach/attach even when size already matches target',
    (tester) async {
      final expandedVN = ValueNotifier(false);
      final pageCtrl = PageController();
      addTearDown(expandedVN.dispose);
      addTearDown(pageCtrl.dispose);
      var ends = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 800,
              child: PageView(
                controller: pageCtrl,
                children: [
                  _KeepAliveHost(
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: SizedBox(
                        width: 180,
                        child: ValueListenableBuilder<bool>(
                          valueListenable: expandedVN,
                          builder: (_, expanded, _) => AnimatedSizeX(
                            duration: const Duration(milliseconds: 400),
                            // Reaches 1.0 at t=0.5 while controller keeps animating until t=1.0.
                            curve: const Interval(0.0, 0.5),
                            alignment: Alignment.topCenter,
                            onEnd: () => ends++,
                            child: SizedBox(height: expanded ? 94 : 56),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const Center(child: Text('Other Tab')),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expandedVN.value = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      final ro = tester.renderObject<RenderAnimatedSize>(
        find.byType(AnimatedSizeX),
      );
      expect(ro.state, RenderAnimatedSizeState.stable);
      expect(ro.isAnimating, isTrue);
      expect(ro.size.height, 94);
      expect(ends, 0);

      // Consecutive KeepAlive detach/attach while size already equals child size.
      pageCtrl.jumpToPage(1);
      await tester.pump();
      pageCtrl.jumpToPage(0);
      await tester.pumpAndSettle();

      expect(ro.size.height, 94);
      expect(ends, 1);
    },
  );

  testWidgets(
    'handles idle state, null child, tight constraints, and dispose after detach safely',
    (tester) async {
      final pageCtrl = PageController();
      addTearDown(pageCtrl.dispose);
      var ends = 0;
      var tight = false;
      var showChild = true;
      late StateSetter setState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, ss) {
                setState = ss;
                return SizedBox(
                  width: 390,
                  height: 800,
                  child: PageView(
                    controller: pageCtrl,
                    children: [
                      _KeepAliveHost(
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: SizedBox(
                            width: 180,
                            height: tight ? 70 : null,
                            child: AnimatedSizeX(
                              duration: const Duration(milliseconds: 300),
                              onEnd: () => ends++,
                              child: showChild
                                  ? const SizedBox(height: 56)
                                  : null,
                            ),
                          ),
                        ),
                      ),
                      const Center(child: Text('Other Tab')),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(ends, 0);

      // Idle detach/attach must not fire onEnd.
      pageCtrl.jumpToPage(1);
      await tester.pump();
      pageCtrl.jumpToPage(0);
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(AnimatedSizeX)).height, 56);
      expect(ends, 0);

      // Tight constraints across detach/attach.
      setState(() => tight = true);
      await tester.pump();
      pageCtrl.jumpToPage(1);
      await tester.pump();
      pageCtrl.jumpToPage(0);
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(AnimatedSizeX)).height, 70);

      // Null child across detach/attach, then unmount while on another tab.
      setState(() {
        tight = false;
        showChild = false;
      });
      await tester.pump();
      pageCtrl.jumpToPage(1);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

class _KeepAliveHost extends StatefulWidget {
  const _KeepAliveHost({required this.child});
  final Widget child;

  @override
  State<_KeepAliveHost> createState() => _KeepAliveHostState();
}

class _KeepAliveHostState extends State<_KeepAliveHost>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
