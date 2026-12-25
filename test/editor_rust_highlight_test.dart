import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';

import 'rust_lib.dart';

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
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  // Pure-Dart tests: run even in CI jobs that do not build `fl_lib_ffi`.
  test('highlightCodeToTextSpan returns null before FlRust is ready and rejects negative limit', () {
    const baseStyle = TextStyle(fontSize: 12);
    expect(
      highlightCodeToTextSpan(
        code: 'final x = 1;',
        language: 'dart',
        baseStyle: baseStyle,
        theme: const {},
      ),
      isNull,
    );
    expect(
      () => highlightCodeToTextSpan(
        code: 'final x = 1;',
        language: 'dart',
        baseStyle: baseStyle,
        theme: const {},
        maxLineUtf16Len: -1,
      ),
      throwsRangeError,
    );
  });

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

    test('a save changes only what was edited', () {
      final file = File('${dir.path}/file');
      const mark = [0xEF, 0xBB, 0xBF];
      void unchanged(List<int> bytes, {bool bom = false}) {
        file.writeAsBytesSync(bytes);
        final loaded = editorReadCodeLines(file.path)!;
        expect(loaded.bom, bom);
        editorWriteCodeLinesSync(
          file.path,
          loaded.codeLines,
          loaded.lineBreak,
          bom: loaded.bom,
        );
        expect(file.readAsBytesSync(), bytes);
      }

      unchanged([...mark, ...utf8.encode('Write-Host "é"\r\n')], bom: true);
      unchanged([...mark, ...utf8.encode('x' * 70000)], bom: true);
      unchanged(mark, bom: true);
      unchanged(utf8.encode('a\nb'));
      unchanged(utf8.encode('a\rb\rc'));
      unchanged(const []);

      // Short reads of 1 or 2 bytes must still detect a 3-byte UTF-8 BOM.
      final bomBytes = [...mark, ...utf8.encode('hello\n')];
      file.writeAsBytesSync(bomBytes);
      for (final chunk in [1, 2]) {
        final loaded = editorReadCodeLines(file.path, chunkSize: chunk)!;
        expect(loaded.bom, isTrue, reason: 'chunkSize=$chunk');
        expect(loaded.codeLines.asString(loaded.lineBreak), 'hello\n');
      }
      file.writeAsBytesSync(utf8.encode('hi'));
      expect(editorReadCodeLines(file.path, chunkSize: 1)!.bom, isFalse);
    });

    test('a file of mixed line endings has the one of most lines', () {
      TextLineBreak of(String text) {
        final file = File('${dir.path}/mixed')..writeAsStringSync(text);
        return editorReadCodeLines(file.path)!.lineBreak;
      }

      expect(of('#!/bin/sh\r\na\nb\n'), TextLineBreak.lf);
      expect(of('a\nb\r\nc\r\n'), TextLineBreak.crlf);
      expect(of('progress\rdone\na\nb\n'), TextLineBreak.lf);
      expect(of('a\r\nb\n'), TextLineBreak.lf);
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

  group('editorWriteCodeLinesSync atomic save and chunked encoding', () {
    late Directory dir;

    setUp(() async => dir = await Directory.systemTemp.createTemp('editor-write-'));
    tearDown(() async {
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['-R', 'u+rwX', dir.path]);
      }
      await dir.delete(recursive: true);
    });

    test('falls back to in-place write when sibling temp creation fails', () {
      final file = File('${dir.path}/target.txt')..writeAsStringSync('old\n');
      var attemptedTemp = false;

      editorWriteCodeLinesSync(
        file.path,
        CodeLines.of(const [CodeLine('updated'), CodeLine('')]),
        TextLineBreak.lf,
        createTempOverride: (tmpPath) {
          attemptedTemp = true;
          throw FileSystemException(
            'Permission denied',
            tmpPath,
            const OSError('EACCES', 13),
          );
        },
      );

      expect(attemptedTemp, isTrue);
      expect(file.readAsStringSync(), 'updated\n');
    });

    test('falls back on permission-denied rename without early temp deletion and rethrows unrelated errors', () {
      final file = File('${dir.path}/rename_fallback.txt')
        ..writeAsStringSync('before\n');
      String? capturedTmp;

      editorWriteCodeLinesSync(
        file.path,
        CodeLines.of(const [CodeLine('after'), CodeLine('')]),
        TextLineBreak.lf,
        renameOverride: (from, to) {
          capturedTmp = from;
          expect(File(from).existsSync(), isTrue);
          throw FileSystemException(
            'Permission denied',
            to,
            OSError('EACCES', Platform.isWindows ? 5 : 13),
          );
        },
      );

      expect(capturedTmp, isNotNull);
      expect(File(capturedTmp!).existsSync(), isFalse);
      expect(file.readAsStringSync(), 'after\n');

      // Unrelated rename failure (e.g. EXDEV/ENOSPC) must propagate and clean up temp.
      String? failedTmp;
      expect(
        () => editorWriteCodeLinesSync(
          file.path,
          CodeLines.of(const [CodeLine('never'), CodeLine('')]),
          TextLineBreak.lf,
          renameOverride: (from, to) {
            failedTmp = from;
            throw const FileSystemException(
              'No space left on device',
              '',
              OSError('ENOSPC', 28),
            );
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(failedTmp, isNotNull);
      expect(File(failedTmp!).existsSync(), isFalse);
      expect(file.readAsStringSync(), 'after\n');
    });

    test('flushes >64 KiB single lines with surrogate pairs across slice boundaries losslessly', () {
      final file = File('${dir.path}/surrogates.txt');
      // Place a surrogate-pair emoji right across the 16,384 UTF-16 boundary.
      final bigLine = '${'a' * 16383}🚀${'b' * 65536}🎉';
      editorWriteCodeLinesSync(
        file.path,
        CodeLines.of([CodeLine(bigLine), const CodeLine('tail')]),
        TextLineBreak.crlf,
      );

      expect(file.readAsStringSync(), '$bigLine\r\ntail');
    });

    test(
      'preserves inode for hard-linked files and refuses unwritable targets',
      () {
        // Hard-linked file: saving via path A must remain visible via path B.
        final linkA = File('${dir.path}/link_a.txt')..writeAsStringSync('v1\n');
        final linkB = File('${dir.path}/link_b.txt');
        final ln = Process.runSync('ln', [linkA.path, linkB.path]);
        expect(ln.exitCode, 0);

        editorWriteCodeLinesSync(
          linkA.path,
          CodeLines.of(const [CodeLine('v2'), CodeLine('')]),
          TextLineBreak.lf,
        );
        expect(linkA.readAsStringSync(), 'v2\n');
        expect(linkB.readAsStringSync(), 'v2\n');

        // Unwritable target (0444): refuse replacement when non-root.
        final ro = File('${dir.path}/readonly.txt')..writeAsStringSync('keep\n');
        Process.runSync('chmod', ['0444', ro.path]);
        var canStillOpenAppend = false;
        try {
          final raf = ro.openSync(mode: FileMode.append);
          raf.closeSync();
          canStillOpenAppend = true;
        } on FileSystemException {
          canStillOpenAppend = false;
        }
        if (!canStillOpenAppend) {
          expect(
            () => editorWriteCodeLinesSync(
              ro.path,
              CodeLines.of(const [CodeLine('overwrite'), CodeLine('')]),
              TextLineBreak.lf,
            ),
            throwsA(isA<FileSystemException>()),
          );
          expect(ro.readAsStringSync(), 'keep\n');
        }
      },
      skip: Platform.isWindows,
    );

    test(
      'falls back to in-place write when file has extended ACLs or owner cannot be preserved',
      () {
        // 1) File with an extended ACL: must write in place without creating a
        // replacement temp file so named-user ACL entries remain attached.
        final aclFile = File('${dir.path}/with_acl.txt')
          ..writeAsStringSync('acl-v1\n');
        var createdTempForAcl = false;
        editorWriteCodeLinesSync(
          aclFile.path,
          CodeLines.of(const [CodeLine('acl-v2'), CodeLine('')]),
          TextLineBreak.lf,
          hasAclOverride: (_) => true,
          createTempOverride: (_) => createdTempForAcl = true,
        );
        expect(createdTempForAcl, isFalse);
        expect(aclFile.readAsStringSync(), 'acl-v2\n');

        // 2) File owned by another user whose ownership cannot be preserved via
        // chown: must fall back to in-place write without renaming the temp file.
        final foreignOwned = File('${dir.path}/other_owner.txt')
          ..writeAsStringSync('owner-v1\n');
        var chownAttempted = false;
        var renameAttempted = false;
        editorWriteCodeLinesSync(
          foreignOwned.path,
          CodeLines.of(const [CodeLine('owner-v2'), CodeLine('')]),
          TextLineBreak.lf,
          hasAclOverride: (_) => false,
          statMetaOverride: (p) => p == foreignOwned.path
              ? (nlink: 1, uid: 12345, gid: 100)
              : (nlink: 1, uid: 99999, gid: 100),
          chownOverride: (_, uid, gid) {
            chownAttempted = true;
            expect(uid, 12345);
            expect(gid, 100);
            return false;
          },
          renameOverride: (_, _) => renameAttempted = true,
        );
        expect(chownAttempted, isTrue);
        expect(renameAttempted, isFalse);
        expect(foreignOwned.readAsStringSync(), 'owner-v2\n');
      },
      skip: Platform.isWindows,
    );

    test('parseLsAclStatus distinguishes absent, present, unknown (?), and malformed output', () {
      expect(parseLsAclStatus('-rw-r--r-- 1 u g 10 Jan 1 f', isDarwin: false), isFalse);
      expect(parseLsAclStatus('-rw-r--r--. 1 u g 10 Jan 1 f', isDarwin: false), isFalse);
      expect(parseLsAclStatus('-rw-r--r--+ 1 u g 10 Jan 1 f', isDarwin: false), isTrue);
      expect(parseLsAclStatus('-rw-------? 1 u g 10 Jan 1 f', isDarwin: false), isNull);
      expect(parseLsAclStatus('garbage', isDarwin: false), isNull);
      expect(parseLsAclStatus('', isDarwin: false), isNull);

      expect(parseLsAclStatus('-rw-r--r--@ 1 u g 10 Jan 1 f', isDarwin: true), isFalse);
      expect(
        parseLsAclStatus(
          '-rw-r--r--+ 1 u g 10 Jan 1 f\n 0: user:alice allow read',
          isDarwin: true,
        ),
        isTrue,
      );
      expect(parseLsAclStatus('-rw-------? 1 u g 10 Jan 1 f', isDarwin: true), isNull);
    });

    test(
      'stages inside a private 0700 directory and preserves Linux user.* xattrs via in-place fallback',
      () {
        // 1) Atomic replacement writes into a private 0700 staging directory on
        // the same filesystem and cleans it up afterward.
        final normal = File('${dir.path}/staged_private.txt')
          ..writeAsStringSync('before\n');
        String? stageParent;
        int? stageDirMode;
        editorWriteCodeLinesSync(
          normal.path,
          CodeLines.of(const [CodeLine('after'), CodeLine('')]),
          TextLineBreak.lf,
          renameOverride: (from, to) {
            final stageDir = File(from).parent;
            stageParent = stageDir.path;
            stageDirMode = stageDir.statSync().mode & 0xFFF;
            File(from).renameSync(to);
          },
        );
        expect(stageParent, isNotNull);
        expect(stageParent, isNot(dir.path));
        expect(Directory(stageParent!).parent.path, dir.path);
        expect(stageDirMode, 0x1C0 /* 0700 */);
        expect(Directory(stageParent!).existsSync(), isFalse);
        expect(normal.readAsStringSync(), 'after\n');

        // 2) Linux user.* xattr presence triggers in-place write without staging.
        final xattrFile = File('${dir.path}/with_xattr.txt')
          ..writeAsStringSync('x1\n');
        var stagedForXattr = false;
        editorWriteCodeLinesSync(
          xattrFile.path,
          CodeLines.of(const [CodeLine('x2'), CodeLine('')]),
          TextLineBreak.lf,
          hasAclOverride: (_) => false,
          hasUserXattrOverride: (_) => true,
          createTempOverride: (_) => stagedForXattr = true,
        );
        expect(stagedForXattr, isFalse);
        expect(xattrFile.readAsStringSync(), 'x2\n');

        // 3) NUL-delimited listxattr buffer parsing.
        expect(
          containsLinuxUserXattr(
            Uint8List.fromList('security.selinux\x00user.tag\x00'.codeUnits),
          ),
          isTrue,
        );
        expect(
          containsLinuxUserXattr(
            Uint8List.fromList('security.selinux\x00system.posix_acl\x00'.codeUnits),
          ),
          isFalse,
        );
      },
      skip: Platform.isWindows,
    );
  });

  // Rust-dependent tests: setUpAll runs only for this group.
  group('RustCodeHighlightDelegate', () {
    setUpAll(loadFlRustForTest);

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

      // Plain text filenames resolve to null.
      expect(RustCodeHighlightDelegate.tryCreate('/tmp/notes.txt'), isNull);
    });

    testWidgets(
      'EditorPage keeps Rust highlighting active on >=1 MiB Dart and >=1 MiB minified JSON and reveals omitted long-line text',
      (tester) async {
        final dir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('editor-rust-'),
        );
        addTearDown(() => dir!.delete(recursive: true));

        // 1) >= 1 MiB multi-line Dart fixture.
        final dartBuf = StringBuffer();
        for (var i = 0; i < 24000; i++) {
          dartBuf.writeln("final int value$i = $i + 42; // item $i 'dart'");
        }
        final dartFile = File('${dir!.path}/large.dart');
        await tester.runAsync(() => dartFile.writeAsString(dartBuf.toString()));
        final dartBytes = await tester.runAsync(() => dartFile.length());
        expect(dartBytes, greaterThanOrEqualTo(1024 * 1024));

        await tester.pumpWidget(
          app(
            EditorPageArgs(
              path: dartFile.path,
              enableHighlight: true,
              onSave: (_) => true,
            ),
          ),
        );
        for (var i = 0; i < 120 && find.byType(CodeEditor).evaluate().isEmpty; i++) {
          await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        await pumpFrames(tester);

        var editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
        expect(editor.style?.codeTheme?.delegate, isA<RustCodeHighlightDelegate>());
        expect(editor.readOnly, isFalse);

        await tester.pump(const Duration(milliseconds: 150));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        // 2) >= 1 MiB minified single-line JSON fixture.
        final jsonBuf = StringBuffer('{');
        for (var i = 0; i < 80000; i++) {
          if (i > 0) jsonBuf.write(',');
          jsonBuf.write('"k$i":$i');
        }
        jsonBuf.write('}');
        final jsonFile = File('${dir.path}/minified.json');
        await tester.runAsync(() => jsonFile.writeAsString(jsonBuf.toString()));
        final jsonBytes = await tester.runAsync(() => jsonFile.length());
        expect(jsonBytes, greaterThanOrEqualTo(1024 * 1024));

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
        for (var i = 0; i < 120 && find.byType(CodeEditor).evaluate().isEmpty; i++) {
          await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        await pumpFrames(tester);

        editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
        expect(editor.style?.codeTheme?.delegate, isA<RustCodeHighlightDelegate>());
        expect(editor.wordWrap, isFalse);
        expect(editor.readOnly, isFalse);
        expect(editor.maxLengthSingleLineRendering, kEditorMaxSingleLineRenderLength);

        // Moving selection beyond the initial rendered prefix expands the window.
        editor.controller!.selection = const CodeLineSelection.collapsed(
          index: 0,
          offset: 10000,
        );
        await pumpFrames(tester);
        editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
        expect(editor.maxLengthSingleLineRendering, greaterThan(10000));

        // Explicit AppBar reveal button toggles full single-line rendering.
        final revealBtn = find.widgetWithIcon(IconButton, Icons.unfold_more);
        expect(revealBtn, findsOneWidget);
        await tester.tap(revealBtn);
        await pumpFrames(tester);
        editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
        expect(editor.maxLengthSingleLineRendering, isNull);

        await tester.pump(const Duration(milliseconds: 150));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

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

        // 2) Writable file inside a non-writable (0555) directory: verify
        // sibling creation is actually rejected before asserting fallback save.
        await tester.runAsync(() async => Process.runSync('chmod', ['0555', dir.path]));
        final siblingBlocked = await tester.runAsync(() async {
          final probe = File('${dir.path}/.probe_create');
          try {
            probe.createSync(exclusive: true);
            probe.deleteSync();
            return false;
          } on FileSystemException {
            return true;
          }
        });

        if (siblingBlocked == true) {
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
        }

        await tester.pump(const Duration(milliseconds: 150));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
      skip: Platform.isWindows,
    );

    test('highlightCodeToTextSpan styles known languages and preserves text verbatim', () {
      const baseStyle = TextStyle(fontSize: 12, color: Color(0xffcccccc));
      const theme = <String, TextStyle>{
        'keyword': TextStyle(color: Color(0xfff92672)),
        'string': TextStyle(color: Color(0xffe6db74)),
        'number': TextStyle(color: Color(0xffae81ff)),
        'comment': TextStyle(color: Color(0xff75715e)),
        'title': TextStyle(color: Color(0xffa6e22e)),
      };

      // CJK + emoji surrogate pair before tokens verifies UTF-16 offset alignment.
      const dartCode = 'final s = "中文🚀"; final n = 42;\n\n// comment\n';
      final dartSpan = highlightCodeToTextSpan(
        code: dartCode,
        language: 'dart',
        baseStyle: baseStyle,
        theme: theme,
      );
      expect(dartSpan, isNotNull);
      expect(dartSpan!.toPlainText(), dartCode);
      final dartChildren = dartSpan.children!.whereType<TextSpan>().toList();
      final numSpan = dartChildren.firstWhere((s) => s.text == '42');
      expect(numSpan.style?.color, theme['number']?.color);

      // Aliases (js, py, sh) and CRLF line endings.
      for (final (lang, sample) in const [
        ('js', 'function hi() {\r\n  return "ok";\r\n}'),
        ('py', 'def hi():\n    return 1'),
        ('sh', 'echo "hello"'),
      ]) {
        final span = highlightCodeToTextSpan(
          code: sample,
          language: lang,
          baseStyle: baseStyle,
          theme: theme,
        );
        expect(span, isNotNull, reason: lang);
        expect(span!.toPlainText(), sample, reason: lang);
        expect(
          span.children!.whereType<TextSpan>().any((s) => s.style != null),
          isTrue,
          reason: lang,
        );
      }

      // Bounding per-line tokenization keeps suffix unstyled and intact,
      // including when the limit falls mid-surrogate-pair.
      final longLine = 'final x = "${'a' * 100}"; final tail = 99;';
      final bounded = highlightCodeToTextSpan(
        code: longLine,
        language: 'dart',
        baseStyle: baseStyle,
        theme: theme,
        maxLineUtf16Len: 12,
      );
      expect(bounded, isNotNull);
      expect(bounded!.toPlainText(), longLine);
      final lastSpan = bounded.children!.last as TextSpan;
      expect(lastSpan.style, isNull);
      expect(lastSpan.text, contains('final tail = 99;'));

      const emojiLine = 'final s = "🚀";';
      final midSurrogate = highlightCodeToTextSpan(
        code: emojiLine,
        language: 'dart',
        baseStyle: baseStyle,
        theme: theme,
        maxLineUtf16Len: 12,
      );
      expect(midSurrogate, isNotNull);
      expect(midSurrogate!.toPlainText(), emojiLine);

      // maxLineUtf16Len=0 and empty theme return a flat plain TextSpan for
      // supported languages without wrapping in children.
      final zeroLimit = highlightCodeToTextSpan(
        code: 'final x = 1;',
        language: 'dart',
        baseStyle: baseStyle,
        theme: theme,
        maxLineUtf16Len: 0,
      );
      expect(zeroLimit, isNotNull);
      expect(zeroLimit!.children, isNull);
      expect(zeroLimit.text, 'final x = 1;');

      final emptyTheme = highlightCodeToTextSpan(
        code: 'final x = 1;',
        language: 'dart',
        baseStyle: baseStyle,
        theme: const {},
      );
      expect(emptyTheme, isNotNull);
      expect(emptyTheme!.children, isNull);
      expect(emptyTheme.text, 'final x = 1;');

      // Single styled token unwraps into a flat merged TextSpan.
      final singleToken = highlightCodeToTextSpan(
        code: '42',
        language: 'dart',
        baseStyle: baseStyle,
        theme: theme,
      );
      expect(singleToken, isNotNull);
      expect(singleToken!.children, isNull);
      expect(singleToken.text, '42');
      expect(singleToken.style?.color, theme['number']?.color);
      expect(singleToken.style?.fontSize, baseStyle.fontSize);

      // >512 lines multi-line block comment stays exact past checkpoint/cache bounds.
      final manyLines = '/*\n${List.filled(598, 'inside comment').join('\n')}\n*/\nfinal after = 1;';
      final bigSpan = highlightCodeToTextSpan(
        code: manyLines,
        language: 'dart',
        baseStyle: baseStyle,
        theme: theme,
      );
      expect(bigSpan, isNotNull);
      expect(bigSpan!.toPlainText(), manyLines);
      final bigChildren = bigSpan.children!.whereType<TextSpan>().toList();
      expect(
        bigChildren.lastWhere((s) => s.text == '1').style?.color,
        theme['number']?.color,
      );

      // Unknown, plaintext, whitespace, or empty inputs return null.
      for (final (lang, sample) in const [
        ('no-such-lang', 'hello'),
        ('plaintext', 'hello'),
        ('   ', 'hello'),
        ('dart', ''),
      ]) {
        expect(
          highlightCodeToTextSpan(
            code: sample,
            language: lang,
            baseStyle: baseStyle,
            theme: theme,
          ),
          isNull,
          reason: '$lang / $sample',
        );
      }
    });
  });
}
