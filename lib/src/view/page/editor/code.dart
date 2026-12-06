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

/// Above this byte size, `re_highlight` degrades super-linearly and is
/// automatically disabled in favor of plain text rendering.
const kEditorHighlightMaxBytes = 512 * 1024;

/// Above this single-line character count, regex-based syntax highlighting can
/// stall on minified bundles and is automatically disabled.
const kEditorHighlightMaxLineLength = 4096;

/// Above this single-line character count, soft-wrapping causes severe per-key
/// relayout stalls in `re_editor` and is automatically disabled.
const kEditorSoftWrapMaxLineLength = 8192;

/// Above this single-line character count, interactive editing in `re_editor`
/// can block the UI thread; the editor opens in read-only mode instead.
const kEditorEditableMaxLineLength = 64 * 1024;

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

  /// Snapshot of what was last read or written: shares immutable line segments
  /// with [_controller.codeLines] so dirty checks neither duplicate the full
  /// file in RAM nor rejoin the document on every keystroke.
  CodeLines? _savedLines;
  var _dirty = false;
  var _saving = false;

  /// Measured when the document loads and incrementally updated per modified
  /// `CodeLineSegment` on edits to guard against syntax-highlighting and
  /// long-line relayout stalls on large or minified files.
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
    _focusNode.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // Not lazy: in preview nothing reads it before `dispose`, which would then
    // create it on the already disposed [_controller].
    _findController = CodeFindController(_controller);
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
    final dirty = _loaded && !_codeLinesEqual(lines, _savedLines);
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
      // Only `dirty: true` segments are frozen/copy-on-write in `re_editor`;
      // mutable (`dirty: false`) segments must be re-measured each edit.
      var cached = seg.dirty ? _segmentMetrics[seg] : null;
      if (cached == null) {
        var segBytes = 0;
        var segMax = 0;
        final items = seg.codeLines;
        for (var i = 0; i < items.length; i++) {
          final text = items[i].text;
          final m = measureEditorText(text);
          segBytes += m.byteLength + 1; // +1 for line break
          if (m.maxLineLength > segMax) segMax = m.maxLineLength;
        }
        cached = (byteLength: segBytes, maxLineLength: segMax);
        if (seg.dirty) _segmentMetrics[seg] = cached;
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
    return CodeEditor(
      style: CodeEditorStyle(
        fontFamily: widget.args?.fontFamily ?? bodyMedium?.fontFamily,
        fontFamilyFallback: bodyMedium?.fontFamilyFallback,
        textColor: rootStyle?.color,
        backgroundColor: rootStyle?.backgroundColor,
        codeTheme: useHighlight
            ? CodeHighlightTheme(
                languages: _modesMap,
                theme: _codeTheme,
              )
            : null,
      ),
      controller: _controller,
      findController: _findController,
      chunkAnalyzer: const NonCodeChunkAnalyzer(),
      wordWrap: _wordWrapEnabled,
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
      final EditorFileContent? content;
      try {
        content = await compute(editorReadFile, path);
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
      if (_isMarkdown && _contentBytes > kEditorHighlightMaxBytes) {
        _previewing = false;
      }
      _controller.text = content.text;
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
      final text = _controller.text;
      final path = widget.args?.path;
      final EditorPageRet ret;
      if (path != null) {
        final (res, _) = await context.showLoadingSheet(
          fn: () => File(path).writeAsString(text),
        );
        if (res == null) {
          Toast.error(libL10n.fail);
          return false;
        }
        if (!mounted) return false;
        ret = EditorPageRet(EditorPageRetType.path, path);
      } else {
        ret = EditorPageRet(EditorPageRetType.text, text);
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

/// Linear-time equality check over [CodeLines] segments.
///
/// `re_editor`'s `CodeLines.equals` falls back to indexed `this[i] != other[i]`
/// when segment boundaries shift after inserting/deleting lines, which degrades
/// to O(N^2) on large files. Walking both segment lists with two cursors skips
/// shared segments in O(1) and compares shifted segments in O(N).
bool _codeLinesEqual(CodeLines a, CodeLines? b) {
  if (b == null) return false;
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  if (a.isEmpty) return true;
  if (a.first != b.first || a.last != b.last) return false;

  final segsA = a.segments;
  final segsB = b.segments;
  var sa = 0;
  var ia = 0;
  var sb = 0;
  var ib = 0;

  while (sa < segsA.length && sb < segsB.length) {
    final listA = segsA[sa].codeLines;
    final listB = segsB[sb].codeLines;
    if (ia == 0 && ib == 0 && identical(listA, listB)) {
      sa++;
      sb++;
      continue;
    }
    if (ia >= listA.length) {
      sa++;
      ia = 0;
      continue;
    }
    if (ib >= listB.length) {
      sb++;
      ib = 0;
      continue;
    }
    if (listA[ia] != listB[ib]) return false;
    ia++;
    ib++;
  }
  return true;
}
