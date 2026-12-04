import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';

void main() {
  testWidgets(
    'closeAfterSave waits for async onSave and stays open with unsaved state when declined',
    (tester) async {
      final gate = Completer<bool>();
      var saveCalls = 0;
      var popped = false;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            LibLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: LibLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  await EditorPage.route.go(
                    context,
                    args: EditorPageArgs(
                      lang: ProgLang.json,
                      text: '{"a":1}',
                      closeAfterSave: true,
                      onSave: (_) {
                        saveCalls++;
                        return gate.future;
                      },
                    ),
                  );
                  popped = true;
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await _pumpFrames(tester);

      final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
      editor.controller!.text = '{"a":2}';
      await _pumpFrames(tester);

      final saveBtn = find.widgetWithIcon(IconButton, Icons.save);
      await tester.tap(saveBtn);
      await tester.pump();

      // Disabled while the async save is in flight, and still on screen.
      expect(saveCalls, 1);
      expect(popped, isFalse);
      expect(find.byType(EditorPage), findsOneWidget);
      expect(tester.widget<IconButton>(saveBtn).onPressed, isNull);

      // Declining the save leaves the editor open and the buffer dirty.
      gate.complete(false);
      await _pumpFrames(tester);
      expect(popped, isFalse);
      expect(find.byType(EditorPage), findsOneWidget);
      expect(tester.widget<IconButton>(saveBtn).onPressed, isNotNull);

      final guard = tester.widget<PopGuard>(find.byType(PopGuard));
      expect(guard.enabled, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'closeAfterSave closes once async onSave succeeds',
    (tester) async {
      final gate = Completer<bool>();
      var popped = false;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            LibLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: LibLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  await EditorPage.route.go(
                    context,
                    args: EditorPageArgs(
                      lang: ProgLang.json,
                      text: '{"a":1}',
                      closeAfterSave: true,
                      onSave: (_) => gate.future,
                    ),
                  );
                  popped = true;
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await _pumpFrames(tester);

      final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
      editor.controller!.text = '{"a":2}';
      await _pumpFrames(tester);

      await tester.tap(find.widgetWithIcon(IconButton, Icons.save));
      await tester.pump();
      expect(popped, isFalse);

      gate.complete(true);
      await tester.pumpAndSettle();
      expect(popped, isTrue);
      expect(find.byType(EditorPage), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

Future<void> _pumpFrames(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}
