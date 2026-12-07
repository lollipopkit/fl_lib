//! Incremental syntax highlighter for large code files.
//!
//! Uses pure-Rust `syntect` (`regex-fancy`) with `two-face`'s extended syntax
//! set (150+ languages, zero C dependencies). Maintains sparse parse-state
//! checkpoints every [`CHECKPOINT_INTERVAL`] lines and a hot sequential cursor
//! so rendering a viewport of visible lines or editing a single line in a
//! multi-megabyte file parses only O(visible lines) work.
//!
//! When the viewport jumps far past the furthest computed checkpoint (beyond
//! [`MAX_SYNC_ADVANCE_LINES`]), [`HighlightSession::highlight_line`] renders
//! immediately from a fresh approximate state so the UI thread never stalls,
//! while [`HighlightSession::advance_checkpoints_batch`] catches up exact
//! parse states cooperatively on a background thread.

use std::collections::HashMap;
use std::sync::OnceLock;

use syntect::parsing::{
    ParseState, Scope, ScopeStack, ScopeStackOp, SyntaxReference, SyntaxSet,
};

/// Store a `(ParseState, ScopeStack)` checkpoint every N lines.
const CHECKPOINT_INTERVAL: usize = 64;

/// Maximum number of uncheckpointed lines parsed synchronously on the UI
/// thread during a jump; larger jumps render immediately using an approximate
/// local state and schedule background checkpoint catch-up.
const MAX_SYNC_ADVANCE_LINES: usize = 512;

/// Maximum per-line cached span entries before pruning.
const MAX_LINE_CACHE: usize = 512;

/// Upper bound (in UTF-8 bytes) parsed per line when advancing intermediate
/// checkpoints so a single megabyte minified line never stalls scrolling.
const MAX_CHECKPOINT_LINE_BYTES: usize = 16 * 1024;

/// highlight.js class names indexed by `scope_id` (`0` = unstyled).
pub const SCOPE_NAMES: &[&str] = &[
    "",               // 0: plain / unstyled
    "comment",        // 1
    "keyword",        // 2
    "string",         // 3
    "number",         // 4
    "literal",        // 5
    "title",          // 6
    "built_in",       // 7
    "type",           // 8
    "attr",           // 9
    "meta",           // 10
    "variable",       // 11
    "params",         // 12
    "tag",            // 13
    "name",           // 14
    "attribute",      // 15
    "symbol",         // 16
    "section",        // 17
    "regexp",         // 18
    "subst",          // 19
    "addition",       // 20
    "deletion",       // 21
    "doctag",         // 22
    "emphasis",       // 23
    "strong",         // 24
    "link",           // 25
    "quote",          // 26
    "bullet",         // 27
    "selector-tag",   // 28
    "selector-class", // 29
    "selector-id",    // 30
];

const SCOPE_PLAIN: u32 = 0;
const SCOPE_COMMENT: u32 = 1;
const SCOPE_KEYWORD: u32 = 2;
const SCOPE_STRING: u32 = 3;
const SCOPE_NUMBER: u32 = 4;
const SCOPE_LITERAL: u32 = 5;
const SCOPE_TITLE: u32 = 6;
const SCOPE_BUILT_IN: u32 = 7;
const SCOPE_TYPE: u32 = 8;
const SCOPE_ATTR: u32 = 9;
const SCOPE_META: u32 = 10;
const SCOPE_VARIABLE: u32 = 11;
const SCOPE_PARAMS: u32 = 12;
const SCOPE_TAG: u32 = 13;
const SCOPE_NAME: u32 = 14;
const SCOPE_ATTRIBUTE: u32 = 15;
const SCOPE_SYMBOL: u32 = 16;
const SCOPE_SECTION: u32 = 17;
const SCOPE_REGEXP: u32 = 18;
const SCOPE_SUBST: u32 = 19;
const SCOPE_ADDITION: u32 = 20;
const SCOPE_DELETION: u32 = 21;
const SCOPE_DOCTAG: u32 = 22;
const SCOPE_EMPHASIS: u32 = 23;
const SCOPE_STRONG: u32 = 24;
const SCOPE_LINK: u32 = 25;
const SCOPE_QUOTE: u32 = 26;
const SCOPE_BULLET: u32 = 27;
const SCOPE_SELECTOR_TAG: u32 = 28;
const SCOPE_SELECTOR_CLASS: u32 = 29;
const SCOPE_SELECTOR_ID: u32 = 30;

struct ScopeRule {
    prefix: Scope,
    id: u32,
}

static SYNTAX_SET: OnceLock<SyntaxSet> = OnceLock::new();
static SCOPE_RULES: OnceLock<Vec<ScopeRule>> = OnceLock::new();

/// Returns the global lazily-loaded `SyntaxSet`.
pub fn syntax_set() -> &'static SyntaxSet {
    SYNTAX_SET.get_or_init(two_face::syntax::extra_newlines)
}

fn scope_rules() -> &'static [ScopeRule] {
    SCOPE_RULES.get_or_init(|| {
        const RAW: &[(&str, u32)] = &[
            ("comment.block.documentation", SCOPE_COMMENT),
            ("storage.type.class.jsdoc", SCOPE_DOCTAG),
            ("comment", SCOPE_COMMENT),
            ("string.regexp", SCOPE_REGEXP),
            ("punctuation.section.interpolation", SCOPE_SUBST),
            ("punctuation.definition.template-expression", SCOPE_SUBST),
            ("meta.interpolation", SCOPE_SUBST),
            ("string.quoted.docstring", SCOPE_COMMENT),
            ("string", SCOPE_STRING),
            ("constant.numeric", SCOPE_NUMBER),
            ("constant.language", SCOPE_LITERAL),
            ("constant.character.escape", SCOPE_SUBST),
            ("constant.other.symbol", SCOPE_SYMBOL),
            ("constant.other.key", SCOPE_ATTR),
            ("constant", SCOPE_LITERAL),
            ("keyword.operator", SCOPE_KEYWORD),
            ("keyword.control", SCOPE_KEYWORD),
            ("keyword.other.directive", SCOPE_META),
            ("keyword", SCOPE_KEYWORD),
            ("storage.type", SCOPE_KEYWORD),
            ("storage.modifier", SCOPE_KEYWORD),
            ("storage", SCOPE_KEYWORD),
            ("entity.name.function", SCOPE_TITLE),
            ("entity.name.method", SCOPE_TITLE),
            ("entity.name.class", SCOPE_TITLE),
            ("entity.name.struct", SCOPE_TITLE),
            ("entity.name.enum", SCOPE_TITLE),
            ("entity.name.trait", SCOPE_TITLE),
            ("entity.name.interface", SCOPE_TITLE),
            ("entity.name.type", SCOPE_TYPE),
            ("entity.name.section", SCOPE_SECTION),
            ("entity.name.tag.css", SCOPE_SELECTOR_TAG),
            ("entity.name.tag", SCOPE_NAME),
            ("entity.other.attribute-name.class.css", SCOPE_SELECTOR_CLASS),
            ("entity.other.attribute-name.id.css", SCOPE_SELECTOR_ID),
            ("entity.other.attribute-name", SCOPE_ATTR),
            ("entity.other.inherited-class", SCOPE_TYPE),
            ("support.type.property-name", SCOPE_ATTR),
            ("support.function", SCOPE_BUILT_IN),
            ("support.class", SCOPE_TYPE),
            ("support.type", SCOPE_TYPE),
            ("support.constant", SCOPE_BUILT_IN),
            ("support.variable", SCOPE_BUILT_IN),
            ("support", SCOPE_BUILT_IN),
            ("variable.parameter", SCOPE_PARAMS),
            ("variable.language", SCOPE_BUILT_IN),
            ("variable.other.constant", SCOPE_LITERAL),
            ("variable.other.member", SCOPE_ATTR),
            ("variable.other.property", SCOPE_ATTR),
            ("variable.other.key", SCOPE_ATTR),
            ("variable.function", SCOPE_TITLE),
            ("variable", SCOPE_VARIABLE),
            ("meta.preprocessor", SCOPE_META),
            ("meta.annotation", SCOPE_META),
            ("meta.decorator", SCOPE_META),
            ("meta.attribute", SCOPE_META),
            ("meta.tag", SCOPE_TAG),
            ("meta.property-name", SCOPE_ATTRIBUTE),
            ("markup.heading", SCOPE_SECTION),
            ("markup.inserted", SCOPE_ADDITION),
            ("markup.deleted", SCOPE_DELETION),
            ("markup.italic", SCOPE_EMPHASIS),
            ("markup.bold", SCOPE_STRONG),
            ("markup.underline.link", SCOPE_LINK),
            ("markup.quote", SCOPE_QUOTE),
            ("markup.list", SCOPE_BULLET),
            ("markup.raw", SCOPE_STRING),
            ("markup.inline.raw", SCOPE_STRING),
            ("invalid", SCOPE_DELETION),
        ];
        RAW.iter()
            .filter_map(|&(name, id)| Scope::new(name).ok().map(|prefix| ScopeRule { prefix, id }))
            .collect()
    })
}

fn classify_scope_stack(stack: &ScopeStack, rules: &[ScopeRule]) -> u32 {
    for scope in stack.as_slice().iter().rev() {
        for rule in rules {
            if rule.prefix.is_prefix_of(*scope) {
                return rule.id;
            }
        }
    }
    SCOPE_PLAIN
}

/// Resolves a language name (e.g. `ProgLang.name`), file extension, or filename
/// to a `syntect` syntax definition. Returns `None` for plaintext or unknown
/// hints.
pub fn resolve_syntax(hint: &str) -> Option<&'static SyntaxReference> {
    let trimmed = hint.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if matches!(lower.as_str(), "plaintext" | "plain" | "text" | "txt" | "none") {
        return None;
    }

    let ss = syntax_set();

    let alias = match lower.as_str() {
        "cpp" => Some("c++"),
        "csharp" => Some("cs"),
        "objectivec" => Some("m"),
        "shell" | "bash" | "sh" | "zsh" => Some("sh"),
        "pgsql" | "postgresql" => Some("sql"),
        "x86asm" => Some("asm"),
        "dockerfile" => Some("Dockerfile"),
        "makefile" => Some("Makefile"),
        "nginx" => Some("nginx.conf"),
        "apache" => Some("htaccess"),
        "latex" => Some("tex"),
        "protobuf" => Some("proto"),
        "properties" => Some("properties"),
        "vbscript" => Some("vbs"),
        "stylus" => Some("styl"),
        "javascript" => Some("js"),
        "typescript" => Some("ts"),
        "markdown" => Some("md"),
        "python" => Some("py"),
        "ruby" => Some("rb"),
        "rust" => Some("rs"),
        "kotlin" => Some("kt"),
        "haskell" => Some("hs"),
        "erlang" => Some("erl"),
        "ocaml" => Some("ml"),
        "clojure" => Some("clj"),
        "fortran" => Some("f90"),
        "verilog" => Some("v"),
        "powershell" => Some("ps1"),
        "applescript" => Some("applescript"),
        "arduino" => Some("ino"),
        "delphi" => Some("pas"),
        "django" => Some("jinja"),
        "gradle" => Some("groovy"),
        "graphql" => Some("graphql"),
        "ini" => Some("ini"),
        "toml" => Some("toml"),
        "yaml" => Some("yaml"),
        "xml" => Some("xml"),
        "json" => Some("json"),
        "wasm" => Some("wat"),
        _ => None,
    };

    if let Some(tok) = alias
        && let Some(s) = find_by_token_or_name(ss, tok)
    {
        return Some(s);
    }

    if let Some(s) = find_by_token_or_name(ss, trimmed) {
        return Some(s);
    }

    let basename = trimmed.rsplit(['/', '\\']).next().unwrap_or(trimmed);
    if basename != trimmed
        && let Some(s) = find_by_token_or_name(ss, basename)
    {
        return Some(s);
    }
    if let Some((_, ext)) = basename.rsplit_once('.') {
        if let Some(s) = ss
            .find_syntax_by_extension(ext)
            .filter(|s| s.name != "Plain Text")
        {
            return Some(s);
        }
        let lower_ext = ext.to_ascii_lowercase();
        if let Some(s) = ss
            .find_syntax_by_extension(&lower_ext)
            .filter(|s| s.name != "Plain Text")
        {
            return Some(s);
        }
    }

    None
}

fn find_by_token_or_name(ss: &'static SyntaxSet, token: &str) -> Option<&'static SyntaxReference> {
    ss.find_syntax_by_token(token)
        .or_else(|| ss.find_syntax_by_extension(token))
        .or_else(|| ss.find_syntax_by_name(token))
        .filter(|s| s.name != "Plain Text")
}

fn slice_by_utf16(s: &str, max_utf16: usize) -> &str {
    if max_utf16 == 0 {
        return s;
    }
    if s.is_ascii() {
        return &s[..s.len().min(max_utf16)];
    }
    let mut utf16 = 0usize;
    for (byte_idx, ch) in s.char_indices() {
        let step = ch.len_utf16();
        if utf16 + step > max_utf16 {
            return &s[..byte_idx];
        }
        utf16 += step;
    }
    s
}

fn slice_by_bytes(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

struct CachedLine {
    max_utf16_len: usize,
    approximate: bool,
    spans: Vec<u32>,
}

/// Result of one cooperative checkpoint catch-up batch.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CatchUpStep {
    /// More lines remain before reaching the pending target; call again.
    MoreWork,
    /// Target reached; approximate cached spans were cleared and callers
    /// should repaint visible lines.
    Completed,
    /// Nothing was pending.
    Idle,
}

/// Stateful incremental syntax highlighter session for a single open document.
pub struct HighlightSession {
    syntax: Option<&'static SyntaxReference>,
    lines: Vec<String>,
    /// `checkpoints[k]` holds the exact parser state right BEFORE line `k * CHECKPOINT_INTERVAL`.
    checkpoints: Vec<(ParseState, ScopeStack)>,
    /// Hot exact sequential cursor: `(next_line_index, state_before_next_line, stack_before_next_line)`.
    cursor: Option<(usize, ParseState, ScopeStack)>,
    /// Hot approximate sequential cursor used after a far jump beyond `MAX_SYNC_ADVANCE_LINES`.
    approx_cursor: Option<(usize, ParseState, ScopeStack)>,
    /// Target line that needs background checkpoint catch-up after an approximate jump.
    pending_target: Option<usize>,
    /// Cached flat `[utf16_start, utf16_end, scope_id, ...]` spans per line.
    line_cache: HashMap<usize, CachedLine>,
    /// Reusable line buffer with trailing `'\n'` to avoid per-line allocations.
    scratch: String,
    /// Monotonic edit generation counter.
    generation: u64,
}

impl HighlightSession {
    pub fn new(language_hint: &str) -> Self {
        let syntax = resolve_syntax(language_hint);
        let checkpoints = match syntax {
            Some(s) => vec![(ParseState::new(s), ScopeStack::new())],
            None => Vec::new(),
        };
        Self {
            syntax,
            lines: Vec::new(),
            checkpoints,
            cursor: None,
            approx_cursor: None,
            pending_target: None,
            line_cache: HashMap::new(),
            scratch: String::with_capacity(256),
            generation: 0,
        }
    }

    pub fn has_syntax(&self) -> bool {
        self.syntax.is_some()
    }

    pub fn syntax_name(&self) -> &'static str {
        self.syntax.map_or("", |s| s.name.as_str())
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn has_pending_checkpoints(&self) -> bool {
        self.pending_target.is_some()
    }

    pub fn set_language(&mut self, language_hint: &str) -> bool {
        self.syntax = resolve_syntax(language_hint);
        self.checkpoints.clear();
        if let Some(s) = self.syntax {
            self.checkpoints.push((ParseState::new(s), ScopeStack::new()));
        }
        self.cursor = None;
        self.approx_cursor = None;
        self.pending_target = None;
        self.line_cache.clear();
        self.generation = self.generation.wrapping_add(1);
        self.syntax.is_some()
    }

    /// Replaces the entire document line buffer from a single `\n`-delimited
    /// string, avoiding marshalling tens of thousands of individual strings
    /// across FFI on file open.
    pub fn set_text(&mut self, text: &str) {
        self.lines = text.split('\n').map(str::to_owned).collect();
        self.reset_state();
    }

    /// Replaces the entire document line buffer.
    pub fn set_lines(&mut self, lines: Vec<String>) {
        self.lines = lines;
        self.reset_state();
    }

    fn reset_state(&mut self) {
        self.checkpoints.truncate(1);
        if let Some(s) = self.syntax
            && self.checkpoints.is_empty()
        {
            self.checkpoints.push((ParseState::new(s), ScopeStack::new()));
        }
        self.cursor = None;
        self.approx_cursor = None;
        self.pending_target = None;
        self.line_cache.clear();
        self.generation = self.generation.wrapping_add(1);
    }

    /// Applies an incremental line-range edit replacing `start_line..old_end_line`
    /// with `new_lines`. Preserves all exact checkpoints before `start_line`.
    pub fn apply_edit(
        &mut self,
        start_line: usize,
        old_end_line: usize,
        new_lines: Vec<String>,
    ) {
        let len = self.lines.len();
        let start = start_line.min(len);
        let end = old_end_line.clamp(start, len);
        self.lines.splice(start..end, new_lines);

        let keep_checkpoints = (start / CHECKPOINT_INTERVAL) + 1;
        if self.checkpoints.len() > keep_checkpoints {
            self.checkpoints.truncate(keep_checkpoints);
        }

        if let Some((cursor_line, _, _)) = &self.cursor
            && *cursor_line > start
        {
            self.cursor = None;
        }
        self.approx_cursor = None;
        if let Some(target) = self.pending_target
            && target >= self.lines.len()
        {
            self.pending_target = self.lines.len().checked_sub(1);
        }

        self.line_cache.retain(|&idx, _| idx < start);
        self.generation = self.generation.wrapping_add(1);
    }

    /// Returns flat `[utf16_start, utf16_end, scope_id, ...]` highlight spans
    /// for `line_index`.
    ///
    /// If `line_index` is more than [`MAX_SYNC_ADVANCE_LINES`] past the furthest
    /// exact checkpoint, returns immediately using an approximate local state
    /// and records `pending_target` so background catch-up can refine it without
    /// blocking the UI thread.
    pub fn highlight_line(&mut self, line_index: usize, max_utf16_len: usize) -> Vec<u32> {
        let Some(syntax) = self.syntax else {
            return Vec::new();
        };
        if line_index >= self.lines.len() {
            return Vec::new();
        }
        if let Some(cached) = self.line_cache.get(&line_index)
            && cached.max_utf16_len == max_utf16_len
        {
            return cached.spans.clone();
        }

        let furthest_exact = self.furthest_exact_line();
        if line_index > furthest_exact.saturating_add(MAX_SYNC_ADVANCE_LINES) {
            // Far jump: highlight immediately from approximate state to keep UI at 60 FPS.
            let target = self.pending_target.map_or(line_index, |t| t.max(line_index));
            self.pending_target = Some(target);

            let (mut state, mut stack) = match &self.approx_cursor {
                Some((cl, _, _)) if *cl == line_index => {
                    let (_, s, st) = self.approx_cursor.take().unwrap();
                    (s, st)
                }
                _ => (ParseState::new(syntax), ScopeStack::new()),
            };
            let spans = self.tokenize_line_with_state(
                line_index,
                max_utf16_len,
                false,
                &mut state,
                &mut stack,
            );
            self.approx_cursor = Some((line_index + 1, state, stack));
            self.store_cache(line_index, max_utf16_len, true, &spans);
            return spans;
        }

        let (mut state, mut stack) = self.state_before_line(line_index);
        let spans = self.tokenize_line_with_state(
            line_index,
            max_utf16_len,
            true,
            &mut state,
            &mut stack,
        );

        let next_line = line_index + 1;
        if next_line.is_multiple_of(CHECKPOINT_INTERVAL) {
            let cp_idx = next_line / CHECKPOINT_INTERVAL;
            if cp_idx == self.checkpoints.len() {
                self.checkpoints.push((state.clone(), stack.clone()));
            }
        }
        self.cursor = Some((next_line, state, stack));
        self.store_cache(line_index, max_utf16_len, false, &spans);
        spans
    }

    pub fn highlight_range(
        &mut self,
        start_line: usize,
        count: usize,
        max_utf16_len: usize,
    ) -> Vec<Vec<u32>> {
        if self.syntax.is_none() || count == 0 || start_line >= self.lines.len() {
            return Vec::new();
        }
        let end = (start_line.saturating_add(count)).min(self.lines.len());
        let mut out = Vec::with_capacity(end - start_line);
        for i in start_line..end {
            out.push(self.highlight_line(i, max_utf16_len));
        }
        out
    }

    /// Advances exact checkpoints by up to `max_lines` toward `pending_target`.
    /// Designed to be called repeatedly in small batches from a background
    /// worker so mutex hold times remain only a few milliseconds.
    pub fn advance_checkpoints_batch(&mut self, max_lines: usize) -> CatchUpStep {
        if self.syntax.is_none() || self.checkpoints.is_empty() {
            self.pending_target = None;
            return CatchUpStep::Idle;
        }
        let Some(target) = self.pending_target else {
            return CatchUpStep::Idle;
        };
        let clamped_target = target.min(self.lines.len().saturating_sub(1));
        let target_cp_idx = clamped_target / CHECKPOINT_INTERVAL;
        if self.checkpoints.len() > target_cp_idx {
            self.finish_catch_up();
            return CatchUpStep::Completed;
        }

        let ss = syntax_set();
        let last_cp_idx = self.checkpoints.len() - 1;
        let last_cp_line = last_cp_idx * CHECKPOINT_INTERVAL;

        // Resume from exact cursor if it sits ahead of the last stored checkpoint.
        let (mut cur_line, mut state, mut stack) = match &self.cursor {
            Some((cl, _, _)) if *cl >= last_cp_line && *cl <= clamped_target => {
                self.cursor.take().unwrap()
            }
            _ => {
                let (s, st) = &self.checkpoints[last_cp_idx];
                (last_cp_line, s.clone(), st.clone())
            }
        };

        let stop_line = (cur_line.saturating_add(max_lines.max(CHECKPOINT_INTERVAL)))
            .min(target_cp_idx * CHECKPOINT_INTERVAL);

        while cur_line < stop_line && cur_line < self.lines.len() {
            let line = &self.lines[cur_line];
            let slice = slice_by_bytes(line, MAX_CHECKPOINT_LINE_BYTES);
            self.scratch.clear();
            self.scratch.push_str(slice);
            self.scratch.push('\n');

            if let Ok(ops) = state.parse_line(&self.scratch, ss) {
                for (_, op) in ops {
                    let _ = stack.apply(&op);
                }
            }

            cur_line += 1;
            if cur_line.is_multiple_of(CHECKPOINT_INTERVAL) {
                let cp_idx = cur_line / CHECKPOINT_INTERVAL;
                if cp_idx == self.checkpoints.len() {
                    self.checkpoints.push((state.clone(), stack.clone()));
                }
            }
        }

        self.cursor = Some((cur_line, state, stack));

        if self.checkpoints.len() > target_cp_idx {
            self.finish_catch_up();
            CatchUpStep::Completed
        } else {
            CatchUpStep::MoreWork
        }
    }

    fn finish_catch_up(&mut self) {
        self.pending_target = None;
        self.approx_cursor = None;
        self.line_cache.retain(|_, v| !v.approximate);
    }

    fn furthest_exact_line(&self) -> usize {
        let cp_line = self
            .checkpoints
            .len()
            .saturating_sub(1)
            .saturating_mul(CHECKPOINT_INTERVAL);
        match &self.cursor {
            Some((cl, _, _)) => (*cl).max(cp_line),
            None => cp_line,
        }
    }

    fn store_cache(
        &mut self,
        line_index: usize,
        max_utf16_len: usize,
        approximate: bool,
        spans: &[u32],
    ) {
        if self.line_cache.len() >= MAX_LINE_CACHE {
            self.line_cache.clear();
        }
        self.line_cache.insert(
            line_index,
            CachedLine {
                max_utf16_len,
                approximate,
                spans: spans.to_vec(),
            },
        );
    }

    fn state_before_line(&mut self, target_line: usize) -> (ParseState, ScopeStack) {
        if let Some((cursor_line, _, _)) = &self.cursor
            && *cursor_line == target_line
        {
            let (_, state, stack) = self.cursor.take().unwrap();
            return (state, stack);
        }

        let ss = syntax_set();
        let target_cp = target_line / CHECKPOINT_INTERVAL;
        let nearest_cp_idx = target_cp.min(self.checkpoints.len().saturating_sub(1));
        let nearest_cp_line = nearest_cp_idx * CHECKPOINT_INTERVAL;

        let (mut cur_line, mut state, mut stack) =
            if let Some((cursor_line, _, _)) = &self.cursor {
                if *cursor_line <= target_line && *cursor_line > nearest_cp_line {
                    self.cursor.take().unwrap()
                } else {
                    let (s, st) = &self.checkpoints[nearest_cp_idx];
                    (nearest_cp_line, s.clone(), st.clone())
                }
            } else {
                let (s, st) = &self.checkpoints[nearest_cp_idx];
                (nearest_cp_line, s.clone(), st.clone())
            };

        while cur_line < target_line {
            let line = &self.lines[cur_line];
            let slice = slice_by_bytes(line, MAX_CHECKPOINT_LINE_BYTES);
            self.scratch.clear();
            self.scratch.push_str(slice);
            self.scratch.push('\n');

            if let Ok(ops) = state.parse_line(&self.scratch, ss) {
                for (_, op) in ops {
                    let _ = stack.apply(&op);
                }
            }

            cur_line += 1;
            if cur_line.is_multiple_of(CHECKPOINT_INTERVAL) {
                let cp_idx = cur_line / CHECKPOINT_INTERVAL;
                if cp_idx == self.checkpoints.len() {
                    self.checkpoints.push((state.clone(), stack.clone()));
                }
            }
        }

        (state, stack)
    }

    fn tokenize_line_with_state(
        &mut self,
        line_index: usize,
        max_utf16_len: usize,
        advance_exact_tail: bool,
        state: &mut ParseState,
        stack: &mut ScopeStack,
    ) -> Vec<u32> {
        let ss = syntax_set();
        let rules = scope_rules();

        let full_line = &self.lines[line_index];
        // Never parse more than MAX_CHECKPOINT_LINE_BYTES on a single line even
        // when max_utf16_len == 0, preventing UI stalls on megabyte lines.
        let bounded_line = slice_by_bytes(full_line, MAX_CHECKPOINT_LINE_BYTES);
        let slice = slice_by_utf16(bounded_line, max_utf16_len);
        let slice_bytes = slice.len();
        let is_ascii = slice.is_ascii();

        // When advancing exact parse state on a line longer than max_utf16_len,
        // parse the full bounded prefix so multi-line closures (e.g. `*/`) past
        // max_utf16_len are reflected in `state`/`stack`, while only emitting
        // visual spans up to `slice_bytes`.
        let parse_target = if advance_exact_tail && slice_bytes < bounded_line.len() {
            bounded_line
        } else {
            slice
        };

        self.scratch.clear();
        self.scratch.push_str(parse_target);
        self.scratch.push('\n');

        let ops = match state.parse_line(&self.scratch, ss) {
            Ok(ops) => ops,
            Err(_) => {
                if self.scratch.capacity() > 32 * 1024 {
                    self.scratch = String::with_capacity(256);
                }
                return Vec::new();
            }
        };

        let mut spans: Vec<u32> = Vec::with_capacity(ops.len().min(64) * 3);
        let mut prev_byte: usize = 0;
        let mut utf16_cursor_byte: usize = 0;
        let mut utf16_cursor_pos: usize = 0;

        let mut to_utf16 = |target_byte: usize| -> u32 {
            let clamped = target_byte.min(slice_bytes);
            if is_ascii {
                return clamped as u32;
            }
            if clamped > utf16_cursor_byte {
                for ch in slice[utf16_cursor_byte..clamped].chars() {
                    utf16_cursor_pos += ch.len_utf16();
                }
                utf16_cursor_byte = clamped;
            }
            utf16_cursor_pos as u32
        };

        for (byte_pos, op) in ops {
            if prev_byte < slice_bytes {
                let clamped = byte_pos.min(slice_bytes);
                if clamped > prev_byte {
                    let scope_id = classify_scope_stack(stack, rules);
                    if scope_id != SCOPE_PLAIN {
                        let u16_start = to_utf16(prev_byte);
                        let u16_end = to_utf16(clamped);
                        if u16_end > u16_start {
                            push_coalesced(&mut spans, u16_start, u16_end, scope_id);
                        }
                    } else {
                        let _ = to_utf16(clamped);
                    }
                    prev_byte = clamped;
                }
            }
            apply_op(stack, &op);
        }

        if prev_byte < slice_bytes {
            let scope_id = classify_scope_stack(stack, rules);
            if scope_id != SCOPE_PLAIN {
                let u16_start = to_utf16(prev_byte);
                let u16_end = to_utf16(slice_bytes);
                if u16_end > u16_start {
                    push_coalesced(&mut spans, u16_start, u16_end, scope_id);
                }
            }
        }

        if self.scratch.capacity() > 32 * 1024 {
            self.scratch = String::with_capacity(256);
        }

        spans
    }
}

fn apply_op(stack: &mut ScopeStack, op: &ScopeStackOp) {
    let _ = stack.apply(op);
}

fn push_coalesced(spans: &mut Vec<u32>, start: u32, end: u32, scope_id: u32) {
    let len = spans.len();
    if len >= 3 && spans[len - 1] == scope_id && spans[len - 2] == start {
        spans[len - 2] = end;
        return;
    }
    spans.push(start);
    spans.push(end);
    spans.push(scope_id);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    fn decode_spans(line: &str, flat: &[u32]) -> Vec<(String, &'static str)> {
        let utf16: Vec<u16> = line.encode_utf16().collect();
        flat.as_chunks::<3>()
            .0
            .iter()
            .map(|c| {
                let s = String::from_utf16(&utf16[c[0] as usize..c[1] as usize]).unwrap();
                (s, SCOPE_NAMES[c[2] as usize])
            })
            .collect()
    }

    #[test]
    fn resolves_common_languages() {
        for lang in [
            "dart",
            "rust",
            "go",
            "python",
            "typescript",
            "javascript",
            "json",
            "yaml",
            "toml",
            "sql",
            "dockerfile",
            "nginx",
            "markdown",
            "shell",
            "cpp",
            "java",
            "kotlin",
            "swift",
        ] {
            assert!(
                resolve_syntax(lang).is_some(),
                "expected syntax for language '{lang}'"
            );
        }
        assert!(resolve_syntax("plaintext").is_none());
        assert!(resolve_syntax("").is_none());
        assert!(resolve_syntax("/tmp/notes.txt").is_none());
        assert!(resolve_syntax("README.TXT").is_none());
    }

    #[test]
    fn highlights_dart_and_utf16_emoji_offsets() {
        let mut session = HighlightSession::new("dart");
        let lines = vec![
            "void main() {".to_string(),
            "  final msg = 'hello 🚀 world'; // comment".to_string(),
            "}".to_string(),
        ];
        session.set_lines(lines.clone());

        let s0 = decode_spans(&lines[0], &session.highlight_line(0, 0));
        assert!(s0.iter().any(|(t, k)| t.trim() == "void" && *k == "keyword"));

        let s1 = decode_spans(&lines[1], &session.highlight_line(1, 0));
        assert!(s1.iter().any(|(t, k)| t.contains("🚀") && *k == "string"));
        assert!(s1.iter().any(|(t, k)| t.contains("comment") && *k == "comment"));
    }

    #[test]
    fn incremental_edit_updates_multiline_block_comment() {
        let mut session = HighlightSession::new("rust");
        session.set_text("fn main() {\n    let x = 42;\n    let y = 99;\n}");

        let before = session.highlight_line(2, 0);
        assert!(before.as_chunks::<3>().0.iter().any(|c| c[2] == SCOPE_NUMBER));

        session.apply_edit(1, 2, vec!["    /* let x = 42;".to_string()]);
        let during = session.highlight_line(2, 0);
        assert!(during.as_chunks::<3>().0.iter().all(|c| c[2] == SCOPE_COMMENT));

        session.apply_edit(1, 2, vec!["    /* let x = 42; */".to_string()]);
        let after = session.highlight_line(2, 0);
        assert!(after.as_chunks::<3>().0.iter().any(|c| c[2] == SCOPE_NUMBER));
    }

    #[test]
    fn far_jump_returns_immediately_and_converges_after_catch_up() {
        // Put an unclosed block comment at line 0 and jump directly to line 1000.
        let mut lines = Vec::with_capacity(1100);
        lines.push("/* start comment".to_string());
        for i in 1..1100 {
            lines.push(format!("final int v{i} = {i};"));
        }
        let mut session = HighlightSession::new("dart");
        session.set_lines(lines);

        // Immediate far jump: returns instantly with approximate state and marks pending.
        let t0 = Instant::now();
        let approx = session.highlight_line(1000, 0);
        assert!(t0.elapsed().as_millis() < 50);
        assert!(session.has_pending_checkpoints());
        assert!(approx.as_chunks::<3>().0.iter().any(|c| c[2] == SCOPE_KEYWORD));

        // Run cooperative catch-up batches until complete.
        loop {
            match session.advance_checkpoints_batch(256) {
                CatchUpStep::MoreWork => continue,
                CatchUpStep::Completed => break,
                CatchUpStep::Idle => panic!("expected catch-up to complete"),
            }
        }
        assert!(!session.has_pending_checkpoints());

        // Now line 1000 must reflect the exact block comment state from line 0.
        let exact = session.highlight_line(1000, 0);
        assert!(!exact.is_empty());
        assert!(exact.as_chunks::<3>().0.iter().all(|c| c[2] == SCOPE_COMMENT));
    }

    #[test]
    fn exact_state_advances_past_max_utf16_len_for_long_line_closures() {
        let mut long_comment = String::from("/* ");
        long_comment.push_str(&"x".repeat(4500));
        long_comment.push_str(" */");

        let mut session = HighlightSession::new("dart");
        session.set_lines(vec![long_comment, "final int x = 42;".to_string()]);

        let spans0 = session.highlight_line(0, 4096);
        assert!(!spans0.is_empty());
        assert!(spans0.as_chunks::<3>().0.iter().all(|c| c[1] <= 4096));

        // Line 1 must NOT be treated as inside an unclosed block comment.
        let spans1 = session.highlight_line(1, 4096);
        assert!(spans1.as_chunks::<3>().0.iter().any(|c| c[2] == SCOPE_KEYWORD));
        assert!(spans1.as_chunks::<3>().0.iter().any(|c| c[2] == SCOPE_NUMBER));
    }

    #[test]
    fn bounds_ultra_long_single_line_and_large_file_viewport() {
        let mut big_json = String::with_capacity(1_050_000);
        big_json.push('{');
        for i in 0..40_000 {
            if i > 0 {
                big_json.push(',');
            }
            big_json.push_str(&format!("\"k{i}\":{i}"));
        }
        big_json.push('}');

        let mut session = HighlightSession::new("json");
        session.set_lines(vec![big_json]);

        let t0 = Instant::now();
        let spans = session.highlight_line(0, 4096);
        let elapsed = t0.elapsed();
        assert!(!spans.is_empty());
        assert!(spans.as_chunks::<3>().0.iter().all(|c| c[1] <= 4096));
        assert!(
            elapsed.as_millis() < 200,
            "1MB single-line bounded highlight took {:?}",
            elapsed
        );

        let mut dart_lines = Vec::with_capacity(50_000);
        for i in 0..50_000 {
            dart_lines.push(format!("final int value{i} = {i}; // item {i}"));
        }
        let mut dart = HighlightSession::new("dart");
        dart.set_lines(dart_lines);

        let t1 = Instant::now();
        let vp = dart.highlight_range(0, 50, 4096);
        let vp_elapsed = t1.elapsed();
        assert_eq!(vp.len(), 50);
        assert!(
            vp_elapsed.as_millis() < 200,
            "50-line viewport on 50k-line Dart file took {:?}",
            vp_elapsed
        );
    }
}
