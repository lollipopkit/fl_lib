import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  /// A tab has a navigator of its own, and the sheet is on the one above it.
  testWidgets('cancelling an entry keeps JsonListEditor and the rest', (
    tester,
  ) async {
    List<dynamic>? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Navigator(
          onGenerateRoute: (_) => AppPageRoute(
            builder: (context) => TextButton(
              onPressed: () async => saved = await JsonListEditor.route.go(
                context,
                const JsonListEditorArgs(data: ['a']),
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
    await tester.enterText(find.byType(TextField), '"b"');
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
      expect(find.byType(JsonListEditor), findsOneWidget);
    }

    await tester.tap(find.byTooltip(libL10n.save));
    await settle();
    expect(saved, ['a', 'b']);
  });
}
