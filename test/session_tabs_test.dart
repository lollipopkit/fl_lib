import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void _ensureBinding() => TestWidgetsFlutterBinding.ensureInitialized();

/// The two things that are easy to get subtly wrong when a page hosts several
/// live sessions: naming a second session on the same target, and deciding
/// what to show after one in the middle is closed.
void main() {
  _ensureBinding();

  group('names', () {
    test('a second session on one target does not reuse the name', () {
      final c = SessionTabsController<String>();
      final first = c.add(preferred: 'alpine', build: (_, _, _) => 'srv');
      final second = c.add(preferred: 'alpine', build: (_, _, _) => 'srv');
      final third = c.add(preferred: 'alpine', build: (_, _, _) => 'srv');

      expect(first.name, 'alpine');
      expect(second.name, 'alpine(1)');
      expect(
        third.name,
        'alpine(2)',
        reason: 'two tabs labelled the same leave no way to say which is which',
      );
    });

    test('the leading tab reserves its name too', () {
      final c = SessionTabsController<String>(leadingName: '+');
      expect(c.add(preferred: '+', build: (_, _, _) => 'srv').name, '+(1)');
    });

    test('an id is never handed out again, even when the name is', () {
      // A callback that outlives its tab — a connection that ends long after
      // the tab was closed — must not act on whichever tab now answers to the
      // same name.
      final c = SessionTabsController<String>();
      final first = c.add(preferred: 'alpine', build: (_, _, _) => 'srv');
      c.remove(first.id);
      final second = c.add(preferred: 'alpine', build: (_, _, _) => 'srv');

      expect(second.name, first.name, reason: 'the label comes back');
      expect(second.id, isNot(first.id), reason: 'the identity does not');

      c.remove(first.id);
      expect(c.tabs.length, 1, reason: 'the stale id removed nothing');
    });

    test('a name freed by closing is available again', () {
      final c = SessionTabsController<String>();
      c.add(preferred: 'alpine', build: (_, _, _) => 'srv');
      c.add(preferred: 'alpine', build: (_, _, _) => 'srv');
      c.remove(c.tabs.first.id);

      expect(c.add(preferred: 'alpine', build: (_, _, _) => 'srv').name, 'alpine');
    });
  });

  group('closing', () {
    test('closing to the left of the visible tab keeps it visible', () {
      final c = SessionTabsController<String>();
      c.add(preferred: 'a', build: (_, _, _) => 'a');
      c.add(preferred: 'b', build: (_, _, _) => 'b');
      c.add(preferred: 'c', build: (_, _, _) => 'c');
      c.select(2); // showing 'c'

      c.remove(c.tabs.firstWhere((t) => t.name == 'a').id);

      expect(c.index, 1);
      expect(
        c.current?.name,
        'c',
        reason: 'closing a tab elsewhere must not move the user',
      );
    });

    test('closing the visible tab shows its neighbour', () {
      final c = SessionTabsController<String>();
      c.add(preferred: 'a', build: (_, _, _) => 'a');
      c.add(preferred: 'b', build: (_, _, _) => 'b');
      c.select(1);

      c.remove(c.tabs.firstWhere((t) => t.name == 'b').id);

      expect(c.index, 0);
      expect(c.current?.name, 'a');
    });

    test('closing the last one falls back to the leading tab', () {
      final c = SessionTabsController<String>(leadingName: '+');
      c.add(preferred: 'a', build: (_, _, _) => 'a');
      c.select(1);

      c.remove(c.tabs.firstWhere((t) => t.name == 'a').id);

      expect(c.index, 0);
      expect(c.current, isNull, reason: 'the leading tab has no session');
    });

    test('closing something that is not there changes nothing', () {
      final c = SessionTabsController<String>();
      c.add(preferred: 'a', build: (_, _, _) => 'a');
      c.select(0);

      expect(c.remove('no-such-id'), 0);
      expect(c.tabs.length, 1);
    });
  });

  test('disposing right after a close does not dispose the tab twice', () {
    // Closing a tab defers disposing its focus node by a frame; leaving the
    // page in that same frame used to dispose it a second time.
    final c = SessionTabsController<String>();
    final tab = c.add(preferred: 'a', build: (_, _, _) => 'a');
    c.remove(tab.id);
    c.dispose();

    // The deferred callback runs on the next frame; nothing should throw.
    expect(() => WidgetsBinding.instance.handleBeginFrame(null), returnsNormally);
    expect(() => WidgetsBinding.instance.handleDrawFrame(), returnsNormally);
  });

  testWidgets('a session that ends leaves the focus to the one shown', (tester) async {
    final c = SessionTabsController<String>();
    addTearDown(c.dispose);
    for (final name in ['a', 'b', 'c']) {
      c.add(preferred: name, build: (_, _, _) => name);
    }
    var may = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: SessionTabsView<String>(
            controller: c,
            mayFocus: () => may,
            // Mounted out of sight too, as a terminal is.
            builder: (_, tab) => _Kept(key: ValueKey(tab.id), focus: tab.focus),
          ),
        ),
      ),
    );
    final [a, b, last] = [...c.tabs];
    for (final i in [1, 0, 2]) {
      c.select(i);
      await tester.pumpAndSettle();
    }
    expect(last.focus.hasFocus, isTrue);

    c.remove(last.id);
    await tester.pumpAndSettle();
    expect(c.current, b);
    expect((a.focus.hasFocus, b.focus.hasFocus), (false, true));

    // One that was not typed in asks for nothing.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    c.remove(b.id);
    await tester.pumpAndSettle();
    expect(c.current, a);
    expect(a.focus.hasFocus, isFalse);
  });

  testWidgets('only the selected session is marked visible', (tester) async {
    final c = SessionTabsController<String>(leadingName: '+');
    addTearDown(c.dispose);
    c.add(preferred: 'a', build: (_, _, _) => 'a');
    c.add(preferred: 'b', build: (_, _, _) => 'b');

    await tester.pumpWidget(
      MaterialApp(
        home: SessionTabsView<String>(
          controller: c,
          leading: const Text('add'),
          builder: (_, tab) => Text('page ${tab.name}'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    c.select(2);
    await tester.pumpAndSettle();

    expect(c.tabs[0].visible.value, isFalse);
    expect(
      c.tabs[1].visible.value,
      isTrue,
      reason: 'a background terminal should stop repainting',
    );
  });

  // Opened from the leading page with another tab between: the animation
  // passed that tab, which was then selected instead.
  testWidgets('a tab opened past another is the one shown', (tester) async {
    final c = SessionTabsController<String>(leadingName: '+');
    addTearDown(c.dispose);
    c.add(preferred: 'a', build: (_, _, _) => 'a');
    await tester.pumpWidget(
      MaterialApp(
        home: SessionTabsView<String>(
          controller: c,
          leading: const Text('add'),
          builder: (_, tab) => Focus(focusNode: tab.focus, child: Text('page ${tab.name}')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final b = c.add(preferred: 'b', build: (_, _, _) => 'b');
    c.select(c.names.indexOf(b.name));
    await tester.pumpAndSettle();

    expect(c.index, 2);
    expect(find.text('page b'), findsOneWidget);
    expect(b.visible.value, isTrue);
    expect(b.focus.hasPrimaryFocus, isTrue);
    expect(c.tabs[0].visible.value, isFalse);
  });

  Future<SessionTabsController<String>> pumpTwo(WidgetTester tester) async {
    final c = SessionTabsController<String>(leadingName: '+');
    addTearDown(c.dispose);
    c.add(preferred: 'a', build: (_, _, _) => 'a');
    c.add(preferred: 'b', build: (_, _, _) => 'b');
    await tester.pumpWidget(
      MaterialApp(
        home: SessionTabsView<String>(
          controller: c,
          leading: const Text('add'),
          // Steady, so a test can stop it over the tab in between.
          curve: Curves.linear,
          builder: (_, tab) => Focus(focusNode: tab.focus, child: Text('page ${tab.name}')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return c;
  }

  testWidgets('a tab chosen while passing it is where the view stops', (tester) async {
    final c = await pumpTwo(tester);
    c.select(2);
    await tester.pump();
    final page = tester.widget<PageView>(find.byType(PageView)).controller!;
    while (page.page! < 0.6) {
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(page.page!.round(), 1, reason: 'passing tab a');
    c.select(1);
    // Its move starts here, over tab a.
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('page a'), findsOneWidget);
    expect(find.text('page b'), findsNothing);
    expect(c.tabs[0].visible.value, isTrue);
    expect(c.tabs[1].visible.value, isFalse);
    expect(c.tabs[0].focus.hasPrimaryFocus, isTrue);
  });

  testWidgets('two selections in one frame focus once the page is there', (tester) async {
    final c = await pumpTwo(tester);
    c.select(1);
    c.select(2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));

    expect(c.tabs[1].focus.hasFocus, isFalse, reason: 'on a phone, a keyboard over the page still sliding in');
    expect(c.tabs[1].visible.value, isFalse);

    await tester.pumpAndSettle();
    expect(c.tabs[1].focus.hasPrimaryFocus, isTrue);
    expect(c.tabs[1].visible.value, isTrue);
  });

  // A view on a page that is not on screen switched sessions as they were
  // restored, and took the focus — on a phone, a terminal's keyboard — from
  // the page the user was on.
  group('focus after a switch', () {
    Future<SessionTabsController<String>> pump(WidgetTester tester, bool Function()? mayFocus) async {
      final c = SessionTabsController<String>(leadingName: '+');
      addTearDown(c.dispose);
      c.add(preferred: 'a', build: (_, _, _) => 'a');
      await tester.pumpWidget(
        MaterialApp(
          home: SessionTabsView<String>(
            controller: c,
            leading: const Text('add'),
            mayFocus: mayFocus,
            builder: (_, tab) => Focus(focusNode: tab.focus, child: Text('page ${tab.name}')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      c.select(1);
      await tester.pumpAndSettle();
      return c;
    }

    testWidgets('the session switched to takes it', (tester) async {
      final c = await pump(tester, null);
      expect(c.tabs[0].focus.hasPrimaryFocus, isTrue);
    });

    testWidgets('not while mayFocus says no', (tester) async {
      final c = await pump(tester, () => false);
      expect(c.tabs[0].focus.hasFocus, isFalse);
      expect(c.tabs[0].visible.value, isTrue, reason: 'it is still the selected session');
    });
  });

  test('a build that throws leaves no tab and nothing undisposed', () {
    final c = SessionTabsController<String>();
    addTearDown(c.dispose);
    late FocusNode given;
    expect(
      () => c.add(preferred: 'a', build: (_, focus, _) {
        given = focus;
        throw StateError('no');
      }),
      throwsStateError,
    );
    expect(c.length, 0);
    // A disposed notifier refuses listeners.
    expect(() => given.addListener(() {}), throwsFlutterError);
  });

  test('selecting on an empty controller stays on page 0', () {
    final c = SessionTabsController<String>();
    addTearDown(c.dispose);
    expect(() => c.select(3), returnsNormally);
    expect(c.index, 0);
  });

  testWidgets('a new controller is the one followed', (tester) async {
    final first = SessionTabsController<String>(leadingName: '+');
    final second = SessionTabsController<String>(leadingName: '+');
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    Widget view(SessionTabsController<String> c) => MaterialApp(
      home: SessionTabsView<String>(
        controller: c,
        leading: const Text('add'),
        builder: (_, tab) => Text('page ${tab.name}'),
      ),
    );
    await tester.pumpWidget(view(first));
    await tester.pumpWidget(view(second));
    second.add(preferred: 'b', build: (_, _, _) => 'b');
    second.select(1);
    await tester.pumpAndSettle();
    expect(find.text('page b'), findsOneWidget);
    expect(second.tabs[0].visible.value, isTrue);
  });
}

class _Kept extends StatefulWidget {
  const _Kept({super.key, required this.focus});

  final FocusNode focus;

  @override
  State<_Kept> createState() => _KeptState();
}

class _KeptState extends State<_Kept> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return TextField(focusNode: widget.focus);
  }
}
