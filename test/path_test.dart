import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';

/// `Paths.adoptLegacyDoc` moves an install's whole database, on two platforms
/// that already shipped the old location. Every branch here is one where
/// getting it wrong looks to the user like the app forgot them.
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fl_lib_paths_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  String at(String name) => '${root.path}/$name';

  Future<Directory> makeLegacy(String name, {String? content}) async {
    final dir = await Directory(at(name)).create(recursive: true);
    await File('${dir.path}/server_enc.hive').writeAsString(content ?? 'boxes');
    return dir;
  }

  test('a destination that is not there yet takes the whole directory', () async {
    await makeLegacy('config');
    final to = at('data/App');

    await Paths.adoptLegacyDoc(from: at('config'), to: to);

    expect(await File('$to/server_enc.hive').readAsString(), 'boxes');
    expect(await Directory(at('config')).exists(), false);
  });

  test('a destination with data in it is left alone', () async {
    await makeLegacy('config', content: 'old');
    final to = await Directory(at('data')).create(recursive: true);
    await File('${to.path}/server_enc.hive').writeAsString('current');

    await Paths.adoptLegacyDoc(from: at('config'), to: to.path);

    // Both survive: the newer one in place, the older one where it was, so a
    // wrong answer here is recoverable rather than a deletion.
    expect(await File('${to.path}/server_enc.hive').readAsString(), 'current');
    expect(await File(at('config/server_enc.hive')).readAsString(), 'old');
  });

  test('an empty destination is replaced, not refused', () async {
    await makeLegacy('config');
    final to = await Directory(at('data')).create(recursive: true);

    await Paths.adoptLegacyDoc(from: at('config'), to: to.path);

    expect(await File('${to.path}/server_enc.hive').readAsString(), 'boxes');
  });

  test('nothing to adopt leaves the destination as it found it', () async {
    final to = at('data');

    await Paths.adoptLegacyDoc(from: at('config'), to: to);

    // Not created here: `_getDoc` makes it right after, and a directory this
    // returned would say a move happened.
    expect(await Directory(to).exists(), false);
  });

  test('an empty destination survives having nothing to adopt', () async {
    final to = await Directory(at('data')).create(recursive: true);

    await Paths.adoptLegacyDoc(from: at('config'), to: to.path);

    expect(await Directory(to.path).exists(), true);
  });

  test('a destination on another filesystem is copied and swapped in', () async {
    final legacy = await makeLegacy('config');
    await Directory('${legacy.path}/file/srv-1').create(recursive: true);
    await File('${legacy.path}/file/srv-1/note.txt').writeAsString('kept');
    final to = at('data/App');

    await Paths.adoptLegacyDoc(
      from: legacy.path,
      to: to,
      move: (_, _) => throw const FileSystemException('EXDEV'),
    );

    expect(await File('$to/server_enc.hive').readAsString(), 'boxes');
    expect(await File('$to/file/srv-1/note.txt').readAsString(), 'kept');
    expect(await legacy.exists(), false);
    expect(await Directory('$to.incoming').exists(), false);
  });

  test('a copy that fails leaves the original and no half-written destination',
      () async {
    final legacy = await makeLegacy('config');
    final to = at('data/App');
    // A file where the staging directory has to go: the copy cannot start.
    await Directory(at('data')).create(recursive: true);
    await File('$to.incoming').writeAsString('in the way');

    await Paths.adoptLegacyDoc(
      from: legacy.path,
      to: to,
      move: (_, _) => throw const FileSystemException('EXDEV'),
    );

    expect(await File('${legacy.path}/server_enc.hive').readAsString(), 'boxes');
    expect(await Directory(to).exists(), false);
  });

  test('the same directory twice is not a move', () async {
    await makeLegacy('config');

    await Paths.adoptLegacyDoc(from: at('config'), to: at('config'));

    expect(await File(at('config/server_enc.hive')).readAsString(), 'boxes');
  });

  test('no legacy location on this platform is not a move', () async {
    await Paths.adoptLegacyDoc(from: null, to: at('data'));

    expect(await Directory(at('data')).exists(), false);
  });

  group('adoptIosDocuments', () {
    late String documents;
    late String doc;

    Future<void> write(String path, [String content = 'x']) async {
      await File(path).parent.create(recursive: true);
      await File(path).writeAsString(content);
    }

    Future<Set<String>> names(String dir) =>
        Directory(dir).list().map((e) => e.path.split('/').last).toSet();

    Future<void> adopt() =>
        Paths.adoptIosDocuments(documents: documents, doc: doc);

    /// What a released build left in Documents.
    Future<void> released() async {
      await write('$documents/store.db', 'db');
      await write('$documents/store.db-wal', 'wal');
      await write('$documents/img/ssh_bg_1.png');
      await write('$documents/logs/app.log');
      await write('$documents/file/srv-1/note.txt', 'note');
      await write('$documents/file/a.txt', 'a');
      await write('$documents/Inbox/shared.txt', 'shared');
    }

    setUp(() async {
      documents = at('Documents');
      doc = at('Library/Application Support/App');
      await Directory(documents).create(recursive: true);
    });

    test('the app\'s data leaves, the user\'s files come up', () async {
      await released();

      await adopt();

      expect(await File('$doc/store.db').readAsString(), 'db');
      expect(await File('$doc/store.db-wal').readAsString(), 'wal');
      expect(await File('$doc/img/ssh_bg_1.png').exists(), true);
      expect(await File('$doc/logs/app.log').exists(), true);
      expect(await File('$documents/a.txt').readAsString(), 'a');
      expect(await File('$documents/srv-1/note.txt').readAsString(), 'note');
      expect(await File('$documents/Inbox/shared.txt').readAsString(), 'shared');
      expect(await names(documents), {'a.txt', 'srv-1', 'Inbox'});
      expect(await Directory('$doc.incoming').exists(), false);
    });

    test('a finished move does not run again', () async {
      await released();
      await adopt();
      // The user's own, put there through the Files app.
      await write('$documents/logs/mine.txt');
      await write('$documents/file/mine.txt');

      await adopt();

      expect(await File('$documents/logs/mine.txt').exists(), true);
      expect(await File('$documents/file/mine.txt').exists(), true);
    });

    test('a launch that died moving the app\'s data finishes it', () async {
      await released();
      await Directory('$doc.incoming').create(recursive: true);
      await File('$documents/store.db').rename('$doc.incoming/store.db');

      await adopt();

      expect(await File('$doc/store.db').readAsString(), 'db');
      expect(await File('$doc/store.db-wal').readAsString(), 'wal');
      expect(await File('$documents/a.txt').exists(), true);
    });

    test('a launch that died moving the user\'s files takes none of them',
        () async {
      await released();
      await adopt();
      await write('$doc/.moved-from-documents', '');
      await Directory('$documents/.file-moving').create();
      await File('$documents/a.txt').rename('$documents/.file-moving/a.txt');

      await adopt();

      expect(await File('$documents/a.txt').readAsString(), 'a');
      expect(await File('$documents/srv-1/note.txt').readAsString(), 'note');
      expect(await Directory('$documents/.file-moving').exists(), false);
      expect(await File('$doc/srv-1/note.txt').exists(), false);
    });

    test('what is kept stays at its path in `file`', () async {
      await write('$documents/file/file/x.txt', 'x');
      await write('$documents/file/Inbox/mine.txt', 'mine');
      await write('$documents/file/b.txt', 'b');
      await write('$documents/Inbox/shared.txt');

      await adopt();

      expect(await File('$documents/b.txt').readAsString(), 'b');
      expect(await File('$documents/file/file/x.txt').readAsString(), 'x');
      expect(await File('$documents/file/Inbox/mine.txt').readAsString(), 'mine');
      expect(await names(documents), {'b.txt', 'file', 'Inbox'});
      expect(await Directory('$documents/.file-moving').exists(), false);
    });

    test('a user file whose name is taken stays in `file`', () async {
      await write('$documents/file/Inbox/mine.txt', 'mine');
      await write('$documents/file/b.txt', 'b');
      await write('$documents/Inbox/shared.txt');

      await adopt();

      expect(await File('$documents/b.txt').readAsString(), 'b');
      expect(await File('$documents/file/Inbox/mine.txt').readAsString(), 'mine');
    });

    test('a fresh install ends with the marker and an empty Documents', () async {
      await adopt();

      expect(await File('$doc/.moved-from-documents').readAsString(), 'done');
      expect(await Directory(documents).list().isEmpty, true);
    });

    test('a failure puts the data back and throws', () async {
      await released();
      // Something already in `doc`: the staging directory cannot take its
      // place.
      await write('$doc/other');

      await expectLater(adopt(), throwsStateError);

      expect(await File('$documents/store.db').readAsString(), 'db');
      expect(await File('$documents/img/ssh_bg_1.png').exists(), true);
      expect(await File('$documents/file/a.txt').exists(), true);
      expect(await Directory('$doc.incoming').exists(), false);
      expect(await File('$doc/.moved-from-documents').exists(), false);
    });
  });

  group('adoptIosDocumentsToFileProvider', () {
    late String documents;
    late String files;
    late String doc;

    Future<void> write(String path, [String content = 'x']) async {
      await File(path).parent.create(recursive: true);
      await File(path).writeAsString(content);
    }

    Future<Set<String>> names(String dir) =>
        Directory(dir).list().map((e) => e.path.split('/').last).toSet();

    Future<({bool movedAny, bool completed})> adopt({
      Future<void> Function(FileSystemEntity source, String dest)? move,
    }) =>
        Paths.adoptIosDocumentsToFileProvider(
          documents: documents,
          files: files,
          doc: doc,
          move: move,
        );

    setUp(() async {
      documents = at('Documents');
      files = at('Group/File Provider Storage/files');
      doc = at('Library/Application Support/App');
      await Directory(documents).create(recursive: true);
      await Directory(doc).create(recursive: true);
    });

    test('moves user files and preserves Inbox and .Trash', () async {
      await write('$documents/a.txt', 'a');
      await write('$documents/.env', 'SECRET=1');
      await write('$documents/srv-1/note.txt', 'note');
      await write('$documents/Inbox/incoming.sbxsrv', 'share');
      await write('$documents/.Trash/deleted.txt', 'trash');

      final res = await adopt();

      expect(res, (movedAny: true, completed: true));
      expect(await File('$files/a.txt').readAsString(), 'a');
      expect(await File('$files/.env').readAsString(), 'SECRET=1');
      expect(await File('$files/srv-1/note.txt').readAsString(), 'note');
      expect(await names(documents), {'Inbox', '.Trash'});
      expect(
        await File('$documents/Inbox/incoming.sbxsrv').readAsString(),
        'share',
      );
      expect(
        await File('$doc/.moved-files-to-provider').readAsString(),
        'done',
      );
    });

    test('is idempotent once completed', () async {
      await write('$documents/a.txt', 'a');
      expect(await adopt(), (movedAny: true, completed: true));

      // Simulate something placed in Documents after completion.
      await write('$documents/later.txt', 'later');
      expect(await adopt(), (movedAny: false, completed: true));
      expect(await File('$documents/later.txt').exists(), isTrue);
      expect(await File('$files/later.txt').exists(), isFalse);
    });

    test('falls back to copy-and-delete when rename fails across volumes',
        () async {
      await write('$documents/report.pdf', 'pdf');
      await write('$documents/sub/child.txt', 'child');

      final res = await adopt(
        move: (_, _) async => throw const FileSystemException('EXDEV'),
      );

      expect(res, (movedAny: true, completed: true));
      expect(await File('$files/report.pdf').readAsString(), 'pdf');
      expect(await File('$files/sub/child.txt').readAsString(), 'child');
      expect(await names(documents), isEmpty);
      expect(
        await Directory(at('Group/File Provider Storage/.migrating-files'))
            .exists(),
        isFalse,
      );
    });

    test('merges colliding directories and renames colliding files without loss',
        () async {
      await write('$files/existing.txt', 'new');
      await write('$files/.env', 'new-env');
      await write('$files/srv-1/keep.txt', 'keep');
      await write('$files/srv-1/dup.txt', 'dest-dup');
      await write('$files/type-clash', 'existing-file');

      await write('$documents/existing.txt', 'old');
      await write('$documents/.env', 'old-env');
      await write('$documents/srv-1/moved.txt', 'moved');
      await write('$documents/srv-1/dup.txt', 'src-dup');
      await write('$documents/type-clash/inside.txt', 'dir-data');

      final res = await adopt();

      expect(res, (movedAny: true, completed: true));
      expect(await File('$files/existing.txt').readAsString(), 'new');
      expect(await File('$files/existing 2.txt').readAsString(), 'old');
      expect(await File('$files/.env').readAsString(), 'new-env');
      expect(await File('$files/.env 2').readAsString(), 'old-env');
      expect(await File('$files/srv-1/keep.txt').readAsString(), 'keep');
      expect(await File('$files/srv-1/moved.txt').readAsString(), 'moved');
      expect(await File('$files/srv-1/dup.txt').readAsString(), 'dest-dup');
      expect(await File('$files/srv-1/dup 2.txt').readAsString(), 'src-dup');
      expect(await File('$files/type-clash').readAsString(), 'existing-file');
      expect(
        await File('$files/type-clash 2/inside.txt').readAsString(),
        'dir-data',
      );
      expect(await names(documents), isEmpty);
      expect(Paths.readIosFileProviderRenames(doc), {
        'existing.txt': 'existing 2.txt',
        '.env': '.env 2',
        'srv-1/dup.txt': 'srv-1/dup 2.txt',
        'type-clash': 'type-clash 2',
      });
    });

    test('reuses replacement directory on retry after partial copy failure',
        () async {
      await write('$files/photos', 'existing-file');
      await write('$documents/photos/a.jpg', 'a');
      await write('$documents/photos/b.jpg', 'b');

      var failB = true;
      final first = await adopt(
        move: (src, dest) async {
          if (src is Directory) {
            throw const FileSystemException('EXDEV');
          }
          if (failB && src.path.endsWith('b.jpg')) {
            failB = false;
            throw const FileSystemException('denied', '', OSError('EACCES', 13));
          }
          await src.rename(dest);
        },
      );

      expect(first, (movedAny: true, completed: false));
      expect(await File('$files/photos 2/a.jpg').readAsString(), 'a');
      expect(await File('$documents/photos/b.jpg').exists(), isTrue);

      final second = await adopt();
      expect(second, (movedAny: true, completed: true));
      expect(await File('$files/photos 2/a.jpg').readAsString(), 'a');
      expect(await File('$files/photos 2/b.jpg').readAsString(), 'b');
      expect(await Directory('$files/photos 3').exists(), isFalse);
      expect(await names(documents), isEmpty);
    });

    test('cleans up stale staging and defers marker if .file-moving remains',
        () async {
      final stale = Directory(at('Group/File Provider Storage/.migrating-files'));
      await write('${stale.path}/partial.txt', 'partial');
      await write('$documents/.file-moving/pending.txt', 'pending');
      await write('$documents/ready.txt', 'ready');

      final res = await adopt();

      expect(res, (movedAny: true, completed: false));
      expect(await stale.exists(), isFalse);
      expect(await File('$files/ready.txt').readAsString(), 'ready');
      expect(await File('$files/.file-moving/pending.txt').exists(), isFalse);
      expect(await File('$documents/.file-moving/pending.txt').exists(), isTrue);
      // Marker not finalized while `.file-moving` is still unrecovered.
      expect(await File('$doc/.moved-files-to-provider').exists(), isFalse);
    });

    test('chains cleanly after adoptIosDocuments from legacy layout', () async {
      await write('$documents/store.db', 'db');
      await write('$documents/file/note.txt', 'note');
      await write('$documents/Inbox/share.sbxsrv', 'share');

      await Paths.adoptIosDocuments(documents: documents, doc: doc);
      expect(await adopt(), (movedAny: true, completed: true));

      expect(await File('$doc/store.db').readAsString(), 'db');
      expect(await File('$files/note.txt').readAsString(), 'note');
      expect(await names(documents), {'Inbox'});
      expect(
        await File('$doc/.moved-files-to-provider').readAsString(),
        'done',
      );
    });

    test('defers legacy `file/` when adoptIosDocuments Phase 2 is incomplete',
        () async {
      // `.moved-from-documents` exists with empty content => Phase 2 not done.
      await write('$doc/.moved-from-documents', '');
      await write('$documents/file/legacy.txt', 'legacy');
      await write('$documents/top.txt', 'top');

      final first = await adopt();

      expect(first, (movedAny: true, completed: false));
      expect(await File('$files/top.txt').readAsString(), 'top');
      expect(await File('$documents/file/legacy.txt').exists(), isTrue);
      expect(await File('$files/file/legacy.txt').exists(), isFalse);
      expect(await File('$doc/.moved-files-to-provider').exists(), isFalse);

      // Once Phase 2 completes, the next launch moves the promoted file and writes done.
      await Paths.adoptIosDocuments(documents: documents, doc: doc);
      expect(await adopt(), (movedAny: true, completed: true));
      expect(await File('$files/legacy.txt').readAsString(), 'legacy');
      expect(
        await File('$doc/.moved-files-to-provider').readAsString(),
        'done',
      );
    });

    test('preserves symlinks (including broken) in rename and copy fallback',
        () async {
      if (Platform.isWindows) return;
      await write('$documents/target.txt', 'hello');
      await Link('$documents/good-link').create('target.txt');
      await Link('$documents/broken-link').create('/nonexistent/nowhere');

      final res = await adopt(
        move: (_, _) async => throw const FileSystemException('EXDEV'),
      );

      expect(res, (movedAny: true, completed: true));
      expect(await Link('$files/good-link').target(), 'target.txt');
      expect(await Link('$files/broken-link').target(), '/nonexistent/nowhere');
      expect(await names(documents), isEmpty);
    });

    test('isolates partial failures and finishes on retry', () async {
      await write('$documents/a.txt', 'a');
      await write('$documents/b.txt', 'b');
      var failOnce = true;

      final first = await adopt(
        move: (src, dest) async {
          if (failOnce && src.path.endsWith('b.txt')) {
            failOnce = false;
            throw const FileSystemException('denied', '', OSError('EACCES', 13));
          }
          await src.rename(dest);
        },
      );

      expect(first, (movedAny: true, completed: false));
      expect(await File('$files/a.txt').readAsString(), 'a');
      expect(await File('$documents/b.txt').exists(), isTrue);
      expect(await File('$files/b.txt').exists(), isFalse);
      expect(await File('$doc/.moved-files-to-provider').exists(), isFalse);

      final second = await adopt();
      expect(second, (movedAny: true, completed: true));
      expect(await File('$files/b.txt').readAsString(), 'b');
      expect(await names(documents), isEmpty);
      expect(
        await File('$doc/.moved-files-to-provider').readAsString(),
        'done',
      );
    });

    test('skips migration when documents and files resolve to same or nested path',
        () async {
      await write('$documents/keep.txt', 'keep');

      // Same directory with trailing slash.
      final sameMoved = await Paths.adoptIosDocumentsToFileProvider(
        documents: '$documents/',
        files: documents,
        doc: doc,
      );
      expect(sameMoved, (movedAny: false, completed: false));
      expect(await File('$documents/keep.txt').readAsString(), 'keep');
      expect(await File('$documents/keep 2.txt').exists(), isFalse);

      // Nested destination inside documents.
      final nestedMoved = await Paths.adoptIosDocumentsToFileProvider(
        documents: documents,
        files: '$documents/nested-files',
        doc: doc,
      );
      expect(nestedMoved, (movedAny: false, completed: false));
      expect(await File('$documents/keep.txt').readAsString(), 'keep');
    });

    test('cleans stale non-directory staging file before migrating', () async {
      await write(at('Group/File Provider Storage/.migrating-files'), 'junk');
      await write('$documents/ok.txt', 'ok');

      expect(await adopt(), (movedAny: true, completed: true));
      expect(await File('$files/ok.txt').readAsString(), 'ok');
      expect(
        await FileSystemEntity.type(
          at('Group/File Provider Storage/.migrating-files'),
          followLinks: false,
        ),
        FileSystemEntityType.notFound,
      );
    });

    test('persists collision rename mapping before moving or removing source',
        () async {
      await write('$files/mono.ttf', 'existing');
      await write('$documents/mono.ttf', 'user-font');

      Map<String, String>? persistedDuringMove;
      final res = await adopt(
        move: (src, dest) async {
          persistedDuringMove = Paths.readIosFileProviderRenames(doc);
          await src.rename(dest);
        },
      );

      expect(res, (movedAny: true, completed: true));
      expect(persistedDuringMove, {'mono.ttf': 'mono 2.ttf'});
      expect(await File('$files/mono 2.ttf').readAsString(), 'user-font');
    });

    test('rolls back pending rename mapping when a colliding move fails',
        () async {
      await write('$files/mono.ttf', 'existing');
      await write('$documents/mono.ttf', 'user-font');

      final res = await adopt(
        move: (_, _) async => throw const FileSystemException(
          'denied',
          '',
          OSError('EACCES', 13),
        ),
      );

      expect(res, (movedAny: false, completed: false));
      expect(Paths.readIosFileProviderRenames(doc), isEmpty);
      expect(await File('$documents/mono.ttf').exists(), isTrue);
    });

    test('clears stale rename mapping when retry lands on original name',
        () async {
      // Simulate crash after persisting `mono.ttf -> mono 2.ttf` and creating
      // an empty claimed placeholder, before the original was removed, followed
      // by `files/mono.ttf` being cleared prior to retry.
      await write('$doc/.moved-files-to-provider.map', '{"mono.ttf":"mono 2.ttf"}');
      await write('$doc/.moved-files-to-provider.map.tmp', 'partial');
      await write('$files/mono 2.ttf', '');
      await write('$documents/mono.ttf', 'user-font');

      final res = await adopt();

      expect(res, (movedAny: true, completed: true));
      expect(await File('$files/mono.ttf').readAsString(), 'user-font');
      expect(Paths.readIosFileProviderRenames(doc), isEmpty);
      expect(
        await File('$doc/.moved-files-to-provider.map.tmp').exists(),
        isFalse,
      );
    });

    test('persists rename mapping during EXDEV copy fallback for colliding file',
        () async {
      await write('$files/mono.ttf', 'existing');
      await write('$documents/mono.ttf', 'user-font');

      final res = await adopt(
        move: (_, _) async => throw const FileSystemException('EXDEV'),
      );

      expect(res, (movedAny: true, completed: true));
      expect(Paths.readIosFileProviderRenames(doc), {'mono.ttf': 'mono 2.ttf'});
      expect(await File('$files/mono 2.ttf').readAsString(), 'user-font');
      expect(await File('$documents/mono.ttf').exists(), isFalse);
    });
  });
}
