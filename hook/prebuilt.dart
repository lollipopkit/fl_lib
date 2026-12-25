import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

/// Wire format version baked into `inputsBlake3` and `BLAKE3SUMS`.
const prebuiltFormatVersion = 'rust-prebuilt-v1';

/// Default ABI baselines built by `.github/workflows/prebuilt-rust.yml`.
const defaultPrebuiltIosMin = '15.0';
const defaultPrebuiltMacosMin = '12.0';
const defaultPrebuiltAndroidApi = 24;
const defaultPrebuiltNdkVersion = '28.2.13676358';

const _userAgent = 'rust-prebuilt/1.0';
const _maxRedirects = 5;
const _maxSumsBytes = 256 * 1024;
const _downloadDeadline = Duration(seconds: 60);
const _encodedRustFlagSeparator = '\u001f';

const _excludedDirNames = <String>{
  '.git',
  'target',
  'node_modules',
  '.dart_tool',
  'build',
  '__pycache__',
  '.worktrees',
  'tests',
  'examples',
  'benches',
  'proptest-regressions',
};

const _excludedFileNames = <String>{'.git', '.DS_Store'};

final _hex64Pattern = RegExp(r'^[0-9a-f]{64}$');
final _safeTokenPattern = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_-]*$');

/// Configuration for fetching a prebuilt native Rust library from a rolling
/// release or static mirror.
final class PrebuiltRustConfig {
  const PrebuiltRustConfig({
    required this.baseUrl,
    required this.crateName,
    required this.assetName,
    String? libName,
    this.inputPaths = const <String>['rust'],
    this.features = const <String>[],
    this.enableDefaultFeatures = true,
    this.iosMin = defaultPrebuiltIosMin,
    this.macosMin = defaultPrebuiltMacosMin,
    this.androidApi = defaultPrebuiltAndroidApi,
    this.ndkVersion = defaultPrebuiltNdkVersion,
    this.maxCompressedBytes = 32 * 1024 * 1024,
    this.maxRawBytes = 64 * 1024 * 1024,
  }) : libName = (libName == null || libName == '') ? crateName : libName;

  /// Base URL ending in `/` where `<crate>-<hash16>-BLAKE3SUMS` and
  /// `<crate>-<hash16>-<target>.gz` are hosted.
  final String baseUrl;

  /// Cargo package name (`[package].name`).
  final String crateName;

  /// Compiled shared library stem (`[lib].name`, defaults to [crateName]).
  final String libName;

  /// Code asset name relative to `lib/` (e.g. `src/ffi.dart`).
  final String assetName;

  /// Package-root-relative files or directories included in `inputsBlake3`.
  final List<String> inputPaths;

  /// Extra Cargo features enabled during the build.
  final List<String> features;

  /// Whether Cargo default features are enabled.
  final bool enableDefaultFeatures;

  /// Minimum iOS deployment target of the prebuilt binaries.
  final String iosMin;

  /// Minimum macOS deployment target of the prebuilt binaries.
  final String macosMin;

  /// Android NDK API level of the prebuilt binaries.
  final int androidApi;

  /// Pinned Android NDK version used to build the prebuilt binaries.
  final String ndkVersion;

  /// Hard upper bound on downloaded `.gz` payload bytes.
  final int maxCompressedBytes;

  /// Hard upper bound on decompressed native library bytes.
  final int maxRawBytes;
}

/// Result of computing the deterministic `inputsBlake3` digest over package
/// sources and ABI metadata.
final class PrebuiltInputsDigest {
  const PrebuiltInputsDigest({
    required this.digest,
    required this.files,
    required this.directories,
  });

  /// Full 64-char lowercase hex BLAKE3 digest.
  final String digest;

  /// 16-char lowercase hex prefix used in release asset filenames.
  String get hash16 => digest.substring(0, 16);

  /// All hashed input files.
  final List<Uri> files;

  /// All traversed non-excluded directories (trailing `/` URIs), so adding a
  /// new source file invalidates `hooks_runner`'s cache.
  final List<Uri> directories;

  /// Combined dependency URIs to register with `BuildOutputBuilder.dependencies`.
  List<Uri> get dependencies => <Uri>[...files, ...directories];
}

/// Attempts to satisfy [input] with a verified prebuilt native library.
///
/// Returns `true` when the prebuilt asset was emitted into [output] (caller
/// should skip Cargo). Returns `false` on opt-out, incompatible ABI/link mode,
/// or any download/verification miss so the caller falls back to building from
/// source.
Future<bool> tryFetchPrebuiltRustAsset({
  required BuildInput input,
  required BuildOutputBuilder output,
  required PrebuiltRustConfig config,
  Map<String, String>? environment,
  HttpClient? httpClient,
  bool allowInsecureLoopback = false,
  void Function(String message)? log,
}) async {
  if (!input.config.buildCodeAssets) return false;

  final env = environment ?? Platform.environment;
  final logger = log ?? (String m) => stderr.writeln('[rust_prebuilt] $m');

  if (config.maxCompressedBytes <= 0 || config.maxRawBytes <= 0) {
    logger('invalid byte size limits; building from source');
    return false;
  }

  if (_isOptedOut(input, env)) {
    return false;
  }

  final code = input.config.code;
  final linkMode = _resolveLinkMode(code.linkModePreference);
  if (linkMode is! DynamicLoadingBundled) {
    return false;
  }

  final targetTriple = resolveRustTargetTriple(code);
  if (targetTriple == null) {
    return false;
  }

  if (!_isAbiCompatible(code, config)) {
    logger(
      'ABI below prebuilt baseline for ${config.crateName} ($targetTriple); building from source',
    );
    return false;
  }

  final packageRoot = Directory.fromUri(input.packageRoot);
  final inputs = computeInputsBlake3(packageRoot, config);
  if (inputs == null) {
    logger(
      'unable to hash inputs for ${config.crateName}; building from source',
    );
    return false;
  }

  final hash16 = inputs.hash16;
  final canonicalFileName = code.targetOS
      .libraryFileName(config.libName, DynamicLoadingBundled())
      .replaceAll('-', '_');

  final sharedRoot = _trimTrailingSeparators(
    Directory.fromUri(input.outputDirectoryShared).path,
    isWindows: Platform.isWindows,
  );
  final cacheDir = Directory(
    _joinPath(<String>[
      sharedRoot,
      'prebuilt',
      config.crateName,
      hash16,
      targetTriple,
    ]),
  );
  final cachedLib = File(_joinPath(<String>[cacheDir.path, canonicalFileName]));
  final cachedStamp = File('${cachedLib.path}.blake3');

  if (_verifyCachedLibrary(
    libFile: cachedLib,
    stampFile: cachedStamp,
    expectedInputsDigest: inputs.digest,
    maxRawBytes: config.maxRawBytes,
  )) {
    _emitPrebuiltAsset(
      input: input,
      output: output,
      config: config,
      file: cachedLib,
      dependencies: inputs.dependencies,
    );
    return true;
  }

  final baseUri = _normalizeBaseUri(
    config.baseUrl,
    allowInsecureLoopback: allowInsecureLoopback,
  );
  if (baseUri == null) {
    logger('rejected unsafe prebuilt URL; building from source');
    return false;
  }

  final sumsFileName = '${config.crateName}-$hash16-BLAKE3SUMS';
  final assetFileName = '${config.crateName}-$hash16-$targetTriple.gz';
  final ownedClient = httpClient == null;
  final client = httpClient ?? HttpClient();
  if (ownedClient) {
    client.connectionTimeout = const Duration(seconds: 10);
    client.userAgent = _userAgent;
    client.autoUncompress = false;
    client.findProxy = (Uri uri) =>
        HttpClient.findProxyFromEnvironment(uri, environment: env);
  }

  try {
    final sumsBytes = await _downloadBytes(
      client: client,
      uri: baseUri.resolve(sumsFileName),
      maxBytes: _maxSumsBytes,
      allowInsecureLoopback: allowInsecureLoopback,
    );
    if (sumsBytes == null) {
      logger(
        'miss for ${config.crateName} ($targetTriple, $hash16): BLAKE3SUMS unavailable, falling back to cargo',
      );
      return false;
    }

    final entry = _parseBlake3Sums(
      utf8.decode(sumsBytes, allowMalformed: false),
      expectedInputsDigest: inputs.digest,
      expectedCrate: config.crateName,
      expectedLib: config.libName,
      expectedAssetName: assetFileName,
      maxRawBytes: config.maxRawBytes,
    );
    if (entry == null) {
      logger(
        'miss for ${config.crateName} ($targetTriple, $hash16): entry missing or invalid in BLAKE3SUMS, falling back to cargo',
      );
      return false;
    }

    final gzBytes = await _downloadBytes(
      client: client,
      uri: baseUri.resolve(assetFileName),
      maxBytes: config.maxCompressedBytes,
      allowInsecureLoopback: allowInsecureLoopback,
    );
    if (gzBytes == null) {
      logger(
        'miss for ${config.crateName} ($targetTriple, $hash16): archive unavailable, falling back to cargo',
      );
      return false;
    }

    final actualGzDigest = blake3Hex(gzBytes);
    if (actualGzDigest != entry.gzBlake3) {
      logger('checksum mismatch for $assetFileName; falling back to cargo');
      return false;
    }

    final rawBytes = _gunzipBoundedSync(gzBytes, entry.rawSize);
    final actualRawDigest = blake3Hex(rawBytes);
    if (actualRawDigest != entry.rawBlake3) {
      logger(
        'decompressed checksum mismatch for $assetFileName; falling back to cargo',
      );
      return false;
    }

    await cacheDir.create(recursive: true);
    _atomicWriteBytes(cachedLib, rawBytes);
    _atomicWriteBytes(
      cachedStamp,
      utf8.encode('${inputs.digest} ${entry.rawBlake3} ${entry.rawSize}\n'),
    );

    _emitPrebuiltAsset(
      input: input,
      output: output,
      config: config,
      file: cachedLib,
      dependencies: inputs.dependencies,
    );
    return true;
  } on Object catch (e) {
    logger(
      'prebuilt fetch failed for ${config.crateName} ($targetTriple): $e; falling back to cargo',
    );
    return false;
  } finally {
    if (ownedClient) {
      client.close(force: true);
    }
  }
}

/// Computes `inputsBlake3` deterministically over [config.inputPaths] and ABI
/// metadata, matching `scripts/prebuilt.py compute-hash` bit-for-bit.
///
/// Returns `null` if identifiers are invalid, any declared input path is
/// missing, escapes [packageRoot], contains a symlink, or resolves to 0 files.
PrebuiltInputsDigest? computeInputsBlake3(
  Directory packageRoot,
  PrebuiltRustConfig config,
) {
  if (!_safeTokenPattern.hasMatch(config.crateName) ||
      !_safeTokenPattern.hasMatch(config.libName)) {
    return null;
  }

  final normalizedFeatures = <String>[];
  for (final rawFeature in config.features) {
    final f = rawFeature.trim();
    if (f.isEmpty) continue;
    if (f.contains(',') || f.contains('\n') || f.contains('\x00')) {
      return null;
    }
    normalizedFeatures.add(f);
  }
  normalizedFeatures.sort(_compareUtf8);

  final rootPath = _trimTrailingSeparators(
    packageRoot.absolute.path,
    isWindows: Platform.isWindows,
  );
  final seenFiles = <String, File>{};
  final seenDirs = <String, Directory>{};

  for (final rawRel in config.inputPaths) {
    final normalized = _normalizeRelPosix(rawRel);
    if (normalized == null) return null;

    // Verify every intermediate path segment does not traverse a symlink.
    final segments = normalized.split('/');
    var curPath = rootPath;
    for (var i = 0; i < segments.length; i++) {
      curPath = _joinPath(<String>[curPath, segments[i]]);
      final segType = FileSystemEntity.typeSync(curPath, followLinks: false);
      if (segType == FileSystemEntityType.notFound ||
          segType == FileSystemEntityType.link) {
        return null;
      }
      if (i < segments.length - 1 &&
          segType != FileSystemEntityType.directory) {
        return null;
      }
    }

    final type = FileSystemEntity.typeSync(curPath, followLinks: false);
    if (type == FileSystemEntityType.file) {
      seenFiles[normalized] = File(curPath);
    } else if (type == FileSystemEntityType.directory) {
      seenDirs[normalized] = Directory(curPath);
      if (!_collectDirectoryFiles(
        dir: Directory(curPath),
        relPrefix: normalized,
        outFiles: seenFiles,
        outDirs: seenDirs,
      )) {
        return null;
      }
    } else {
      return null;
    }
  }

  if (seenFiles.isEmpty) return null;

  final sortedRelPaths = seenFiles.keys.toList()..sort(_compareUtf8);
  final manifestHasher = Blake3Hasher();

  final metadata = <String, String>{
    'android_api': '${config.androidApi}',
    'crate': config.crateName,
    'default_features': config.enableDefaultFeatures ? 'true' : 'false',
    'features': normalizedFeatures.join(','),
    'format': prebuiltFormatVersion,
    'ios_min': config.iosMin,
    'lib': config.libName,
    'macos_min': config.macosMin,
    'ndk': config.ndkVersion,
  };
  final metaKeys = metadata.keys.toList()..sort(_compareUtf8);
  for (final key in metaKeys) {
    manifestHasher.update(utf8.encode('meta\x00$key\x00${metadata[key]}\n'));
  }

  final fileUris = <Uri>[];
  for (final rel in sortedRelPaths) {
    final file = seenFiles[rel]!;
    final fileDigest = blake3HexFileSync(file);
    manifestHasher.update(utf8.encode('file\x00$rel\x00$fileDigest\n'));
    fileUris.add(file.uri);
  }

  final sortedDirKeys = seenDirs.keys.toList()..sort(_compareUtf8);
  final dirUris = <Uri>[
    for (final rel in sortedDirKeys)
      Uri.directory(seenDirs[rel]!.path, windows: Platform.isWindows),
  ];

  return PrebuiltInputsDigest(
    digest: manifestHasher.hexdigest(),
    files: fileUris,
    directories: dirUris,
  );
}

bool _collectDirectoryFiles({
  required Directory dir,
  required String relPrefix,
  required Map<String, File> outFiles,
  required Map<String, Directory> outDirs,
}) {
  final entries = dir.listSync(followLinks: false);
  for (final entity in entries) {
    final name = _baseName(entity.path);
    if (name.isEmpty) continue;
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      return false;
    }
    if (type == FileSystemEntityType.directory) {
      if (_excludedDirNames.contains(name)) continue;
      final childRel = '$relPrefix/$name';
      final childDir = Directory(entity.path);
      outDirs[childRel] = childDir;
      if (!_collectDirectoryFiles(
        dir: childDir,
        relPrefix: childRel,
        outFiles: outFiles,
        outDirs: outDirs,
      )) {
        return false;
      }
    } else if (type == FileSystemEntityType.file) {
      if (_excludedFileNames.contains(name)) continue;
      outFiles['$relPrefix/$name'] = File(entity.path);
    }
  }
  return true;
}

/// Maps [CodeConfig] to one of the 12 supported Rust target triples, or `null`
/// if unsupported.
String? resolveRustTargetTriple(CodeConfig code) {
  return switch ((code.targetOS, code.targetArchitecture)) {
    (OS.android, Architecture.arm64) => 'aarch64-linux-android',
    (OS.android, Architecture.arm) => 'armv7-linux-androideabi',
    (OS.android, Architecture.x64) => 'x86_64-linux-android',
    (OS.iOS, Architecture.arm64)
        when code.iOS.targetSdk == IOSSdk.iPhoneSimulator =>
      'aarch64-apple-ios-sim',
    (OS.iOS, Architecture.arm64) when code.iOS.targetSdk == IOSSdk.iPhoneOS =>
      'aarch64-apple-ios',
    (OS.iOS, Architecture.x64)
        when code.iOS.targetSdk == IOSSdk.iPhoneSimulator =>
      'x86_64-apple-ios',
    (OS.windows, Architecture.arm64) => 'aarch64-pc-windows-msvc',
    (OS.windows, Architecture.x64) => 'x86_64-pc-windows-msvc',
    (OS.linux, Architecture.arm64) => 'aarch64-unknown-linux-gnu',
    (OS.linux, Architecture.x64) => 'x86_64-unknown-linux-gnu',
    (OS.macOS, Architecture.arm64) => 'aarch64-apple-darwin',
    (OS.macOS, Architecture.x64) => 'x86_64-apple-darwin',
    _ => null,
  };
}

LinkMode? _resolveLinkMode(LinkModePreference preference) {
  return switch (preference) {
    LinkModePreference.dynamic ||
    LinkModePreference.preferDynamic => DynamicLoadingBundled(),
    LinkModePreference.static ||
    LinkModePreference.preferStatic => StaticLinking(),
    _ => null,
  };
}

bool _isOptedOut(BuildInput input, Map<String, String> env) {
  final userDefine = input.userDefines['prebuilt'];
  if (userDefine == false || userDefine == 0) return true;
  if (userDefine is String) {
    final normalized = userDefine.trim().toLowerCase();
    if (normalized == 'false' || normalized == '0' || normalized == 'no') {
      return true;
    }
  }

  final buildFromSource = env['CARGO_BUILD_FROM_SOURCE']?.trim().toLowerCase();
  if (buildFromSource == '1' ||
      buildFromSource == 'true' ||
      buildFromSource == 'yes') {
    return true;
  }

  final cargoOffline = env['CARGO_NET_OFFLINE']?.trim().toLowerCase();
  if (cargoOffline == '1' || cargoOffline == 'true') {
    return true;
  }

  if (_hasCargoOfflineConfig(
    packageRoot: Directory.fromUri(input.packageRoot).path,
    environment: env,
    isWindows: Platform.isWindows,
  )) {
    return true;
  }

  return false;
}

bool _hasCargoOfflineConfig({
  required String packageRoot,
  required Map<String, String> environment,
  required bool isWindows,
}) {
  final candidateDirs = <String>{};
  void addAncestors(String start) {
    var current = Directory(start).absolute;
    while (true) {
      candidateDirs.add(_joinPath(<String>[current.path, '.cargo']));
      final parent = current.parent;
      if (parent.path == current.path) break;
      current = parent;
    }
  }

  addAncestors(packageRoot);
  final cargoHome = resolveCargoHome(environment, isWindows: isWindows);
  if (cargoHome != null) {
    candidateDirs.add(cargoHome);
  }

  for (final dir in candidateDirs) {
    for (final name in const <String>['config.toml', 'config']) {
      final file = File(_joinPath(<String>[dir, name]));
      if (!file.existsSync()) continue;
      try {
        if (_tomlHasNetOfflineTrue(file.readAsStringSync())) {
          return true;
        }
      } on Object {
        // Ignore unreadable config; Cargo itself will validate if needed.
      }
    }
  }
  return false;
}

bool _tomlHasNetOfflineTrue(String content) {
  var currentSection = '';
  for (final rawLine in content.split('\n')) {
    final line = _stripTomlComment(rawLine).trim();
    if (line.isEmpty) continue;
    if (line.startsWith('[') && line.endsWith(']')) {
      currentSection = line.substring(1, line.length - 1).trim();
      continue;
    }
    if (currentSection == 'net' &&
        RegExp(r'^offline\s*=\s*true$').hasMatch(line)) {
      return true;
    }
    if (currentSection.isEmpty) {
      if (RegExp(r'^net\.offline\s*=\s*true$').hasMatch(line)) {
        return true;
      }
      final inlineMatch = RegExp(r'^net\s*=\s*\{(.*)\}$').firstMatch(line);
      if (inlineMatch != null) {
        final body = inlineMatch.group(1)!;
        if (RegExp(r'(?:^|,)\s*offline\s*=\s*true\s*(?:,|$)').hasMatch(body)) {
          return true;
        }
      }
    }
  }
  return false;
}

String _stripTomlComment(String line) {
  var inSingle = false;
  var inDouble = false;
  var escaped = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (inDouble && ch == r'\') {
      escaped = true;
      continue;
    }
    if (!inSingle && ch == '"') {
      inDouble = !inDouble;
    } else if (!inDouble && ch == "'") {
      inSingle = !inSingle;
    } else if (!inSingle && !inDouble && ch == '#') {
      return line.substring(0, i);
    }
  }
  return line;
}

bool _isAbiCompatible(CodeConfig code, PrebuiltRustConfig config) {
  switch (code.targetOS) {
    case OS.iOS:
      final requested = code.iOS.deploymentVersion;
      if (requested.major <= 0) return true;
      final baseline = _parseVersionTuple(config.iosMin);
      if (baseline == null) return false;
      return _compareVersionTuples((
            requested.major,
            requested.minor,
            requested.patch,
          ), baseline) >=
          0;
    case OS.macOS:
      final requested = code.macOS.deploymentVersion;
      if (requested.major <= 0) return true;
      final baseline = _parseVersionTuple(config.macosMin);
      if (baseline == null) return false;
      return _compareVersionTuples((
            requested.major,
            requested.minor,
            requested.patch,
          ), baseline) >=
          0;
    case OS.android:
      return code.android.targetNdkApi >= config.androidApi;
    default:
      return true;
  }
}

(int, int, int)? _parseVersionTuple(String raw) {
  final parts = raw.trim().split('.');
  if (parts.isEmpty || parts.length > 3) return null;
  final major = int.tryParse(parts[0]);
  final minor = parts.length > 1 ? int.tryParse(parts[1]) : 0;
  final patch = parts.length > 2 ? int.tryParse(parts[2]) : 0;
  if (major == null || minor == null || patch == null) return null;
  return (major, minor, patch);
}

int _compareVersionTuples((int, int, int) a, (int, int, int) b) {
  if (a.$1 != b.$1) return a.$1.compareTo(b.$1);
  if (a.$2 != b.$2) return a.$2.compareTo(b.$2);
  return a.$3.compareTo(b.$3);
}

bool _verifyCachedLibrary({
  required File libFile,
  required File stampFile,
  required String expectedInputsDigest,
  required int maxRawBytes,
}) {
  if (FileSystemEntity.typeSync(libFile.path, followLinks: false) !=
          FileSystemEntityType.file ||
      FileSystemEntity.typeSync(stampFile.path, followLinks: false) !=
          FileSystemEntityType.file) {
    return false;
  }
  try {
    final parts = stampFile.readAsStringSync().trim().split(RegExp(r'\s+'));
    if (parts.length != 3) return false;
    final stampInputs = parts[0];
    final stampRaw = parts[1];
    final stampSize = int.tryParse(parts[2]);
    if (stampInputs != expectedInputsDigest ||
        !_hex64Pattern.hasMatch(stampRaw) ||
        stampSize == null ||
        stampSize <= 0 ||
        stampSize > maxRawBytes) {
      return false;
    }
    if (libFile.lengthSync() != stampSize) return false;
    return blake3HexFileSync(libFile) == stampRaw;
  } on Object {
    return false;
  }
}

void _emitPrebuiltAsset({
  required BuildInput input,
  required BuildOutputBuilder output,
  required PrebuiltRustConfig config,
  required File file,
  required List<Uri> dependencies,
}) {
  output.dependencies.addAll(dependencies);
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: config.assetName,
      linkMode: DynamicLoadingBundled(),
      file: file.uri,
    ),
  );
}

Uri? _normalizeBaseUri(String raw, {required bool allowInsecureLoopback}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null ||
      parsed.hasQuery ||
      parsed.hasFragment ||
      parsed.userInfo.isNotEmpty) {
    return null;
  }
  final normalized = trimmed.endsWith('/') ? parsed : Uri.tryParse('$trimmed/');
  if (normalized == null ||
      !_isAllowedUri(
        normalized,
        allowInsecureLoopback: allowInsecureLoopback,
      )) {
    return null;
  }
  return normalized;
}

bool _isAllowedUri(Uri uri, {required bool allowInsecureLoopback}) {
  if (!uri.isAbsolute || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return false;
  }
  if (uri.scheme == 'https') return true;
  if (allowInsecureLoopback &&
      uri.scheme == 'http' &&
      (uri.host == '127.0.0.1' ||
          uri.host == 'localhost' ||
          uri.host == '::1')) {
    return true;
  }
  return false;
}

Future<void> _discardResponse(HttpClientResponse response) async {
  try {
    final sub = response.listen((_) {}, onError: (_) {});
    await sub.cancel();
  } on Object {
    // Best-effort cancellation.
  }
}

Future<Uint8List?> _downloadBytes({
  required HttpClient client,
  required Uri uri,
  required int maxBytes,
  required bool allowInsecureLoopback,
}) async {
  const maxAttempts = 2;
  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    final deadline = DateTime.now().add(_downloadDeadline);
    Duration remaining() {
      final diff = deadline.difference(DateTime.now());
      if (diff <= Duration.zero) {
        throw TimeoutException('download exceeded $_downloadDeadline');
      }
      return diff;
    }

    try {
      var current = uri;
      for (var hop = 0; hop <= _maxRedirects; hop++) {
        if (!_isAllowedUri(
          current,
          allowInsecureLoopback: allowInsecureLoopback,
        )) {
          return null;
        }
        final request = await client.getUrl(current).timeout(remaining());
        request.followRedirects = false;
        request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final response = await request.close().timeout(remaining());
        final status = response.statusCode;

        if (status == HttpStatus.movedPermanently ||
            status == HttpStatus.found ||
            status == HttpStatus.seeOther ||
            status == HttpStatus.temporaryRedirect ||
            status == HttpStatus.permanentRedirect) {
          await _discardResponse(response);
          if (hop == _maxRedirects) return null;
          final location = response.headers.value(HttpHeaders.locationHeader);
          if (location == null || location.isEmpty) return null;
          final next = current.resolve(location);
          if (current.scheme == 'https' && next.scheme != 'https') {
            return null;
          }
          if (!_isAllowedUri(
            next,
            allowInsecureLoopback: allowInsecureLoopback,
          )) {
            return null;
          }
          current = next;
          continue;
        }

        if (status == HttpStatus.notFound) {
          await _discardResponse(response);
          return null;
        }

        if (status >= 500 && attempt + 1 < maxAttempts) {
          await _discardResponse(response);
          await Future<void>.delayed(
            Duration(milliseconds: 250 * (attempt + 1)),
          );
          break;
        }

        if (status != HttpStatus.ok) {
          await _discardResponse(response);
          return null;
        }

        final contentLength = response.contentLength;
        if (contentLength > maxBytes) {
          await _discardResponse(response);
          return null;
        }

        final builder = BytesBuilder(copy: false);
        var received = 0;
        final completer = Completer<Uint8List?>();
        late final StreamSubscription<List<int>> sub;
        Timer? timer;

        void finish(Uint8List? value) {
          timer?.cancel();
          if (!completer.isCompleted) {
            completer.complete(value);
          }
        }

        timer = Timer(remaining(), () {
          unawaited(sub.cancel());
          finish(null);
        });

        sub = response.listen(
          (chunk) {
            received += chunk.length;
            if (received > maxBytes) {
              unawaited(sub.cancel());
              finish(null);
              return;
            }
            builder.add(chunk);
          },
          onDone: () => finish(builder.takeBytes()),
          onError: (_) {
            unawaited(sub.cancel());
            finish(null);
          },
          cancelOnError: true,
        );

        return await completer.future;
      }
    } on Object {
      if (attempt + 1 >= maxAttempts) return null;
      await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
    }
  }
  return null;
}

final class _SumsEntry {
  const _SumsEntry({
    required this.gzBlake3,
    required this.rawBlake3,
    required this.rawSize,
  });

  final String gzBlake3;
  final String rawBlake3;
  final int rawSize;
}

_SumsEntry? _parseBlake3Sums(
  String content, {
  required String expectedInputsDigest,
  required String expectedCrate,
  required String expectedLib,
  required String expectedAssetName,
  required int maxRawBytes,
}) {
  var sawFormat = false;
  var sawDataLine = false;
  String? inputsDigest;
  String? crate;
  String? lib;
  _SumsEntry? matched;

  for (final rawLine in content.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#')) {
      if (sawDataLine) return null;
      final body = line.substring(1).trim();
      if (body == prebuiltFormatVersion) {
        if (sawFormat) return null;
        sawFormat = true;
      } else if (body.startsWith('inputs_blake3:')) {
        if (inputsDigest != null) return null;
        inputsDigest = body.substring('inputs_blake3:'.length).trim();
      } else if (body.startsWith('crate:')) {
        if (crate != null) return null;
        crate = body.substring('crate:'.length).trim();
      } else if (body.startsWith('lib:')) {
        if (lib != null) return null;
        lib = body.substring('lib:'.length).trim();
      }
      continue;
    }

    sawDataLine = true;
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length != 4) return null;
    final gzHash = parts[0];
    final filename = parts[1];
    if (!_hex64Pattern.hasMatch(gzHash)) return null;

    String? rawHash;
    int? rawSize;
    for (final token in parts.skip(2)) {
      if (token.startsWith('raw:')) {
        if (rawHash != null) return null;
        rawHash = token.substring(4);
      } else if (token.startsWith('size:')) {
        if (rawSize != null) return null;
        rawSize = int.tryParse(token.substring(5));
      } else {
        return null;
      }
    }
    if (rawHash == null ||
        !_hex64Pattern.hasMatch(rawHash) ||
        rawSize == null ||
        rawSize <= 0 ||
        rawSize > maxRawBytes) {
      return null;
    }

    if (filename == expectedAssetName) {
      if (matched != null) return null;
      matched = _SumsEntry(
        gzBlake3: gzHash,
        rawBlake3: rawHash,
        rawSize: rawSize,
      );
    }
  }

  if (!sawFormat ||
      inputsDigest != expectedInputsDigest ||
      crate != expectedCrate ||
      lib != expectedLib) {
    return null;
  }
  return matched;
}

/// Synchronously inflates [compressed] while enforcing [expectedSize] inside
/// the chunked sink callback so gzip bombs abort immediately before OOM.
Uint8List _gunzipBoundedSync(Uint8List compressed, int expectedSize) {
  final sink = _BoundedBytesSink(expectedSize);
  final inputSink = gzip.decoder.startChunkedConversion(sink);
  const step = 16 * 1024;
  for (var offset = 0; offset < compressed.length; offset += step) {
    final end = offset + step < compressed.length
        ? offset + step
        : compressed.length;
    inputSink.add(Uint8List.sublistView(compressed, offset, end));
  }
  inputSink.close();
  final raw = sink.takeBytes();
  if (raw.length != expectedSize) {
    throw FormatException(
      'decompressed size ${raw.length} != declared $expectedSize',
    );
  }
  return raw;
}

final class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(this.maxBytes);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _total = 0;

  @override
  void add(List<int> data) {
    _total += data.length;
    if (_total > maxBytes) {
      throw const FormatException('decompressed payload exceeds declared size');
    }
    _builder.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

void _atomicWriteBytes(File target, List<int> data) {
  final nonce = Random().nextInt(1 << 30);
  final tmp = File(
    '${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.$nonce.tmp',
  );
  try {
    tmp.writeAsBytesSync(data, flush: true);
    tmp.renameSync(target.path);
  } finally {
    if (tmp.existsSync()) {
      try {
        tmp.deleteSync();
      } on Object {
        // Best-effort cleanup.
      }
    }
  }
}

String? _normalizeRelPosix(String raw) {
  final posix = raw.replaceAll(r'\', '/').trim();
  if (posix.isEmpty || posix.startsWith('/')) return null;
  final segments = posix
      .split('/')
      .where((s) => s.isNotEmpty && s != '.')
      .toList();
  if (segments.isEmpty) return null;
  for (final seg in segments) {
    if (seg == '..' || seg.contains(':')) return null;
  }
  return segments.join('/');
}

String _joinPath(List<String> parts) => parts.join(Platform.pathSeparator);

String _baseName(String path) {
  final normalized = path.replaceAll(r'\', '/');
  final idx = normalized.lastIndexOf('/');
  return idx < 0 ? normalized : normalized.substring(idx + 1);
}

int _compareUtf8(String a, String b) {
  final ab = utf8.encode(a);
  final bb = utf8.encode(b);
  final minLen = ab.length < bb.length ? ab.length : bb.length;
  for (var i = 0; i < minLen; i++) {
    final diff = ab[i] - bb[i];
    if (diff != 0) return diff;
  }
  return ab.length - bb.length;
}

// ---------------------------------------------------------------------------
// Shared Cargo fallback environment helpers
// ---------------------------------------------------------------------------

/// Cargo environment that keeps host-specific paths out of Rust artifacts and
/// adds required Apple / Android 16 KB linker flags when [input] is provided.
Map<String, String> reproducibleCargoEnvironment({
  required Map<String, String> environment,
  required String packageRoot,
  required bool isWindows,
  BuildInput? input,
}) {
  final inheritedFlags = _inheritedEncodedRustFlags(environment);
  final flags = <String>[
    ?inheritedFlags,
    if (resolveCargoHome(environment, isWindows: isWindows)
        case final cargoHome?)
      _remapFlag(cargoHome, '/cargo', isWindows: isWindows),
    _remapFlag(packageRoot, '/source', isWindows: isWindows),
  ];

  if (input != null && input.config.buildCodeAssets) {
    final code = input.config.code;
    if (code.targetOS == OS.iOS || code.targetOS == OS.macOS) {
      if (!flags.any((f) => f.contains('-headerpad_max_install_names'))) {
        flags.addAll(const <String>[
          '-C',
          'link-arg=-Wl,-headerpad_max_install_names',
        ]);
      }
    } else if (code.targetOS == OS.android &&
        (code.targetArchitecture == Architecture.arm64 ||
            code.targetArchitecture == Architecture.x64)) {
      if (!flags.any((f) => f.contains('max-page-size=16384'))) {
        flags.addAll(const <String>[
          '-C',
          'link-arg=-Wl,-z,max-page-size=16384',
        ]);
      }
    }
  }

  return {'CARGO_ENCODED_RUSTFLAGS': flags.join(_encodedRustFlagSeparator)};
}

/// Disables whole-program LTO for debug builds (`linkingEnabled == false`).
Map<String, String> debugBuildCargoEnvironment({
  required bool linkingEnabled,
}) => linkingEnabled
    ? const {}
    : const {
        'CARGO_PROFILE_RELEASE_LTO': 'false',
        'CARGO_PROFILE_RELEASE_CODEGEN_UNITS': '16',
      };

/// Aligns `cc` and `rustc` on the app's Apple deployment target.
Map<String, String> deploymentTargetEnvironment(BuildInput input) {
  if (!input.config.buildCodeAssets) return const {};
  final code = input.config.code;
  return switch (code.targetOS) {
    OS.iOS => _appleTargetEnv(
      'IPHONEOS_DEPLOYMENT_TARGET',
      code.iOS.deploymentVersion,
    ),
    OS.macOS => _appleTargetEnv(
      'MACOSX_DEPLOYMENT_TARGET',
      code.macOS.deploymentVersion,
    ),
    _ => const {},
  };
}

Map<String, String> _appleTargetEnv(String name, AppleVersion version) {
  if (version.major <= 0) return const {};
  final formatted = version.patch > 0
      ? '${version.major}.${version.minor}.${version.patch}'
      : '${version.major}.${version.minor}';
  return {name: formatted};
}

String? _inheritedEncodedRustFlags(Map<String, String> environment) {
  final encoded = environment['CARGO_ENCODED_RUSTFLAGS'];
  if (encoded != null && encoded.isNotEmpty) return encoded;

  for (final name in const <String>['RUSTFLAGS', 'CARGO_BUILD_RUSTFLAGS']) {
    final rustFlags = environment[name]?.trim();
    if (rustFlags != null && rustFlags.isNotEmpty) {
      return rustFlags.split(RegExp(r'\s+')).join(_encodedRustFlagSeparator);
    }
  }
  return null;
}

/// Resolves Cargo's default home without depending on the current directory.
String? resolveCargoHome(
  Map<String, String> environment, {
  required bool isWindows,
}) {
  final configured = environment['CARGO_HOME'];
  if (configured != null && configured.isNotEmpty) return configured;

  final home = isWindows
      ? _firstNonEmpty(environment['USERPROFILE'], environment['HOME'])
      : _firstNonEmpty(environment['HOME']);
  if (home == null) return null;

  final separator = isWindows ? r'\' : '/';
  return '${_trimTrailingSeparators(home, isWindows: isWindows)}'
      '$separator.cargo';
}

String _remapFlag(
  String source,
  String destination, {
  required bool isWindows,
}) =>
    '--remap-path-prefix='
    '${_trimTrailingSeparators(source, isWindows: isWindows)}=$destination';

String? _firstNonEmpty(String? first, [String? second]) {
  if (first != null && first.isNotEmpty) return first;
  if (second != null && second.isNotEmpty) return second;
  return null;
}

String _trimTrailingSeparators(String path, {required bool isWindows}) {
  var end = path.length;
  while (end > 1) {
    final candidate = path.substring(0, end);
    if (isWindows && RegExp(r'^[A-Za-z]:[\\/]$').hasMatch(candidate)) break;
    final last = path.codeUnitAt(end - 1);
    final isSep = isWindows ? (last == 0x2f || last == 0x5c) : (last == 0x2f);
    if (!isSep) break;
    end--;
  }
  return path.substring(0, end);
}

// ---------------------------------------------------------------------------
// Pure-Dart BLAKE3 (standard 32-byte hash mode)
// ---------------------------------------------------------------------------

/// Computes the 64-character lowercase hex BLAKE3 digest of [input].
String blake3Hex(List<int> input) {
  final hasher = Blake3Hasher()..update(input);
  return hasher.hexdigest();
}

/// Streams [file] in 64 KiB chunks and returns its 64-char hex BLAKE3 digest.
String blake3HexFileSync(File file) {
  final hasher = Blake3Hasher();
  final raf = file.openSync();
  try {
    final buf = Uint8List(64 * 1024);
    while (true) {
      final read = raf.readIntoSync(buf);
      if (read == 0) break;
      hasher.update(
        read == buf.length ? buf : Uint8List.sublistView(buf, 0, read),
      );
    }
  } finally {
    raf.closeSync();
  }
  return hasher.hexdigest();
}

const _b3Mask = 0xFFFFFFFF;
const _b3ChunkLen = 1024;
const _b3BlockLen = 64;
const _b3ChunkStart = 1;
const _b3ChunkEnd = 2;
const _b3Parent = 4;
const _b3Root = 8;

const _b3Iv = <int>[
  0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, //
  0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
];

const _b3Permutation = <int>[
  2,
  6,
  3,
  10,
  7,
  0,
  4,
  13,
  1,
  11,
  12,
  5,
  9,
  14,
  15,
  8,
];

int _b3Rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & _b3Mask;

void _b3G(List<int> s, int a, int b, int c, int d, int mx, int my) {
  s[a] = (s[a] + s[b] + mx) & _b3Mask;
  s[d] = _b3Rotr(s[d] ^ s[a], 16);
  s[c] = (s[c] + s[d]) & _b3Mask;
  s[b] = _b3Rotr(s[b] ^ s[c], 12);
  s[a] = (s[a] + s[b] + my) & _b3Mask;
  s[d] = _b3Rotr(s[d] ^ s[a], 8);
  s[c] = (s[c] + s[d]) & _b3Mask;
  s[b] = _b3Rotr(s[b] ^ s[c], 7);
}

List<int> _b3Compress(
  List<int> cv,
  List<int> block,
  int counter,
  int blockLen,
  int flags,
) {
  final s = <int>[
    ...cv,
    _b3Iv[0], _b3Iv[1], _b3Iv[2], _b3Iv[3], //
    counter & _b3Mask, (counter >> 32) & _b3Mask, blockLen, flags,
  ];
  var m = List<int>.of(block);
  for (var round = 0; round < 7; round++) {
    _b3G(s, 0, 4, 8, 12, m[0], m[1]);
    _b3G(s, 1, 5, 9, 13, m[2], m[3]);
    _b3G(s, 2, 6, 10, 14, m[4], m[5]);
    _b3G(s, 3, 7, 11, 15, m[6], m[7]);
    _b3G(s, 0, 5, 10, 15, m[8], m[9]);
    _b3G(s, 1, 6, 11, 12, m[10], m[11]);
    _b3G(s, 2, 7, 8, 13, m[12], m[13]);
    _b3G(s, 3, 4, 9, 14, m[14], m[15]);
    if (round < 6) m = <int>[for (final i in _b3Permutation) m[i]];
  }
  for (var i = 0; i < 8; i++) {
    s[i] ^= s[i + 8];
    s[i + 8] ^= cv[i];
  }
  return s;
}

List<int> _b3Words(Uint8List block) {
  final data = ByteData.sublistView(block);
  return <int>[
    for (var i = 0; i < 16; i++) data.getUint32(i * 4, Endian.little),
  ];
}

final class _B3Output {
  _B3Output(this.cv, this.block, this.counter, this.blockLen, this.flags);

  final List<int> cv;
  final List<int> block;
  final int counter;
  final int blockLen;
  final int flags;

  List<int> chainingValue() =>
      _b3Compress(cv, block, counter, blockLen, flags).sublist(0, 8);

  Uint8List rootBytes() {
    final words = _b3Compress(cv, block, 0, blockLen, flags | _b3Root);
    final out = ByteData(32);
    for (var i = 0; i < 8; i++) {
      out.setUint32(i * 4, words[i], Endian.little);
    }
    return out.buffer.asUint8List();
  }
}

final class _B3ChunkState {
  _B3ChunkState(this.cv, this.counter);

  List<int> cv;
  final int counter;
  final block = Uint8List(_b3BlockLen);
  var blockLen = 0;
  var blocksCompressed = 0;

  int get len => _b3BlockLen * blocksCompressed + blockLen;
  int get _startFlag => blocksCompressed == 0 ? _b3ChunkStart : 0;

  void update(List<int> input, int from, int to) {
    while (from < to) {
      if (blockLen == _b3BlockLen) {
        cv = _b3Compress(
          cv,
          _b3Words(block),
          counter,
          _b3BlockLen,
          _startFlag,
        ).sublist(0, 8);
        blocksCompressed++;
        block.fillRange(0, _b3BlockLen, 0);
        blockLen = 0;
      }
      final take = (_b3BlockLen - blockLen).clamp(0, to - from);
      block.setRange(blockLen, blockLen + take, input, from);
      blockLen += take;
      from += take;
    }
  }

  _B3Output output() => _B3Output(
    cv,
    _b3Words(block),
    counter,
    blockLen,
    _startFlag | _b3ChunkEnd,
  );
}

_B3Output _b3ParentOutput(List<int> left, List<int> right) =>
    _B3Output(_b3Iv, <int>[...left, ...right], 0, _b3BlockLen, _b3Parent);

/// Incremental pure-Dart BLAKE3 hasher.
final class Blake3Hasher {
  var _chunk = _B3ChunkState(_b3Iv, 0);
  final _stack = <List<int>>[];

  void update(List<int> input) {
    var from = 0;
    while (from < input.length) {
      if (_chunk.len == _b3ChunkLen) {
        var cv = _chunk.output().chainingValue();
        var total = _chunk.counter + 1;
        while (total & 1 == 0) {
          cv = _b3ParentOutput(_stack.removeLast(), cv).chainingValue();
          total >>= 1;
        }
        _stack.add(cv);
        _chunk = _B3ChunkState(_b3Iv, _chunk.counter + 1);
      }
      final take = (_b3ChunkLen - _chunk.len).clamp(0, input.length - from);
      _chunk.update(input, from, from + take);
      from += take;
    }
  }

  Uint8List finalize() {
    var output = _chunk.output();
    for (var i = _stack.length - 1; i >= 0; i--) {
      output = _b3ParentOutput(_stack[i], output.chainingValue());
    }
    return output.rootBytes();
  }

  String hexdigest() {
    final sb = StringBuffer();
    for (final b in finalize()) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}
