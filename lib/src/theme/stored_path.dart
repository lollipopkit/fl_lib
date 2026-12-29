import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/src/theme/host.dart';

/// The absolute paths the settings keep to files under [Paths.doc], moved onto
/// where [Paths.doc] is now.
///
/// iOS gives an app a new data container when it is installed again or
/// updated, and carries the files across. A path written before that names the
/// old container, where nothing is: a theme's background, the user's own
/// background and the fonts would all be dropped without a word.
abstract final class StoredPaths {
  /// Once at launch, after the stores are open and before anything reads them.
  ///
  /// [alsoRepair] is the app's own paths under [Paths.doc] kept in the same
  /// store, such as a terminal font, repaired the same way.
  static void repair({Iterable<SqlitePropDefault<String>> alsoRepair = const []}) {
    final settings = ThemeHost.settings;
    final renames = Paths.iosFilesApp
        ? Paths.readIosFileProviderRenames()
        : const <String, String>{};
    for (final prop in [
      settings.appBackgroundPath,
      settings.appCustomBackgroundPath,
      settings.appImportedFontPath,
      ...alsoRepair,
    ]) {
      // TODO: remove `formerly`, `files`, and `renames` with `Paths.adoptIosDocuments`.
      final moved = rebase(
        prop.fetch(),
        doc: Paths.doc,
        formerly: Paths.iosFilesApp ? 'Documents' : null,
        files: Paths.iosFilesApp ? Paths.file : null,
        renames: renames,
      );
      if (moved == null) continue;
      // Not the user's edit: another device syncing this setting has paths of
      // its own either way.
      settings.set(prop.key, moved, updateLastUpdateTsOnSet: false);
    }
  }

  /// [path] under [doc], by what follows [doc]'s own name in it — or
  /// [formerly], the name of a directory [doc] used to be, whose `file/` came
  /// up into [files] but for what is kept in `files/file` — when [path] is
  /// gone and the file is there. Null when there is nothing to move.
  ///
  /// When [renames] records collision-renamed relative paths from migrating
  /// `Documents/` into `File Provider Storage/files/`, those actual
  /// destinations take precedence over the colliding original name.
  static String? rebase(
    String path, {
    required String doc,
    String? formerly,
    String? files,
    Map<String, String> renames = const {},
    bool Function(String path)? exists,
  }) {
    final isFile = exists ?? (p) => File(p).existsSync();
    if (path.isEmpty || isFile(path)) return null;
    final isWindowsInput = _isWindowsPath(path);
    final normDoc = _stripTrailingSlash(doc);
    final normFiles = files == null ? null : _stripTrailingSlash(files);
    // Only normalize `\` -> `/` for Windows paths; POSIX paths may contain
    // literal backslashes in filenames.
    final matchPath = isWindowsInput ? path.replaceAll(r'\', '/') : path;

    String? under(String dirName) {
      if (dirName.isEmpty) return null;
      final name = '/$dirName/';
      final at = matchPath.indexOf(name);
      return at < 0 ? null : matchPath.substring(at + name.length);
    }

    String join(String base, String rel) {
      final useBackslash = _isWindowsPath(base);
      final sep = useBackslash ? r'\' : '/';
      final normalizedRel = useBackslash ? rel.replaceAll('/', r'\') : rel;
      return '$base$sep$normalizedRel';
    }

    String? lastSegment(String p) {
      final normalized = _isWindowsPath(p) ? p.replaceAll(r'\', '/') : p;
      final idx = normalized.lastIndexOf('/');
      final seg = idx < 0 ? normalized : normalized.substring(idx + 1);
      return seg.isEmpty ? null : seg;
    }

    final candidates = <String>[];

    // Check the specific File Provider anchor first so a user folder matching
    // the app's name (e.g. `.../File Provider Storage/files/ServerBox/...`) is
    // not misrouted to `doc`.
    if (normFiles != null) {
      final filesAnchor = _filesAnchor(normFiles);
      final inFiles = filesAnchor == null ? null : under(filesAnchor);
      if (inFiles != null) candidates.add(join(normFiles, inFiles));
    }

    final docName = lastSegment(normDoc);
    final inDoc = docName == null ? null : under(docName);
    if (inDoc != null) candidates.add(join(normDoc, inDoc));

    final inFormer = formerly == null ? null : under(formerly);
    if (inFormer != null) {
      if (normFiles != null) {
        final renamedDirect = _resolveRenamed(inFormer, renames);
        if (renamedDirect != null) candidates.add(join(normFiles, renamedDirect));
      }
      if (normFiles != null && inFormer.startsWith('file/')) {
        final stripped = inFormer.substring(5);
        final renamedStripped = _resolveRenamed(stripped, renames);
        if (renamedStripped != null) {
          candidates.add(join(normFiles, renamedStripped));
        }
        // Kept first: only what stayed is still under `file`, and what came
        // up in its place at the top is another file.
        candidates.add(join(normFiles, inFormer));
        candidates.add(join(normFiles, stripped));
      }
      candidates.add(join(normDoc, inFormer));
      if (normFiles != null && !inFormer.startsWith('file/')) {
        // User files that lived directly in iOS Documents before moving to
        // `File Provider Storage/files`.
        candidates.add(join(normFiles, inFormer));
      }
    }
    for (final moved in candidates) {
      if (moved != path && isFile(moved)) return moved;
    }
    return null;
  }

  /// Resolves [rel] through [renames], supporting both exact file renames and
  /// renamed ancestor directories (e.g. `photos` -> `photos 2`).
  static String? _resolveRenamed(String rel, Map<String, String> renames) {
    if (renames.isEmpty) return null;
    final exact = renames[rel];
    if (exact != null) return exact;
    var prefix = rel;
    while (true) {
      final slash = prefix.lastIndexOf('/');
      if (slash <= 0) return null;
      prefix = prefix.substring(0, slash);
      final mapped = renames[prefix];
      if (mapped != null) {
        return '$mapped${rel.substring(prefix.length)}';
      }
    }
  }

  static bool _isWindowsPath(String p) {
    if (p.startsWith('/')) return false;
    return p.contains(r'\') || (p.length >= 2 && p[1] == ':');
  }

  static String _stripTrailingSlash(String path) {
    var out = path;
    while (out.length > 1 && (out.endsWith('/') || out.endsWith(r'\'))) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  /// Extracts a stable suffix for App Group File Provider paths (e.g.
  /// `File Provider Storage/files`) so stored paths survive container UUID
  /// changes without matching unrelated `/files/` segments.
  static String? _filesAnchor(String files) {
    final normalized = _isWindowsPath(files)
        ? files.replaceAll(r'\', '/')
        : files;
    final trimmed = _stripTrailingSlash(normalized);
    const providerPrefix = '/File Provider Storage/';
    final at = trimmed.indexOf(providerPrefix);
    if (at >= 0) {
      final anchor = trimmed.substring(at + 1);
      if (anchor.isNotEmpty) return anchor;
    }
    return null;
  }
}
