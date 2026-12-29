import 'package:fl_lib/theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const oldDoc = '/var/mobile/Containers/Data/Application/OLD/Documents';
  const doc = '/var/mobile/Containers/Data/Application/NEW/Documents';
  const rel = 'themes/serverbox.piggy/background.png';

  String? rebase(String path, Set<String> files) =>
      StoredPaths.rebase(path, doc: doc, exists: files.contains);

  test('a path into an old container moves onto the current one', () {
    expect(rebase('$oldDoc/$rel', {'$doc/$rel'}), '$doc/$rel');
  });

  test('a path that still resolves is left alone', () {
    expect(rebase('$oldDoc/$rel', {'$oldDoc/$rel', '$doc/$rel'}), isNull);
    expect(rebase('$doc/$rel', {'$doc/$rel'}), isNull);
  });

  test('nothing moves when the file is not under the current one either', () {
    expect(rebase('$oldDoc/$rel', {}), isNull);
  });

  test('an empty path, or one outside any documents directory, is kept', () {
    expect(rebase('', {'$doc/'}), isNull);
    expect(rebase('/Users/me/font.ttf', {'$doc/font.ttf'}), isNull);
  });

  test('a path into Documents follows the data out of it', () {
    const support =
        '/var/mobile/Containers/Data/Application/NEW/Library/Application Support/ServerBox';
    String? moved(String path, Set<String> files) => StoredPaths.rebase(
      path,
      doc: support,
      formerly: 'Documents',
      files: doc,
      exists: files.contains,
    );

    expect(moved('$oldDoc/$rel', {'$support/$rel'}), '$support/$rel');
    // The user's files came up into Documents itself.
    expect(moved('$oldDoc/file/a.ttf', {'$doc/a.ttf'}), '$doc/a.ttf');
    expect(moved('$oldDoc/file/a.ttf', {}), isNull);
    // Kept in `file` for a name taken at the top: that one, not the other.
    expect(moved('$oldDoc/file/Inbox/a.ttf', {'$doc/file/Inbox/a.ttf'}),
        '$doc/file/Inbox/a.ttf');
    expect(
        moved('$oldDoc/file/Inbox/a.ttf',
            {'$doc/file/Inbox/a.ttf', '$doc/Inbox/a.ttf'}),
        '$doc/file/Inbox/a.ttf');
    expect(moved('$support/$rel', {'$support/$rel'}), isNull);
  });

  test('a path into Documents or old App Group follows files into File Provider Storage', () {
    const support =
        '/var/mobile/Containers/Data/Application/NEW/Library/Application Support/ServerBox';
    const oldProviderFiles =
        '/var/mobile/Containers/Shared/AppGroup/OLD-GRP/File Provider Storage/files';
    const providerFiles =
        '/var/mobile/Containers/Shared/AppGroup/NEW-GRP/File Provider Storage/files';

    String? moved(String path, Set<String> files) => StoredPaths.rebase(
      path,
      doc: support,
      formerly: 'Documents',
      files: providerFiles,
      exists: files.contains,
    );

    // User file that lived directly under Documents/ (post-#1858) moved to
    // File Provider Storage/files/.
    expect(
      moved('$oldDoc/fonts/mono.ttf', {'$providerFiles/fonts/mono.ttf'}),
      '$providerFiles/fonts/mono.ttf',
    );
    // App-owned file under Documents/ prefers doc over files.
    expect(
      moved('$oldDoc/img/bg.png', {
        '$support/img/bg.png',
        '$providerFiles/img/bg.png',
      }),
      '$support/img/bg.png',
    );
    // Legacy pre-#1858 path under Documents/file/ resolves into providerFiles.
    expect(
      moved('$oldDoc/file/mono.ttf', {'$providerFiles/mono.ttf'}),
      '$providerFiles/mono.ttf',
    );
    // Path already in File Provider Storage/files rebases across App Group UUIDs.
    expect(
      moved('$oldProviderFiles/fonts/mono.ttf', {'$providerFiles/fonts/mono.ttf'}),
      '$providerFiles/fonts/mono.ttf',
    );
    // Conflict file kept under `file/Inbox` before moving to providerFiles.
    expect(
      moved('$oldDoc/file/Inbox/a.ttf', {'$providerFiles/file/Inbox/a.ttf'}),
      '$providerFiles/file/Inbox/a.ttf',
    );
    // Trailing slashes on doc/files still rebase cleanly without `//`.
    expect(
      StoredPaths.rebase(
        '$oldProviderFiles/fonts/mono.ttf',
        doc: '$support/',
        formerly: 'Documents',
        files: '$providerFiles/',
        exists: {'$providerFiles/fonts/mono.ttf'}.contains,
      ),
      '$providerFiles/fonts/mono.ttf',
    );
    // Plain `/files/` outside `File Provider Storage` does not falsely match.
    expect(
      moved('/tmp/other/files/mono.ttf', {'$providerFiles/mono.ttf'}),
      isNull,
    );
    // Provider path containing a folder named after the app prefers provider
    // storage over `doc`.
    expect(
      moved('$oldProviderFiles/ServerBox/bg.png', {
        '$support/bg.png',
        '$providerFiles/ServerBox/bg.png',
      }),
      '$providerFiles/ServerBox/bg.png',
    );
    // Collision-renamed files and ancestor directories follow migration map.
    expect(
      StoredPaths.rebase(
        '$oldDoc/fonts/mono.ttf',
        doc: support,
        formerly: 'Documents',
        files: providerFiles,
        renames: const {'fonts/mono.ttf': 'fonts/mono 2.ttf'},
        exists: {
          '$providerFiles/fonts/mono.ttf',
          '$providerFiles/fonts/mono 2.ttf',
        }.contains,
      ),
      '$providerFiles/fonts/mono 2.ttf',
    );
    expect(
      StoredPaths.rebase(
        '$oldDoc/photos/bg.png',
        doc: support,
        formerly: 'Documents',
        files: providerFiles,
        renames: const {'photos': 'photos 2'},
        exists: {'$providerFiles/photos 2/bg.png'}.contains,
      ),
      '$providerFiles/photos 2/bg.png',
    );
    // POSIX filenames with literal backslashes are preserved intact.
    expect(
      StoredPaths.rebase(
        r'/OLD/Documents/a\b.png',
        doc: '/NEW/Documents',
        exists: {r'/NEW/Documents/a\b.png'}.contains,
      ),
      r'/NEW/Documents/a\b.png',
    );
  });
}
