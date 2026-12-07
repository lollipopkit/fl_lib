import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:fl_lib/src/core/rust.dart';
import 'package:fl_lib/src/rust/api/highlight.dart' as rust_hl;
import 'package:flutter/foundation.dart';
import 'package:re_editor/re_editor.dart';

/// Maximum number of per-line decoded span lists cached on the Dart side.
const _kMaxDartSpanCache = 512;

/// Hard fallback per-line UTF-16 highlight bound when the caller passes
/// `maxLength == null`, preventing megabyte single-line tokenization stalls.
const _kDefaultMaxHighlightUtf16 = 4096;

/// Above this segment count (~512 lines) or single-line UTF-16 length, initial
/// document preparation and Rust installation run off the UI isolate so the
/// editor's first layout stays non-blocking.
const _kAsyncInitSegmentsThreshold = 2;
const _kAsyncInitLineLenThreshold = 16 * 1024;

String _joinCodeLinesWorker(CodeLines lines) =>
    lines.asString(TextLineBreak.lf, false);

/// Incremental [CodeHighlightDelegate] backed by `fl_lib`'s pure-Rust
/// `syntect` + `two-face` engine ([rust_hl.CodeHighlightSession]).
///
/// Diffs updated [CodeLines] at the [CodeLineSegment] level so single-line
/// edits in multi-megabyte documents transfer only the modified line(s) across
/// FFI, while Rust preserves sparse parse-state checkpoints up to the edit.
class RustCodeHighlightDelegate extends CodeHighlightDelegate {
  static List<String>? _scopeNames;

  final rust_hl.CodeHighlightSession _session;
  final String syntaxName;
  final LinkedHashMap<int, _CachedLineSpans> _cache = LinkedHashMap();

  CodeLines? _lastLines;
  CodeLines? _pendingTargetLines;
  bool _sessionReady = false;
  int _initEpoch = 0;
  bool _disposed = false;
  bool _catchUpScheduled = false;
  bool _catchUpRunning = false;

  RustCodeHighlightDelegate._(this._session, this.syntaxName);

  /// Creates a Rust-backed delegate for [languageHint] (a `ProgLang` name,
  /// file extension, or filename), or returns `null` when native Rust is not
  /// initialized or no non-plaintext grammar matches.
  static RustCodeHighlightDelegate? tryCreate(String? languageHint) {
    if (!FlRust.ready || languageHint == null || languageHint.isEmpty) {
      return null;
    }
    final session = rust_hl.CodeHighlightSession(languageHint: languageHint);
    if (!session.hasSyntax()) {
      session.dispose();
      return null;
    }
    _scopeNames ??= rust_hl.highlightScopeNames();
    return RustCodeHighlightDelegate._(session, session.syntaxName());
  }

  /// Synchronizes [lines] into the Rust session using an O(changed lines)
  /// segment diff when a previous snapshot exists.
  ///
  /// For large initial documents, joining and installing lines runs off the UI
  /// isolate so the editor's first layout never stalls; once ready, any edits
  /// made in the meantime are reconciled and listeners are notified.
  @override
  void syncDocument(CodeLines lines) {
    if (_disposed) return;

    if (!_sessionReady) {
      if (identical(_pendingTargetLines, lines)) return;
      final isFirstInit = _pendingTargetLines == null;
      _pendingTargetLines = lines;

      if (isFirstInit && !_shouldInitAsync(lines)) {
        _session.setText(text: lines.asString(TextLineBreak.lf, false));
        _cache.clear();
        _lastLines = lines;
        _pendingTargetLines = null;
        _sessionReady = true;
        return;
      }

      if (isFirstInit) {
        _startAsyncInitialSync(lines);
      }
      return;
    }

    final prev = _lastLines;
    if (identical(prev, lines)) return;
    if (prev == null) {
      _session.setText(text: lines.asString(TextLineBreak.lf, false));
      _cache.clear();
      _lastLines = lines;
      return;
    }

    final diff = diffCodeLinesForHighlight(prev, lines);
    _lastLines = lines;
    if (diff == null) return;

    _session.applyEdit(
      startLine: diff.startLine,
      oldEndLine: diff.oldEndLine,
      newLines: diff.newLines,
    );
    _cache.removeWhere((lineIndex, _) => lineIndex >= diff.startLine);
  }

  static bool _shouldInitAsync(CodeLines lines) {
    if (lines.segments.length > _kAsyncInitSegmentsThreshold) return true;
    for (final seg in lines.segments) {
      for (final line in seg.codeLines) {
        if (line.length > _kAsyncInitLineLenThreshold) return true;
      }
    }
    return false;
  }

  void _startAsyncInitialSync(CodeLines initialLines) {
    final epoch = ++_initEpoch;
    unawaited(() async {
      final joined = await compute(_joinCodeLinesWorker, initialLines);
      if (_disposed || epoch != _initEpoch) return;
      await _session.setTextAsync(text: joined);
      if (_disposed || epoch != _initEpoch) return;

      final latest = _pendingTargetLines;
      _pendingTargetLines = null;
      _lastLines = initialLines;
      _sessionReady = true;
      _cache.clear();

      // Reconcile any edits that arrived while initial sync was in flight.
      if (latest != null && !identical(latest, initialLines)) {
        final diff = diffCodeLinesForHighlight(initialLines, latest);
        _lastLines = latest;
        if (diff != null) {
          _session.applyEdit(
            startLine: diff.startLine,
            oldEndLine: diff.oldEndLine,
            newLines: diff.newLines,
          );
        }
      }
      notifyListeners();
    }().catchError((Object _) {
      if (!_disposed && epoch == _initEpoch) {
        _pendingTargetLines = null;
      }
    }));
  }

  @override
  List<CodeHighlightSpan>? highlightLine(
    int lineIndex,
    String lineText, {
    int? maxLength,
  }) {
    if (_disposed || !_sessionReady) return null;
    final limit = maxLength ?? _kDefaultMaxHighlightUtf16;

    final cached = _cache.remove(lineIndex);
    if (cached != null &&
        cached.limit == limit &&
        identical(cached.text, lineText)) {
      _cache[lineIndex] = cached;
      return cached.spans;
    }

    final raw = _session.highlightLine(
      lineIndex: lineIndex,
      maxUtf16Len: limit,
    );
    final spans = _decodeFlatSpans(raw);
    _cache[lineIndex] = _CachedLineSpans(limit, lineText, spans);
    while (_cache.length > _kMaxDartSpanCache) {
      _cache.remove(_cache.keys.first);
    }
    if (!_catchUpScheduled && !_catchUpRunning && _session.hasPendingCheckpoints()) {
      _scheduleCatchUp();
    }
    return spans;
  }

  void _scheduleCatchUp() {
    if (_disposed || _catchUpScheduled || _catchUpRunning) return;
    _catchUpScheduled = true;
    // Defer until after the current layout/paint pass so the background worker
    // never contends on the session mutex with the remaining visible lines.
    Timer.run(() {
      _catchUpScheduled = false;
      if (_disposed || _catchUpRunning) return;
      if (!_session.hasPendingCheckpoints()) return;
      _catchUpRunning = true;
      _session.catchUpCheckpoints().then((completed) {
        _catchUpRunning = false;
        if (_disposed) return;
        if (completed) {
          _cache.clear();
          notifyListeners();
        } else if (_session.hasPendingCheckpoints()) {
          _scheduleCatchUp();
        }
      }).catchError((Object _) {
        _catchUpRunning = false;
      });
    });
  }

  List<CodeHighlightSpan> _decodeFlatSpans(Uint32List raw) {
    if (raw.isEmpty) return const [];
    final names = _scopeNames ?? const <String>[];
    final count = raw.length ~/ 3;
    final out = List<CodeHighlightSpan>.generate(count, (i) {
      final base = i * 3;
      final scopeId = raw[base + 2];
      final className = scopeId > 0 && scopeId < names.length
          ? names[scopeId]
          : null;
      return CodeHighlightSpan(raw[base], raw[base + 1], className);
    }, growable: false);
    return out;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _initEpoch++;
    _sessionReady = false;
    _cache.clear();
    _lastLines = null;
    _pendingTargetLines = null;
    _session.cancel();
    _session.dispose();
    super.dispose();
  }
}

final class _CachedLineSpans {
  final int limit;
  final String text;
  final List<CodeHighlightSpan> spans;

  const _CachedLineSpans(this.limit, this.text, this.spans);
}

/// Minimal line-range diff between two [CodeLines] snapshots.
@visibleForTesting
final class HighlightLineDiff {
  final int startLine;
  final int oldEndLine;
  final List<String> newLines;

  const HighlightLineDiff({
    required this.startLine,
    required this.oldEndLine,
    required this.newLines,
  });
}

/// Computes the minimal `(startLine, oldEndLine, newLines)` edit transforming
/// [prev] into [next], skipping identical copy-on-write [CodeLineSegment]s in
/// O(segments). Returns `null` when both snapshots have identical line text.
@visibleForTesting
HighlightLineDiff? diffCodeLinesForHighlight(CodeLines prev, CodeLines next) {
  final prevSegs = prev.segments;
  final nextSegs = next.segments;
  final oldTotal = prev.length;
  final newTotal = next.length;

  var startSeg = 0;
  var prefixLines = 0;
  final minSegs = prevSegs.length < nextSegs.length
      ? prevSegs.length
      : nextSegs.length;
  while (startSeg < minSegs &&
      nextSegs[startSeg].dirty &&
      identical(prevSegs[startSeg].codeLines, nextSegs[startSeg].codeLines)) {
    prefixLines += prevSegs[startSeg].length;
    startSeg++;
  }

  var prevEndSeg = prevSegs.length;
  var nextEndSeg = nextSegs.length;
  var suffixLines = 0;
  while (prevEndSeg > startSeg &&
      nextEndSeg > startSeg &&
      nextSegs[nextEndSeg - 1].dirty &&
      identical(
        prevSegs[prevEndSeg - 1].codeLines,
        nextSegs[nextEndSeg - 1].codeLines,
      )) {
    suffixLines += prevSegs[prevEndSeg - 1].length;
    prevEndSeg--;
    nextEndSeg--;
  }

  if (startSeg == prevEndSeg && startSeg == nextEndSeg) {
    return null;
  }

  final oldMid = _collectSegmentTexts(prevSegs, startSeg, prevEndSeg);
  final newMid = _collectSegmentTexts(nextSegs, startSeg, nextEndSeg);

  var p = 0;
  while (p < oldMid.length && p < newMid.length && oldMid[p] == newMid[p]) {
    p++;
  }
  var q = 0;
  while (q < oldMid.length - p &&
      q < newMid.length - p &&
      oldMid[oldMid.length - 1 - q] == newMid[newMid.length - 1 - q]) {
    q++;
  }

  final startLine = prefixLines + p;
  final oldEndLine = oldTotal - suffixLines - q;
  final newSliceEnd = newMid.length - q;
  if (startLine == oldEndLine && p == newSliceEnd) {
    return null;
  }

  final newLines = newSliceEnd > p
      ? newMid.sublist(p, newSliceEnd)
      : const <String>[];
  assert(oldTotal - (oldEndLine - startLine) + newLines.length == newTotal);
  return HighlightLineDiff(
    startLine: startLine,
    oldEndLine: oldEndLine,
    newLines: newLines,
  );
}

List<String> _collectSegmentTexts(
  List<CodeLineSegment> segments,
  int start,
  int end,
) {
  final out = <String>[];
  for (var s = start; s < end; s++) {
    for (final line in segments[s].codeLines) {
      out.add(line.text);
    }
  }
  return out;
}
