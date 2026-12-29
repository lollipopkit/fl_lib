import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fl_lib/src/core/ext/ctx/l10n.dart';
import 'package:fl_lib/src/core/ext/datetime.dart';
import 'package:fl_lib/src/core/ext/string.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart' show LaunchMode;

/// Platforms
enum Pfs {
  android,
  ios,
  linux,
  macos,
  windows,
  web,
  fuchsia,
  unknown;

  /// The current platform
  static final type = () {
    if (kIsWeb) {
      return web;
    }
    return switch (Platform.operatingSystem) {
      'android' => android,
      'ios' => ios,
      'linux' => linux,
      'macos' => macos,
      'windows' => windows,
      'fuchsia' => fuchsia,
      // If the platform is not recognized, return unknown
      _ => unknown,
    };
  }();

  @override
  String toString() => switch (this) {
    macos => 'macOS',
    ios => 'iOS',
    final val => val.name.capitalize,
  };

  static final String seperator = isWindows ? '\\' : '/';

  /// Whether macOS is confining this process to a container.
  ///
  /// The container id is in the environment of a sandboxed app and absent
  /// otherwise, which is the cheapest reliable answer — verified both ways.
  /// Asked of the running process rather than baked in at build time, so one
  /// binary is honest in either build.
  ///
  /// False everywhere else: no other platform this ships on has two builds of
  /// itself that differ in what the process may do.
  static final bool isMacSandboxed =
      isMacOS && Platform.environment.containsKey('APP_SANDBOX_CONTAINER_ID');

  /// Available only on desktop,
  /// return null on mobile
  static final String? homeDir = () {
    final envVars = Platform.environment;
    if (isMacOS || isLinux) {
      return envVars['HOME'];
    } else if (isWindows) {
      return envVars['UserProfile'];
    }
    return null;
  }();

  /// Share files.
  /// Open share sheet on mobile, reveal in file explorer on desktop.
  static Future<ShareResult?> sharePaths({required List<String> paths, String? title}) async {
    if (isDesktop) {
      /// Open the paths
      for (final path in paths) {
        final file = File(path);
        if (!await file.exists()) {
          Logger.root.warning('File not found: $path');
          continue;
        }
        await revealPath(path);
      }
      return null;
    }

    title ??= libL10n.share;
    final files = paths.map((path) => XFile(path)).toList();
    final params = ShareParams(title: title, files: files);
    return SharePlus.instance.share(params);
  }

  /// Share string data with a file name.
  static Future<ShareResult> shareStr(String data, {String? title}) async {
    title ??= libL10n.share;
    final params = ShareParams(text: data, title: title);
    return SharePlus.instance.share(params);
  }

  /// Share bytes data.
  static Future<ShareResult> shareBytes({
    required Uint8List bytes,
    String? title,
    String? fileName,
    String mime = 'application/octet-stream',
  }) async {
    title;
    final xfile = XFile.fromData(bytes, mimeType: mime, name: fileName ?? 'shared_file_${DateTimeX.timestamp}.bin');
    final params = ShareParams(files: [xfile], title: title ?? libL10n.share);
    return SharePlus.instance.share(params);
  }

  /// Pick a file and return the [PlatformFile] object.
  static Future<PlatformFile?> pickFile() {
    return FilePicker.pickFile(type: FileType.any);
  }

  /// Pick a file and return the file path.
  static Future<String?> pickFilePath() async {
    final picked = await pickFile();
    return picked?.path;
  }

  /// Pick a file and return its bytes.
  static Future<Uint8List?> pickFileBytes() async {
    final picked = await pickFile();
    if (picked == null) return null;

    switch (Pfs.type) {
      case Pfs.web:
        // Read on demand since file_picker 12; there is no eagerly filled
        // `bytes` to reach for any more.
        return await picked.readAsBytes();
      default:
        final path = picked.path;
        if (path == null) return null;
        return await File(path).readAsBytes();
    }
  }

  /// Pick a file and return the file String.
  static Future<String?> pickFileString() async {
    final bytes = await pickFileBytes();
    return bytes == null ? null : utf8.decode(bytes);
  }

  /// Copy the data to the clipboard.
  static void copy(dynamic data) => switch (data.runtimeType) {
    const (String) => Clipboard.setData(ClipboardData(text: data)),
    final val => throw UnimplementedError('Not supported type: $val(${val.runtimeType})'),
  };

  /// Paste the data from the clipboard.
  static Future<String?> paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  }

  static const _macosPackageExts = {
    'app',
    'workflow',
    'scptd',
    'action',
    'pkg',
    'mpkg',
    'prefpane',
    'qlgenerator',
    'mdimporter',
    'plugin',
    'kext',
    'xpc',
    'appex',
    'framework',
    'bundle',
    'rtfd',
    'playground',
    'xcodeproj',
    'xcworkspace',
  };

  static bool _isMacosPackagePath(String path) {
    var trimmed = path;
    while (trimmed.length > 1 && trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    final slash = trimmed.lastIndexOf('/');
    final base = slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
    final dot = base.lastIndexOf('.');
    if (dot <= 0 || dot == base.length - 1) return false;
    return _macosPackageExts.contains(base.substring(dot + 1).toLowerCase());
  }

  static String _posixParentDir(String path) {
    var trimmed = path;
    while (trimmed.length > 1 && trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    final idx = trimmed.lastIndexOf('/');
    if (idx <= 0) return '/';
    return trimmed.substring(0, idx);
  }

  static bool _isWindowsAbsolutePath(String winPath) {
    if (winPath.length >= 3 &&
        winPath[1] == ':' &&
        winPath[2] == r'\') {
      final code = winPath.codeUnitAt(0);
      return (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A);
    }
    if (winPath.startsWith(r'\\')) {
      final parts = winPath
          .substring(2)
          .split(r'\')
          .where((s) => s.isNotEmpty)
          .toList();
      return parts.length >= 2;
    }
    return false;
  }

  static String? _windowsParentDir(String winPath) {
    if (!_isWindowsAbsolutePath(winPath)) return null;
    if (winPath.startsWith(r'\\')) {
      final trimmed = winPath.replaceFirst(RegExp(r'\\+$'), '');
      final parts = trimmed.substring(2).split(r'\');
      if (parts.length <= 2) return trimmed;
      return r'\\' + parts.sublist(0, parts.length - 1).join(r'\');
    }
    var trimmed = winPath;
    while (trimmed.length > 3 && trimmed.endsWith(r'\')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    if (trimmed.length == 3 && trimmed[1] == ':' && trimmed[2] == r'\') {
      return trimmed;
    }
    final idx = trimmed.lastIndexOf(r'\');
    if (idx < 2) return null;
    if (idx == 2) return '${trimmed.substring(0, 2)}\\';
    return trimmed.substring(0, idx);
  }

  /// Builds the `shareddocuments://` URI for the iOS Files app, or `null` for
  /// empty / non-absolute paths.
  ///
  /// Normalizes `/var/...` to the canonical `/private/var/...` container path
  /// that the Files app matches, always targeting a directory URI with a
  /// trailing slash (for files, their parent directory).
  @visibleForTesting
  static Uri? iosRevealUri(String path, {required bool isDirectory}) {
    if (path.isEmpty || !path.startsWith('/')) return null;
    final normalized = path.startsWith('/var/') ? '/private$path' : path;
    final targetDir = isDirectory ? normalized : _posixParentDir(normalized);
    return Uri.directory(targetDir, windows: false)
        .replace(scheme: 'shareddocuments');
  }

  /// Builds `open` arguments for macOS: opens ordinary directories directly,
  /// while revealing files and macOS bundle/package directories (`.app`,
  /// `.workflow`, etc.) in Finder instead of launching them.
  @visibleForTesting
  static List<String> macosRevealArgs(String path, {required bool isDirectory}) {
    final openDir = isDirectory && !_isMacosPackagePath(path);
    return openDir ? ['--', path] : ['-R', '--', path];
  }

  /// Builds the Windows executable and arguments to open a directory or reveal
  /// a file, or `null` for empty / non-absolute paths.
  ///
  /// Passes `/select,` and the path as two separate arguments so Dart only
  /// quotes paths with spaces (never quoting `/select,`), and falls back to
  /// `rundll32.exe url.dll,FileProtocolHandler` when opening a directory whose
  /// path contains a comma (which `explorer.exe` splits as a delimiter).
  @visibleForTesting
  static ({String executable, List<String> args})? windowsRevealCommand(
    String path, {
    required bool isDirectory,
  }) {
    if (path.isEmpty) return null;
    final winPath = path.replaceAll('/', r'\');
    if (!_isWindowsAbsolutePath(winPath)) return null;

    ({String executable, List<String> args}) openDir(String dir) =>
        dir.contains(',')
        ? (
            executable: 'rundll32.exe',
            args: ['url.dll,FileProtocolHandler', dir],
          )
        : (executable: 'explorer', args: [dir]);

    if (isDirectory) return openDir(winPath);
    if (winPath.contains(',')) {
      final parent = _windowsParentDir(winPath);
      return parent == null ? null : openDir(parent);
    }
    return (executable: 'explorer', args: ['/select,', winPath]);
  }

  /// Builds `dbus-send` arguments for `org.freedesktop.FileManager1.ShowItems`
  /// on Linux, percent-encoding commas so `dbus-send` does not split the
  /// `array:string:` element.
  @visibleForTesting
  static List<String> linuxShowItemsArgs(String path) {
    final absPath = path.startsWith('/') ? path : '/$path';
    final fileUri = Uri.file(absPath, windows: false)
        .toString()
        .replaceAll(',', '%2C');
    return [
      '--session',
      '--print-reply',
      '--reply-timeout=2000',
      '--dest=org.freedesktop.FileManager1',
      '/org/freedesktop/FileManager1',
      'org.freedesktop.FileManager1.ShowItems',
      'array:string:$fileUri',
      'string:',
    ];
  }

  static Future<String> _resolveCanonicalPath(String path) async {
    try {
      final entityType = await FileSystemEntity.type(path);
      if (entityType == FileSystemEntityType.directory) {
        return await Directory(path).resolveSymbolicLinks();
      }
      if (entityType != FileSystemEntityType.notFound) {
        return await File(path).resolveSymbolicLinks();
      }
    } catch (_) {}
    return path;
  }

  /// Open a directory or reveal a file in the system file manager.
  ///
  /// **Desktop, and iOS** for a path exposed to the Files app (via
  /// `UIFileSharingEnabled` in Documents or an embedded `NSFileProviderExtension`
  /// under `File Provider Storage`): the Files app opens on the directory (or
  /// parent directory for files). On Linux, files never fall back to `xdg-open`
  /// on the file itself so executables/scripts are revealed rather than
  /// launched.
  static Future<void> revealPath(String path) async {
    if (path.trim().isEmpty) return;
    try {
      final isDir = await FileSystemEntity.isDirectory(path);
      final absPath = (isDir ? Directory(path) : File(path)).absolute.path;
      switch (type) {
        case Pfs.ios:
          final resolved = await _resolveCanonicalPath(absPath);
          final uri = iosRevealUri(resolved, isDirectory: isDir);
          if (uri == null) return;
          final url = uri.toString();
          if (!await url.launchUrl(mode: LaunchMode.externalApplication)) {
            Logger.root.warning('reveal path: $url refused');
          }
          break;
        case Pfs.macos:
          await Process.start(
            'open',
            macosRevealArgs(absPath, isDirectory: isDir),
            mode: ProcessStartMode.detached,
          );
          break;
        case Pfs.windows:
          final cmd = windowsRevealCommand(absPath, isDirectory: isDir);
          if (cmd == null) return;
          await Process.start(
            cmd.executable,
            cmd.args,
            mode: ProcessStartMode.detached,
          );
          break;
        case Pfs.linux:
          if (isDir) {
            await Process.start(
              'xdg-open',
              [absPath],
              mode: ProcessStartMode.detached,
            );
            break;
          }
          var revealed = false;
          Process? proc;
          try {
            proc = await Process.start('dbus-send', linuxShowItemsArgs(absPath));
            unawaited(proc.stdout.drain<void>().catchError((_) {}));
            unawaited(proc.stderr.drain<void>().catchError((_) {}));
            final code = await proc.exitCode.timeout(const Duration(seconds: 2));
            revealed = code == 0;
          } catch (_) {
            proc?.kill();
          }
          if (!revealed) {
            await Process.start(
              'xdg-open',
              [_posixParentDir(absPath)],
              mode: ProcessStartMode.detached,
            );
          }
          break;
        default:
          throw UnimplementedError('Unsupported platform: $type');
      }
    } catch (e) {
      Logger.root.warning('reveal path: $path', e);
    }
  }
}

final isAndroid = Pfs.type == Pfs.android;
final isIOS = Pfs.type == Pfs.ios;
final isLinux = Pfs.type == Pfs.linux;
final isMacOS = Pfs.type == Pfs.macos;
final isWindows = Pfs.type == Pfs.windows;
final isWeb = Pfs.type == Pfs.web;
final isMobile = Pfs.type == Pfs.ios || Pfs.type == Pfs.android;
final isDesktop = Pfs.type == Pfs.linux || Pfs.type == Pfs.macos || Pfs.type == Pfs.windows;
