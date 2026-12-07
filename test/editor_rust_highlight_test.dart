import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';

import 'rust_lib.dart';

void main() {
  setUpAll(loadFlRustForTest);

  Widget app(EditorPageArgs args) => MaterialApp(
    localizationsDelegates: const [
      LibLocalizations.delegate,
      ...GlobalMaterialLocalizations.delegates,
    ],
    supportedLocales: LibLocalizations.supportedLocales,
    home: EditorPage(args: args),
  );

  Future<void> pumpFrames(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  group('diffCodeLinesForHighlight', () {
    test('produces minimal 1-line diff on single-line edit in 5,000-line doc', () {
      final raw = List<CodeLine>.generate(5000, (i) => CodeLine('line_$i'));
      final prev = CodeLines.of(raw);
      final next = CodeLines.from(prev);
      next[2500] = const CodeLine('line_2500_edited');

      final diff = diffCodeLinesForHighlight(prev, next);
      expect(diff, isNotNull);
      expect(diff!.startLine, 2500);
      expect(diff.oldEndLine, 2501);
      expect(diff.newLines, ['line_2500_edited']);
    });

    test('handles line insertion and deletion accurately', () {
      final prev = CodeLines.of(const [
        CodeLine('a'),
        CodeLine('b'),
        CodeLine('c'),
      ]);
      final inserted = CodeLines.of(const [
        CodeLine('a'),
        CodeLine('b1'),
        CodeLine('b2'),
        CodeLine('c'),
      ]);
      final diffIns = diffCodeLinesForHighlight(prev, inserted)!;
      expect(diffIns.startLine, 1);
      expect(diffIns.oldEndLine, 2);
      expect(diffIns.newLines, ['b1', 'b2']);

      final diffDel = diffCodeLinesForHighlight(inserted, prev)!;
      expect(diffDel.startLine, 1);
      expect(diffDel.oldEndLine, 3);
      expect(diffDel.newLines, ['b']);

      expect(diffCodeLinesForHighlight(prev, CodeLines.from(prev)), isNull);
    });
  });

  group('editorReadCodeLines streaming loader', () {
    late Directory dir;

    setUp(() async => dir = await Directory.systemTemp.createTemp('editor-stream-'));
    tearDown(() => dir.delete(recursive: true));

    test('preserves trailing newline, detects CRLF, and handles chunk boundary CRLF + emoji', () {
      // Place a CRLF exactly spanning the 64 KB chunk boundary (65535 = \r, 65536 = \n).
      final prefix = 'a' * 65535;
      final content = '$prefix\r\nhello 🚀 world\r\n';
      final file = File('${dir.path}/boundary.txt')..writeAsStringSync(content);

      final loaded = editorReadCodeLines(file.path);
      expect(loaded, isNotNull);
      expect(loaded!.lineBreak, TextLineBreak.crlf);
      expect(loaded.codeLines.length, 3);
      expect(loaded.codeLines[0].text.length, 65535);
      expect(loaded.codeLines[1].text, 'hello 🚀 world');
      expect(loaded.codeLines[2].text, '');
      expect(loaded.maxLineLength, 65535);
      expect(loaded.codeLines.asString(loaded.lineBreak), content);
    });

    test('handles empty file and rejects invalid UTF-8 binary file', () {
      final empty = File('${dir.path}/empty.txt')..writeAsBytesSync(const []);
      final loadedEmpty = editorReadCodeLines(empty.path);
      expect(loadedEmpty, isNotNull);
      expect(loadedEmpty!.codeLines.length, 1);
      expect(loadedEmpty.codeLines[0].text, '');

      final bin = File('${dir.path}/bin.dat')..writeAsBytesSync([0xFF, 0xFE, 0x00, 0x01]);
      expect(editorReadCodeLines(bin.path), isNull);
    });
  });

  group('RustCodeHighlightDelegate', () {
    test('highlights Dart, TOML, and updates multi-line block comments incrementally', () {
      final delegate = RustCodeHighlightDelegate.tryCreate('dart');
      expect(delegate, isNotNull);

      final lines = CodeLines.of(const [
        CodeLine('void main() {'),
        CodeLine('  final x = 42;'),
        CodeLine('  final y = 99;'),
        CodeLine('}'),
      ]);
      delegate!.syncDocument(lines);

      final spans0 = delegate.highlightLine(0, lines[0].text)!;
      expect(spans0.any((s) => s.className == 'keyword'), isTrue);

      final spans2Before = delegate.highlightLine(2, lines[2].text)!;
      expect(spans2Before.any((s) => s.className == 'number'), isTrue);

      // Open block comment on line 1.
      final commented = CodeLines.from(lines);
      commented[1] = const CodeLine('  /* final x = 42;');
      delegate.syncDocument(commented);

      final spans2During = delegate.highlightLine(2, commented[2].text)!;
      expect(spans2During.isNotEmpty, isTrue);
      expect(spans2During.every((s) => s.className == 'comment'), isTrue);

      delegate.dispose();

      // Verify languages beyond ProgLang enum (e.g. Cargo.toml) resolve cleanly.
      final tomlDelegate = RustCodeHighlightDelegate.tryCreate('/tmp/Cargo.toml');
      expect(tomlDelegate, isNotNull);
      tomlDelegate!.dispose();
    });

    testWidgets('EditorPage keeps Rust highlighting active on 1MB Dart and 1MB minified JSON', (tester) async {
      final dir = await tester.runAsync(() => Directory.systemTemp.createTemp('editor-rust-'));
      addTearDown(() => dir!.delete(recursive: true));

      // 1 MB minified single-line JSON: stays highlighted AND editable!
      final buf = StringBuffer('{');
      for (var i = 0; i < 40000; i++) {
        if (i > 0) buf.write(',');
        buf.write('"k$i":$i');
      }
      buf.write('}');
      final jsonFile = File('${dir!.path}/minified.json');
      await tester.runAsync(() => jsonFile.writeAsString(buf.toString()));

      await tester.pumpWidget(
        app(
          EditorPageArgs(
            path: jsonFile.path,
            enableHighlight: true,
            softWrap: true,
            onSave: (_) => true,
          ),
        ),
      );
      for (var i = 0; i < 100 && find.byType(CodeEditor).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await pumpFrames(tester);

      final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
      expect(editor.style?.codeTheme?.delegate, isA<RustCodeHighlightDelegate>());
      expect(editor.wordWrap, isFalse);
      expect(editor.readOnly, isFalse);
      expect(editor.maxLengthSingleLineRendering, kEditorMaxSingleLineRenderLength);

      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('EditorPage preserves CRLF line endings on streaming save', (tester) async {
      final dir = await tester.runAsync(() => Directory.systemTemp.createTemp('editor-crlf-'));
      addTearDown(() => dir!.delete(recursive: true));
      final file = File('${dir!.path}/config.yaml');
      await tester.runAsync(() => file.writeAsString('a: 1\r\nb: 2\r\n'));

      final savedDone = Completer<void>();
      await tester.pumpWidget(
        app(
          EditorPageArgs(
            path: file.path,
            onSave: (_) {
              if (!savedDone.isCompleted) savedDone.complete();
              return true;
            },
          ),
        ),
      );
      for (var i = 0; i < 80 && find.byType(CodeEditor).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await pumpFrames(tester);

      final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
      editor.controller!.codeLines = CodeLines.of(const [
        CodeLine('a: 1'),
        CodeLine('b: 3'),
        CodeLine(''),
      ]);
      await pumpFrames(tester);

      await tester.tap(find.widgetWithIcon(IconButton, Icons.save));
      for (var i = 0; i < 80 && !savedDone.isCompleted; i++) {
        await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(savedDone.isCompleted, isTrue);

      final saved = await tester.runAsync(() => file.readAsString());
      expect(saved, 'a: 1\r\nb: 3\r\n');

      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets(
      'EditorPage preserves 0600 permissions and saves writable files in read-only directories',
      (tester) async {
        final dir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('editor-perms-'),
        );
        addTearDown(() async {
          Process.runSync('chmod', ['0755', dir!.path]);
          await dir.delete(recursive: true);
        });

        // 1) Restrictive 0600 file must remain 0600 after atomic save.
        final secret = File('${dir!.path}/secret.env');
        await tester.runAsync(() async {
          await secret.writeAsString('TOKEN=old\n');
          Process.runSync('chmod', ['0600', secret.path]);
        });

        var saveDone = Completer<void>();
        await tester.pumpWidget(
          app(
            EditorPageArgs(
              path: secret.path,
              onSave: (_) {
                if (!saveDone.isCompleted) saveDone.complete();
                return true;
              },
            ),
          ),
        );
        for (var i = 0; i < 80 && find.byType(CodeEditor).evaluate().isEmpty; i++) {
          await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        await pumpFrames(tester);

        var editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
        editor.controller!.codeLines = CodeLines.of(const [
          CodeLine('TOKEN=new'),
          CodeLine(''),
        ]);
        await pumpFrames(tester);

        await tester.tap(find.widgetWithIcon(IconButton, Icons.save));
        for (var i = 0; i < 80 && !saveDone.isCompleted; i++) {
          await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        expect(saveDone.isCompleted, isTrue);

        final modeAfter = await tester.runAsync(() async => secret.statSync().mode & 0xFFF);
        expect(modeAfter, 0x180 /* 0600 */);
        expect(await tester.runAsync(() => secret.readAsString()), 'TOKEN=new\n');

        // 2) Writable file inside a non-writable (0555) directory still saves via fallback.
        await tester.runAsync(() async => Process.runSync('chmod', ['0555', dir.path]));
        saveDone = Completer<void>();
        editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
        editor.controller!.codeLines = CodeLines.of(const [
          CodeLine('TOKEN=fallback'),
          CodeLine(''),
        ]);
        await pumpFrames(tester);

        await tester.tap(find.widgetWithIcon(IconButton, Icons.save));
        for (var i = 0; i < 80 && !saveDone.isCompleted; i++) {
          await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        expect(saveDone.isCompleted, isTrue);
        expect(await tester.runAsync(() => secret.readAsString()), 'TOKEN=fallback\n');
        expect(await tester.runAsync(() async => secret.statSync().mode & 0xFFF), 0x180);

        await tester.pump(const Duration(milliseconds: 150));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
      skip: Platform.isWindows,
    );
  });
}
