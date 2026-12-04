import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  /// Two pages at a given window size, in a given language.
  ///
  /// [maxWidth] is the content column the bar aligns itself to; the bar puts
  /// labelled buttons in it, so a language with long words is the case
  /// that decides whether the column is wide enough.
  Widget harness(Locale locale, {double maxWidth = UIs.pageColumnWidth}) {
    return MaterialApp(
      locale: locale,
      localizationsDelegates: const [
        LibLocalizations.delegate,
        ...GlobalMaterialLocalizations.delegates,
      ],
      supportedLocales: LibLocalizations.supportedLocales,
      // Deliberately no `ResponsivePoints.builder`: this page is used by apps
      // that never installed one, and asking for it was what made it throw
      // there. Leaving it out is what keeps that from coming back.
      home: IntroPage(
        args: IntroPageArgs(
          maxWidth: maxWidth,
          pages: const [Center(child: Text('one')), Center(child: Text('two'))],
          onDone: (_) {},
        ),
      ),
    );
  }

  /// Overflow is reported as an exception rather than a failed frame, so it has
  /// to be drained explicitly — and drained on both pages, because `previous`
  /// shows on the second.
  List<Object> takeErrors() {
    final errs = <Object>[];
    var e = TestWidgetsFlutterBinding.instance.takeException();
    while (e != null) {
      errs.add(e);
      e = TestWidgetsFlutterBinding.instance.takeException();
    }
    return errs;
  }

  const sizes = [
    Size(1400, 900), // desktop
    Size(700, 800),
    Size(390, 844), // phone
  ];

  for (final size in sizes) {
    for (final locale in LibLocalizations.supportedLocales) {
      testWidgets('bar fits ${size.width.toInt()}w in $locale', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(harness(locale));
        await tester.pumpAndSettle();
        expect(takeErrors(), isEmpty, reason: 'page 1');

        await tester.tap(find.byType(FilledButton));
        await tester.pumpAndSettle();
        expect(takeErrors(), isEmpty, reason: 'page 2');
      });
    }
  }

  for (final width in [1400.0, 390.0]) {
    testWidgets('counter centred between the buttons at ${width.toInt()}w', (tester) async {
      tester.view.physicalSize = Size(width, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(harness(const Locale('en')));
      await tester.pumpAndSettle();

      final counter = tester.getCenter(find.text('1/2', findRichText: true));
      expect(counter.dx, closeTo(width / 2, 1));
      final next = tester.getTopRight(find.byType(FilledButton));
      // Bounded by the content column rather than the window.
      expect(next.dx, lessThanOrEqualTo(width / 2 + UIs.pageColumnWidth / 2));
    });
  }

  testWidgets('previous is hidden on the first page only', (tester) async {
    await tester.pumpWidget(harness(const Locale('en')));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Previous'), findsNothing);

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Previous'));
    await tester.pumpAndSettle();
    expect(find.text('one'), findsOneWidget);
  });

  for (final (label, size) in [
    ('wide', const Size(1400, 900)),
    ('compact', const Size(390, 844)),
  ]) {
    testWidgets('a single page shows no counter ($label)', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [LibLocalizations.delegate],
          home: IntroPage(
            args: IntroPageArgs(
              pages: const [Center(child: Text('only'))],
              onDone: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('/'), findsNothing);
      // Asserted alongside, because "no counter" is also what a bar that
      // failed to render at all would look like.
      expect(find.text('only'), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
    });
  }

  testWidgets('canProceed gates Next button and IntroPage.nextOf skips', (tester) async {
    final gate = false.vn;
    addTearDown(gate.dispose);
    var doneCalled = false;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: [
              Builder(
                builder: (ctx) => Center(
                  child: TextButton(
                    onPressed: () => IntroPage.nextOf(ctx),
                    child: const Text('skip'),
                  ),
                ),
              ),
              const Center(child: Text('page2')),
            ],
            canProceed: (page) => page == 0 ? gate : null,
            onDone: (_) => doneCalled = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Next is disabled while gate is false.
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);

    // Explicit skip advances to page 2 even while gate is false.
    await tester.tap(find.text('skip'));
    await tester.pumpAndSettle();
    expect(find.text('page2'), findsOneWidget);

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(doneCalled, isTrue);
  });

  testWidgets('a locked page swipes back, not forward', (tester) async {
    final gate = false.vn;
    addTearDown(gate.dispose);
    Future<void> swipe(double dx) async {
      await tester.drag(find.byType(PageView), Offset(dx, 0));
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
              Center(child: Text('page-3')),
            ],
            canProceed: (page) => page == 1 ? gate : null,
            onBeforeNext: (page) => page == 2 ? () async => true : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await swipe(-600);
    expect(find.text('page-1'), findsOneWidget);
    await swipe(-600);
    expect(find.text('page-1'), findsOneWidget);
    await tester.fling(find.byType(PageView), const Offset(-200, 0), 3000);
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);
    await swipe(600);
    expect(find.text('page-0'), findsOneWidget);

    // A page with a commit hook swipes back too.
    gate.value = true;
    await swipe(-600);
    await swipe(-600);
    expect(find.text('page-2'), findsOneWidget);
    await swipe(-600);
    expect(find.text('page-2'), findsOneWidget);
    await tester.fling(find.byType(PageView), const Offset(-200, 0), 3000);
    await tester.pumpAndSettle();
    expect(find.text('page-2'), findsOneWidget);
    await swipe(600);
    expect(find.text('page-1'), findsOneWidget);
  });

  testWidgets('onBeforeNext locks swiping, gates advance, and blocks concurrent nav', (tester) async {
    final gate = true.vn;
    addTearDown(gate.dispose);
    const allowCommit = false;
    Completer<bool>? pendingCommit;
    var commitCalls = 0;
    var doneCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: [
              Builder(
                builder: (ctx) => Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('commit-page'),
                      TextButton(
                        onPressed: () => IntroPage.nextOf(ctx),
                        child: const Text('skip'),
                      ),
                    ],
                  ),
                ),
              ),
              const Center(child: Text('page2')),
            ],
            canProceed: (page) => page == 0 ? gate : null,
            onBeforeNext: (page) => page == 0
                ? () async {
                    commitCalls++;
                    final pending = pendingCommit;
                    if (pending != null) return pending.future;
                    return allowCommit;
                  }
                : null,
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Even with canProceed == true, swiping cannot bypass onBeforeNext.
    await tester.drag(find.byType(PageView), const Offset(-400, 0));
    await tester.pumpAndSettle();
    expect(find.text('commit-page'), findsOneWidget);
    expect(commitCalls, 0);

    // Returning false stays on the page.
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('commit-page'), findsOneWidget);
    expect(commitCalls, 1);

    // While an async onBeforeNext is in flight, repeated Next or Skip taps are ignored.
    pendingCommit = Completer<bool>();
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    await tester.tap(find.byType(FilledButton));
    await tester.tap(find.text('skip'));
    await tester.pumpAndSettle();
    expect(commitCalls, 2);
    expect(find.text('commit-page'), findsOneWidget);
    expect(find.text('page2'), findsNothing);

    pendingCommit.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('page2'), findsOneWidget);

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(doneCalls, 1);
  });

  testWidgets('IntroPage.finishOf finishes immediately', (tester) async {
    var doneCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: [
              Builder(
                builder: (ctx) => Center(
                  child: TextButton(
                    onPressed: () => IntroPage.finishOf(ctx),
                    child: const Text('finish-now'),
                  ),
                ),
              ),
              const Center(child: Text('page2')),
            ],
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('finish-now'));
    await tester.pump();
    expect(doneCalls, 1);
  });

  testWidgets('double-tapping Next mid-animation runs onBeforeNext only once', (tester) async {
    var commitCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
            ],
            onBeforeNext: (page) => page == 0
                ? () async {
                    commitCalls++;
                    return true;
                  }
                : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Tap Next, pump a short frame before the page animation finishes and page
    // index changes, then tap Next a second time.
    await tester.tap(find.byType(FilledButton));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(commitCalls, 1);
    expect(find.text('page-1'), findsOneWidget);
  });

  testWidgets('Previous holds advance lock for its full animation', (tester) async {
    late BuildContext page1Ctx;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: [
              const Center(child: Text('page-0')),
              Builder(
                builder: (ctx) {
                  page1Ctx = ctx;
                  return const Center(child: Text('page-1'));
                },
              ),
              const Center(child: Text('page-2')),
            ],
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Go to page 1.
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);

    // Tap Previous, then immediately tap Next and call bypass IntroPage.nextOf
    // mid-animation; Previous must complete cleanly to page 0 without
    // overlapping forward navigation.
    await tester.tap(find.text('Previous'));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.byType(FilledButton));
    IntroPage.nextOf(page1Ctx);
    await tester.pumpAndSettle();

    expect(find.text('page-0'), findsOneWidget);
  });

  testWidgets('horizontal pointer-scroll respects canProceed gate and runs onBeforeNext hook', (tester) async {
    final gate = false.vn;
    addTearDown(gate.dispose);
    var allowHook = false;
    var hookCalls = 0;
    var doneCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
            ],
            canProceed: (page) => page == 1 ? gate : null,
            onBeforeNext: (page) => page == 2
                ? () async {
                    hookCalls++;
                    return allowHook;
                  }
                : null,
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> scrollHorizontal(double dx) async {
      final center = tester.getCenter(find.byType(PageView));
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(center));
      await tester.sendEventToBinding(pointer.scroll(Offset(dx, 0)));
      await tester.pumpAndSettle();
    }

    // Move to gated page-1 via Next.
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);

    // Forward horizontal pointer-scroll (> half viewport) on locked page-1 must not advance.
    await scrollHorizontal(500);
    expect(find.text('page-1'), findsOneWidget);

    // Backward horizontal pointer-scroll still navigates back.
    await scrollHorizontal(-500);
    expect(find.text('page-0'), findsOneWidget);

    // Unlock page-1 and advance to hook-guarded final page-2.
    gate.value = true;
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('page-2'), findsOneWidget);

    // Forward horizontal pointer-scroll runs onBeforeNext; returning false stays.
    await scrollHorizontal(500);
    expect(hookCalls, 1);
    expect(doneCalls, 0);
    expect(find.text('page-2'), findsOneWidget);

    // When onBeforeNext succeeds on the last page, matches Done behavior.
    allowHook = true;
    await scrollHorizontal(500);
    expect(hookCalls, 2);
    expect(doneCalls, 1);
  });

  testWidgets('a long drag from an open page stops at the first gated one', (tester) async {
    tester.view.physicalSize = const Size(300, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gate = false.vn;
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
            ],
            canProceed: (page) => page == 1 ? gate : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // One update past a page and a half: past page 1 were nothing stopping it.
    final drag = await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await drag.moveBy(const Offset(-20, 0));
    await drag.moveBy(const Offset(-500, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);
  });

  testWidgets('a gate closed while the hook answers holds the page', (tester) async {
    final gate = true.vn;
    addTearDown(gate.dispose);
    final answer = Completer<bool>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            canProceed: (page) => page == 0 ? gate : null,
            onBeforeNext: (page) => page == 0 ? () => answer.future : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    gate.value = false;
    answer.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('page-0'), findsOneWidget);
  });

  testWidgets('large horizontal pointer-scroll delta cannot skip intermediate gated or hook pages', (tester) async {
    final gate = false.vn;
    addTearDown(gate.dispose);
    var hookCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
              Center(child: Text('page-3')),
            ],
            canProceed: (page) => page == 1 ? gate : null,
            onBeforeNext: (page) => page == 2
                ? () async {
                    hookCalls++;
                    return false;
                  }
                : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> scrollHorizontal(double dx) async {
      final center = tester.getCenter(find.byType(PageView));
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(center));
      await tester.sendEventToBinding(pointer.scroll(Offset(dx, 0)));
      await tester.pumpAndSettle();
    }

    // Huge forward delta from unlocked page-0 must stop at gated page-1, never skipping to page-2/3.
    await scrollHorizontal(2400);
    expect(find.text('page-1'), findsOneWidget);

    // Unlock page-1, go back to page-0, and send huge forward delta: must stop at hook-guarded page-2.
    gate.value = true;
    await scrollHorizontal(-800);
    expect(find.text('page-0'), findsOneWidget);

    await scrollHorizontal(2400);
    expect(find.text('page-2'), findsOneWidget);
    expect(hookCalls, 0);

    // Attempting to scroll past hook-guarded page-2 runs the hook instead of skipping to page-3.
    await scrollHorizontal(800);
    expect(hookCalls, 1);
    expect(find.text('page-2'), findsOneWidget);
  });

  testWidgets('onBeforeNext completion is discarded if user scrolled back while awaiting', (tester) async {
    final pending = Completer<bool>();
    var doneCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
            ],
            onBeforeNext: (page) => page == 1 ? () => pending.future : null,
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Go to page-1 and start async onBeforeNext via Next.
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);

    await tester.tap(find.byType(FilledButton));
    await tester.pump();

    // Swipe back to page-0 while page-1's hook is still pending.
    await tester.drag(find.byType(PageView), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('page-0'), findsOneWidget);

    // Hook resolves true: stale completion must be discarded, staying on page-0.
    pending.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('page-0'), findsOneWidget);
    expect(doneCalls, 0);
  });

  testWidgets('onBeforeNext completion is discarded after ABA page navigation (1 -> 0 -> 1)', (tester) async {
    final pending = Completer<bool>();
    var doneCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
            ],
            onBeforeNext: (page) => page == 1 ? () => pending.future : null,
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Go to page-1 and start async onBeforeNext.
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pump();

    // Navigate 1 -> 0 -> 1 while the original hook is still pending.
    await tester.drag(find.byType(PageView), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('page-0'), findsOneWidget);

    await tester.drag(find.byType(PageView), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);

    // Original hook resolves true: ABA navigation must still discard it.
    pending.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);
    expect(doneCalls, 0);
  });

  testWidgets('closing page 0 gate mid-drag after viewport center crosses settles back on page 0', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate = true.vn;
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            canProceed: (page) => page == 0 ? gate : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Drag past halfway (> 200px) so PageView fires onPageChanged(1), then close
    // page 0's gate before releasing.
    final drag = await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await drag.moveBy(const Offset(-20, 0));
    await drag.moveBy(const Offset(-240, 0));
    await tester.pump();
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.pixels, greaterThan(200.0));
    gate.value = false;
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();

    expect(find.text('page-0'), findsOneWidget);
    expect(find.text('page-1'), findsNothing);
  });

  testWidgets('Done button stays disabled and cannot complete an unsettled swipe', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate = true.vn;
    addTearDown(gate.dispose);
    var doneCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            canProceed: (page) => page == 0 ? gate : null,
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Drag past midpoint so PageView reports page 1 while the swipe is still active.
    final drag = await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await drag.moveBy(const Offset(-20, 0));
    await drag.moveBy(const Offset(-240, 0));
    await tester.pump();
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.pixels, greaterThan(200.0));

    // Close page 0's gate and try tapping Done with a second pointer.
    gate.value = false;
    await tester.pump();
    final doneButton = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(doneButton.onPressed, isNull);
    await tester.tap(find.byType(FilledButton), warnIfMissed: false);
    await tester.pump();
    expect(doneCalls, 0);

    await drag.up();
    await tester.pumpAndSettle();
    expect(doneCalls, 0);
    expect(find.text('page-0'), findsOneWidget);
    expect(scrollable.position.pixels, closeTo(0.0, 0.5));
  });

  testWidgets('closing page 0 gate mid-fling cancels fling and settles cleanly on page 0', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate = true.vn;
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            canProceed: (page) => page == 0 ? gate : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.fling(find.byType(PageView), const Offset(-100, 0), 1200);
    await tester.pump(const Duration(milliseconds: 20));
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.isScrollingNotifier.value, isTrue);
    expect(scrollable.position.pixels, greaterThan(0.0));
    gate.value = false;
    await tester.pumpAndSettle();

    expect(find.text('page-0'), findsOneWidget);
    expect(scrollable.position.pixels, closeTo(0.0, 0.5));
  });

  testWidgets('closing page 0 gate during snap-back to page 1 still settles on page 0 even if touched', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate0 = true.vn;
    final gate1 = true.vn;
    addTearDown(gate0.dispose);
    addTearDown(gate1.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
            ],
            canProceed: (page) => switch (page) {
              0 => gate0,
              1 => gate1,
              _ => null,
            },
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Drag past page 1 toward page 2 while both gates are open, close page 1's
    // gate on release to trigger snap-back to page 1, then close page 0's gate
    // while snap-back is in flight and interrupt with a tap above the 0/1 midpoint.
    final drag = await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await drag.moveBy(const Offset(-20, 0));
    await drag.moveBy(const Offset(-520, 0));
    await tester.pump();
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.pixels, greaterThan(400.0));
    gate1.value = false;
    await tester.pump();
    await drag.up();
    await tester.pump(const Duration(milliseconds: 50));
    gate0.value = false;

    // Advance until the correction toward page 0 is visibly underway between
    // the 0/1 midpoint (200px) and page 1 (400px).
    for (var i = 0; i < 120; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final px = scrollable.position.pixels;
      if (scrollable.position.isScrollingNotifier.value && px < 400.0 && px > 200.0) {
        break;
      }
    }
    expect(scrollable.position.isScrollingNotifier.value, isTrue);
    expect(scrollable.position.pixels, lessThan(400.0));
    expect(scrollable.position.pixels, greaterThan(200.0));

    // Briefly hold and release while still above the 0/1 midpoint (> 200px).
    final hold = await tester.startGesture(tester.getCenter(find.byType(PageView)));
    await tester.pump(const Duration(milliseconds: 16));
    await hold.up();
    await tester.pumpAndSettle();

    expect(find.text('page-0'), findsOneWidget);
    expect(scrollable.position.pixels, closeTo(0.0, 0.5));
  });

  testWidgets('pending onBeforeNext does not authorize completion after step changes on rebuild', (tester) async {
    final pendingA = Completer<bool>();
    var doneCalls = 0;
    var hookBCalls = 0;

    Widget buildIntro({required bool replaced}) => MaterialApp(
      localizationsDelegates: const [LibLocalizations.delegate],
      home: IntroPage(
        args: IntroPageArgs(
          pages: replaced
              ? const [Center(key: ValueKey('step-b'), child: Text('step-b'))]
              : const [
                  Center(key: ValueKey('step-a'), child: Text('step-a')),
                  Center(key: ValueKey('step-2'), child: Text('step-2')),
                ],
          onBeforeNext: replaced
              ? (_) => () async {
                  hookBCalls++;
                  return true;
                }
              : (page) => page == 0 ? () => pendingA.future : null,
          onDone: (_) => doneCalls++,
        ),
      ),
    );

    await tester.pumpWidget(buildIntro(replaced: false));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pump();

    // Parent rebuilds replacing the step at index 0 with a new final step.
    await tester.pumpWidget(buildIntro(replaced: true));
    await tester.pump();

    pendingA.complete(true);
    await tester.pumpAndSettle();
    expect(doneCalls, 0);
    expect(hookBCalls, 0);
  });

  testWidgets('harmless resize rebuild with inline closures preserves pending onBeforeNext completion', (tester) async {
    final pending = Completer<bool>();
    var doneCalls = 0;

    Widget buildIntro(double maxWidth) => MaterialApp(
      localizationsDelegates: const [LibLocalizations.delegate],
      home: IntroPage(
        args: IntroPageArgs(
          maxWidth: maxWidth,
          pages: const [Center(key: ValueKey('only'), child: Text('only'))],
          onBeforeNext: (_) => () => pending.future,
          onDone: (_) => doneCalls++,
        ),
      ),
    );

    await tester.pumpWidget(buildIntro(600));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pump();

    // Simulate window resize rebuilding IntroPageArgs with fresh inline closures.
    await tester.pumpWidget(buildIntro(800));
    await tester.pump();

    pending.complete(true);
    await tester.pumpAndSettle();
    expect(doneCalls, 1);
  });

  testWidgets('disposing IntroPage mid-snap-back does not throw on disposed ValueNotifier', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate = true.vn;
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            canProceed: (page) => page == 0 ? gate : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.fling(find.byType(PageView), const Offset(-100, 0), 1200);
    await tester.pump(const Duration(milliseconds: 20));
    gate.value = false;
    await tester.pump(const Duration(milliseconds: 20));

    // Unmount IntroPage while snap-back animation is active.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping Done with an empty page list invokes onDone', (tester) async {
    var doneCalls = 0;
    final closedGate = false.vn;
    addTearDown(closedGate.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [],
            canProceed: (_) => closedGate,
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(doneCalls, 1);
  });

  testWidgets('leaving a page with a pending onBeforeNext hook unlocks Next on the new page', (tester) async {
    final pendingPage1 = Completer<bool>();
    var doneCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(key: ValueKey('p0'), child: Text('page-0')),
              Center(key: ValueKey('p1'), child: Text('page-1')),
            ],
            onBeforeNext: (page) => page == 1 ? () => pendingPage1.future : null,
            onDone: (_) => doneCalls++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Advance to page 1 and start its pending hook.
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);
    await tester.tap(find.byType(FilledButton));
    await tester.pump();

    // Return to page 0 via Previous while page 1's hook is still pending.
    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();
    expect(find.text('page-0'), findsOneWidget);

    // Next on page 0 must work immediately without waiting for page 1's abandoned hook.
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('page-1'), findsOneWidget);
    expect(doneCalls, 0);

    // Late completion of the abandoned hook must not trigger onDone.
    pendingPage1.complete(true);
    await tester.pumpAndSettle();
    expect(doneCalls, 0);
  });

  testWidgets('bouncing leading-edge fling at page 0 recovers to page 0 when a later gate is closed', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate1 = false.vn;
    addTearDown(gate1.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.iOS),
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            canProceed: (page) => page == 1 ? gate1 : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Fling backward past the leading edge (overscroll < 0) on bouncing physics.
    await tester.fling(find.byType(PageView), const Offset(100, 0), 1000);
    await tester.pumpAndSettle();

    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.pixels, closeTo(0.0, 0.5));
    expect(find.text('page-0'), findsOneWidget);
  });

  testWidgets('large forward wheel delta during Next animation cannot bypass closed gate and drag recovers after resize', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate1 = false.vn;
    addTearDown(gate1.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [
              Center(child: Text('page-0')),
              Center(child: Text('page-1')),
              Center(child: Text('page-2')),
              Center(child: Text('page-3')),
            ],
            canProceed: (page) => page == 1 ? gate1 : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Tap Next from unlocked page-0 toward gated page-1, then mid-animation
    // send a huge forward horizontal wheel delta and resize the window.
    await tester.tap(find.byType(FilledButton));
    await tester.pump(const Duration(milliseconds: 50));

    final center = tester.getCenter(find.byType(PageView));
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(center));
    await tester.sendEventToBinding(pointer.scroll(const Offset(2400, 0)));

    tester.view.physicalSize = const Size(420, 600);
    await tester.pumpAndSettle();

    expect(find.text('page-1'), findsOneWidget);
    expect(find.text('page-2'), findsNothing);
    expect(find.text('page-3'), findsNothing);

    // Dragging back after the mid-animation resize must still work.
    await tester.drag(find.byType(PageView), const Offset(300, 0));
    await tester.pumpAndSettle();
    expect(find.text('page-0'), findsOneWidget);
  });

  testWidgets('throwing onBeforeNext stays on page and allows retry', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            onBeforeNext: (page) => page == 0
                ? () async {
                    calls++;
                    if (calls == 1) throw StateError('commit failed');
                    return true;
                  }
                : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(calls, 1);
    expect(find.text('page-0'), findsOneWidget);

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('page-1'), findsOneWidget);
  });

  testWidgets('reopening page 0 gate in the same turn cancels scheduled snap-back', (tester) async {
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final gate0 = true.vn;
    addTearDown(gate0.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [LibLocalizations.delegate],
        home: IntroPage(
          args: IntroPageArgs(
            pages: const [Center(child: Text('page-0')), Center(child: Text('page-1'))],
            canProceed: (page) => page == 0 ? gate0 : null,
            onDone: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Fling forward past midpoint, close page 0's gate (scheduling snap-back
    // microtask), then immediately reopen it in the same turn before microtasks run.
    await tester.fling(find.byType(PageView), const Offset(-260, 0), 1500);
    await tester.pump(const Duration(milliseconds: 20));
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.pixels, greaterThan(0.0));
    gate0.value = false;
    gate0.value = true;
    await tester.pumpAndSettle();

    expect(find.text('page-1'), findsOneWidget);
    expect(scrollable.position.pixels, closeTo(400.0, 0.5));
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNotNull);
  });
}
