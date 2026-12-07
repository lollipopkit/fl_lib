//! `fl_highlight` for Dart: stateful incremental syntax highlighting sessions
//! backed by pure-Rust `syntect` + `two-face`.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use fl_highlight::CatchUpStep;
use flutter_rust_bridge::frb;

/// highlight.js class names indexed by `scope_id` (`0` = plain / unstyled).
#[frb(sync)]
pub fn highlight_scope_names() -> Vec<String> {
    fl_highlight::SCOPE_NAMES
        .iter()
        .map(|s| (*s).to_string())
        .collect()
}

/// Returns true if a non-plaintext grammar exists for [language_hint]
/// (a `ProgLang` name, extension, or filename).
#[frb(sync)]
pub fn highlight_supports_language(language_hint: String) -> bool {
    fl_highlight::resolve_syntax(&language_hint).is_some()
}

/// Pre-initializes the global syntax set on a background worker thread so
/// opening the first editor never deserializes grammars on the UI thread.
pub fn highlight_warmup() {
    let _ = fl_highlight::syntax_set();
}

/// Stateful incremental syntax highlighter for a single open document.
#[frb(opaque)]
pub struct CodeHighlightSession {
    inner: Mutex<fl_highlight::HighlightSession>,
    cancelled: AtomicBool,
    ui_waiting: AtomicBool,
}

impl CodeHighlightSession {
    fn with_ui_lock<R>(&self, f: impl FnOnce(&mut fl_highlight::HighlightSession) -> R) -> R {
        self.ui_waiting.store(true, Ordering::Release);
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        self.ui_waiting.store(false, Ordering::Release);
        f(&mut guard)
    }

    /// Creates a new highlighting session for [language_hint].
    #[frb(sync)]
    pub fn new(language_hint: String) -> CodeHighlightSession {
        Self {
            inner: Mutex::new(fl_highlight::HighlightSession::new(&language_hint)),
            cancelled: AtomicBool::new(false),
            ui_waiting: AtomicBool::new(false),
        }
    }

    /// Signals any in-flight background checkpoint catch-up to stop promptly.
    #[frb(sync)]
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }

    /// Returns true if a non-plaintext grammar is active.
    #[frb(sync)]
    pub fn has_syntax(&self) -> bool {
        self.with_ui_lock(|s| s.has_syntax())
    }

    /// Returns the matched grammar name, or empty string for plaintext.
    #[frb(sync)]
    pub fn syntax_name(&self) -> String {
        self.with_ui_lock(|s| s.syntax_name().to_string())
    }

    /// Returns true when a far jump rendered approximately and exact
    /// checkpoints are pending background catch-up.
    #[frb(sync)]
    pub fn has_pending_checkpoints(&self) -> bool {
        self.with_ui_lock(|s| s.has_pending_checkpoints())
    }

    /// Switches the grammar while retaining the current document lines.
    #[frb(sync)]
    pub fn set_language(&self, language_hint: String) -> bool {
        self.with_ui_lock(|s| s.set_language(&language_hint))
    }

    /// Replaces the entire document from a single `\n`-delimited text buffer,
    /// avoiding per-line FFI string marshalling on large file open.
    #[frb(sync)]
    pub fn set_text(&self, text: String) {
        self.with_ui_lock(|s| s.set_text(&text));
    }

    /// Splits and installs a `\n`-delimited document on a background worker
    /// thread so large initial loads never block Flutter's UI isolate.
    pub fn set_text_async(&self, text: String) {
        if self.cancelled.load(Ordering::Acquire) {
            return;
        }
        let lines: Vec<String> = text.split('\n').map(str::to_owned).collect();
        if self.cancelled.load(Ordering::Acquire) {
            return;
        }
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if self.cancelled.load(Ordering::Acquire) {
            return;
        }
        guard.set_lines(lines);
    }

    /// Replaces the entire document line buffer.
    #[frb(sync)]
    pub fn set_lines(&self, lines: Vec<String>) {
        self.with_ui_lock(|s| s.set_lines(lines));
    }

    /// Applies an incremental edit replacing `[start_line, old_end_line)` with
    /// [new_lines]. Preserves all parse-state checkpoints before [start_line].
    #[frb(sync)]
    pub fn apply_edit(&self, start_line: u32, old_end_line: u32, new_lines: Vec<String>) {
        self.with_ui_lock(|s| {
            s.apply_edit(start_line as usize, old_end_line as usize, new_lines)
        });
    }

    /// Highlights a single line, returning flat `[utf16_start, utf16_end, scope_id, ...]`.
    /// When [max_utf16_len] > 0, tokenization stops at that UTF-16 code-unit offset.
    #[frb(sync)]
    pub fn highlight_line(&self, line_index: u32, max_utf16_len: u32) -> Vec<u32> {
        self.with_ui_lock(|s| s.highlight_line(line_index as usize, max_utf16_len as usize))
    }

    /// Highlights `[start_line, start_line + count)` in one FFI call.
    #[frb(sync)]
    pub fn highlight_range(
        &self,
        start_line: u32,
        count: u32,
        max_utf16_len: u32,
    ) -> Vec<Vec<u32>> {
        self.with_ui_lock(|s| {
            s.highlight_range(
                start_line as usize,
                count as usize,
                max_utf16_len as usize,
            )
        })
    }

    /// Advances exact checkpoints on a background worker thread in cooperative
    /// 256-line slices, yielding whenever the UI thread is waiting or when
    /// [cancel] has been called.
    /// Returns `true` if catch-up completed and visible lines should repaint.
    pub fn catch_up_checkpoints(&self) -> bool {
        let start_gen = {
            if self.cancelled.load(Ordering::Acquire) {
                return false;
            }
            self.inner
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .generation()
        };
        loop {
            if self.cancelled.load(Ordering::Acquire) {
                return false;
            }
            if self.ui_waiting.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_millis(1));
                continue;
            }
            let step = {
                let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                if self.cancelled.load(Ordering::Acquire) || guard.generation() != start_gen {
                    return false;
                }
                guard.advance_checkpoints_batch(256)
            };
            match step {
                CatchUpStep::MoreWork => {
                    if self.ui_waiting.load(Ordering::Acquire) {
                        std::thread::sleep(Duration::from_millis(1));
                    } else {
                        std::thread::yield_now();
                    }
                }
                CatchUpStep::Completed => return !self.cancelled.load(Ordering::Acquire),
                CatchUpStep::Idle => return false,
            }
        }
    }
}
