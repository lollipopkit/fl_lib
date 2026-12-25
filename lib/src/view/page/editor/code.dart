import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/styles/a11y-light.dart';
import 'package:re_highlight/styles/monokai.dart';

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

  /// Whether the file starts with a byte order mark, which is no text of it.
  var _bom = false;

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

  /// Dynamic rendering prefix limit for ultra-long single lines when soft-wrap
  /// is off. Starts at [kEditorMaxSingleLineRenderLength] for instant open and
  /// expands automatically when navigating/searching past the rendered prefix,
  /// or completely when [_revealFullLongLines] is toggled on.
  var _singleLineRenderLimit = kEditorMaxSingleLineRenderLength;
  var _revealFullLongLines = false;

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
      _codeTheme = widget.args?.lightTheme?.theme ?? a11YLightTheme;
    }
    if (!_previewing) _focusNode.requestFocus();
  }

  void _onChanged() {
    // Expand the bounded single-line render window whenever caret/find moves
    // past the currently rendered prefix so omitted markers stay reachable.
    var renderExpanded = false;
    if (_loaded && !_wordWrapEnabled && !_revealFullLongLines) {
      final sel = _controller.selection;
      final maxOffset = sel.baseOffset > sel.extentOffset
          ? sel.baseOffset
          : sel.extentOffset;
      if (maxOffset > _singleLineRenderLimit) {
        const step = kEditorMaxSingleLineRenderLength;
        final nextLimit = ((maxOffset ~/ step) + 2) * step;
        if (nextLimit > _singleLineRenderLimit) {
          _singleLineRenderLimit = nextLimit;
          renderExpanded = true;
        }
      }
    }

    final lines = _controller.codeLines;
    if (identical(lines, _comparedLines)) {
      if (renderExpanded) setState(() {});
      return;
    }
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
    if (dirty != _dirty || guardsChanged || renderExpanded) {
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
        if (!_previewing &&
            _loaded &&
            !_wordWrapEnabled &&
            _maxLineLength > kEditorMaxSingleLineRenderLength)
          IconButton(
            icon: Icon(
              _revealFullLongLines ? Icons.unfold_less : Icons.unfold_more,
            ),
            tooltip: _revealFullLongLines ? libL10n.fold : libL10n.more,
            onPressed: () => setState(() {
              _revealFullLongLines = !_revealFullLongLines;
              if (!_revealFullLongLines) {
                _singleLineRenderLimit = kEditorMaxSingleLineRenderLength;
              }
            }),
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
      maxLengthSingleLineRendering: (wordWrap || _revealFullLongLines)
          ? null
          : _singleLineRenderLimit,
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
      _bom = content.bom;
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
            bom: _bom,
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

  /// The one most lines end with.
  final TextLineBreak lineBreak;

  /// Whether it starts with a byte order mark, which [codeLines] leave out.
  final bool bom;

  const EditorLoadedFile({
    required this.codeLines,
    required this.byteLength,
    required this.maxLineLength,
    required this.lineBreak,
    this.bom = false,
  });
}

@visibleForTesting
/// Reads [path] in 64 KB UTF-8 chunks directly into [CodeLines], avoiding
/// full-file byte buffers and monolithic joined strings in RAM.
/// Returns `null` when the bytes are not valid UTF-8.
EditorLoadedFile? editorReadCodeLines(
  String path, {
  @visibleForTesting int chunkSize = 64 * 1024,
}) {
  assert(chunkSize > 0);
  final raf = File(path).openSync(mode: FileMode.read);
  try {
    final collector = _StreamingLineCollector();
    final byteSink = utf8.decoder.startChunkedConversion(collector);
    final buffer = Uint8List(chunkSize);
    final bomHead = Uint8List(_kBom.length);
    var bomLen = 0;
    var totalBytes = 0;
    try {
      while (true) {
        final n = raf.readIntoSync(buffer);
        if (n == 0) break;
        // The decoder drops it without a word; accumulate across short reads.
        if (bomLen < _kBom.length) {
          final remaining = _kBom.length - bomLen;
          final take = n < remaining ? n : remaining;
          for (var i = 0; i < take; i++) {
            bomHead[bomLen++] = buffer[i];
          }
        }
        totalBytes += n;
        byteSink.addSlice(buffer, 0, n, false);
      }
      byteSink.close();
    } on FormatException {
      return null;
    }
    final bom =
        bomLen == _kBom.length &&
        _kBom.indexed.every((b) => bomHead[b.$1] == b.$2);
    return EditorLoadedFile(
      codeLines: collector.buildCodeLines(),
      byteLength: totalBytes,
      maxLineLength: collector.maxLineLength,
      lineBreak: collector.lineBreak,
      bom: bom,
    );
  } finally {
    raf.closeSync();
  }
}

/// U+FEFF in UTF-8.
const _kBom = [0xEF, 0xBB, 0xBF];

bool _writeCodeLinesWorker(
  ({String path, CodeLines lines, TextLineBreak lineBreak, bool bom}) req,
) {
  editorWriteCodeLinesSync(req.path, req.lines, req.lineBreak, bom: req.bom);
  return true;
}

/// Writes [lines] to [path] in bounded UTF-8 chunks inside a background
/// isolate.
///
/// Strategy:
/// - Symlinks, multi-hard-link files (`nlink > 1`), files with extended ACLs,
///   and Linux files with `user.*` extended attributes (or whose metadata
///   cannot be confirmed) are written in place so the existing inode, linked
///   paths, owner, ACLs, and xattrs stay intact.
/// - Existing targets are verified writable without truncating (`FileMode.append`
///   probe) before attempting atomic replacement; unwritable targets fail
///   without being replaced.
/// - Eligible single-link files create a private (`0700`) staging directory in
///   the target's parent directory (same filesystem), write to an exclusive
///   `0600` staged file inside it, restore original POSIX owner, group
///   ownership, and mode, and atomically `renameSync` into place.
/// - When creating the staging directory/file fails, preserving
///   ownership/group/mode fails, or `renameSync` fails with permission denied
///   (`EACCES`/`EPERM`/Windows `ERROR_ACCESS_DENIED`), falls back to an
///   in-place write only when the existing target is verified writable, keeping
///   the staged file until fallback completes and rethrowing unrelated rename
///   errors.
@visibleForTesting
void editorWriteCodeLinesSync(
  String path,
  CodeLines lines,
  TextLineBreak lineBreak, {
  bool bom = false,
  void Function(String tmpPath)? createTempOverride,
  void Function(String from, String to)? renameOverride,
  ({int nlink, int uid, int gid})? Function(String path)? statMetaOverride,
  bool? Function(String path)? hasAclOverride,
  bool? Function(String path)? hasUserXattrOverride,
  bool Function(String path, int uid, int gid)? chownOverride,
}) {
  final target = File(path);
  final existed = target.existsSync();
  final isLink = FileSystemEntity.isLinkSync(path);
  final statMetaFn = statMetaOverride ?? _posixStatMeta;
  final hasAclFn = hasAclOverride ?? _hasAclSync;
  final hasUserXattrFn = hasUserXattrOverride ?? _hasLinuxUserXattrSync;
  final chownFn = chownOverride ?? _chownSync;

  // Check target writability up front without truncating or modifying it.
  if (existed && !_isWritableWithoutTruncate(path)) {
    throw FileSystemException('Target file is not writable', path);
  }

  if (isLink) {
    _writeChunkedSync(path, lines, lineBreak, bom: bom);
    return;
  }

  int? origMode;
  int? origUid;
  int? origGid;
  if (!Platform.isWindows && existed) {
    origMode = target.statSync().mode & 0xFFF;
    final meta = statMetaFn(path);
    final hasAcl = hasAclFn(path);
    final hasUserXattr = hasUserXattrFn(path);
    // Preserve the existing inode when the destination has multiple hard links,
    // extended ACLs, Linux `user.*` extended attributes, or when any of these
    // cannot be confirmed, so linked paths, ACL grants, and xattrs stay intact.
    if (meta == null ||
        meta.nlink > 1 ||
        hasAcl != false ||
        hasUserXattr != false) {
      _writeChunkedSync(path, lines, lineBreak, bom: bom);
      return;
    }
    origUid = meta.uid;
    origGid = meta.gid;
  }

  Directory? stageDir;
  late final String tmpPath;
  late final File tmpFile;
  var tmpCreated = false;
  try {
    // Create a private staging directory on the same filesystem (`mkdtemp`
    // uses mode 0700 on POSIX) so no other user can access or swap the staged
    // file between creation, chmod, write, and atomic rename.
    stageDir = target.parent.createTempSync('.fl_stage_');
    if (!Platform.isWindows &&
        !Platform.isIOS &&
        !_chmodSync(stageDir.path, 0x1C0 /* 0700 */)) {
      throw FileSystemException(
        'Failed to restrict staging directory mode',
        stageDir.path,
      );
    }
    tmpPath = '${stageDir.path}${Platform.pathSeparator}staged';
    tmpFile = File(tmpPath);
    if (createTempOverride != null) {
      createTempOverride(tmpPath);
    } else {
      tmpFile.createSync(exclusive: true);
    }
    tmpCreated = true;
  } on FileSystemException {
    if (stageDir != null) _deleteDirQuietly(stageDir);
    // Parent directory may be non-writable even when the existing file itself
    // is writable; fall back to direct in-place write (preserving inode/mode).
    if (existed && _isWritableWithoutTruncate(path)) {
      _writeChunkedSync(path, lines, lineBreak, bom: bom);
      return;
    }
    rethrow;
  } catch (_) {
    if (stageDir != null) _deleteDirQuietly(stageDir);
    rethrow;
  }

  var renamed = false;
  try {
    if (!Platform.isWindows) {
      // Lock down the empty temp file to 0600 before writing any content.
      if (!_chmodSync(tmpPath, 0x180 /* 0600 */)) {
        if (existed && _isWritableWithoutTruncate(path)) {
          _writeChunkedSync(path, lines, lineBreak, bom: bom);
          return;
        }
        throw FileSystemException('Failed to restrict temp file mode', tmpPath);
      }
    }

    _writeChunkedSync(tmpPath, lines, lineBreak, bom: bom);

    if (!Platform.isWindows && existed) {
      // Restore original owner, group ownership, and mode before atomic
      // replacement so neither owner/group access nor permissions drift under
      // process umask/uid/gid.
      var metadataOk = true;
      if (origUid != null || origGid != null) {
        final tmpMeta = statMetaFn(tmpPath);
        final needsUid =
            origUid != null && (tmpMeta == null || tmpMeta.uid != origUid);
        final needsGid =
            origGid != null && (tmpMeta == null || tmpMeta.gid != origGid);
        if (needsUid) {
          metadataOk = chownFn(tmpPath, origUid, origGid ?? tmpMeta?.gid ?? -1);
        } else if (needsGid) {
          metadataOk = _chgrpSync(tmpPath, origGid);
        }
      }
      if (metadataOk && origMode != null && origMode != 0x180) {
        metadataOk = _chmodSync(tmpPath, origMode);
      }
      if (!metadataOk) {
        if (_isWritableWithoutTruncate(path)) {
          _writeChunkedSync(path, lines, lineBreak, bom: bom);
          return;
        }
        throw FileSystemException('Failed to preserve file metadata', tmpPath);
      }
    }

    // Re-verify writability immediately before rename without modifying target.
    if (existed && !_isWritableWithoutTruncate(path)) {
      throw FileSystemException('Target file is not writable', path);
    }

    try {
      if (renameOverride != null) {
        renameOverride(tmpPath, path);
      } else {
        tmpFile.renameSync(path);
      }
      renamed = true;
    } on FileSystemException catch (e) {
      if (existed &&
          _isPermissionDenied(e) &&
          _isWritableWithoutTruncate(path)) {
        // Keep temp file intact until the in-place fallback finishes.
        _writeChunkedSync(path, lines, lineBreak, bom: bom);
        return;
      }
      rethrow;
    }
  } finally {
    if (tmpCreated && !renamed) {
      _deleteQuietly(tmpFile);
    }
    _deleteDirQuietly(stageDir);
  }
}

/// Opens [path] with `FileMode.append` (O_WRONLY | O_APPEND, no O_TRUNC) and
/// closes immediately without writing any bytes, verifying OS write permission
/// without truncating or modifying the target.
bool _isWritableWithoutTruncate(String path) {
  try {
    final raf = File(path).openSync(mode: FileMode.append);
    raf.closeSync();
    return true;
  } on FileSystemException {
    return false;
  }
}

bool _isPermissionDenied(FileSystemException e) {
  final code = e.osError?.errorCode;
  if (code == null) return false;
  if (Platform.isWindows) {
    return code == 5 /* ERROR_ACCESS_DENIED */;
  }
  return code == 13 /* EACCES */ || code == 1 /* EPERM */;
}

/// Writes [lines] to [path] using a chunked UTF-8 encoder that flushes in
/// bounded slices (<= 64 KiB) even for megabyte single lines and never splits
/// UTF-16 surrogate pairs across slice boundaries.
void _writeChunkedSync(
  String path,
  CodeLines lines,
  TextLineBreak lineBreak, {
  required bool bom,
}) {
  const maxSliceUnits = 16 * 1024; // <= 48 KiB UTF-8 per slice
  const byteFlushThreshold = 64 * 1024;
  final raf = File(path).openSync(mode: FileMode.writeOnly);
  final pendingBytes = BytesBuilder(copy: false);

  void flushBytes() {
    if (pendingBytes.isEmpty) return;
    raf.writeFromSync(pendingBytes.takeBytes());
  }

  final byteSink = _BufferedByteSink(
    pendingBytes,
    byteFlushThreshold,
    flushBytes,
  );
  final strSink = utf8.encoder.startChunkedConversion(byteSink);
  try {
    if (bom) pendingBytes.add(_kBom);
    final sep = lineBreak.value;
    final total = lines.length;
    var written = 0;
    for (final seg in lines.segments) {
      for (final line in seg.codeLines) {
        written++;
        _addStringSlicesSafely(
          strSink,
          line.asString(0, lineBreak),
          maxSliceUnits,
        );
        if (written < total) {
          strSink.add(sep);
        }
      }
    }
    strSink.close();
    flushBytes();
    raf.flushSync();
  } finally {
    raf.closeSync();
  }
}

void _addStringSlicesSafely(
  StringConversionSink sink,
  String text,
  int maxSliceUnits,
) {
  final len = text.length;
  if (len == 0) return;
  if (len <= maxSliceUnits) {
    sink.add(text);
    return;
  }
  var offset = 0;
  while (offset < len) {
    var end = offset + maxSliceUnits < len ? offset + maxSliceUnits : len;
    // Never split a UTF-16 surrogate pair across slice boundaries.
    if (end < len) {
      final lastUnit = text.codeUnitAt(end - 1);
      if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
        if (end - 1 > offset) {
          end--;
        } else {
          end = offset + 2 <= len ? offset + 2 : len;
        }
      }
    }
    sink.addSlice(text, offset, end, false);
    offset = end;
  }
}

final class _BufferedByteSink extends ByteConversionSinkBase {
  _BufferedByteSink(this._builder, this._threshold, this._flush);

  final BytesBuilder _builder;
  final int _threshold;
  final VoidCallback _flush;

  @override
  void add(List<int> chunk) {
    _builder.add(chunk);
    if (_builder.length >= _threshold) {
      _flush();
    }
  }

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    if (end > start) {
      _builder.add(chunk.sublist(start, end));
      if (_builder.length >= _threshold) {
        _flush();
      }
    }
    if (isLast) close();
  }

  @override
  void close() => _flush();
}

({int nlink, int uid, int gid})? _posixStatMeta(String path) {
  try {
    final abs = File(path).absolute.path;
    final args = (Platform.isMacOS || Platform.isIOS)
        ? ['-f', '%l %u %g', abs]
        : ['-c', '%h %u %g', abs];
    final res = Process.runSync('stat', args);
    if (res.exitCode != 0) return null;
    final parts = (res.stdout as String).trim().split(RegExp(r'\s+'));
    if (parts.length < 3) return null;
    final nlink = int.tryParse(parts[0]);
    final uid = int.tryParse(parts[1]);
    final gid = int.tryParse(parts[2]);
    if (nlink == null || uid == null || gid == null) return null;
    return (nlink: nlink, uid: uid, gid: gid);
  } catch (_) {
    return null;
  }
}

/// Returns `true` when [path] has an extended ACL (e.g. named-user ACL),
/// `false` when confirmed absent, or `null` if ACL status cannot be queried.
bool? _hasAclSync(String path) {
  try {
    final abs = File(path).absolute.path;
    final isDarwin = Platform.isMacOS || Platform.isIOS;
    final res = Process.runSync('ls', [isDarwin ? '-led' : '-ld', '--', abs]);
    if (res.exitCode != 0) return null;
    return parseLsAclStatus(res.stdout as String, isDarwin: isDarwin);
  } catch (_) {
    return null;
  }
}

final _kPosixModePrefixRe = RegExp(r'^[bcdlpsD-][rwxstST-]{9}');

/// Parses `ls -led` (Darwin) or `ls -ld` (Linux/POSIX) output into confirmed
/// ACL presence (`true`), confirmed absence (`false`), or unknown (`null`).
@visibleForTesting
bool? parseLsAclStatus(String output, {required bool isDarwin}) {
  final lines = output
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  if (lines.isEmpty) return null;
  final modeToken = lines.first.split(RegExp(r'\s+')).first;
  if (!_kPosixModePrefixRe.hasMatch(modeToken) || modeToken.length > 11) {
    return null;
  }
  final suffix = modeToken.length == 11 ? modeToken[10] : '';
  if (suffix == '+') return true;
  if (suffix == '?') return null;
  if (isDarwin) {
    if (suffix.isNotEmpty && suffix != '@') return null;
    return lines.length > 1;
  }
  // On Linux/GNU coreutils, `.` marks an SELinux context with no ACL; any
  // other 11th character is unknown and must fail closed.
  if (suffix.isNotEmpty && suffix != '.') return null;
  return false;
}

bool _chownSync(String path, int uid, int gid) {
  try {
    final spec = gid >= 0 ? '$uid:$gid' : '$uid';
    final res = Process.runSync('chown', [spec, File(path).absolute.path]);
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

bool _chgrpSync(String path, int gid) {
  try {
    final res = Process.runSync('chgrp', ['$gid', File(path).absolute.path]);
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

bool _chmodSync(String path, int mode) {
  final octal = (mode & 0xFFF).toRadixString(8).padLeft(4, '0');
  try {
    final res = Process.runSync('chmod', [octal, File(path).absolute.path]);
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

void _deleteDirQuietly(Directory dir) {
  try {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  } catch (_) {}
}

typedef _LinuxListXattrNative =
    ffi.IntPtr Function(
      ffi.Pointer<ffi.Uint8> path,
      ffi.Pointer<ffi.Uint8> list,
      ffi.Size size,
    );
typedef _LinuxListXattrDart =
    int Function(
      ffi.Pointer<ffi.Uint8> path,
      ffi.Pointer<ffi.Uint8> list,
      int size,
    );
typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.Size size);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int size);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Uint8> ptr);
typedef _ErrnoLocNative = ffi.Pointer<ffi.Int32> Function();
typedef _ErrnoLocDart = ffi.Pointer<ffi.Int32> Function();

final _linuxXattrFns = _loadLinuxXattrFns();

({
  _LinuxListXattrDart listxattr,
  _MallocDart malloc,
  _FreeDart free,
  _ErrnoLocDart? errnoLoc,
})?
_loadLinuxXattrFns() {
  if (!Platform.isLinux) return null;
  try {
    final lib = ffi.DynamicLibrary.process();
    final listxattr = lib.lookupFunction<_LinuxListXattrNative, _LinuxListXattrDart>(
      'listxattr',
    );
    final malloc = lib.lookupFunction<_MallocNative, _MallocDart>('malloc');
    final free = lib.lookupFunction<_FreeNative, _FreeDart>('free');
    _ErrnoLocDart? errnoLoc;
    try {
      errnoLoc = lib.lookupFunction<_ErrnoLocNative, _ErrnoLocDart>(
        '__errno_location',
      );
    } catch (_) {
      try {
        errnoLoc = lib.lookupFunction<_ErrnoLocNative, _ErrnoLocDart>('__errno');
      } catch (_) {}
    }
    return (
      listxattr: listxattr,
      malloc: malloc,
      free: free,
      errnoLoc: errnoLoc,
    );
  } catch (_) {
    return null;
  }
}

/// Returns `true` when [path] on Linux has any `user.*` extended attribute,
/// `false` when confirmed absent (or unsupported on the filesystem / non-Linux),
/// or `null` when inspection fails (fail-closed to in-place write).
bool? _hasLinuxUserXattrSync(String path) {
  if (!Platform.isLinux) return false;
  final fns = _linuxXattrFns;
  if (fns == null) return null;
  final pathBytes = utf8.encode(File(path).absolute.path);
  final pathPtr = fns.malloc(pathBytes.length + 1);
  if (pathPtr == ffi.nullptr) return null;
  ffi.Pointer<ffi.Uint8> bufPtr = ffi.nullptr;
  try {
    final dst = pathPtr.asTypedList(pathBytes.length + 1);
    dst.setRange(0, pathBytes.length, pathBytes);
    dst[pathBytes.length] = 0;

    // Retry up to 3 times if another writer adds xattrs between sizing and read
    // (ERANGE = 34).
    for (var attempt = 0; attempt < 3; attempt++) {
      final size = fns.listxattr(pathPtr, ffi.nullptr, 0);
      if (size == 0) return false;
      if (size < 0) {
        final err = fns.errnoLoc?.call().value;
        // ENOTSUP/EOPNOTSUPP (95) or ENODATA (61) means xattrs are unsupported or absent.
        if (err == 95 || err == 61) return false;
        return null;
      }

      if (bufPtr != ffi.nullptr) {
        fns.free(bufPtr);
        bufPtr = ffi.nullptr;
      }
      bufPtr = fns.malloc(size);
      if (bufPtr == ffi.nullptr) return null;
      final actual = fns.listxattr(pathPtr, bufPtr, size);
      if (actual < 0) {
        final err = fns.errnoLoc?.call().value;
        if (err == 34 /* ERANGE */) continue;
        if (err == 95 || err == 61) return false;
        return null;
      }
      if (actual == 0) return false;
      return containsLinuxUserXattr(bufPtr.asTypedList(actual));
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    if (bufPtr != ffi.nullptr) fns.free(bufPtr);
    fns.free(pathPtr);
  }
}

/// Parses a NUL-separated Linux `listxattr(2)` buffer and returns whether any
/// attribute belongs to the `user.*` namespace.
@visibleForTesting
bool containsLinuxUserXattr(Uint8List rawNames) {
  var start = 0;
  for (var i = 0; i <= rawNames.length; i++) {
    if (i == rawNames.length || rawNames[i] == 0) {
      if (i - start >= 5 &&
          rawNames[start] == 0x75 /* u */ &&
          rawNames[start + 1] == 0x73 /* s */ &&
          rawNames[start + 2] == 0x65 /* e */ &&
          rawNames[start + 3] == 0x72 /* r */ &&
          rawNames[start + 4] == 0x2E /* . */) {
        return true;
      }
      start = i + 1;
    }
  }
  return false;
}

final class _StreamingLineCollector extends StringConversionSinkBase {
  static const _kSegmentSize = 256;

  final List<CodeLineSegment> _segments = [];
  List<CodeLine> _currentSeg = [];
  final StringBuffer _lineBuf = StringBuffer();
  var _pendingCr = false;
  var _closed = false;
  var _maxLineLength = 0;
  var _lf = 0;
  var _crlf = 0;
  var _cr = 0;

  int get maxLineLength => _maxLineLength;

  /// The one there is most of: a stray one, the first line's say, does not
  /// decide for the others.
  TextLineBreak get lineBreak => _lf >= _crlf && _lf >= _cr
      ? TextLineBreak.lf
      : _crlf >= _cr
      ? TextLineBreak.crlf
      : TextLineBreak.cr;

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
        _crlf++;
        i++;
      } else {
        _cr++;
      }
    }
    var sliceStart = i;
    while (i < end) {
      final unit = str.codeUnitAt(i);
      if (unit == 0x0A) {
        _lf++;
        _finishLine(str, sliceStart, i);
        i++;
        sliceStart = i;
      } else if (unit == 0x0D) {
        _finishLine(str, sliceStart, i);
        if (i + 1 < end) {
          if (str.codeUnitAt(i + 1) == 0x0A) {
            _crlf++;
            i += 2;
          } else {
            _cr++;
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
      _cr++;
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
