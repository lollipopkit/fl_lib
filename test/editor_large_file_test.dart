import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';

void main() {
  Widget app(EditorPageArgs args) => MaterialApp(
    localizationsDelegates: const [
      LibLocalizations.delegate,
      ...GlobalMaterialLocalizations.delegates,
    ],
    supportedLocales: LibLocalizations.supportedLocales,
    home: EditorPage(args: args),
  );

  Future<void> pumpFrames(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  test('measureEditorText matches utf8 byte length and max line length', () {
    const sample = 'abc\r\nhéllo 🚀\n1234567890';
    final metrics = measureEditorText(sample);
    expect(metrics.byteLength, utf8.encode(sample).length);
    expect(metrics.maxLineLength, 10);
  });

  testWidgets('enableHighlight: false disables codeTheme while preserving text color', (tester) async {
    await tester.pumpWidget(
      app(
        EditorPageArgs(
          lang: ProgLang.dart,
          text: 'void main() {}',
          enableHighlight: false,
          onSave: (_) => true,
        ),
      ),
    );
    await pumpFrames(tester);

    final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor.style?.codeTheme, isNull);
    expect(editor.style?.textColor, isNotNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('large file auto-disables syntax highlighting', (tester) async {
    final dir = await tester.runAsync(() => Directory.systemTemp.createTemp('editor-large-'));
    addTearDown(() => dir!.delete(recursive: true));
    final file = File('${dir!.path}/big.dart');
    final line = '${'a' * 100}\n';
    final count = (kEditorHighlightMaxBytes ~/ line.length) + 10;
    await tester.runAsync(() => file.writeAsString(line * count));

    await tester.pumpWidget(
      app(
        EditorPageArgs(
          path: file.path,
          enableHighlight: true,
          onSave: (_) => true,
        ),
      ),
    );
    for (var i = 0; i < 80 && find.byType(CodeEditor).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await pumpFrames(tester);

    final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor.style?.codeTheme, isNull);
    expect(editor.readOnly, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('ultra-long single line disables highlight, soft-wrap, and switches to read-only', (tester) async {
    final longLine = 'x' * (kEditorEditableMaxLineLength + 10);
    await tester.pumpWidget(
      app(
        EditorPageArgs(
          lang: ProgLang.json,
          text: longLine,
          enableHighlight: true,
          softWrap: true,
          onSave: (_) => true,
        ),
      ),
    );
    await pumpFrames(tester);

    final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor.style?.codeTheme, isNull);
    expect(editor.wordWrap, isFalse);
    expect(editor.readOnly, isTrue);
    expect(find.widgetWithIcon(IconButton, Icons.save), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('CodeLines dirty tracking toggles on edit and clears when reverted', (tester) async {
    await tester.pumpWidget(
      app(
        EditorPageArgs(
          lang: ProgLang.json,
          text: '{"a":1}',
          onSave: (_) => true,
        ),
      ),
    );
    await pumpFrames(tester);

    expect(tester.widget<PopGuard>(find.byType(PopGuard)).enabled, isFalse);

    final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    editor.controller!.text = '{"a":2}';
    await pumpFrames(tester);
    expect(tester.widget<PopGuard>(find.byType(PopGuard)).enabled, isTrue);

    editor.controller!.text = '{"a":1}';
    await pumpFrames(tester);
    expect(tester.widget<PopGuard>(find.byType(PopGuard)).enabled, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('safeguards update dynamically when edits cross thresholds and keep save available when dirty', (tester) async {
    await tester.pumpWidget(
      app(
        EditorPageArgs(
          lang: ProgLang.json,
          text: '{"a":1}',
          enableHighlight: true,
          softWrap: true,
          onSave: (_) => true,
        ),
      ),
    );
    await pumpFrames(tester);

    var editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor.style?.codeTheme, isNotNull);
    expect(editor.wordWrap, isTrue);
    expect(editor.readOnly, isFalse);

    // Cross highlight + wrap + editable thresholds via an edit/paste.
    editor.controller!.text = 'a' * (kEditorEditableMaxLineLength + 1);
    await pumpFrames(tester);

    editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor.style?.codeTheme, isNull);
    expect(editor.wordWrap, isFalse);
    expect(editor.readOnly, isTrue);
    // Unsaved edits must still be saveable even after crossing into read-only.
    expect(find.widgetWithIcon(IconButton, Icons.save), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
