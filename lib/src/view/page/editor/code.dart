import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_highlight/themes/a11y-light.dart';
import 'package:flutter_highlight/themes/monokai.dart';
import 'package:re_editor/re_editor.dart';

const _kSoftWrap = false;
const _kEnableHighlight = true;
const _kCloseAfterSave = false;

/// Above this byte size, the fallback `re_highlight` Dart engine degrades
/// super-linearly and is disabled. When native Rust highlighting is active,
/// [kEditorRustHighlightMaxBytes] applies instead.
const kEditorHighlightMaxBytes = 512 * 1024;

/// Maximum byte size for incremental native Rust syntax highlighting.
const kEditorRustHighlightMaxBytes = 50 * 1024 * 1024;

/// Above this single-line character count, fallback `re_highlight` highlighting
/// is disabled. Native Rust highlighting remains enabled and bounds per-line
/// tokenization to [kEditorMaxSingleLineRenderLength].
const kEditorHighlightMaxLineLength = 4096;

/// Maximum UTF-16 characters rendered per line when soft-wrap is off, keeping
/// Skia paragraph layout fast on megabyte minified single lines while keeping
/// the full line intact in memory.
const kEditorMaxSingleLineRenderLength = 4096;

/// Above this single-line character count, soft-wrapping creates excessive
/// visual lines per paragraph and is automatically disabled.
const kEditorSoftWrapMaxLineLength = 8192;

/// Above this single-line character count, interactive editing switches to
/// read-only mode as a safety guardrail.
const kEditorEditableMaxLineLength = 2 * 1024 * 1024;

/// The return value type
enum EditorPageRetType { path, text }

/// The return value of the editor page
final class EditorPageRet {
  final EditorPageRetType typ;
  final String val;

  const EditorPageRet(this.typ, this.val);
}

final class EditorPageArgs {
  /// If path is not null, then it's a file editor
  /// If path is null, then it's a text editor
  final String? path;

  /// Only used when path is null
  final String? text;

  /// Code of language, eg: dart, go, etc.
  /// Higher priority than [path]
  final ProgLang? lang;

  /// The title of the editor
  final String? title;

  /// The theme of the editor in light mode
  final HighlightTheme? lightTheme;

  /// The theme of the editor in dark mode
  final HighlightTheme? darkTheme;

  /// Persists the saved buffer and answers whether it went through. Returning
  /// `false` keeps the buffer unsaved and leaves the editor open.
  final FutureOr<bool> Function(EditorPageRet) onSave;

  /// Whether to soft wrap the text
  final bool softWrap;

  /// Whether to enable highlight
  final bool enableHighlight;

  /// Whether to close the editor after saving
  final bool closeAfterSave;

  /// The controller of the selection toolbar.
  /// eg.: [CodeContextMenuController]
  final SelectionToolbarController? toolbarController;

  /// The font family to use in the editor
  final String? fontFamily;

  /// Whether the editor should open read-only.
  final bool readOnly;

  const EditorPageArgs({
    this.path,
    this.text,
    this.lang,
    this.title,
    required this.onSave,
    this.lightTheme,
    this.darkTheme,
    this.softWrap = _kSoftWrap,
    this.enableHighlight = _kEnableHighlight,
    this.closeAfterSave = _kCloseAfterSave,
    this.toolbarController,
    this.fontFamily,
    this.readOnly = false,
  });
}

/// The code editor page which has code highlighting and syntax highlighting
class EditorPage extends StatefulWidget {
  final EditorPageArgs? args;

  const EditorPage({super.key, this.args});

  static const route = AppRoute<void, EditorPageArgs>(
    page: EditorPage.new,
    path: '/editor',
  );

  @override
  State<EditorPage> createState() => _EditorPageState();
}

class _EditorPageState extends State<EditorPage> {
  final _focusNode = FocusNode();

  final _controller = CodeLineEditingController();
  late final CodeFindController _findController;
  late Map<String, TextStyle> _codeTheme;
  late final _lang = widget.args?.lang ?? ProgLang.parseFileName(widget.args?.path);
  late final _modesMap = _lang?.editorLangs ?? ProgLang.defaultLangModeMap;
  late final _isMarkdown = _lang == ProgLang.markdown;
  RustCodeHighlightDelegate? _rustHighlighter;
  var _lineBreak = TextLineBreak.lf;

  /// Snapshot of what was last read or written: shares immutable line segments
  /// with [_controller.codeLines] so dirty checks neither duplicate the full
  /// file in RAM nor rejoin the document on every keystroke.
  CodeLines? _savedLines;
  var _dirty = false;
  var _saving = false;

  /// Measured when the document loads and incrementally updated per modified
  /// `List<CodeLine>` (shared across `CodeLines.from` copy-on-write wrappers)
  /// to guard against syntax-highlighting and long-line relayout stalls.
  var _contentBytes = 0;
  var _maxLineLength = 0;
  final _segmentMetrics = Expando<({int byteLength, int maxLineLength})>();

  /// The lines last compared: the controller also notifies for the caret and
  /// the selection, which leave the lines as they were.
  Object? _comparedLines;

  /// False while the file is read: saving then would write an empty file,
  /// and typing would be replaced by what was read.
  var _loaded = false;

  /// Markdown opens rendered; the source is one tap away.
  late var _previewing = _isMarkdown;

  bool get _highlightEnabled {
    if (!(widget.args?.enableHighlight ?? _kEnableHighlight)) return false;
    if (_rustHighlighter != null) {
      return _contentBytes <= kEditorRustHighlightMaxBytes;
    }
    if (_lang == null || _lang == ProgLang.plaintext) return false;
    if (_contentBytes > kEditorHighlightMaxBytes) return false;
    if (_maxLineLength > kEditorHighlightMaxLineLength) return false;
    return true;
  }

  bool get _wordWrapEnabled {
    if (!(widget.args?.softWrap ?? _kSoftWrap)) return false;
    if (_maxLineLength > kEditorSoftWrapMaxLineLength) return false;
    return true;
  }

  bool get _readOnly =>
      (widget.args?.readOnly ?? false) || _maxLineLength > kEditorEditableMaxLineLength;

  @override
  void dispose() {
    _findController.dispose();
    _controller.dispose();
    _rustHighlighter?.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // Not lazy: in preview nothing reads it before `dispose`, which would then
    // create it on the already disposed [_controller].
    _findController = CodeFindController(_controller);
    if (widget.args?.enableHighlight ?? _kEnableHighlight) {
      final hint = _lang?.name ?? widget.args?.path;
      _rustHighlighter = RustCodeHighlightDelegate.tryCreate(hint);
    }
    _controller.addListener(_onChanged);
    _setupCtrl();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    if (context.isDark) {
      _codeTheme = widget.args?.darkTheme?.theme ?? monokaiTheme;
    } else {
      _codeTheme = widget.args?.lightTheme?.theme ?? a11yLightTheme;
    }
    if (!_previewing) _focusNode.requestFocus();
  }

  void _onChanged() {
    final lines = _controller.codeLines;
    if (identical(lines, _comparedLines)) return;
    _comparedLines = lines;
    final wasHighlight = _highlightEnabled;
    final wasWrap = _wordWrapEnabled;
    final wasReadOnly = _readOnly;
    if (_loaded) {
      final metrics = _measureCodeLines(lines);
      _contentBytes = metrics.byteLength;
      _maxLineLength = metrics.maxLineLength;
    }
    final dirty = _loaded && !lines.equals(_savedLines);
    final guardsChanged =
        _highlightEnabled != wasHighlight ||
        _wordWrapEnabled != wasWrap ||
        _readOnly != wasReadOnly;
    if (dirty != _dirty || guardsChanged) {
      setState(() => _dirty = dirty);
    }
  }

  ({int byteLength, int maxLineLength}) _measureCodeLines(CodeLines lines) {
    var totalBytes = 0;
    var maxLine = 0;
    final segments = lines.segments;
    for (var s = 0; s < segments.length; s++) {
      final seg = segments[s];
      // Key by `seg.codeLines` rather than `seg`: `CodeLines.from` allocates a
      // new `CodeLineSegment` wrapper (`dirty: true`) per edit while sharing
      // the underlying `List<CodeLine>` for all unmodified segments.
      final items = seg.codeLines;
      var cached = seg.dirty ? _segmentMetrics[items] : null;
      if (cached == null) {
        var segBytes = 0;
        var segMax = 0;
        for (var i = 0; i < items.length; i++) {
          final text = items[i].text;
          final m = measureEditorText(text);
          segBytes += m.byteLength + 1; // +1 for line break
          if (m.maxLineLength > segMax) segMax = m.maxLineLength;
        }
        cached = (byteLength: segBytes, maxLineLength: segMax);
        if (seg.dirty) _segmentMetrics[items] = cached;
      }
      totalBytes += cached.byteLength;
      if (cached.maxLineLength > maxLine) maxLine = cached.maxLineLength;
    }
    return (
      byteLength: totalBytes > 0 ? totalBytes - 1 : 0,
      maxLineLength: maxLine,
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopGuard(
      enabled: _dirty || _saving,
      confirm: _confirmLeave,
      child: Scaffold(
        backgroundColor: _previewing ? null : _codeTheme['root']?.backgroundColor,
        appBar: _buildAppBar(),
        body: _buildBody(),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar() {
    return CustomAppBar(
      title: TwoLineText(
        up: widget.args?.title ?? widget.args?.path?.getFileName() ?? libL10n.unknown,
        down: _previewing ? libL10n.preview : libL10n.editor,
      ),
      actions: [
        if (_isMarkdown)
          IconButton(
            icon: Icon(_previewing ? Icons.edit_outlined : Icons.visibility_outlined),
            tooltip: _previewing ? libL10n.edit : libL10n.preview,
            onPressed: _togglePreview,
          ),
        if (!_previewing)
          IconButton(
            icon: const Icon(Icons.search),
            tooltip: libL10n.search,
            onPressed: _loaded ? () => _findController.findMode() : null,
          ),
        // PopupMenuButton<String>(
        //   icon: const Icon(Icons.language),
        //   tooltip: libL10n.language,
        //   onSelected: (value) {
        //     _langCode = value;
        //   },
        //   initialValue: _langCode,
        //   itemBuilder: (BuildContext context) {
        //     return Highlights.all.keys.map((e) {
        //       return PopupMenuItem(
        //         value: e,
        //         child: Text(e),
        //       );
        //     }).toList();
        //   },
        // ),
        if (!_readOnly || _dirty)
          IconButton(
            icon: const Icon(Icons.save),
            tooltip: libL10n.save,
            onPressed: _loaded && !_saving ? _onSave : null,
          )
      ],
    );
  }

  Widget _buildBody() {
    if (!_loaded) return const Center(child: SizedLoading.medium);
    if (_previewing) return _buildPreview();
    // The family is named even when the user chose none: `re_editor` reads a
    // null family as "start at the fallback list", so the first entry would
    // become the editor's font instead of its last resort.
    final bodyMedium = Theme.of(context).textTheme.bodyMedium;
    final rootStyle = _codeTheme['root'];
    final useHighlight = _highlightEnabled;
    final wordWrap = _wordWrapEnabled;
    return CodeEditor(
      style: CodeEditorStyle(
        fontFamily: widget.args?.fontFamily ?? bodyMedium?.fontFamily,
        fontFamilyFallback: bodyMedium?.fontFamilyFallback,
        textColor: rootStyle?.color,
        backgroundColor: rootStyle?.backgroundColor,
        codeTheme: useHighlight
            ? CodeHighlightTheme(
                languages: _rustHighlighter != null ? const {} : _modesMap,
                theme: _codeTheme,
                delegate: _rustHighlighter,
              )
            : null,
      ),
      controller: _controller,
      findController: _findController,
      chunkAnalyzer: const NonCodeChunkAnalyzer(),
      wordWrap: wordWrap,
      maxLengthSingleLineRendering:
          wordWrap ? null : kEditorMaxSingleLineRenderLength,
      focusNode: _focusNode,
      indicatorBuilder: (context, editingController, chunkController, notifier) {
        return Row(
          children: [
            UIs.width7,
            DefaultCodeLineNumber(
              controller: editingController,
              notifier: notifier,
            ),
            UIs.width7,
          ],
        );
      },
      findBuilder: (context, controller, readOnly) => CodeFindPanelView(controller: controller, readOnly: readOnly),
      readOnly: _saving || _readOnly,
      toolbarController: widget.args?.toolbarController ?? (isMobile ? AdaptiveSelectionToolbarController() : null),
    );
  }

  Widget _buildPreview() {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        // The file may come from anywhere, e.g. a remote server.
        child: SimpleMarkdown(data: _controller.text, selectable: true, loadImages: false),
      ),
    );
  }

  void _markLoaded() => setState(() => _loaded = true);

  void _setSaving(bool value) => setState(() => _saving = value);

  void _togglePreview() {
    setState(() => _previewing = !_previewing);
    if (_previewing) {
      _focusNode.unfocus();
    } else {
      _focusNode.requestFocus();
    }
  }
}

extension on _EditorPageState {
  /// Loads the file, or says why it cannot and closes the editor.
  ///
  /// Started from `initState` with nobody awaiting it, so a failure here had
  /// no handler at all: opening a PDF or an image decoded it as UTF-8 in the
  /// worker, and the `FileSystemException` came back as an uncaught error
  /// while the page sat empty.
  Future<void> _setupCtrl() async {
    final path = widget.args?.path;
    final text = widget.args?.text;
    if (path != null) {
      final EditorLoadedFile? content;
      try {
        content = await compute(editorReadCodeLines, path);
      } catch (e, s) {
        Loggers.app.warning('Editor: read $path', e, s);
        _closeWith(libL10n.fail);
        return;
      }
      if (content == null) {
        _closeWith(libL10n.unsupported);
        return;
      }
      if (!mounted) return;
      _contentBytes = content.byteLength;
      _maxLineLength = content.maxLineLength;
      _lineBreak = content.lineBreak;
      if (_isMarkdown && _contentBytes > kEditorHighlightMaxBytes) {
        _previewing = false;
      }
      _controller.value = CodeLineEditingValue(codeLines: content.codeLines);
      _savedLines = _controller.codeLines;
      _comparedLines = _savedLines;
      _markLoaded();
      return;
    }
    // Synchronous, from `initState`: no rebuild needed yet.
    if (text != null) {
      final metrics = measureEditorText(text);
      _contentBytes = metrics.byteLength;
      _maxLineLength = metrics.maxLineLength;
      if (_isMarkdown && _contentBytes > kEditorHighlightMaxBytes) {
        _previewing = false;
      }
      _controller.text = text;
    }
    _savedLines = _controller.codeLines;
    _comparedLines = _savedLines;
    _loaded = true;
  }

  void _closeWith(String message) {
    if (!mounted) return;
    Toast.show(message);
    context.pop();
  }

  /// Writes the text where it came from; false when that failed or was declined.
  Future<bool> _save() async {
    if (_saving) return false;
    _setSaving(true);
    try {
      final savedLines = _controller.codeLines;
      final path = widget.args?.path;
      final EditorPageRet ret;
      if (path != null) {
        final (res, _) = await context.showLoadingSheet(
          fn: () => compute(_writeCodeLinesWorker, (
            path: path,
            lines: savedLines,
            lineBreak: _lineBreak,
          )),
        );
        if (res == null) {
          Toast.error(libL10n.fail);
          return false;
        }
        if (!mounted) return false;
        ret = EditorPageRet(EditorPageRetType.path, path);
      } else {
        ret = EditorPageRet(EditorPageRetType.text, _controller.text);
      }
      final onSave = widget.args?.onSave;
      if (onSave != null && !await onSave(ret)) {
        return false;
      }
      _savedLines = savedLines;
      _comparedLines = null;
      if (mounted) _onChanged();
      return true;
    } finally {
      if (mounted) _setSaving(false);
    }
  }

  void _onSave() async {
    if (!await _save() || !mounted) return;
    if ((widget.args?.closeAfterSave ?? _kCloseAfterSave) && !_dirty) {
      context.pop();
    }
  }

  /// Save and leave, leave without saving, or stay.
  Future<bool> _confirmLeave() async {
    if (_saving) return false;
    // `popSheet`, not `pop`. `showSheet` puts the sheet on the root
    // navigator, while this context's nearest navigator is the one holding
    // the *page* — a different one wherever the editor was pushed inside a
    // pane or a tab.
    final shouldSave = await contextSafe?.showSheet<bool>(
      title: libL10n.attention,
      child: Text(libL10n.actionAndAction(libL10n.save, libL10n.exit)),
      actions: [
        TextButton(
          onPressed: () => contextSafe?.popSheet(false),
          child: Text(libL10n.exitDirectly),
        ),
        TextButton(
          onPressed: () => contextSafe?.popSheet(true),
          child: Text(libL10n.ok),
        ),
      ],
    );
    if (shouldSave == null) return false;
    if (shouldSave) return _save();
    return true;
  }
}

/// Stream-decoded UTF-8 file lines alongside metrics for editor guardrails.
final class EditorLoadedFile {
  final CodeLines codeLines;
  final int byteLength;
  final int maxLineLength;
  final TextLineBreak lineBreak;

  const EditorLoadedFile({
    required this.codeLines,
    required this.byteLength,
    required this.maxLineLength,
    required this.lineBreak,
  });
}

@visibleForTesting
/// Reads [path] in 64 KB UTF-8 chunks directly into [CodeLines], avoiding
/// full-file byte buffers and monolithic joined strings in RAM.
/// Returns `null` when the bytes are not valid UTF-8.
EditorLoadedFile? editorReadCodeLines(String path) {
  const chunkSize = 64 * 1024;
  final raf = File(path).openSync(mode: FileMode.read);
  try {
    final collector = _StreamingLineCollector();
    final byteSink = utf8.decoder.startChunkedConversion(collector);
    final buffer = Uint8List(chunkSize);
    var totalBytes = 0;
    try {
      while (true) {
        final n = raf.readIntoSync(buffer);
        if (n == 0) break;
        totalBytes += n;
        byteSink.addSlice(buffer, 0, n, false);
      }
      byteSink.close();
    } on FormatException {
      return null;
    }
    return EditorLoadedFile(
      codeLines: collector.buildCodeLines(),
      byteLength: totalBytes,
      maxLineLength: collector.maxLineLength,
      lineBreak: collector.lineBreak,
    );
  } finally {
    raf.closeSync();
  }
}

bool _writeCodeLinesWorker(
  ({String path, CodeLines lines, TextLineBreak lineBreak}) req,
) {
  _writeCodeLinesSync(req.path, req.lines, req.lineBreak);
  return true;
}

/// Writes [lines] to [path] in 64 KB UTF-8 chunks inside a background isolate.
///
/// For non-symlink paths in a writable directory, creates an exclusive sibling
/// temp file with restricted `0600` permissions before writing any content,
/// restores the original file's POSIX mode before atomic rename, and cleans up
/// the temp file on failure. Falls back to an in-place chunked write when the
/// target is a symlink, when creating a sibling in the parent directory fails
/// (e.g. writable file inside a non-writable directory), or when POSIX mode
/// preservation cannot be enforced on the temp file.
void _writeCodeLinesSync(
  String path,
  CodeLines lines,
  TextLineBreak lineBreak,
) {
  final target = File(path);
  final existed = target.existsSync();
  final isLink = FileSystemEntity.isLinkSync(path);
  final int? origMode = (!Platform.isWindows && existed)
      ? (target.statSync().mode & 0xFFF)
      : null;

  if (isLink) {
    _writeChunkedSync(path, lines, lineBreak);
    return;
  }

  final tmpPath =
      '$path.fl_tmp_${pid}_${DateTime.now().microsecondsSinceEpoch}';
  final tmpFile = File(tmpPath);
  var tmpCreated = false;
  try {
    // Create the empty sibling exclusively first so no content is ever exposed
    // before restrictive permissions are applied.
    tmpFile.createSync(exclusive: true);
    tmpCreated = true;
  } on FileSystemException {
    // Parent directory may be non-writable even when the existing file itself
    // is writable; fall back to direct in-place write (preserving inode/mode).
    if (existed) {
      _writeChunkedSync(path, lines, lineBreak);
      return;
    }
    rethrow;
  }

  var renamed = false;
  try {
    if (!Platform.isWindows) {
      // Lock down the empty temp file to 0600 before writing any content.
      if (!_chmodSync(tmpPath, 0x180 /* 0600 */)) {
        _deleteQuietly(tmpFile);
        tmpCreated = false;
        if (existed) {
          _writeChunkedSync(path, lines, lineBreak);
          return;
        }
        throw FileSystemException('Failed to restrict temp file mode', tmpPath);
      }
    }

    _writeChunkedSync(tmpPath, lines, lineBreak);

    if (!Platform.isWindows && origMode != null && origMode != 0x180) {
      if (!_chmodSync(tmpPath, origMode)) {
        // Never replace an existing file with broadened/mismatched permissions.
        _deleteQuietly(tmpFile);
        tmpCreated = false;
        _writeChunkedSync(path, lines, lineBreak);
        return;
      }
    }

    tmpFile.renameSync(path);
    renamed = true;
  } catch (_) {
    if (tmpCreated && !renamed) {
      _deleteQuietly(tmpFile);
    }
    rethrow;
  }
}

void _writeChunkedSync(
  String path,
  CodeLines lines,
  TextLineBreak lineBreak,
) {
  const flushThreshold = 64 * 1024;
  final raf = File(path).openSync(mode: FileMode.writeOnly);
  final buf = StringBuffer();
  try {
    final sep = lineBreak.value;
    final total = lines.length;
    var written = 0;
    for (final seg in lines.segments) {
      for (final line in seg.codeLines) {
        written++;
        buf.write(line.asString(0, lineBreak));
        if (written < total) {
          buf.write(sep);
        }
        if (buf.length >= flushThreshold) {
          raf.writeFromSync(utf8.encode(buf.toString()));
          buf.clear();
        }
      }
    }
    if (buf.isNotEmpty) {
      raf.writeFromSync(utf8.encode(buf.toString()));
      buf.clear();
    }
    raf.flushSync();
  } finally {
    raf.closeSync();
  }
}

bool _chmodSync(String path, int mode) {
  final octal = (mode & 0xFFF).toRadixString(8).padLeft(4, '0');
  try {
    final res = Process.runSync('chmod', [octal, path]);
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

void _deleteQuietly(File file) {
  try {
    if (file.existsSync()) file.deleteSync();
  } catch (_) {}
}

final class _StreamingLineCollector extends StringConversionSinkBase {
  static const _kSegmentSize = 256;

  final List<CodeLineSegment> _segments = [];
  List<CodeLine> _currentSeg = [];
  final StringBuffer _lineBuf = StringBuffer();
  var _pendingCr = false;
  var _closed = false;
  var _maxLineLength = 0;
  TextLineBreak? _detectedBreak;

  int get maxLineLength => _maxLineLength;
  TextLineBreak get lineBreak => _detectedBreak ?? TextLineBreak.lf;

  void _emitLine(String text) {
    if (text.length > _maxLineLength) _maxLineLength = text.length;
    _currentSeg.add(CodeLine(text));
    if (_currentSeg.length >= _kSegmentSize) {
      _segments.add(CodeLineSegment.of(codeLines: _currentSeg, dirty: true));
      _currentSeg = [];
    }
  }

  void _finishLine(String chunk, int start, int end) {
    if (_lineBuf.isEmpty) {
      _emitLine(start == end ? '' : chunk.substring(start, end));
    } else {
      if (end > start) {
        _lineBuf.write(chunk.substring(start, end));
      }
      final line = _lineBuf.toString();
      _lineBuf.clear();
      _emitLine(line);
    }
  }

  @override
  void addSlice(String str, int start, int end, bool isLast) {
    if (start == end) {
      if (isLast) close();
      return;
    }
    var i = start;
    if (_pendingCr) {
      _pendingCr = false;
      if (i < end && str.codeUnitAt(i) == 0x0A) {
        _detectedBreak ??= TextLineBreak.crlf;
        i++;
      } else {
        _detectedBreak ??= TextLineBreak.cr;
      }
    }
    var sliceStart = i;
    while (i < end) {
      final unit = str.codeUnitAt(i);
      if (unit == 0x0A) {
        _detectedBreak ??= TextLineBreak.lf;
        _finishLine(str, sliceStart, i);
        i++;
        sliceStart = i;
      } else if (unit == 0x0D) {
        _finishLine(str, sliceStart, i);
        if (i + 1 < end) {
          if (str.codeUnitAt(i + 1) == 0x0A) {
            _detectedBreak ??= TextLineBreak.crlf;
            i += 2;
          } else {
            _detectedBreak ??= TextLineBreak.cr;
            i++;
          }
          sliceStart = i;
        } else {
          _pendingCr = true;
          sliceStart = end;
          break;
        }
      } else {
        i++;
      }
    }
    if (sliceStart < end) {
      _lineBuf.write(str.substring(sliceStart, end));
    }
    if (isLast) {
      close();
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    if (_pendingCr) {
      _pendingCr = false;
      _detectedBreak ??= TextLineBreak.cr;
    }
    final tail = _lineBuf.toString();
    _lineBuf.clear();
    _emitLine(tail);
  }

  CodeLines buildCodeLines() {
    if (_currentSeg.isNotEmpty) {
      _segments.add(CodeLineSegment.of(codeLines: _currentSeg, dirty: true));
      _currentSeg = [];
    }
    if (_segments.isEmpty) {
      return CodeLines.of(const [CodeLine.empty]);
    }
    return CodeLines(_segments);
  }
}

/// Decoded UTF-8 file text alongside metrics used for editor guardrails.
final class EditorFileContent {
  final String text;
  final int byteLength;
  final int maxLineLength;

  const EditorFileContent({
    required this.text,
    required this.byteLength,
    required this.maxLineLength,
  });
}

@visibleForTesting
/// The file as UTF-8 text, or null when it is not text.
///
/// Top-level so it can run in a worker. Bytes and an explicit decode rather
/// than `readAsString`, so "not text" is an answer instead of the same
/// `FileSystemException` a missing file throws.
String? editorReadUtf8(String path) => editorReadFile(path)?.text;

@visibleForTesting
/// Reads [path] as UTF-8 text and computes size/line-length metrics in one pass.
/// Returns `null` when the bytes are not valid UTF-8.
EditorFileContent? editorReadFile(String path) {
  final bytes = File(path).readAsBytesSync();
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    return null;
  }
  return EditorFileContent(
    text: text,
    byteLength: bytes.length,
    maxLineLength: _maxLineLengthOf(text),
  );
}

@visibleForTesting
({int byteLength, int maxLineLength}) measureEditorText(String text) {
  var bytes = 0;
  var maxLen = 0;
  var cur = 0;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit == 0x0A || unit == 0x0D) {
      if (cur > maxLen) maxLen = cur;
      cur = 0;
      bytes += 1;
      continue;
    }
    cur++;
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        i + 1 < text.length &&
        text.codeUnitAt(i + 1) >= 0xDC00 &&
        text.codeUnitAt(i + 1) <= 0xDFFF) {
      bytes += 4;
      cur++;
      i++;
    } else {
      bytes += 3;
    }
  }
  if (cur > maxLen) maxLen = cur;
  return (byteLength: bytes, maxLineLength: maxLen);
}

int _maxLineLengthOf(String text) {
  var maxLen = 0;
  var cur = 0;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit == 0x0A || unit == 0x0D) {
      if (cur > maxLen) maxLen = cur;
      cur = 0;
    } else {
      cur++;
    }
  }
  if (cur > maxLen) maxLen = cur;
  return maxLen;
}
