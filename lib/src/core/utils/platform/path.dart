import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/src/core/ext/string.dart';
import 'package:fl_lib/src/core/utils/platform/base.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_foundation/path_provider_foundation.dart';

/// The working directories [Paths] can create under [Paths.doc].
///
/// An app names the ones it uses. The fields of the rest are never assigned,
/// so reading one throws instead of handing back an empty directory that
/// nothing in that app writes to.
enum PathDir { dl, audio, video, img, cache, font }

abstract final class Paths {
  static late final String doc;
  static late final String dl;
  static late final String file;
  static late final String audio;
  static late final String video;
  static late final String img;
  static late final String cache;
  static late final String bakName;
  static late final String bak;
  static late final String font;

  static const _allDirs = {
    PathDir.dl,
    PathDir.audio,
    PathDir.video,
    PathDir.img,
    PathDir.cache,
    PathDir.font,
  };

  /// Await [Paths.init] before using any of the paths
  ///
  /// - [dirs] are the working directories this app uses; see [PathDir].
  /// - [fileInUserDocuments] keeps user-visible files in the platform's
  ///   documents directory. Disable it when the app provides its own browser
  ///   and needs a permission-free default location.
  /// - [iosFilesApp] moves [doc] out of iOS Documents into Application Support
  ///   so none of the app's own data is user-visible; [fileInUserDocuments] has
  ///   no say there. See [adoptIosDocuments].
  /// - [iosFileProviderAppGroup] (used with [iosFilesApp]) places [file] in
  ///   `<App Group>/File Provider Storage/files` and migrates existing user
  ///   files from iOS Documents there (preserving `Documents/Inbox` and
  ///   `.Trash`), instead of relying on `UIFileSharingEnabled`.
  static Future<void> init(
    String appName, {
    String? bakName,
    Set<PathDir> dirs = _allDirs,
    bool fileInUserDocuments = true,
    bool iosFilesApp = false,
    String? iosFileProviderAppGroup,
  }) async {
    if (iosFilesApp && isIOS) {
      final (docs, sup) = await (
        getApplicationDocumentsDirectory(),
        getApplicationSupportDirectory(),
      ).wait;
      final documents = _stripTrailingSlash(docs.path);
      final support = _stripTrailingSlash(sup.path).joinPath(appName);
      // Throws rather than staying on Documents: the Files app lists it.
      await adoptIosDocuments(documents: documents, doc: support);
      var filesRoot = documents;
      if (iosFileProviderAppGroup != null) {
        var fellBackToDocuments = false;
        try {
          final rawShared = await PathProviderFoundation().getContainerPath(
            appGroupIdentifier: iosFileProviderAppGroup,
          );
          if (rawShared != null && rawShared.isNotEmpty) {
            final shared = _stripTrailingSlash(rawShared);
            final providerFiles = shared
                .joinPath('File Provider Storage')
                .joinPath('files');
            await Directory(providerFiles).create(recursive: true);
            final migration = await adoptIosDocumentsToFileProvider(
              documents: documents,
              files: providerFiles,
              doc: support,
            );
            _iosFileProviderMigrationIncomplete = !migration.completed;
            if (!migration.completed &&
                !migration.movedAny &&
                await Directory(providerFiles).list(followLinks: false).isEmpty) {
              Logger.root.warning(
                'File Provider migration could not move any entries; '
                'keeping Documents for Paths.file until next launch',
              );
              fellBackToDocuments = true;
            } else {
              filesRoot = providerFiles;
            }
          } else {
            Logger.root.warning(
              'App Group $iosFileProviderAppGroup unavailable; '
              'falling back to Documents for Paths.file',
            );
            fellBackToDocuments = true;
          }
        } catch (e, s) {
          Logger.root.warning(
            'Prepare File Provider storage for $iosFileProviderAppGroup; '
            'falling back to Documents for Paths.file',
            e,
            s,
          );
          fellBackToDocuments = true;
        }
        if (fellBackToDocuments) {
          await _invalidateProviderFilesMarker(support);
        }
      }
      _iosFilesApp = true;
      doc = support;
      file = filesRoot;
    } else {
      doc = await _getDoc(appName);
      file = fileInUserDocuments
          ? await userFilesPath(appName)
          : await _initDir('file');
    }
    for (final dir in dirs) {
      final path = await _dirPath(dir, appName);
      switch (dir) {
        case PathDir.dl:
          dl = path;
        case PathDir.audio:
          audio = path;
        case PathDir.video:
          video = path;
        case PathDir.img:
          img = path;
        case PathDir.cache:
          cache = path;
        case PathDir.font:
          font = path;
      }
    }
    final bakName_ = bakName ?? '${appName}_bak.json';
    Paths.bakName = bakName_;
    bak = doc.joinPath(bakName_);
  }

  static Future<String> _getDoc(String appName) async {
    assert(!isWeb);

    if (isAndroid) {
      final dir = await getExternalStorageDirectory();
      if (dir != null) return dir.path;
    }

    if (isLinux || isWindows) {
      final base = switch (Pfs.type) {
        // XDG's data home. `$XDG_CONFIG_HOME` is for configuration, and a
        // database, an image and a font are not that.
        Pfs.linux => _xdgDir('XDG_DATA_HOME', '.local/share'),
        // Local rather than roaming. `%APPDATA%` is copied to and from a
        // domain server at every logon: it is meant for small settings, and
        // the boxes here grow without bound, are written on every poll, and
        // conflict outright if the same account is signed in on two machines.
        // This app syncs what is worth syncing itself.
        Pfs.windows =>
          Platform.environment['LOCALAPPDATA'] ??
              Platform.environment['APPDATA'],
        _ => null,
      };
      final path = base?.joinPath(appName) ?? '.${appName}_data';

      // Where the released builds put it. `$XDG_CONFIG_HOME` is not consulted
      // for this one on purpose: those builds never read it either, so an
      // install that set it still has its data under `$HOME/.config`.
      //
      // TODO: remove once no install can still be writing the old location.
      await adoptLegacyDoc(
        from: switch (Pfs.type) {
          Pfs.linux => Pfs.homeDir?.joinPath('.config').joinPath(appName),
          Pfs.windows => Platform.environment['APPDATA']?.joinPath(appName),
          _ => null,
        },
        to: path,
      );

      final p = (await Directory(path).create(recursive: true)).path;

      // Move the db data created wrongly in the doc dir
      if (isLinux) {
        // $DOC/*.hive -> $XDG_DATA_HOME/$APP/*.hive
        final wrong = await getApplicationDocumentsDirectory();
        await for (final file in wrong.list()) {
          if (file is! File || !file.path.endsWith('.hive')) continue;
          file.rename(p.joinPath(file.path.split('/').last));
        }
      }
      return p;
    }

    // macOS without the sandbox: the documents directory is the user's own
    // `~/Documents`, which is no place for a database and the app's working
    // directories — and which macOS gates behind a permission prompt this app
    // would have no way to explain. [file] is the exception, and goes there on
    // purpose; see [_fileGoesToUserDocs].
    //
    // The sandboxed build keeps the documents directory, because there it
    // *is* the container: `~/Library/Containers/<id>/Data/Documents`, private
    // to the app and where every install to date has its data.
    if (isMacOS && !Pfs.isMacSandboxed) {
      final home = Pfs.homeDir;
      if (home != null) {
        final dir = Directory(
          home.joinPath('Library').joinPath('Application Support').joinPath(appName),
        );
        return (await dir.create(recursive: true)).path;
      }
    }

    // macOS (sandboxed) / iOS
    final dir = await getApplicationDocumentsDirectory();
    return dir.path;
  }

  /// One of XDG's base directories, or the default the spec gives for it.
  ///
  /// A relative path in one of these variables is invalid and has to be
  /// ignored, which is why this is not a `??` over the environment.
  static String? _xdgDir(String envName, String defaultSuffix) {
    final env = Platform.environment[envName];
    if (env != null && env.startsWith('/')) return env;
    return Pfs.homeDir?.joinPath(defaultSuffix);
  }

  /// Takes over a data directory a released build left somewhere else.
  ///
  /// A whole-directory rename where that is available: [from] and [to] are
  /// usually both under `$HOME` on Linux and both under `AppData` on Windows,
  /// so it is one operation on one filesystem. `$XDG_DATA_HOME` can point at
  /// another one, and the fallback there copies to `<to>.incoming` and swaps
  /// that in — either way [to] appears whole or not at all, and [from] is
  /// dropped only once it has.
  ///
  /// Does nothing once [to] holds anything, so it runs at most once per
  /// install and never overwrites data this build has since written.
  ///
  /// - [move] is how the rename is attempted, for a test that needs it to
  ///   fail the way a second filesystem does.
  @visibleForTesting
  static Future<void> adoptLegacyDoc({
    required String? from,
    required String to,
    Future<void> Function(Directory legacy, String to)? move,
  }) async {
    if (from == null || from == to) return;
    final staging = Directory('$to.incoming');
    try {
      final legacy = Directory(from);
      if (!await legacy.exists()) return;
      final dest = Directory(to);
      if (await dest.exists()) {
        if (!await dest.list().isEmpty) return;
        // Empty: `rename` takes an empty destination on POSIX and refuses one
        // on Windows, and this has to behave the same on both. Only once
        // there is something to put in its place.
        await dest.delete();
      }
      await dest.parent.create(recursive: true);
      // Left by an attempt that died halfway, and no part of it can be
      // trusted.
      if (await staging.exists()) await staging.delete(recursive: true);

      try {
        await (move ?? _renameDir)(legacy, to);
      } on FileSystemException catch (e) {
        Logger.root.info('Rename $from -> $to unavailable, copying: $e');
        await _copyDir(legacy, staging);
        await staging.rename(to);
        await legacy.delete(recursive: true);
      }
      Logger.root.info('Moved $from -> $to');
    } catch (e, s) {
      // The original is untouched until the whole of it is in place, so the
      // app starts on an empty directory rather than not at all, and the next
      // launch tries again. Loud, because the user is looking at an app that
      // appears to have forgotten them.
      Logger.root.warning('Move $from -> $to', e, s);
      try {
        if (await staging.exists()) await staging.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Where the database is. [doc] everywhere but Android, where [doc] is
  /// external storage and the database stays in the app's internal documents
  /// directory, where it always was.
  static Future<String> get storeDir async => isAndroid
      ? (await getApplicationDocumentsDirectory()).path
      : doc;

  static var _iosFilesApp = false;
  static var _iosFileProviderMigrationIncomplete = false;

  /// Whether [doc] is out of the iOS Documents directory: [init] was given
  /// `iosFilesApp` and the app's data has moved. Anything that kept its data
  /// in Documents directly follows [doc] instead.
  static bool get iosFilesApp => _iosFilesApp;

  /// Whether the last iOS `Documents/` -> `File Provider Storage/files/`
  /// migration left entries behind to retry on a later launch.
  static bool get iosFileProviderMigrationIncomplete =>
      _iosFileProviderMigrationIncomplete;

  /// Names in iOS Documents that the system owns: `Inbox` receives the files
  /// other apps hand over, `.Trash` is the Files app's Recently Deleted.
  static const _documentsSystem = {'Inbox', '.Trash'};
  static const _documentsMarker = '.moved-from-documents';
  static const _filesStaging = '.file-moving';
  static const _providerFilesMarker = '.moved-files-to-provider';
  static const _providerFilesRenames = '.moved-files-to-provider.map';
  static const _providerFilesStaging = '.migrating-files';

  /// Relative-path renames recorded when migrating iOS `Documents/` into
  /// `File Provider Storage/files/` (e.g. `fonts/mono.ttf` -> `fonts/mono 2.ttf`),
  /// used by `StoredPaths.repair` so colliding settings follow their moved file.
  static Map<String, String> readIosFileProviderRenames([String? docDir]) {
    final base = _stripTrailingSlash(docDir ?? doc);
    final file = File(base.joinPath(_providerFilesRenames));
    if (!file.existsSync()) return const {};
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return const {};
      return {
        for (final entry in decoded.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      };
    } catch (e, s) {
      Logger.root.warning('Read migration rename map ${file.path}', e, s);
      return const {};
    }
  }

  static Future<void> _invalidateProviderFilesMarker(String docDir) async {
    final marker = File(
      _stripTrailingSlash(docDir).joinPath(_providerFilesMarker),
    );
    await _deleteAnyEntity(marker.path);
  }

  /// Moves what a released build kept in iOS [documents] to [doc], then the
  /// user's files from `Documents/file` up into [documents]. Each entry is one
  /// rename within the app's container.
  ///
  /// The app's data goes into `<doc>.incoming`, marker included, and that
  /// becomes [doc] in one rename: [doc] is whole or absent. A failure there
  /// moves everything back and throws, so the next launch tries again, and a
  /// launch that died there finds the staging directory and carries on.
  ///
  /// The user's files go once the app's data is in [doc], and the marker says
  /// when they are done: from then on a `file` in [documents] is the user's
  /// own. One that fails is left for the next launch. One whose name is taken
  /// at the top, and one named `file`, stays where it was in `file`, so a path
  /// into `file/` names it still — see [StoredPaths.rebase].
  ///
  /// TODO: remove once no install can still have its data in Documents.
  @visibleForTesting
  static Future<void> adoptIosDocuments({
    required String documents,
    required String doc,
  }) async {
    final marker = File(doc.joinPath(_documentsMarker));
    if (!await marker.exists()) {
      final incoming = Directory('$doc.incoming');
      try {
        await incoming.create(recursive: true);
        await for (final entry in Directory(documents).list(followLinks: false)) {
          final name = entry.path.getFileName();
          if (name == null ||
              name == 'file' ||
              _documentsSystem.contains(name)) {
            continue;
          }
          await _renameUnlessTaken(entry, incoming.path.joinPath(name));
        }
        await File(
          incoming.path.joinPath(_documentsMarker),
        ).writeAsString('', flush: true);
        final dest = Directory(doc);
        if (await dest.exists()) {
          if (!await dest.list().isEmpty) throw StateError('$doc is not empty');
          await dest.delete();
        }
        await incoming.rename(doc);
      } catch (e, s) {
        Logger.root.warning('Move $documents -> $doc', e, s);
        await _moveBack(incoming, documents);
        rethrow;
      }
    }

    try {
      if (await marker.readAsString() == 'done') return;
      final files = Directory(documents.joinPath('file'));
      final staging = Directory(documents.joinPath(_filesStaging));
      if (await files.exists() && !await staging.exists()) {
        await files.rename(staging.path);
      }
      if (await staging.exists()) {
        await for (final entry in staging.list(followLinks: false)) {
          final name = entry.path.getFileName();
          // Up as `file`, it would take the name of what is kept.
          if (name == null || name == 'file') continue;
          await _renameUnlessTaken(entry, documents.joinPath(name));
        }
        if (await staging.list().isEmpty) {
          await staging.delete();
        } else {
          await staging.rename(await _freeName(documents, 'file'));
        }
      }
      await marker.writeAsString('done', flush: true);
      Logger.root.info('Moved $documents -> $doc');
    } catch (e, s) {
      Logger.root.warning('Move ${documents.joinPath('file')} -> $documents', e, s);
    }
  }

  /// Moves existing user files from iOS [documents] into the App Group's
  /// File Provider [files] directory (`File Provider Storage/files`).
  ///
  /// Preserves system-owned entries in [documents] (`Inbox`, `.Trash`).
  /// Idempotent via a marker in [doc]: once every user entry has moved, later
  /// launches return immediately. Never throws: any error is logged and leaves
  /// the completion marker unwritten so the next launch retries.
  ///
  /// Prefers same-volume atomic rename and falls back to staging-copy + rename
  /// + delete on cross-volume rename failures (`EXDEV`). Because
  /// `UIFileSharingEnabled` is removed once unified under the File Provider,
  /// colliding names are never left stranded in [documents]: directories merge
  /// recursively, and colliding files (or type mismatches) are placed under a
  /// free name in [files] without overwriting existing destination data.
  ///
  /// Returns `({bool movedAny, bool completed})` describing whether any entry
  /// moved in this invocation and whether all pending entries are now done.
  @visibleForTesting
  static Future<({bool movedAny, bool completed})>
  adoptIosDocumentsToFileProvider({
    required String documents,
    required String files,
    required String doc,
    Future<void> Function(FileSystemEntity source, String dest)? move,
  }) async {
    final normDocs = _stripTrailingSlash(documents);
    final normFiles = _stripTrailingSlash(files);
    final normDoc = _stripTrailingSlash(doc);

    final marker = File(normDoc.joinPath(_providerFilesMarker));
    try {
      if (await marker.exists() && await marker.readAsString() == 'done') {
        return (movedAny: false, completed: true);
      }
    } catch (e, s) {
      Logger.root.warning('Read migration marker ${marker.path}', e, s);
      return (movedAny: false, completed: false);
    }

    var movedAny = false;
    try {
      if (!await Directory(normDocs).exists()) {
        await _writeDoneMarker(normDoc, marker);
        return (movedAny: false, completed: true);
      }

      await Directory(normFiles).create(recursive: true);
      if (await _isSameOrNestedPath(normDocs, normFiles)) {
        Logger.root.warning(
          'Skip File Provider migration: $normDocs and $normFiles overlap',
        );
        return (movedAny: false, completed: false);
      }

      // If `adoptIosDocuments` Phase 2 has not finished yet (marker exists but
      // is not 'done'), defer `file` and `.file-moving` so legacy `Documents/file/`
      // is not moved prematurely into `files/file/`.
      var legacyFilePending = false;
      final docsMarker = File(normDoc.joinPath(_documentsMarker));
      if (await docsMarker.exists() &&
          await docsMarker.readAsString() != 'done') {
        legacyFilePending = true;
      }

      final stagingRoot = Directory(
        Directory(normFiles).parent.path.joinPath(_providerFilesStaging),
      );
      await _deleteAnyEntity(stagingRoot.path);

      final renamesFile = File(normDoc.joinPath(_providerFilesRenames));
      final renamesTmp = File('${renamesFile.path}.tmp');
      await _deleteAnyEntity(renamesTmp.path);
      final renames = Map<String, String>.of(readIosFileProviderRenames(normDoc));
      Future<void> flushRenames() async {
        await Directory(normDoc).create(recursive: true);
        await renamesTmp.writeAsString(jsonEncode(renames), flush: true);
        await renamesTmp.rename(renamesFile.path);
      }

      /// Persists [srcRel] -> [dstRel] atomically before moving/removing the
      /// source, returning a rollback callback to undo the change if the move
      /// fails before taking effect.
      ///
      /// Also clears any stale prior mapping when a retry lands back on the
      /// original name (`srcRel == dstRel`), and ensures rollback removes a
      /// pre-existing stale mapping matching `dstRel` on failure.
      Future<Future<void> Function()> prepareRename(
        String srcRel,
        String dstRel,
      ) async {
        final hadPrev = renames.containsKey(srcRel);
        final prev = renames[srcRel];
        if (srcRel == dstRel) {
          if (!hadPrev) return () async {};
          renames.remove(srcRel);
          try {
            await flushRenames();
          } catch (_) {
            renames[srcRel] = prev!;
            await _deleteAnyEntity(renamesTmp.path);
            rethrow;
          }
          return () async {
            renames[srcRel] = prev!;
            try {
              await flushRenames();
            } catch (e, s) {
              await _deleteAnyEntity(renamesTmp.path);
              Logger.root.warning(
                'Rollback migration rename map ${renamesFile.path}',
                e,
                s,
              );
            }
          };
        }

        final alreadyPersistedSame = hadPrev && prev == dstRel;
        if (!alreadyPersistedSame) {
          renames[srcRel] = dstRel;
          try {
            await flushRenames();
          } catch (_) {
            if (hadPrev) {
              renames[srcRel] = prev!;
            } else {
              renames.remove(srcRel);
            }
            await _deleteAnyEntity(renamesTmp.path);
            rethrow;
          }
        }
        return () async {
          if (hadPrev && !alreadyPersistedSame) {
            renames[srcRel] = prev!;
          } else {
            renames.remove(srcRel);
          }
          try {
            await flushRenames();
          } catch (e, s) {
            await _deleteAnyEntity(renamesTmp.path);
            Logger.root.warning(
              'Rollback migration rename map ${renamesFile.path}',
              e,
              s,
            );
          }
        };
      }

      String joinRel(String base, String name) =>
          base.isEmpty ? name : '$base/$name';

      var hadError = legacyFilePending;
      var stagingSeq = 0;

      late final Future<bool> Function(
        FileSystemEntity entry,
        String destDir,
        String srcRelParent,
        String dstRelParent,
      )
      moveEntryInto;

      Future<bool> mergeDirectoryInto(
        Directory srcDir,
        String destDir,
        String srcRel,
        String dstRel,
      ) async {
        var childError = false;
        var childMoved = false;
        await for (final child in srcDir.list(followLinks: false)) {
          try {
            if (await moveEntryInto(child, destDir, srcRel, dstRel)) {
              childMoved = true;
            }
          } catch (e, s) {
            childError = true;
            Logger.root.warning('Move ${child.path} -> $destDir', e, s);
          }
        }
        if (childError) {
          hadError = true;
        } else if (await srcDir.list(followLinks: false).isEmpty) {
          await srcDir.delete();
        } else {
          // Remaining entries (e.g. concurrent write) must not be abandoned.
          hadError = true;
        }
        return childMoved;
      }

      moveEntryInto =
          (
            FileSystemEntity entry,
            String destDir,
            String srcRelParent,
            String dstRelParent,
          ) async {
            final name = entry.path.getFileName();
            if (name == null) return false;
            final srcRel = joinRel(srcRelParent, name);
            final defaultDstRel = joinRel(dstRelParent, name);

            // Reuse any replacement directory chosen on an earlier interrupted
            // attempt so retries keep merging into the same folder.
            if (entry is Directory) {
              final mappedRel = renames[srcRel];
              if (mappedRel != null) {
                final mappedPath = normFiles.joinPath(mappedRel);
                final mappedType = await FileSystemEntity.type(
                  mappedPath,
                  followLinks: false,
                );
                if (mappedType == FileSystemEntityType.directory) {
                  return mergeDirectoryInto(entry, mappedPath, srcRel, mappedRel);
                }
              }
            }

            final dest = destDir.joinPath(name);
            final existing = await FileSystemEntity.type(
              dest,
              followLinks: false,
            );

            if (entry is Directory &&
                existing == FileSystemEntityType.directory) {
              await prepareRename(srcRel, defaultDstRel);
              return mergeDirectoryInto(entry, dest, srcRel, defaultDstRel);
            }

            final entryType = await FileSystemEntity.type(
              entry.path,
              followLinks: false,
            );

            // Links can be recreated atomically via `Link.create` (EEXIST on
            // collision) without risking overwriting a concurrent file.
            if (entryType == FileSystemEntityType.link) {
              final linkTarget = await Link(entry.path).target();
              if (move != null) {
                // Honour custom test mover first; fall back to atomic symlink
                // creation on EXDEV.
                final target = existing == FileSystemEntityType.notFound
                    ? dest
                    : await _freeNameForEntry(
                        destDir,
                        name,
                        preserveExtension: true,
                      );
                final targetName = target.getFileName() ?? name;
                final rollbackRename = await prepareRename(
                  srcRel,
                  joinRel(dstRelParent, targetName),
                );
                try {
                  await move(entry, target);
                  return true;
                } on FileSystemException catch (e) {
                  await rollbackRename();
                  if (!_shouldCopyFallback(e)) rethrow;
                } catch (_) {
                  await rollbackRename();
                  rethrow;
                }
              }
              final created = await _createLinkExclusively(
                destDir,
                name,
                linkTarget,
              );
              final createdName = created.getFileName() ?? name;
              Future<void> Function()? rollbackRename;
              try {
                rollbackRename = await prepareRename(
                  srcRel,
                  joinRel(dstRelParent, createdName),
                );
                await Link(entry.path).delete();
              } catch (_) {
                await _deleteAnyEntity(created);
                await rollbackRename?.call();
                rethrow;
              }
              return true;
            }

            if (entry is Directory) {
              final target = existing == FileSystemEntityType.notFound
                  ? dest
                  : await _freeNameForEntry(
                      destDir,
                      name,
                      preserveExtension: false,
                    );
              final targetName = target.getFileName() ?? name;
              final targetRel = joinRel(dstRelParent, targetName);
              final rollbackRename = await prepareRename(srcRel, targetRel);
              try {
                await (move ?? _renameEntity)(entry, target);
                return true;
              } on FileSystemException catch (e) {
                await rollbackRename();
                if (!_shouldCopyFallback(e)) rethrow;
                Logger.root.info(
                  'Rename ${entry.path} -> $target unavailable, copying: $e',
                );
              } catch (_) {
                await rollbackRename();
                rethrow;
              }
              final createdDir = await _createDirectoryExclusively(
                destDir,
                name,
              );
              final createdName = createdDir.getFileName() ?? name;
              final createdRel = joinRel(dstRelParent, createdName);
              // Persist directory mapping before moving children so retries
              // after a partial failure keep merging into the same directory.
              try {
                await prepareRename(srcRel, createdRel);
              } catch (_) {
                await _deleteAnyEntity(createdDir);
                rethrow;
              }
              final subMoved = await mergeDirectoryInto(
                entry,
                createdDir,
                srcRel,
                createdRel,
              );
              return subMoved || !await entry.exists();
            }

            if (entryType != FileSystemEntityType.file) {
              // Never call `File.copy` on a FIFO or Unix socket (blocks forever).
              throw FileSystemException(
                'Unsupported entry type for migration: $entryType',
                entry.path,
              );
            }

            // Claim a free destination path atomically (`O_CREAT | O_EXCL`)
            // before publishing so a concurrent creation in the File Provider
            // extension is never overwritten by `rename(2)`.
            final claimed = await _claimFileExclusively(destDir, name);
            final claimedName = claimed.getFileName() ?? name;
            final Future<void> Function() rollbackClaimedRename;
            try {
              rollbackClaimedRename = await prepareRename(
                srcRel,
                joinRel(dstRelParent, claimedName),
              );
            } catch (_) {
              await _deleteAnyEntity(claimed);
              rethrow;
            }
            var movedByRename = false;
            try {
              await (move ?? _renameEntity)(entry, claimed);
              movedByRename = true;
            } on FileSystemException catch (e) {
              await _deleteAnyEntity(claimed);
              await rollbackClaimedRename();
              if (!_shouldCopyFallback(e)) rethrow;
              Logger.root.info(
                'Rename ${entry.path} -> $claimed unavailable, copying: $e',
              );
            } catch (_) {
              await _deleteAnyEntity(claimed);
              await rollbackClaimedRename();
              rethrow;
            }
            if (movedByRename) {
              return true;
            }

            await stagingRoot.create(recursive: true);
            final staged = stagingRoot.path.joinPath('item_${stagingSeq++}');
            String? publishedTarget;
            Future<void> Function()? rollbackStagedRename;
            try {
              await File(entry.path).copy(staged);
              final finalTarget = await _claimFileExclusively(destDir, name);
              final finalName = finalTarget.getFileName() ?? name;
              try {
                rollbackStagedRename = await prepareRename(
                  srcRel,
                  joinRel(dstRelParent, finalName),
                );
                await File(staged).rename(finalTarget);
              } catch (_) {
                await _deleteAnyEntity(finalTarget);
                rethrow;
              }
              publishedTarget = finalTarget;
              await File(entry.path).delete();
              return true;
            } catch (_) {
              await _deleteAnyEntity(staged);
              // If deleting the source failed after publishing, roll back the copy
              // so retries do not create endless `name 2`, `name 3` duplicates.
              if (publishedTarget != null) {
                await _deleteAnyEntity(publishedTarget);
              }
              await rollbackStagedRename?.call();
              rethrow;
            }
          };

      try {
        await for (final entry in Directory(
          normDocs,
        ).list(followLinks: false)) {
          final name = entry.path.getFileName();
          if (name == null || _documentsSystem.contains(name)) continue;
          if (name == _filesStaging || (legacyFilePending && name == 'file')) {
            hadError = true;
            continue;
          }
          try {
            if (await moveEntryInto(entry, normFiles, '', '')) movedAny = true;
          } catch (e, s) {
            hadError = true;
            Logger.root.warning('Move ${entry.path} -> $normFiles', e, s);
          }
        }
      } finally {
        await _deleteAnyEntity(stagingRoot.path);
        await _deleteAnyEntity(renamesTmp.path);
      }

      if (!hadError) {
        await _writeDoneMarker(normDoc, marker);
        if (movedAny) {
          Logger.root.info('Moved user files $normDocs -> $normFiles');
        }
        return (movedAny: movedAny, completed: true);
      }
      return (movedAny: movedAny, completed: false);
    } catch (e, s) {
      Logger.root.warning(
        'Move user files $normDocs -> $normFiles',
        e,
        s,
      );
      return (movedAny: movedAny, completed: false);
    }
  }

  /// Atomically claims a free file path in [dir] via `O_CREAT | O_EXCL` so a
  /// concurrent writer in another process is never overwritten.
  static Future<String> _claimFileExclusively(String dir, String name) async {
    var candidate = await _freeNameForEntry(
      dir,
      name,
      preserveExtension: true,
    );
    for (var attempt = 0; attempt < 1000; attempt++) {
      try {
        await File(candidate).create(exclusive: true);
        return candidate;
      } on PathExistsException {
        candidate = await _freeNameForEntry(
          dir,
          name,
          preserveExtension: true,
        );
      }
    }
    throw FileSystemException('Could not claim unique file name', candidate);
  }

  /// Atomically creates a free symlink in [dir] via `symlink(2)` (`EEXIST` on
  /// collision), never replacing an existing entry.
  static Future<String> _createLinkExclusively(
    String dir,
    String name,
    String linkTarget,
  ) async {
    var candidate = await _freeNameForEntry(
      dir,
      name,
      preserveExtension: true,
    );
    for (var attempt = 0; attempt < 1000; attempt++) {
      try {
        await Link(candidate).create(linkTarget);
        return candidate;
      } on FileSystemException catch (e) {
        final code = e.osError?.errorCode;
        if (e is PathExistsException || code == 17 || code == 183) {
          candidate = await _freeNameForEntry(
            dir,
            name,
            preserveExtension: true,
          );
          continue;
        }
        rethrow;
      }
    }
    throw FileSystemException('Could not claim unique link name', candidate);
  }

  /// Creates a new directory at a free name in [dir] without replacing an
  /// existing file or directory.
  static Future<String> _createDirectoryExclusively(
    String dir,
    String name,
  ) async {
    for (var attempt = 0; attempt < 1000; attempt++) {
      final candidate = await _freeNameForEntry(
        dir,
        name,
        preserveExtension: false,
      );
      try {
        await Directory(candidate).create();
        return candidate;
      } on FileSystemException catch (e) {
        final code = e.osError?.errorCode;
        if (e is PathExistsException || code == 17 || code == 183) continue;
        rethrow;
      }
    }
    throw FileSystemException('Could not create unique directory', dir);
  }

  static Future<void> _writeDoneMarker(String doc, File marker) async {
    await Directory(doc).create(recursive: true);
    await marker.writeAsString('done', flush: true);
  }

  static String _stripTrailingSlash(String path) {
    var out = path;
    while (out.length > 1 && (out.endsWith('/') || out.endsWith(r'\'))) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  /// Whether [a] and [b] refer to the same directory (including symlink aliases
  /// such as `/var` vs `/private/var` and case-insensitive APFS) or one sits
  /// inside the other.
  static Future<bool> _isSameOrNestedPath(String a, String b) async {
    try {
      if (await FileSystemEntity.identical(a, b)) return true;
    } catch (_) {}
    Future<String> resolve(String p) async {
      try {
        return _stripTrailingSlash(await Directory(p).resolveSymbolicLinks());
      } catch (_) {
        return _stripTrailingSlash(p);
      }
    }

    final ra = await resolve(a);
    final rb = await resolve(b);
    if (ra == rb) return true;
    final sep = Pfs.seperator;
    return ra.startsWith('$rb$sep') || rb.startsWith('$ra$sep');
  }

  /// Only fall back to copy-and-delete when `rename` failed due to a
  /// cross-device / unsupported-rename error (or a synthetic test exception
  /// without an OS error code), never on permission errors like `EACCES`.
  static bool _shouldCopyFallback(FileSystemException e) {
    final code = e.osError?.errorCode;
    if (code == null) return true;
    if (Platform.isWindows) return code == 17; // ERROR_NOT_SAME_DEVICE
    // POSIX EXDEV (18), ENOTSUP (45 Darwin / 95 Linux).
    return code == 18 || code == 45 || code == 95;
  }

  static Future<void> _deleteAnyEntity(String path) async {
    try {
      switch (await FileSystemEntity.type(path, followLinks: false)) {
        case FileSystemEntityType.directory:
          await Directory(path).delete(recursive: true);
        case FileSystemEntityType.link:
          await Link(path).delete();
        case FileSystemEntityType.notFound:
          break;
        default:
          await File(path).delete();
      }
    } catch (e, s) {
      Logger.root.warning('Delete $path', e, s);
    }
  }

  /// [name] in [dir], or `base 2.ext` / `name 2` when taken.
  static Future<String> _freeNameForEntry(
    String dir,
    String name, {
    required bool preserveExtension,
  }) async {
    var candidate = dir.joinPath(name);
    if (await FileSystemEntity.type(candidate, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return candidate;
    }
    final dot = preserveExtension ? name.lastIndexOf('.') : -1;
    final hasExt = dot > 0 && dot < name.length - 1;
    final base = hasExt ? name.substring(0, dot) : name;
    final ext = hasExt ? name.substring(dot) : '';
    for (var n = 2; ; n++) {
      candidate = dir.joinPath('$base $n$ext');
      if (await FileSystemEntity.type(candidate, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
  }

  static Future<void> _renameEntity(FileSystemEntity entity, String to) =>
      entity.rename(to).then((_) {});

  /// [name] in [dir], or `name 2`, `name 3`… when that is taken.
  static Future<String> _freeName(String dir, String name) async {
    var candidate = dir.joinPath(name);
    for (var n = 2; await FileSystemEntity.type(candidate, followLinks: false) !=
        FileSystemEntityType.notFound; n++) {
      candidate = dir.joinPath('$name $n');
    }
    return candidate;
  }

  static Future<void> _moveBack(Directory incoming, String documents) async {
    try {
      if (!await incoming.exists()) return;
      await for (final entry in incoming.list(followLinks: false)) {
        final name = entry.path.getFileName();
        if (name == null || name == _documentsMarker) continue;
        // One that cannot go back stays the app's, and the rest still go.
        try {
          await _renameUnlessTaken(entry, documents.joinPath(name));
        } catch (e, s) {
          Logger.root.warning('Move ${entry.path} back', e, s);
        }
      }
      final marker = File(incoming.path.joinPath(_documentsMarker));
      if (await marker.exists()) await marker.delete();
      // Not recursive: what could not go back is still the app's data.
      if (await incoming.list().isEmpty) await incoming.delete();
    } catch (e, s) {
      Logger.root.warning('Move ${incoming.path} back', e, s);
    }
  }

  static Future<void> _renameUnlessTaken(FileSystemEntity entry, String dest) async {
    if (await FileSystemEntity.type(dest, followLinks: false) !=
        FileSystemEntityType.notFound) {
      Logger.root.warning('Keep ${entry.path}: $dest is taken');
      return;
    }
    await entry.rename(dest);
  }

  static Future<void> _renameDir(Directory legacy, String to) =>
      legacy.rename(to).then((_) {});

  static Future<void> _copyDir(Directory from, Directory to) async {
    await to.create(recursive: true);
    await for (final entity in from.list(followLinks: false)) {
      final name = entity.path.getFileName();
      if (name == null) continue;
      final dest = to.path.joinPath(name);
      switch (entity) {
        case final File file:
          await file.copy(dest);
        case final Directory dir:
          await _copyDir(dir, Directory(dest));
        case final Link link:
          await Link(dest).create(await link.target());
      }
    }
  }

  /// Whether [file] belongs in the user's own documents directory rather than
  /// under [doc].
  ///
  /// True on a desktop build that is not confined to a container: [doc] is
  /// `~/Library/Application Support`, `~/.config` or `%APPDATA%` there, which
  /// is the app's to keep and not somewhere the user is expected to open — and
  /// [file] is the one directory holding files that are theirs.
  ///
  /// False in the macOS sandbox and on mobile, where [doc] *is* the app's
  /// container and there is nothing to separate it from.
  static bool get _fileGoesToUserDocs =>
      isLinux || isWindows || (isMacOS && !Pfs.isMacSandboxed);

  /// The user's own files: what was downloaded, and what they put there.
  ///
  /// Resolves the user-visible file directory without creating it. macOS gates
  /// `~/Documents` behind a permission prompt, and resolving a possible legacy
  /// source must not raise that prompt during startup.
  static Future<String> userFilesPath(String appName) async {
    if (!_fileGoesToUserDocs) return _initDir('file');
    final docs = await getApplicationDocumentsDirectory();
    return docs.path.joinPath(appName);
  }

  /// Creates [file] if it isn't there yet, and answers with it.
  ///
  /// Idempotent. Call it before listing [file] or writing into it — see
  /// [_getFile] for why it is not done at [init].
  static Future<Directory> ensureFile() =>
      Directory(file).create(recursive: true);

  static final temp = Directory.systemTemp.path;

  /// Where one of the [dirs] goes: under [doc], unless the platform keeps that
  /// kind of thing in a tree of its own.
  static Future<String> _dirPath(PathDir dir, String appName) async {
    // XDG separates caches from data, so that dropping them does not mean
    // picking through the app's own directory. Everywhere else [doc] already
    // is that directory and there is nothing to separate out.
    //
    // TODO: the released Linux builds made `$doc/cache`, which the move in
    // [adoptLegacyDoc] carries along and nothing reads afterwards. Delete it
    // together with that move.
    if (dir == PathDir.cache && isLinux) {
      final base = _xdgDir('XDG_CACHE_HOME', '.cache');
      if (base != null) {
        final cacheDir = Directory(base.joinPath(appName));
        return (await cacheDir.create(recursive: true)).path;
      }
    }
    return _initDir(dir.name);
  }

  static Future<String> _initDir(String subPath) async {
    final dir = Directory(doc.joinPath(subPath));
    if (!await dir.exists()) {
      await dir.create();
    }
    return dir.path;
  }
}
