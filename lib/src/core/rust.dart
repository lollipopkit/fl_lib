import 'package:fl_lib/src/rust/api/highlight.dart' show highlightWarmup;
import 'package:fl_lib/src/rust/frb_generated.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;

/// fl_lib's Rust (`rust/ffi`): the theme packages (`fl_theme`), LK Cloud
/// (`fl_lkc`), and syntax highlighting (`fl_highlight`) share one library,
/// loaded once.
abstract final class FlRust {
  static Future<void>? _init;
  static var _ready = false;

  /// Loads the library and warms up the syntax set on a background worker
  /// before marking [ready] so creating the first highlight session stays
  /// synchronous without deserializing grammars on the UI isolate.
  /// [library] is for tests, which load the one cargo built.
  static Future<void> ensureInitialized({ExternalLibrary? library}) =>
      _init ??= () async {
        await RustLib.init(externalLibrary: library);
        await highlightWarmup();
        _ready = true;
      }();

  static bool get ready => _ready && RustLib.instance.initialized;
}
