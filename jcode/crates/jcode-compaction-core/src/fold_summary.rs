//! Summaries that keep facts: the Phase 4 fold-summary helpers.
//!
//! Four pieces live here:
//!
//! * [`render_fold_input`] renders a consumed range for a summarizer without
//!   the blind spots of the old 500-byte tool-result prefix: per result it
//!   keeps the command line, exit code, paths from the call arguments, error
//!   and backtrace lines, and a head/tail excerpt capped at 8 KiB; reasoning
//!   is marked and quoted for its first 400 chars; images become
//!   `[Image mime N KB; call was ...]` markers with no base64.
//! * [`fold_summary_system_prompt`] is the real system spec for the fold
//!   summarizer (what must survive, length targets, anti-hallucination, one
//!   worked example), and [`build_fold_summary_prompt`] pairs the rendered
//!   range with the per-range instructions under a hard prompt cap.
//! * [`validate_summary`] is the language-neutral replacement for the old
//!   "at least three words" rule: 120 characters minimum (40 for scripts
//!   written without spaces such as CJK or Thai), at most 40% of the visible
//!   range, at least one concrete token, not identical to an existing
//!   summary, and at most 64 KiB.
//! * [`extractive_fold`] builds a deterministic, model-free fallback summary
//!   for tool-only ranges, with per-bullet message refs, structural ranking,
//!   and a small character budget. [`FoldKind`] and [`choose_fold_kind`]
//!   encode when a fold defaults to the extractive path.
//!
//! Everything here is deterministic byte-for-byte: no clock, no randomness,
//! no hash-map iteration feeding output.

use crate::{message_char_count, truncate_str_boundary};
use jcode_message_types::{ContentBlock, Message, Role};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};

/// Hard ceiling for a fold summary, in bytes.
pub const MAX_SUMMARY_BYTES: usize = 64 * 1024;
/// Minimum summary length for scripts that separate words with spaces.
pub const MIN_SUMMARY_CHARS: usize = 120;
/// Minimum summary length for scripts written without spaces (CJK, Thai, ...).
pub const MIN_SUMMARY_UNSPACED_CHARS: usize = 40;
/// A summary may use at most this percentage of the visible range's chars.
pub const MAX_SUMMARY_RATIO_PERCENT: usize = 40;
/// Per tool-result cap in the summarizer input.
pub const TOOL_RESULT_INPUT_CAP_BYTES: usize = 8 * 1024;
/// Reasoning is quoted for at most this many chars in the summarizer input.
pub const REASONING_EXCERPT_CHARS: usize = 400;
/// Leading lines of a tool result shown to the summarizer.
pub const TOOL_RESULT_HEAD_LINES: usize = 40;
/// Trailing lines of a tool result shown to the summarizer.
pub const TOOL_RESULT_TAIL_LINES: usize = 20;
/// Per-line cap inside a tool-result excerpt.
pub const TOOL_RESULT_LINE_CAP_CHARS: usize = 300;
/// Extractive char budget cap for tool-only ranges.
pub const EXTRACTIVE_TOOL_ONLY_BUDGET: usize = 1_200;
/// Extractive char budget cap for ranges that also contain prose.
pub const EXTRACTIVE_PROSE_BUDGET: usize = 2_400;
/// Maximum bullets the extractive fold emits.
pub const EXTRACTIVE_MAX_BLOCKS: usize = 16;
/// Chars kept from one prose block (user or assistant text) in the extractive
/// fold. Prose is where goals, requirements and decisions with their reasons
/// live, so it is quoted longer than a tool fact.
pub const EXTRACTIVE_PROSE_EXCERPT_CHARS: usize = 360;

/// Smallest char budget the extractive fold will use. A short tool-only range
/// still gets its header plus its top-ranked facts instead of a cut-off header.
pub const EXTRACTIVE_MIN_BUDGET: usize = 400;
/// A tool result longer than this (bytes) gets a head/tail block in the
/// extractive fold instead of a one-line gist.
pub const LARGE_OUTPUT_CHARS: usize = 4_096;

/// Storage name for model-written fold summaries.
pub const FOLD_KIND_MODEL: &str = "model";
/// Storage name for extractive fold summaries.
pub const FOLD_KIND_EXTRACTIVE: &str = "extractive";

/// How a fold summary was produced.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FoldKind {
    /// Written by a model from [`render_fold_input`].
    Model,
    /// Built deterministically by [`extractive_fold`] without a provider call.
    Extractive,
}

impl FoldKind {
    /// Stable lowercase name for config and fold records.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Model => FOLD_KIND_MODEL,
            Self::Extractive => FOLD_KIND_EXTRACTIVE,
        }
    }

    /// Parse a stored or user-supplied kind. Accepts surrounding whitespace and
    /// any ASCII case.
    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "model" => Some(Self::Model),
            "extractive" => Some(Self::Extractive),
            _ => None,
        }
    }
}

impl std::fmt::Display for FoldKind {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.as_str())
    }
}

impl std::str::FromStr for FoldKind {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        Self::parse(value).ok_or_else(|| {
            format!("Expected fold kind \"model\" or \"extractive\", got {value:?}")
        })
    }
}

/// System prompt for the fold summarizer. See [`fold_summary_system_prompt`].
pub const FOLD_SUMMARY_SYSTEM: &str = concat!(
    r#"You write replacement summaries for consumed ranges of an agent's conversation context. Another agent continues the work from your summary alone: the original messages leave its context. "#,
    crate::retention_sentence!(),
    r#" Write a dense, verifiable fact sheet, not a vague digest.

What must survive, verbatim where possible:
- the user's goal, requirements, and constraints;
- decisions with their reasons, including approaches tried and rejected;
- file paths with line numbers, function and type signatures, commands run and their exit codes;
- exact error messages, test failures, and backtrace locations;
- test pass/fail counts, key numeric results, and URLs;
- open TODOs and what was about to happen next.

Leave out raw logs, duplicate reads, and exploration that led nowhere. Name in one line what each dropped item covered.

Rules:
- Be extractive: quote identifiers, paths, numbers, and errors exactly as they appear. Never invent a fact, a file name, a value, or a result. If the range does not answer something, state that it is unknown. Say so when a tool result was truncated.
- Aim for at most 1,200 characters; never exceed 4,000.
- Message refs such as m00041 are optional. Use one only to cite a message shown in the input, never a ref that was not provided.
- Write in the language of the range.
- Output only the summary: no preamble, no headings that carry no facts.

Worked example.
Range: the user asks why the aarch64 build fails; the assistant runs `cargo build --target aarch64-unknown-linux-gnu` (m00041); it exits 101 with `error[E0308]: mismatched types` at src/sys.rs:42:9 (m00042); the assistant edits src/sys.rs (m00045) and the rerun exits 0 (m00047).
Summary:
"The user's goal is a passing `cargo build --target aarch64-unknown-linux-gnu` (m00041). The build first exited 101 with `error[E0308]: mismatched types` at src/sys.rs:42:9 (m00042). Decision: cast the buffer pointer in src/sys.rs:42 to `*const u8` (m00045). The same build then exited 0 (m00047). Open TODO: run the arm test suite."
"#,
);

/// Per-range instruction appended to the rendered range by
/// [`build_fold_summary_prompt`].
pub const FOLD_SUMMARY_INSTRUCTIONS: &str = concat!(
    "Summarise the range above so it can replace those messages in an ongoing agent session. The reader will not see the originals. Keep verbatim: the user's goal and requirements, decisions with their reasons, file paths with line numbers, signatures, exact errors and exit codes, test results, and open TODOs. Drop logs, duplicate reads and consumed exploration; name in one line what each dropped item covered. Use the same language as the range. Aim for at most 1,200 characters and never exceed 4,000. Quote a message ref such as m00041 only when it helps and only from the refs shown above. Never invent a fact: state what is unknown or truncated instead. Output only the summary, with no preamble. ",
    crate::retention_sentence!(),
);

/// System prompt for the fold summarizer model.
pub fn fold_summary_system_prompt() -> &'static str {
    FOLD_SUMMARY_SYSTEM
}

/// Marker appended when the rendered range is shortened to fit a prompt cap.
const RANGE_TRUNCATION_MARKER: &str = concat!(
    "\n... [range truncated to fit the prompt. ",
    crate::retention_sentence!(),
    "]\n",
);

// ---------------------------------------------------------------------------
// Language-neutral validation
// ---------------------------------------------------------------------------

const SUMMARY_GUIDE: &str =
    "Write what the range contained: paths with line numbers, decisions, open TODOs.";

const SUMMARY_POINTERS: [&str; 11] = [
    "see above",
    "as above",
    "the above",
    "mentioned above",
    "previous messages",
    "earlier messages",
    "earlier conversation",
    "same as before",
    "continue as before",
    "nothing to report",
    "no changes",
];

/// Validate a fold summary in a language-neutral way.
///
/// Rejects empty summaries, placeholder tags, pointer-only summaries, byte
/// bloat over [`MAX_SUMMARY_BYTES`], summaries below [`MIN_SUMMARY_CHARS`]
/// (or [`MIN_SUMMARY_UNSPACED_CHARS`] for scripts written without spaces),
/// summaries without any concrete token, and summaries larger than
/// [`MAX_SUMMARY_RATIO_PERCENT`] of the visible range. Every error states the
/// threshold it missed.
pub fn validate_summary(summary: &str, visible_chars: usize) -> Result<(), String> {
    validate_summary_against(summary, visible_chars, std::iter::empty::<&str>())
}

/// Like [`validate_summary`], and also rejects a summary that is byte-identical
/// to any of `existing_summaries` (typically the other fold summaries already
/// placed in the context).
pub fn validate_summary_against<I, S>(
    summary: &str,
    visible_chars: usize,
    existing_summaries: I,
) -> Result<(), String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let text = summary.trim();
    if text.is_empty() {
        return Err(format!("Summary is empty. {SUMMARY_GUIDE}"));
    }
    if summary.len() > MAX_SUMMARY_BYTES {
        return Err(format!(
            "Summary is {} bytes; the ceiling is 64 KiB ({MAX_SUMMARY_BYTES} bytes).",
            summary.len()
        ));
    }
    if text.starts_with('[') {
        let head = text.chars().take(80).collect::<String>().to_ascii_lowercase();
        if ["fold", "summar", "context", "compac"]
            .iter()
            .any(|word| head.contains(word))
        {
            return Err(format!(
                "Summary looks like a placeholder tag, not a summary. {SUMMARY_GUIDE}"
            ));
        }
    }
    let lower = text.to_ascii_lowercase();
    let word_like = text
        .split(|c: char| !c.is_alphanumeric())
        .filter(|part| !part.is_empty())
        .count();
    if word_like <= 30
        && SUMMARY_POINTERS
            .iter()
            .any(|pointer| lower.contains(pointer))
    {
        return Err(format!(
            "Summary points at other context instead of stating facts. {SUMMARY_GUIDE}"
        ));
    }
    for existing in existing_summaries {
        let existing = existing.as_ref();
        if existing == summary || existing.trim() == text {
            return Err(
                "Summary is byte-identical to an existing fold summary; state what this range contained."
                    .to_string(),
            );
        }
    }

    let chars = text.chars().count();
    let unspaced = is_unspaced_summary(text);
    let floor = if unspaced {
        MIN_SUMMARY_UNSPACED_CHARS
    } else {
        MIN_SUMMARY_CHARS
    };
    if chars < floor {
        return Err(format!(
            "Summary is too short: {chars} characters; the minimum is {floor} characters{}. {SUMMARY_GUIDE}",
            if unspaced {
                " for scripts written without spaces (CJK, Thai, ...)"
            } else {
                ""
            }
        ));
    }
    if !has_concrete_token(text) {
        return Err(
            "Summary has no concrete token (a path like a/b, an identifier with _ or camelCase, a number, or a quoted string). Quote specific facts from the range."
                .to_string(),
        );
    }
    let limit = visible_chars * MAX_SUMMARY_RATIO_PERCENT / 100;
    if chars > limit {
        return Err(format!(
            "Summary is {chars} characters; the ceiling is {MAX_SUMMARY_RATIO_PERCENT}% of the {visible_chars}-character visible range ({limit} characters)."
        ));
    }
    Ok(())
}

/// True when a char belongs to a script that does not separate words with
/// spaces (CJK, Thai, Lao, Khmer, Myanmar, Tibetan, Hangul, kana).
fn is_unspaced_char(c: char) -> bool {
    matches!(
        c as u32,
        0x0E00..=0x0EFF // Thai, Lao
            | 0x0F00..=0x0FFF // Tibetan
            | 0x1000..=0x109F // Myanmar
            | 0x1100..=0x11FF // Hangul Jamo
            | 0x1780..=0x17FF // Khmer
            | 0x2000..=0x206F // general punctuation (not script text; excluded below)
            | 0x3040..=0x30FF // Hiragana, Katakana
            | 0x3130..=0x318F // Hangul compatibility Jamo
            | 0x31F0..=0x31FF // Katakana phonetic extensions
            | 0x3400..=0x4DBF // CJK extension A
            | 0x4E00..=0x9FFF // CJK unified ideographs
            | 0xAC00..=0xD7AF // Hangul syllables
            | 0xF900..=0xFAFF // CJK compatibility ideographs
            | 0x20000..=0x2A6DF // CJK extension B
    ) && !(0x2000..=0x206F).contains(&(c as u32))
}

/// True when the majority of non-whitespace chars are in unspaced scripts.
fn is_unspaced_summary(text: &str) -> bool {
    let mut unspaced = 0usize;
    let mut total = 0usize;
    for c in text.chars() {
        if c.is_whitespace() {
            continue;
        }
        total += 1;
        if is_unspaced_char(c) {
            unspaced += 1;
        }
    }
    total > 0 && unspaced * 2 >= total
}

/// True when the summary contains at least one concrete token that can be
/// checked against the range: a number, a path-like `a/b`, an identifier with
/// `_` or camelCase, or a quoted string.
fn has_concrete_token(text: &str) -> bool {
    let chars: Vec<char> = text.chars().collect();
    if chars.iter().any(|c| c.is_numeric()) {
        return true;
    }
    // Identifier with an underscore between alphanumerics.
    for index in 1..chars.len().saturating_sub(1) {
        if chars[index] == '_' && chars[index - 1].is_alphanumeric() && chars[index + 1].is_alphanumeric() {
            return true;
        }
    }
    // camelCase: a lowercase ASCII letter followed by an uppercase ASCII one
    // inside one alphanumeric run.
    for index in 1..chars.len() {
        if chars[index].is_uppercase()
            && chars[index - 1].is_lowercase()
            && chars[index - 1].is_ascii()
            && chars[index].is_ascii()
        {
            return true;
        }
    }
    // Path-like: alphanumeric on both sides of a slash.
    for index in 1..chars.len().saturating_sub(1) {
        if chars[index] == '/' {
            let before = chars[index - 1];
            let after = chars[index + 1];
            if (before.is_alphanumeric() || matches!(before, '.' | '_' | '-'))
                && (after.is_alphanumeric() || matches!(after, '_' | '.'))
            {
                return true;
            }
        }
    }
    // Quoted string: backticks, double quotes, curly quotes, or single quotes
    // that do not sit inside a word (so "don't" is not a quote pair).
    if has_quote_pair(&chars, '`', '`') || has_quote_pair(&chars, '"', '"') {
        return true;
    }
    if chars.contains(&'“') && chars.contains(&'”') {
        return true;
    }
    for index in 0..chars.len() {
        if chars[index] != '\'' {
            continue;
        }
        let opening_ok = index == 0
            || !chars[index - 1].is_alphanumeric();
        if !opening_ok {
            continue;
        }
        for end in (index + 1)..chars.len() {
            if chars[end] != '\'' || end == index + 1 {
                continue;
            }
            let closing_ok = end + 1 >= chars.len() || !chars[end + 1].is_alphanumeric();
            if closing_ok {
                return true;
            }
        }
    }
    false
}

fn has_quote_pair(chars: &[char], open: char, close: char) -> bool {
    let mut seen_open = false;
    for &c in chars {
        if c == open && !seen_open {
            seen_open = true;
        } else if c == close && seen_open {
            return true;
        }
    }
    false
}

// ---------------------------------------------------------------------------
// Fold kind rule
// ---------------------------------------------------------------------------

fn block_is_tool_content(block: &ContentBlock) -> bool {
    matches!(
        block,
        ContentBlock::ToolUse { .. }
            | ContentBlock::ToolResult { .. }
            | ContentBlock::ToolReference { .. }
            | ContentBlock::ProviderNative { .. }
            | ContentBlock::OpenAICompaction { .. }
    )
}

/// True when the range holds only tool calls and tool results (harness
/// system-reminder nudges are ignored). Such ranges default to the
/// deterministic extractive fold.
pub fn range_is_tool_only(messages: &[Message]) -> bool {
    let mut has_tool = false;
    let mut only_tool = true;
    for message in messages {
        if message.is_internal_system_reminder() {
            continue;
        }
        for block in &message.content {
            if block_is_tool_content(block) {
                has_tool = true;
            } else {
                only_tool = false;
            }
        }
    }
    has_tool && only_tool
}

/// Default [`FoldKind`] for a range: tool-only ranges are `Extractive`, any
/// range with user or assistant prose is `Model`.
pub fn fold_kind_for_range(messages: &[Message]) -> FoldKind {
    if range_is_tool_only(messages) {
        FoldKind::Extractive
    } else {
        FoldKind::Model
    }
}

/// Decide how a range is folded.
///
/// `/compact <focus>` always uses `Model`; an explicit forced kind wins next;
/// without a summarizer the extractive fold is the fallback; otherwise the
/// range kind rule applies.
pub fn choose_fold_kind(
    messages: &[Message],
    forced: Option<FoldKind>,
    has_focus: bool,
    summarizer_available: bool,
) -> FoldKind {
    if has_focus {
        return FoldKind::Model;
    }
    if let Some(kind) = forced {
        return kind;
    }
    if !summarizer_available {
        return FoldKind::Extractive;
    }
    fold_kind_for_range(messages)
}

/// Total character count of a range, as the visible chars a summary replaces.
pub fn range_char_count(messages: &[Message]) -> usize {
    messages.iter().map(message_char_count).sum()
}

// ---------------------------------------------------------------------------
// Small text helpers
// ---------------------------------------------------------------------------

fn collapse_ws(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn truncate_chars(text: &str, max_chars: usize) -> &str {
    match text.char_indices().nth(max_chars) {
        Some((byte_index, _)) => &text[..byte_index],
        None => text,
    }
}

fn with_ellipsis(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let keep = max_chars.saturating_sub(3);
    let mut out = truncate_chars(text, keep).to_string();
    out.push_str("...");
    out
}

fn first_chars_with_marker(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let mut out = truncate_chars(text, max_chars).to_string();
    out.push_str("...");
    out
}

fn cap_text_bytes(text: &str, cap: usize, suffix: &str) -> String {
    if text.len() <= cap {
        return text.to_string();
    }
    let keep = cap.saturating_sub(suffix.len());
    let mut out = truncate_str_boundary(text, keep).to_string();
    if out.len() + suffix.len() <= cap {
        out.push_str(suffix);
    }
    out
}

fn tail_str_boundary(value: &str, max_bytes: usize) -> &str {
    if value.len() <= max_bytes {
        return value;
    }
    let mut start = value.len() - max_bytes;
    while start < value.len() && !value.is_char_boundary(start) {
        start += 1;
    }
    &value[start..]
}

fn format_size_chars(value: usize) -> String {
    if value >= 1_000 {
        format!("{:.1}KB", value as f64 / 1_000.0)
    } else {
        format!("{value}B")
    }
}

fn json_str<'a>(input: &'a Value, keys: &[&str]) -> Option<&'a str> {
    for key in keys {
        if let Some(value) = input.get(*key).and_then(|value| value.as_str()) {
            if !value.trim().is_empty() {
                return Some(value);
            }
        }
    }
    None
}

fn json_usize(input: &Value, keys: &[&str]) -> Option<usize> {
    for key in keys {
        let Some(value) = input.get(*key) else {
            continue;
        };
        if let Some(number) = value.as_u64() {
            return Some(number as usize);
        }
        if let Some(text) = value.as_str() {
            if let Ok(number) = text.trim().parse::<usize>() {
                return Some(number);
            }
        }
    }
    None
}

fn push_unique(list: &mut Vec<String>, value: &str) {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return;
    }
    if list.iter().any(|existing| existing == trimmed) {
        return;
    }
    list.push(trimmed.to_string());
}

// ---------------------------------------------------------------------------
// Tool-call description and facts
// ---------------------------------------------------------------------------

fn is_command_tool(lower_name: &str) -> bool {
    matches!(
        lower_name,
        "bash" | "shell" | "sh" | "exec" | "terminal" | "run"
    )
}

fn is_edit_tool(lower_name: &str) -> bool {
    matches!(
        lower_name,
        "edit" | "multiedit" | "write" | "apply_patch" | "replace" | "create" | "delete" | "patch"
            | "str_replace" | "str_replace_editor" | "write_file"
    )
}

fn is_read_tool(lower_name: &str) -> bool {
    matches!(lower_name, "read" | "read_file" | "view")
}

fn is_search_tool(lower_name: &str) -> bool {
    matches!(
        lower_name,
        "grep" | "agentgrep" | "glob" | "search" | "recall" | "websearch"
            | "webfetch" | "find"
    )
}

fn input_line_range_suffix(input: &Value) -> String {
    if let Some(start) = json_usize(input, &["start_line"]) {
        if let Some(end) = json_usize(input, &["end_line"]) {
            return format!(":{start}-{end}");
        }
        if let Some(limit) = json_usize(input, &["limit"]) {
            if limit > 0 {
                return format!(":{start}-{}", start + limit - 1);
            }
        }
        return format!(":{start}");
    }
    if let Some(offset) = json_usize(input, &["offset"]) {
        let start = offset + 1;
        if let Some(limit) = json_usize(input, &["limit"]) {
            if limit > 0 {
                return format!(":{start}-{}", offset + limit);
            }
        }
        return format!(":{start}");
    }
    if let Some(limit) = json_usize(input, &["limit"]) {
        if limit > 0 {
            return format!(":1-{limit}");
        }
    }
    String::new()
}

fn summarize_json(input: &Value) -> String {
    let Some(object) = input.as_object() else {
        return with_ellipsis(&collapse_ws(&input.to_string()), 120);
    };
    let mut parts = Vec::new();
    for (key, value) in object {
        if key == "intent" {
            continue;
        }
        let shown = match value {
            Value::String(text) => {
                let bulky = matches!(
                    key.as_str(),
                    "content"
                        | "old_string"
                        | "new_string"
                        | "old_str"
                        | "new_str"
                        | "data"
                        | "patch"
                        | "text"
                ) || text.len() > 120;
                if bulky {
                    format!("<{} chars>", text.chars().count())
                } else {
                    format!("{text:?}")
                }
            }
            Value::Array(items) => format!("[{} items]", items.len()),
            Value::Object(_) => "{...}".to_string(),
            other => other.to_string(),
        };
        parts.push(format!("{key}={shown}"));
        if parts.len() >= 6 {
            break;
        }
    }
    with_ellipsis(&parts.join(" "), 240)
}

/// One-line description of a tool call's arguments for the summarizer.
fn describe_tool_input(name: &str, input: &Value) -> String {
    let lower = name.to_ascii_lowercase();
    if is_command_tool(&lower) {
        if let Some(command) = json_str(input, &["command", "cmd", "script"]) {
            return format!("command: {}", with_ellipsis(&collapse_ws(command), 300));
        }
        if let Some(path) = json_str(input, &["file_path", "path"]) {
            return path.to_string();
        }
        return String::new();
    }
    if is_read_tool(&lower) {
        if let Some(path) = json_str(input, &["file_path", "path", "file"]) {
            return format!("{path}{}", input_line_range_suffix(input));
        }
    }
    if matches!(lower.as_str(), "edit" | "multiedit" | "replace" | "str_replace" | "str_replace_editor" | "patch") {
        if let Some(path) = json_str(input, &["file_path", "path", "file"]) {
            let mut text = path.to_string();
            if let Some(edits) = input.get("edits").and_then(Value::as_array) {
                text.push_str(&format!(
                    " ({} edit{})",
                    edits.len(),
                    if edits.len() == 1 { "" } else { "s" }
                ));
            }
            return text;
        }
    }
    if matches!(lower.as_str(), "write" | "create" | "write_file") {
        if let Some(path) = json_str(input, &["file_path", "path", "file"]) {
            if let Some(content) = json_str(input, &["content", "text"]) {
                return format!("{path} ({} lines)", content.lines().count().max(1));
            }
            return path.to_string();
        }
    }
    if let Some(path) = json_str(
        input,
        &["file_path", "path", "file", "filename", "notebook_path"],
    ) {
        return format!("{path}{}", input_line_range_suffix(input));
    }
    if let Some(query) = json_str(input, &["query", "pattern", "q"]) {
        let mut text = format!("{query:?}");
        if let Some(path) = json_str(input, &["path", "file_path", "glob", "include"]) {
            text.push_str(&format!(" in {path}"));
        }
        return with_ellipsis(&collapse_ws(&text), 240);
    }
    if let Some(url) = json_str(input, &["url", "uri"]) {
        return with_ellipsis(url, 200);
    }
    if let Some(description) = json_str(input, &["description", "prompt", "id"]) {
        return with_ellipsis(&collapse_ws(description), 200);
    }
    summarize_json(input)
}

fn looks_like_path(token: &str) -> bool {
    if token.len() < 3 || token.len() > 200 {
        return false;
    }
    if token.starts_with('-') || token.starts_with("http://") || token.starts_with("https://") {
        return false;
    }
    if token.chars().any(|c| c.is_control()) {
        return false;
    }
    let chars: Vec<char> = token.chars().collect();
    let mut has_slash_path = false;
    for index in 1..chars.len().saturating_sub(1) {
        if chars[index] != '/' {
            continue;
        }
        let before = chars[index - 1];
        let after = chars[index + 1];
        if (before.is_alphanumeric() || matches!(before, '.' | '_' | '-'))
            && (after.is_alphanumeric() || matches!(after, '_' | '.'))
        {
            has_slash_path = true;
            break;
        }
    }
    if has_slash_path {
        return true;
    }
    const EXTS: [&str; 18] = [
        ".rs", ".py", ".ts", ".tsx", ".js", ".jsx", ".json", ".toml", ".md", ".go", ".java",
        ".c", ".h", ".cpp", ".sh", ".yml", ".yaml", ".txt",
    ];
    EXTS.iter().any(|ext| token.ends_with(ext))
}

fn extract_paths_from_input(name: &str, input: &Value) -> Vec<String> {
    let mut paths: Vec<String> = Vec::new();
    const KEYS: [&str; 12] = [
        "file_path",
        "path",
        "file",
        "filename",
        "cwd",
        "workdir",
        "working_dir",
        "directory",
        "dir",
        "notebook_path",
        "output_file",
        "output_path",
    ];
    for key in KEYS {
        if let Some(value) = input.get(key).and_then(Value::as_str) {
            push_unique(&mut paths, value);
        }
    }
    for key in ["files", "paths", "file_paths"] {
        if let Some(items) = input.get(key).and_then(Value::as_array) {
            for item in items {
                if let Some(value) = item.as_str() {
                    push_unique(&mut paths, value);
                }
            }
        }
    }
    if let Some(edits) = input.get("edits").and_then(Value::as_array) {
        for edit in edits {
            if let Some(value) = edit.get("file_path").and_then(Value::as_str) {
                push_unique(&mut paths, value);
            }
        }
    }
    if is_command_tool(&name.to_ascii_lowercase()) {
        if let Some(command) = json_str(input, &["command", "cmd", "script"]) {
            for token in command.split_whitespace() {
                let token = token.trim_matches(|c| matches!(c, '"' | '\'' | ';' | ',' | '(' | ')'));
                let token = token.rsplit('=').next().unwrap_or(token);
                if looks_like_path(token) {
                    push_unique(&mut paths, token);
                }
                if paths.len() >= 6 {
                    break;
                }
            }
        }
    }
    paths.truncate(6);
    paths
}

fn parse_int_after(text: &str) -> Option<i32> {
    const SKIP: &str = ": =\"'`[](){}";
    let mut chars = text.chars().peekable();
    let mut saw_separator = false;
    for _ in 0..24 {
        let c = *chars.peek()?;
        if c.is_ascii_digit() || c == '-' {
            let mut token = String::new();
            while let Some(&next) = chars.peek() {
                if next.is_ascii_digit() || (next == '-' && token.is_empty()) {
                    token.push(next);
                    chars.next();
                } else {
                    break;
                }
            }
            return token.parse::<i32>().ok();
        }
        if SKIP.contains(c) {
            saw_separator = true;
            chars.next();
            continue;
        }
        if c.is_whitespace() {
            chars.next();
            continue;
        }
        if saw_separator {
            return None;
        }
        return None;
    }
    None
}

fn parse_exit_code(content: &str) -> Option<i32> {
    let lower = content.to_ascii_lowercase();
    for needle in [
        "exit code",
        "exit status",
        "exited with code",
        "exited with status",
    ] {
        let mut from = 0usize;
        while let Some(position) = lower[from..].find(needle) {
            let at = from + position + needle.len();
            if let Some(code) = parse_int_after(&content[at..]) {
                return Some(code);
            }
            from = at;
        }
    }
    None
}

fn is_error_line(line: &str) -> bool {
    let t = line.trim();
    if t.is_empty() {
        return false;
    }
    let lower = t.to_ascii_lowercase();
    if lower.starts_with("error") {
        let rest = &t[5..];
        if rest.is_empty()
            || rest.starts_with(|c: char| matches!(c, ':' | '[' | ' ' | '!' | '('))
        {
            return true;
        }
    }
    if lower.starts_with("fatal:")
        || lower.starts_with("fatal error")
        || lower.starts_with("fatal ")
        || lower.starts_with("panic:")
        || lower.starts_with("npm err!")
        || lower.starts_with("caused by:")
        || lower.starts_with("traceback (most recent call last)")
    {
        return true;
    }
    if lower.starts_with("failed ")
        || lower.starts_with("fail ")
        || lower.contains("panicked at")
        || lower.contains("stack backtrace")
    {
        return true;
    }
    if lower.contains("error:")
        || lower.contains("error[")
        || lower.contains("error!")
        || lower.contains("exception:")
        || lower.contains("assertionerror")
    {
        return true;
    }
    if lower.contains("assertion") && lower.contains("failed") {
        return true;
    }
    if t.contains("FAILED") {
        return true;
    }
    false
}

fn error_lines(content: &str, limit: usize) -> Vec<String> {
    if limit == 0 {
        return Vec::new();
    }
    let lower_all = content.to_ascii_lowercase();
    let has_trace = lower_all.contains("backtrace")
        || lower_all.contains("traceback")
        || lower_all.contains("panicked at");
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for raw in content.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.len() > 2000 {
            continue;
        }
        let is_frame = has_trace && is_trace_frame(raw, trimmed);
        if is_error_line(trimmed) || is_frame || is_error_location_line(trimmed) {
            let text = with_ellipsis(trimmed, 300);
            if seen.insert(text.clone()) {
                out.push(text);
                if out.len() >= limit {
                    break;
                }
            }
        }
    }
    out
}

/// Compiler/frontend location pointers such as rustc's `--> src/a.rs:10:5`
/// or a Python/JS frame like `at run (src/a.js:10:5)`.
fn is_error_location_line(trimmed: &str) -> bool {
    if trimmed.starts_with("-->") || trimmed.starts_with("File \"") {
        return true;
    }
    if let Some(rest) = trimmed.strip_prefix("at ") {
        // Only frame-like `at ...:line` pointers, not prose such as `at least`.
        return rest.contains(':');
    }
    false
}

fn is_trace_frame(raw: &str, trimmed: &str) -> bool {
    if trimmed.starts_with("at ") || trimmed.starts_with("File \"") {
        return true;
    }
    if !raw.starts_with(' ') {
        return false;
    }
    let mut chars = trimmed.chars();
    let mut digits = 0usize;
    let mut rest = String::new();
    for c in chars.by_ref() {
        if c.is_ascii_digit() {
            digits += 1;
        } else {
            rest.push(c);
            break;
        }
    }
    rest.extend(chars);
    digits > 0 && rest.starts_with(": ")
}

fn is_test_summary_line(line: &str) -> bool {
    let t = line.trim();
    if t.is_empty() || t.len() > 400 {
        return false;
    }
    let lower = t.to_ascii_lowercase();
    if lower.contains("test result:") {
        return true;
    }
    if lower.contains("passed") && lower.contains("failed") {
        return true;
    }
    if lower.contains("passed")
        && (lower.contains("skipped")
            || lower.contains(" in ")
            || lower.contains("tests")
            || lower.starts_with("ok "))
    {
        return true;
    }
    if lower.contains("tests passed")
        || lower.contains("tests failed")
        || lower.contains("failures=")
    {
        return true;
    }
    if lower.starts_with("tests:") {
        return true;
    }
    false
}

fn test_summary_lines(content: &str, limit: usize) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for raw in content.lines() {
        let t = raw.trim();
        if is_test_summary_line(t) {
            let text = with_ellipsis(t, 200);
            if seen.insert(text.clone()) {
                out.push(text);
                if out.len() >= limit {
                    break;
                }
            }
        }
    }
    out
}

fn is_key_numeric_line(line: &str) -> bool {
    let t = line.trim();
    if t.is_empty() || t.len() > 300 {
        return false;
    }
    if !t.chars().any(|c| c.is_ascii_digit()) {
        return false;
    }
    let lower = t.to_ascii_lowercase();
    if t.contains('%') {
        return true;
    }
    const KEYS: [&str; 14] = [
        "tokens", "bytes", "ms", "seconds", "total", "count", "size", "saved", "passed", "failed",
        "coverage", "lines", "mb", "kb",
    ];
    KEYS.iter().any(|key| lower.contains(key))
}

fn numeric_output_lines(content: &str, limit: usize) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for raw in content.lines() {
        let t = raw.trim();
        if t.is_empty() || t.len() > 300 {
            continue;
        }
        if is_test_summary_line(t) || is_error_line(t) {
            continue;
        }
        if is_key_numeric_line(t) {
            let text = with_ellipsis(t, 160);
            if seen.insert(text.clone()) {
                out.push(text);
                if out.len() >= limit {
                    break;
                }
            }
        }
    }
    out
}

fn extract_urls(text: &str) -> Vec<String> {
    let mut starts: Vec<(usize, usize)> = Vec::new();
    for needle in ["https://", "http://"] {
        for (position, _) in text.match_indices(needle) {
            starts.push((position, needle.len()));
        }
    }
    starts.sort();
    let mut out: Vec<String> = Vec::new();
    let mut last_end = 0usize;
    for (position, prefix_len) in starts {
        if position < last_end {
            continue;
        }
        let rest = &text[position..];
        let mut end = rest.len();
        for (index, c) in rest.char_indices() {
            if index < prefix_len {
                continue;
            }
            if index > 500
                || c.is_whitespace()
                || matches!(c, '"' | '\'' | '<' | '>' | '`' | ')' | ']' | '}' | ',')
            {
                end = index;
                break;
            }
        }
        let mut url = &rest[..end];
        loop {
            let Some(last) = url.chars().last() else {
                break;
            };
            if matches!(last, '.' | ';' | ':' | '!' | '?') {
                url = &url[..url.len() - last.len_utf8()];
            } else {
                break;
            }
        }
        if url.len() > "https://".len() + 2 {
            last_end = position + url.len();
            out.push(url.to_string());
        }
    }
    out
}

fn parse_line_range_after(text: &str) -> Option<String> {
    let t = text.trim_start_matches(|c: char| matches!(c, ':' | ' ' | '('));
    let digits: String = t.chars().take_while(|c| c.is_ascii_digit()).collect();
    if digits.is_empty() {
        return None;
    }
    let rest = &t[digits.len()..];
    if let Some(after) = rest.strip_prefix('-') {
        let digits2: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
        if !digits2.is_empty() {
            return Some(format!("{digits}-{digits2}"));
        }
    }
    Some(digits)
}

fn extract_edit_line_range(content: &str) -> Option<String> {
    let lower = content.to_ascii_lowercase();
    for needle in ["edited lines ", "context after edit (lines ", "lines "] {
        let mut from = 0usize;
        while let Some(position) = lower[from..].find(needle) {
            let at = from + position + needle.len();
            if let Some(range) = parse_line_range_after(&content[at..]) {
                return Some(range);
            }
            from = at;
        }
    }
    None
}

fn parse_read_result_lines(content: &str) -> Option<(usize, usize)> {
    let mut first: Option<usize> = None;
    let mut last: Option<usize> = None;
    for line in content.lines() {
        let trimmed = line.trim_start();
        let digits: String = trimmed.chars().take_while(|c| c.is_ascii_digit()).collect();
        if digits.is_empty() {
            continue;
        }
        let rest = &trimmed[digits.len()..];
        if !rest.starts_with('\t') && !rest.starts_with(' ') {
            continue;
        }
        let Ok(number) = digits.parse::<usize>() else {
            continue;
        };
        if first.is_none() {
            first = Some(number);
        }
        last = Some(number);
    }
    match (first, last) {
        (Some(start), Some(end)) => Some((start, end)),
        _ => None,
    }
}

fn read_line_range(input: Option<&Value>, content: &str) -> Option<String> {
    if let Some((start, end)) = parse_read_result_lines(content) {
        return Some(if start == end {
            start.to_string()
        } else {
            format!("{start}-{end}")
        });
    }
    let input = input?;
    if let Some(start) = json_usize(input, &["start_line"]) {
        if let Some(end) = json_usize(input, &["end_line"]) {
            return Some(format!("{start}-{end}"));
        }
        if let Some(limit) = json_usize(input, &["limit"]) {
            if limit > 0 {
                return Some(format!("{start}-{}", start + limit - 1));
            }
        }
        return Some(start.to_string());
    }
    if let Some(offset) = json_usize(input, &["offset"]) {
        let start = offset + 1;
        if let Some(limit) = json_usize(input, &["limit"]) {
            if limit > 0 {
                return Some(format!("{start}-{}", offset + limit));
            }
        }
        return Some(start.to_string());
    }
    None
}

fn image_kb(data: &str) -> usize {
    let decoded = data.len().saturating_mul(3) / 4;
    decoded.div_ceil(1024).max(1)
}

fn render_image(media_type: &str, data: &str, call: Option<(&str, &Value)>) -> String {
    let kb = image_kb(data);
    match call {
        Some((name, input)) => {
            let desc = describe_tool_input(name, input);
            if desc.is_empty() {
                format!("[Image {media_type} {kb} KB; call was `{name}`]")
            } else {
                format!(
                    "[Image {media_type} {kb} KB; call was `{name}`: {}]",
                    with_ellipsis(&desc, 120)
                )
            }
        }
        None => format!("[Image {media_type} {kb} KB]"),
    }
}

fn render_reasoning(text: &str) -> String {
    let cleaned = collapse_ws(text);
    if cleaned.is_empty() {
        return "[Reasoning (not a fact; empty)]\n".to_string();
    }
    format!(
        "[Reasoning (not a fact; may be wrong or abandoned): {}]\n",
        first_chars_with_marker(&cleaned, REASONING_EXCERPT_CHARS)
    )
}

// ---------------------------------------------------------------------------
// Extraction renderer
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct CallInfo {
    name: String,
    input: Value,
    index: usize,
}

fn collect_tool_calls(messages: &[Message]) -> BTreeMap<String, CallInfo> {
    let mut calls: BTreeMap<String, CallInfo> = BTreeMap::new();
    for (index, message) in messages.iter().enumerate() {
        for block in &message.content {
            if let ContentBlock::ToolUse {
                id, name, input, ..
            } = block
            {
                calls.entry(id.clone()).or_insert_with(|| CallInfo {
                    name: name.clone(),
                    input: input.clone(),
                    index,
                });
            }
        }
    }
    calls
}

fn collect_native_call_inputs(messages: &[Message]) -> BTreeMap<String, Value> {
    let mut inputs: BTreeMap<String, Value> = BTreeMap::new();
    for message in messages {
        for block in &message.content {
            if let ContentBlock::ProviderNative { provider, item } = block {
                if let Some(display) =
                    jcode_message_types::provider_native::provider_native_display(provider, item)
                {
                    if display.output.is_none() {
                        if let Some(input) = display.input {
                            inputs.insert(display.id, input);
                        }
                    }
                }
            }
        }
    }
    inputs
}

fn role_label(role: &Role) -> &'static str {
    match role {
        Role::User => "User",
        Role::Assistant => "Assistant",
    }
}

fn first_user_text(messages: &[Message]) -> Option<&str> {
    for message in messages {
        if message.role != Role::User || message.is_internal_system_reminder() {
            continue;
        }
        for block in &message.content {
            if let ContentBlock::Text { text, .. } = block {
                if !text.trim().is_empty() {
                    return Some(text);
                }
            }
        }
    }
    None
}

/// Render a tool result for the summarizer: command line, paths from the call
/// arguments, exit code, error lines, and a head/tail output excerpt, capped
/// at [`TOOL_RESULT_INPUT_CAP_BYTES`].
fn render_tool_result_block(
    result_ref: &str,
    call_ref: Option<&str>,
    tool_name: Option<&str>,
    input: Option<&Value>,
    content: &str,
    is_error: bool,
) -> String {
    let name = tool_name.unwrap_or("unknown");
    let mut header = format!("[Tool result {result_ref} for `{name}`");
    if let Some(call_ref) = call_ref {
        header.push_str(&format!(" (call {call_ref})"));
    }
    header.push_str("]\n");

    let mut fixed = String::new();
    if let Some(input) = input {
        let description = describe_tool_input(name, input);
        if !description.is_empty() {
            fixed.push_str(&format!("call: {description}\n"));
        }
        let paths = extract_paths_from_input(name, input);
        if !paths.is_empty() {
            fixed.push_str(&format!("paths: {}\n", paths.join(", ")));
        }
    }
    if let Some(code) = parse_exit_code(content) {
        fixed.push_str(&format!("exit code: {code}\n"));
    } else if is_error {
        fixed.push_str("exit code: error (no exit code reported)\n");
    }

    let errors = error_lines(content, 12);
    let mut errors_section = String::new();
    if !errors.is_empty() {
        let mut section = format!("error lines ({}):\n", errors.len());
        for line in &errors {
            section.push_str(&format!("  {}\n", with_ellipsis(line, 300)));
        }
        errors_section = cap_text_bytes(
            &section,
            2048,
            "  ... (more error lines in the original)\n",
        );
    }

    let lines: Vec<&str> = content.lines().collect();
    let total_lines = lines.len();
    let cap = TOOL_RESULT_INPUT_CAP_BYTES;
    let fixed_len = header.len() + fixed.len() + errors_section.len();
    let mut output_section = String::new();
    if total_lines > 0 && fixed_len + 160 < cap {
        let (head_count, tail_count, show_all) =
            if total_lines <= TOOL_RESULT_HEAD_LINES + TOOL_RESULT_TAIL_LINES {
                (total_lines, 0usize, true)
            } else {
                (TOOL_RESULT_HEAD_LINES, TOOL_RESULT_TAIL_LINES, false)
            };
        let label = if show_all {
            format!("output ({total_lines} lines):\n")
        } else {
            format!(
                "output ({total_lines} lines; first {head_count} and last {tail_count} shown, {} omitted):\n",
                total_lines - head_count - tail_count
            )
        };
        let shown = head_count + tail_count;
        let available = cap.saturating_sub(fixed_len + label.len() + 200);
        let per_line = ((available / shown.max(1)).saturating_sub(4))
            .clamp(40, TOOL_RESULT_LINE_CAP_CHARS);
        let mut body = String::new();
        for line in lines.iter().take(head_count) {
            body.push_str("  ");
            body.push_str(&with_ellipsis(line.trim_end(), per_line));
            body.push('\n');
        }
        if !show_all {
            let omitted = total_lines - head_count - tail_count;
            body.push_str(&format!(
                "  ... ({omitted} lines omitted; original has {} chars) ...\n",
                content.len()
            ));
            for line in lines.iter().skip(total_lines - tail_count) {
                body.push_str("  ");
                body.push_str(&with_ellipsis(line.trim_end(), per_line));
                body.push('\n');
            }
        }
        output_section.push_str(&label);
        output_section.push_str(&body);
    } else if total_lines == 0 && !content.is_empty() {
        output_section.push_str(&format!(
            "output (1 line):\n  {}\n",
            with_ellipsis(content, 300)
        ));
    }

    let mut block = String::new();
    block.push_str(&header);
    block.push_str(&fixed);
    block.push_str(&errors_section);
    block.push_str(&output_section);
    let suffix = format!(
        "\n... [tool result excerpt truncated at 8 KiB; original has {} chars and stays in the transcript]\n",
        content.len()
    );
    cap_text_bytes(&block, cap, &suffix)
}

/// Render a consumed range as summarizer input.
///
/// Message refs are slice-relative (`m00001..` for the first message). When
/// the range is a sub-slice of a larger history, use
/// [`render_fold_input_at`] or [`render_fold_input_with_refs`] so refs match
/// the transcript.
pub fn render_fold_input(messages: &[Message], goal: Option<&str>) -> String {
    render_fold_input_with_refs(messages, goal, |index| format!("m{:05}", index + 1))
}

/// Like [`render_fold_input`], with refs starting at `start_index`
/// (`m{start_index + 1:05}` for the first message).
pub fn render_fold_input_at(messages: &[Message], goal: Option<&str>, start_index: usize) -> String {
    render_fold_input_with_refs(messages, goal, move |index| {
        format!("m{:05}", start_index + index + 1)
    })
}

/// Like [`render_fold_input`], with caller-provided refs.
pub fn render_fold_input_with_refs<F: Fn(usize) -> String>(
    messages: &[Message],
    goal: Option<&str>,
    start_ref: F,
) -> String {
    let calls = collect_tool_calls(messages);
    let native_inputs = collect_native_call_inputs(messages);
    let tool_calls = messages
        .iter()
        .flat_map(|message| message.content.iter())
        .filter(|block| matches!(block, ContentBlock::ToolUse { .. }))
        .count();

    let goal_text = goal
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|value| with_ellipsis(&collapse_ws(value), 800))
        .or_else(|| {
            first_user_text(messages).map(|text| with_ellipsis(&collapse_ws(text), 800))
        })
        .unwrap_or_else(|| "(none recorded)".to_string());

    let range = if messages.is_empty() {
        format!("{} (empty range)", start_ref(0))
    } else {
        format!("{}-{}", start_ref(0), start_ref(messages.len() - 1))
    };

    let mut out = String::new();
    out.push_str("## Session goal\n");
    out.push_str(&goal_text);
    out.push_str("\n\n## Range\n");
    out.push_str(&format!(
        "Summarising {range} ({} messages, {tool_calls} tool calls).\n",
        messages.len()
    ));
    out.push_str(&format!(
        "Originals are not lost: the messages below stay in the transcript. {} State what is truncated or unknown instead of guessing.\n\n",
        crate::voice::RETENTION_SENTENCE
    ));
    out.push_str("## Messages\n\n");

    let mut last_tool_use: Option<(String, Value)> = None;
    for (index, message) in messages.iter().enumerate() {
        let reference = start_ref(index);
        out.push_str(&format!("### {reference} {}\n", role_label(&message.role)));
        let result_call_id: Option<String> = message.content.iter().find_map(|block| match block {
            ContentBlock::ToolResult { tool_use_id, .. } => Some(tool_use_id.clone()),
            _ => None,
        });
        let mut wrote_block = false;
        for block in &message.content {
            match block {
                ContentBlock::Text { text, .. } => {
                    if text.trim().is_empty() {
                        continue;
                    }
                    out.push_str(text.trim_end());
                    out.push_str("\n\n");
                    wrote_block = true;
                }
                ContentBlock::Reasoning { text } | ContentBlock::ReasoningTrace { text } => {
                    out.push_str(&render_reasoning(text));
                    wrote_block = true;
                }
                ContentBlock::AnthropicThinking { thinking, .. } => {
                    out.push_str(&render_reasoning(thinking));
                    wrote_block = true;
                }
                ContentBlock::OpenAIReasoning {
                    summary,
                    encrypted_content,
                    ..
                } => {
                    let joined = summary.join(" ");
                    let source = if !joined.trim().is_empty() {
                        joined
                    } else if encrypted_content.is_some() {
                        "(encrypted reasoning; text not shown)".to_string()
                    } else {
                        "(empty reasoning)".to_string()
                    };
                    out.push_str(&render_reasoning(&source));
                    wrote_block = true;
                }
                ContentBlock::ToolUse {
                    name, input, ..
                } => {
                    let description = describe_tool_input(name, input);
                    if description.is_empty() {
                        out.push_str(&format!("[Tool call `{name}`]\n"));
                    } else {
                        out.push_str(&format!("[Tool call `{name}`: {description}]\n"));
                    }
                    last_tool_use = Some((name.clone(), input.clone()));
                    wrote_block = true;
                }
                ContentBlock::ToolResult {
                    tool_use_id,
                    content,
                    is_error,
                } => {
                    let call = calls.get(tool_use_id);
                    let call_ref = call.map(|info| start_ref(info.index));
                    let block_text = render_tool_result_block(
                        &reference,
                        call_ref.as_deref(),
                        call.map(|info| info.name.as_str()),
                        call.map(|info| &info.input),
                        content,
                        is_error.unwrap_or(false),
                    );
                    out.push_str(&block_text);
                    out.push('\n');
                    wrote_block = true;
                }
                ContentBlock::Image { media_type, data } => {
                    let call = result_call_id
                        .as_deref()
                        .and_then(|id| calls.get(id))
                        .map(|info| (info.name.as_str(), &info.input))
                        .or_else(|| {
                            last_tool_use
                                .as_ref()
                                .map(|(name, input)| (name.as_str(), input))
                        });
                    out.push_str(&render_image(media_type, data, call));
                    out.push('\n');
                    wrote_block = true;
                }
                ContentBlock::ToolReference { tool_name, .. } => {
                    out.push_str(&format!("[Tool reference: {tool_name}]\n"));
                    wrote_block = true;
                }
                ContentBlock::OpenAICompaction { encrypted_content } => {
                    out.push_str(&format!(
                        "[OpenAI native compaction payload: {} chars]\n",
                        encrypted_content.len()
                    ));
                    wrote_block = true;
                }
                ContentBlock::ProviderNative { provider, item } => {
                    let Some(display) =
                        jcode_message_types::provider_native::provider_native_display(provider, item)
                    else {
                        continue;
                    };
                    if display.output.is_none() {
                        continue;
                    }
                    let input = native_inputs.get(&display.id);
                    if let Some(text) = jcode_message_types::provider_native::provider_native_text_fallback(
                        provider, item, input,
                    ) {
                        let body = cap_text_bytes(
                            &text,
                            TOOL_RESULT_INPUT_CAP_BYTES,
                            "\n... (truncated at 8 KiB; original available with recall)\n",
                        );
                        out.push_str(&format!(
                            "[Provider-native result ({}): {body}]\n",
                            display.name
                        ));
                        wrote_block = true;
                    }
                }
            }
        }
        if !wrote_block {
            out.push_str("(no renderable content)\n");
        }
        out.push('\n');
    }
    out
}

// ---------------------------------------------------------------------------
// Prompt builder
// ---------------------------------------------------------------------------

fn finish_fold_prompt(input: String, max_prompt_chars: usize) -> String {
    let instructions = FOLD_SUMMARY_INSTRUCTIONS;
    let overhead = instructions.len() + RANGE_TRUNCATION_MARKER.len() + 8;
    let mut text = input;
    if max_prompt_chars <= overhead + instructions.len() {
        // Even the scoring text alone would overflow: return it truncated.
        return truncate_str_boundary(instructions, max_prompt_chars.max(1)).to_string();
    }
    let budget = max_prompt_chars.saturating_sub(overhead + 1);
    if text.len() > budget {
        let kept = truncate_str_boundary(&text, budget);
        text = kept.to_string();
        text.push_str(RANGE_TRUNCATION_MARKER);
    }
    format!("{text}\n---\n\n{instructions}")
}

/// Build the summarizer prompt: rendered range plus [`FOLD_SUMMARY_INSTRUCTIONS`],
/// truncating the rendered range if needed so the whole prompt is at most
/// `max_prompt_chars` bytes.
pub fn build_fold_summary_prompt(
    messages: &[Message],
    goal: Option<&str>,
    max_prompt_chars: usize,
) -> String {
    let input = render_fold_input(messages, goal);
    finish_fold_prompt(input, max_prompt_chars)
}

/// Like [`build_fold_summary_prompt`], with refs starting at `start_index`.
pub fn build_fold_summary_prompt_at(
    messages: &[Message],
    goal: Option<&str>,
    start_index: usize,
    max_prompt_chars: usize,
) -> String {
    let input = render_fold_input_at(messages, goal, start_index);
    finish_fold_prompt(input, max_prompt_chars)
}

/// Like [`build_fold_summary_prompt`], with caller-provided refs.
pub fn build_fold_summary_prompt_with_refs<F: Fn(usize) -> String>(
    messages: &[Message],
    goal: Option<&str>,
    start_ref: F,
    max_prompt_chars: usize,
) -> String {
    let input = render_fold_input_with_refs(messages, goal, start_ref);
    finish_fold_prompt(input, max_prompt_chars)
}

// ---------------------------------------------------------------------------
// Deterministic extractive fold
// ---------------------------------------------------------------------------

#[derive(Default)]
struct RangeStats {
    tool_calls: usize,
    edits: usize,
    failed: usize,
}

enum ExtractiveBody {
    Text(String),
    LargeOutput { content: String },
}

struct ExtractiveBlock {
    index: usize,
    order: usize,
    score: i32,
    body: ExtractiveBody,
}

#[derive(Default)]
struct ExtractiveBuilder {
    blocks: Vec<ExtractiveBlock>,
    seen: HashSet<String>,
    order: usize,
}

impl ExtractiveBuilder {
    fn push(&mut self, index: usize, score: i32, text: String) {
        if text.trim().is_empty() {
            return;
        }
        if !self.seen.insert(text.clone()) {
            return;
        }
        let order = self.order;
        self.order += 1;
        self.blocks.push(ExtractiveBlock {
            index,
            order,
            score,
            body: ExtractiveBody::Text(text),
        });
    }

    fn push_large(&mut self, index: usize, score: i32, content: &str) {
        let key = format!(
            "large:{index}:{}:{}",
            content.len(),
            truncate_str_boundary(content, 64)
        );
        if !self.seen.insert(key) {
            return;
        }
        let order = self.order;
        self.order += 1;
        self.blocks.push(ExtractiveBlock {
            index,
            order,
            score,
            body: ExtractiveBody::LargeOutput {
                content: content.to_string(),
            },
        });
    }
}

/// Char budget for an extractive fold: a quarter of the range, capped at
/// [`EXTRACTIVE_TOOL_ONLY_BUDGET`] for tool-only ranges (and at
/// [`EXTRACTIVE_PROSE_BUDGET`] otherwise), with a floor of
/// [`EXTRACTIVE_MIN_BUDGET`] so a short range does not collapse to its header.
pub fn extractive_char_budget(range_chars: usize, tool_only: bool) -> usize {
    let quarter = range_chars / 4;
    if tool_only {
        quarter.min(EXTRACTIVE_TOOL_ONLY_BUDGET).max(EXTRACTIVE_MIN_BUDGET)
    } else {
        quarter.min(EXTRACTIVE_PROSE_BUDGET).max(EXTRACTIVE_MIN_BUDGET)
    }
}

fn is_trivial_command(command: &str) -> bool {
    let t = command.trim();
    if t.is_empty() {
        return true;
    }
    if t.contains("&&")
        || t.contains("||")
        || t.contains(';')
        || t.contains('|')
        || t.contains('>')
        || t.contains('<')
        || t.contains('\n')
    {
        return false;
    }
    let first = t.split_whitespace().next().unwrap_or("");
    let first = first.rsplit('/').next().unwrap_or(first);
    matches!(
        first,
        "cd" | "pwd" | "ls" | "ll" | "la" | "echo" | "printf" | "true" | "false" | ":" | "clear"
            | "sleep" | "export" | "set" | "unset" | "which" | "type" | "date" | "whoami"
            | "hostname" | "tput"
    )
}

fn is_test_command(command: &str) -> bool {
    let lower = command.to_ascii_lowercase();
    const NEEDLES: [&str; 22] = [
        "cargo test",
        "cargo nextest",
        "cargo check",
        "cargo clippy",
        "pytest",
        "python -m pytest",
        "npm test",
        "npm run test",
        "yarn test",
        "pnpm test",
        "go test",
        "jest",
        "vitest",
        "bun test",
        "make test",
        "mvn test",
        "gradle test",
        "rspec",
        "phpunit",
        "dotnet test",
        "ctest",
        "bazel test",
    ];
    NEEDLES.iter().any(|needle| lower.contains(needle))
        || lower.starts_with("test ")
        || lower.contains(" && test ")
        || lower.contains("; test ")
        || lower.contains("cargo test")
        || lower.contains(" --test")
}

fn is_workflow_command(command: &str) -> bool {
    let t = command.trim();
    let first = t.split_whitespace().next().unwrap_or("");
    let first = first.rsplit('/').next().unwrap_or(first);
    matches!(
        first,
        "git" | "cargo" | "make" | "npm" | "yarn" | "pnpm" | "bun" | "go" | "python" | "python3"
            | "node" | "deno" | "docker" | "kubectl" | "gh" | "just" | "cmake" | "ninja"
            | "gradle" | "mvn" | "dotnet" | "swift" | "mix" | "uv" | "pixi" | "pip" | "pip3"
    ) || t.contains(" && ")
        || t.contains("; ")
}

fn range_stats(messages: &[Message]) -> RangeStats {
    let mut stats = RangeStats::default();
    for message in messages {
        for block in &message.content {
            match block {
                ContentBlock::ToolUse { name, .. } => {
                    stats.tool_calls += 1;
                    if is_edit_tool(&name.to_ascii_lowercase()) {
                        stats.edits += 1;
                    }
                }
                ContentBlock::ToolResult {
                    content, is_error, ..
                } => {
                    let exit = parse_exit_code(content);
                    let failed = exit.map(|code| code != 0).unwrap_or(is_error.unwrap_or(false));
                    if failed {
                        stats.failed += 1;
                    }
                }
                _ => {}
            }
        }
    }
    stats
}

fn large_output_snippet(content: &str, allowance: usize) -> String {
    if allowance < 100 {
        return String::new();
    }
    const MARKER_RESERVE: usize = 48;
    let snippet_budget = allowance.saturating_sub(MARKER_RESERVE);
    let head_budget = snippet_budget / 2;
    let tail_budget = snippet_budget - head_budget;
    if content.len() <= head_budget + tail_budget {
        return truncate_str_boundary(content, allowance).to_string();
    }
    let head = truncate_str_boundary(content, head_budget);
    let tail = tail_str_boundary(content, tail_budget);
    let omitted = content.len().saturating_sub(head.len() + tail.len());
    let snippet = format!("{head}\n  ... ({omitted} chars omitted) ...\n  {tail}");
    if snippet.len() > allowance {
        truncate_str_boundary(&snippet, allowance).to_string()
    } else {
        snippet
    }
}

/// Deterministic, model-free summary of a consumed range. Tool facts
/// (commands with exit codes, files read or edited with line ranges, exact
/// errors, test counts, key numbers, URLs, and head/tail snippets of large
/// outputs) become bullets ranked structurally, each tagged with the nearest
/// message ref from `start_ref`.
pub fn extractive_fold(messages: &[Message], start_ref: impl Fn(usize) -> String) -> String {
    extractive_fold_with_budget(messages, &start_ref, None)
}

/// Like [`extractive_fold`] with refs starting at `start_index`.
pub fn extractive_fold_at(messages: &[Message], start_index: usize) -> String {
    let start_ref = |index: usize| format!("m{:05}", start_index + index + 1);
    extractive_fold_with_budget(messages, &start_ref, None)
}

fn extractive_fold_with_budget(
    messages: &[Message],
    start_ref: &impl Fn(usize) -> String,
    budget_override: Option<usize>,
) -> String {
    let range_chars = range_char_count(messages);
    let tool_only = range_is_tool_only(messages);
    let stats = range_stats(messages);
    let calls = collect_tool_calls(messages);
    let result_ids: HashSet<&str> = messages
        .iter()
        .flat_map(|message| message.content.iter())
        .filter_map(|block| match block {
            ContentBlock::ToolResult { tool_use_id, .. } => Some(tool_use_id.as_str()),
            _ => None,
        })
        .collect();

    let first_ref = start_ref(0);
    let last_ref = if messages.is_empty() {
        first_ref.clone()
    } else {
        start_ref(messages.len() - 1)
    };
    let header = format!(
        "[folds {first_ref}-{last_ref}: {} msgs, {} tool calls, {} edits, {} failed commands]",
        messages.len(),
        stats.tool_calls,
        stats.edits,
        stats.failed
    );
    let budget = budget_override.unwrap_or_else(|| extractive_char_budget(range_chars, tool_only));
    if header.len() > budget {
        return truncate_str_boundary(&header, budget).to_string();
    }

    let mut builder = ExtractiveBuilder::default();
    for (index, message) in messages.iter().enumerate() {
        for block in &message.content {
            match block {
                ContentBlock::Text { text, .. } => {
                    let cleaned = collapse_ws(text);
                    if cleaned.is_empty() || message.is_internal_system_reminder() {
                        continue;
                    }
                    let (score, label) = if message.role == Role::User {
                        // Prose outranks every tool fact: it is where the goal,
                        // the requirements and the decisions with their reasons
                        // live, and nothing else in the range repeats them.
                        (130, "user")
                    } else {
                        (115, "assistant")
                    };
                    builder.push(
                        index,
                        score,
                        format!(
                            "{label}: {}",
                            with_ellipsis(&cleaned, EXTRACTIVE_PROSE_EXCERPT_CHARS)
                        ),
                    );
                    for url in extract_urls(text) {
                        builder.push(index, 70, format!("url: {url}"));
                    }
                }
                ContentBlock::Image { media_type, data } => {
                    builder.push(index, 60, format!("image: {media_type} {} KB", image_kb(data)));
                }
                ContentBlock::ToolUse {
                    id, name, input, ..
                } => {
                    let lower = name.to_ascii_lowercase();
                    if !result_ids.contains(id.as_str()) {
                        let description = describe_tool_input(name, input);
                        let score = if is_edit_tool(&lower) {
                            100
                        } else if is_command_tool(&lower) && is_test_command(&description) {
                            95
                        } else if is_command_tool(&lower) && is_workflow_command(&description) {
                            75
                        } else if is_command_tool(&lower) {
                            60
                        } else {
                            55
                        };
                        let text = if description.is_empty() {
                            lower.clone()
                        } else {
                            format!("{lower}: {}", with_ellipsis(&description, 180))
                        };
                        builder.push(index, score, text);
                    }
                }
                ContentBlock::ToolResult {
                    tool_use_id,
                    content,
                    is_error,
                } => {
                    let call = calls.get(tool_use_id);
                    let name = call.map(|info| info.name.as_str()).unwrap_or("unknown");
                    let lower = name.to_ascii_lowercase();
                    let input = call.map(|info| &info.input);
                    let exit = parse_exit_code(content);
                    let reported_error = is_error.unwrap_or(false);
                    let failed = exit.map(|code| code != 0).unwrap_or(reported_error);

                    if is_command_tool(&lower) {
                        let command = input
                            .and_then(|value| json_str(value, &["command", "cmd", "script"]))
                            .unwrap_or("")
                            .trim();
                        if !(is_trivial_command(command) && !failed) {
                            let command_flat = with_ellipsis(&collapse_ws(command), 200);
                            let status = match exit {
                                Some(code) => format!("exit {code}"),
                                None if reported_error => "error".to_string(),
                                None => "no exit code".to_string(),
                            };
                            let score = if is_test_command(command) {
                                95
                            } else if is_workflow_command(command) {
                                75
                            } else {
                                60
                            };
                            let text = if command_flat.is_empty() {
                                format!("bash -> {status}")
                            } else {
                                format!("bash `{command_flat}` -> {status}")
                            };
                            builder.push(index, score, text);
                        }
                    } else if is_edit_tool(&lower) {
                        let path = input
                            .and_then(|value| json_str(value, &["file_path", "path", "file"]))
                            .unwrap_or("(unknown path)");
                        let mut text = format!("{lower} {path}");
                        if let Some(range) = extract_edit_line_range(content) {
                            text.push_str(&format!(":{range}"));
                        }
                        if failed {
                            text.push_str(" (failed)");
                        }
                        builder.push(index, 100, text);
                    } else if is_read_tool(&lower) {
                        let path = input
                            .and_then(|value| json_str(value, &["file_path", "path", "file"]))
                            .unwrap_or("(unknown path)");
                        let mut text = format!("read {path}");
                        if let Some(range) = read_line_range(input, content) {
                            text.push_str(&format!(":{range}"));
                        }
                        builder.push(index, 70, text);
                    } else if is_search_tool(&lower) {
                        let description = input
                            .map(|value| describe_tool_input(name, value))
                            .unwrap_or_default();
                        let text = if description.is_empty() {
                            lower.clone()
                        } else {
                            format!("{lower}: {}", with_ellipsis(&description, 180))
                        };
                        builder.push(index, 65, text);
                    } else {
                        let description = input
                            .map(|value| describe_tool_input(name, value))
                            .unwrap_or_default();
                        let text = if description.is_empty() {
                            lower.clone()
                        } else {
                            format!("{lower}: {}", with_ellipsis(&description, 180))
                        };
                        builder.push(index, 55, text);
                    }

                    let mut emitted: HashSet<String> = HashSet::new();
                    if is_command_tool(&lower) || reported_error || failed {
                        for line in error_lines(content, 3) {
                            emitted.insert(collapse_ws(&line));
                            builder.push(
                                index,
                                120,
                                format!("error: {}", with_ellipsis(&line, 240)),
                            );
                        }
                    }
                    if is_command_tool(&lower) {
                        for line in test_summary_lines(content, 2) {
                            if !emitted.insert(collapse_ws(&line)) {
                                continue;
                            }
                            builder.push(
                                index,
                                110,
                                format!("tests: {}", with_ellipsis(&line, 200)),
                            );
                        }
                        for line in numeric_output_lines(content, 2) {
                            if !emitted.insert(collapse_ws(&line)) {
                                continue;
                            }
                            builder.push(
                                index,
                                50,
                                format!("output: {}", with_ellipsis(&line, 160)),
                            );
                        }
                        if content.len() > LARGE_OUTPUT_CHARS {
                            builder.push_large(index, 85, content);
                        } else if let Some(first) = content.lines().map(str::trim).find(|l| !l.is_empty()) {
                            builder.push(
                                index,
                                55,
                                format!("output: {}", with_ellipsis(first, 160)),
                            );
                        }
                    }
                    for url in extract_urls(content) {
                        builder.push(index, 70, format!("url: {url}"));
                    }
                }
                ContentBlock::OpenAICompaction { .. } => {
                    builder.push(index, 40, "native context compaction payload".to_string());
                }
                ContentBlock::ProviderNative { .. } => {
                    let provider_item = match block {
                        ContentBlock::ProviderNative { provider, item } => Some((provider, item)),
                        _ => None,
                    };
                    if let Some((provider, item)) = provider_item {
                        if let Some(display) =
                            jcode_message_types::provider_native::provider_native_display(provider, item)
                        {
                            let text = if display.output.is_some() {
                                format!("{} result", display.name)
                            } else {
                                format!("{} call", display.name)
                            };
                            builder.push(index, 55, text);
                        }
                    }
                }
                ContentBlock::Reasoning { .. }
                | ContentBlock::ReasoningTrace { .. }
                | ContentBlock::AnthropicThinking { .. }
                | ContentBlock::OpenAIReasoning { .. }
                | ContentBlock::ToolReference { .. } => {}
            }
        }
    }

    // Rank structurally: prose (goal, requirements, decisions) outranks
    // error/test/edit facts, which outrank narrative and tool noise.
    // Ties go to the newest block, then to later blocks in the same message.
    let mut ranked: Vec<usize> = (0..builder.blocks.len()).collect();
    ranked.sort_by(|&left, &right| {
        let a = &builder.blocks[left];
        let b = &builder.blocks[right];
        b.score
            .cmp(&a.score)
            .then(b.index.cmp(&a.index))
            .then(b.order.cmp(&a.order))
    });
    ranked.truncate(EXTRACTIVE_MAX_BLOCKS);

    let mut remaining = budget.saturating_sub(header.len() + 1);
    let mut chosen: Vec<(usize, usize, String)> = Vec::new();
    for position in ranked {
        let block = &builder.blocks[position];
        let reference = start_ref(block.index);
        match &block.body {
            ExtractiveBody::Text(text) => {
                let bullet = format!("- {text} [{reference}]");
                let cost = bullet.len() + 1;
                if cost <= remaining {
                    remaining -= cost;
                    chosen.push((block.index, block.order, bullet));
                }
            }
            ExtractiveBody::LargeOutput { content } => {
                let prefix = format!("- output {}; ", format_size_chars(content.len()));
                let suffix = format!(" [{reference}]");
                let fixed = prefix.len() + suffix.len() + 1;
                if remaining > fixed + 100 {
                    let allowance = remaining - fixed;
                    let snippet = large_output_snippet(content, allowance);
                    if !snippet.is_empty() {
                        let bullet = format!("{prefix}{snippet}{suffix}");
                        if bullet.len() + 1 <= remaining {
                            remaining -= bullet.len() + 1;
                            chosen.push((block.index, block.order, bullet));
                        }
                    }
                }
            }
        }
    }

    chosen.sort_by_key(|(index, order, _)| (*index, *order));
    let mut out = header;
    for (_, _, bullet) in chosen {
        out.push('\n');
        out.push_str(&bullet);
    }
    if out.len() > budget {
        out = truncate_str_boundary(&out, budget).to_string();
    }
    out
}

#[cfg(test)]
mod tests;
