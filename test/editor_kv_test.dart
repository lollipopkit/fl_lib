import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// An edit the editor refuses changes nothing.
///
/// It showed the error and then saved anyway — an empty key or value went in
/// — and renaming one key onto another replaced the other's value, so the
/// entry under that key was gone without a word.
void main() {
  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: KvEditor(args: KvEditorArgs(data: {'a': '1', 'b': '2'})),
      ),
    );
    await tester.pump();
  }

  Future<void> edit(WidgetTester tester, {required String key}) async {
    // A frame to start the sheet's slide in, and one past its end: the first
    // frame of a route is the start of its animation.
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tester.tap(find.byTooltip(libL10n.edit).first);
    await settle();
    await tester.enterText(find.byType(TextField).first, key);
    await tester.tap(find.text(libL10n.ok));
    await settle();
  }

  testWidgets('renaming onto a key that is there is refused', (tester) async {
    await pump(tester);
    await edit(tester, key: 'b');

    expect(find.text(libL10n.existsFmt('b')), findsOneWidget);
    // The error has no button; it goes as a tap outside it.
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('a'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
  });

  testWidgets('an empty key is refused, not saved', (tester) async {
    await pump(tester);
    await edit(tester, key: '');

    expect(find.text(libL10n.empty), findsOneWidget);
    // The error has no button; it goes as a tap outside it.
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('a'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
  });

  /// A tab has a navigator of its own, and the sheet is on the one above it.
  testWidgets('cancelling an entry keeps the editor and the rest', (
    tester,
  ) async {
    Map<String, String>? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Navigator(
          onGenerateRoute: (_) => AppPageRoute(
            builder: (context) => TextButton(
              onPressed: () async => saved = await KvEditor.route.go(
                context,
                const KvEditorArgs(data: {'a': '1'}),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    await tester.tap(find.text('open'));
    await settle();
    await tester.tap(find.byTooltip(libL10n.add));
    await settle();
    await tester.enterText(find.byType(TextField).at(0), 'b');
    await tester.enterText(find.byType(TextField).at(1), '2');
    await tester.tap(find.text(libL10n.ok));
    await settle();

    for (final button in [
      find.byTooltip(libL10n.add),
      find.byTooltip(libL10n.edit).first,
    ]) {
      await tester.tap(button);
      await settle();
      await tester.tap(find.text(libL10n.cancel));
      await settle();
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(KvEditor), findsOneWidget);
    }

    await tester.tap(find.byTooltip(libL10n.save));
    await settle();
    expect(saved, {'a': '1', 'b': '2'});
  });
}
