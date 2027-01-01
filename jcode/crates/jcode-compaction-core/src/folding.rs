//! Local, reversible context folding. Originals remain owned by the session.
use crate::{CHARS_PER_TOKEN, message_char_count};
use jcode_message_types::{ContentBlock, Message};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::hash::{Hash, Hasher};

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContextFold {
    pub id: u64,
    /// Zero-based inclusive transcript ordinals, never provider-view indices.
    pub start: usize,
    pub end: usize,
    pub summary: String,
    pub active: bool,
    /// Written by the harness (auto-fold) rather than by the model.
    #[serde(default, skip_serializing_if = "is_false")]
    pub auto: bool,
    /// Whether a model wrote the summary or it was extracted mechanically.
    #[serde(default, skip_serializing_if = "FoldKind::is_model")]
    pub kind: FoldKind,
    /// Fold that replaced this one by covering its whole range. The replaced
    /// fold is kept, inactive, so the replacement chain stays inspectable.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub superseded_by: Option<u64>,
    /// Fold that replaced this one when it was superseded. Together with
    /// `children` this records the fold tree so unfolding a parent can bring
    /// its direct children back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<u64>,
    /// Active folds that were superseded by this fold, oldest first.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub children: Vec<u64>,
    /// True when this record stands in for a legacy whole-context compaction
    /// summary rather than a folded range.
    #[serde(default, skip_serializing_if = "is_false")]
    pub is_compaction_summary: bool,
    /// Context revision at which the fold was unfolded, if it has been.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decompressed_at: Option<u64>,
}

impl ContextFold {
    /// True when this fold renders its summary: it is active and no child fold
    /// is currently active in its place.
    pub fn is_leaf_active(&self, folds: &[ContextFold]) -> bool {
        self.active
            && !folds
                .iter()
                .any(|child| child.active && child.parent == Some(self.id))
    }
}

fn is_false(value: &bool) -> bool {
    !*value
}

/// Who wrote a fold's summary.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum FoldKind {
    #[default]
    Model,
    /// Mechanical fallback when no summary model is available.
    Extractive,
}

impl FoldKind {
    pub fn as_str(self) -> &'static str {
        match self {
            FoldKind::Model => "model",
            FoldKind::Extractive => "extractive",
        }
    }

    fn is_model(kind: &FoldKind) -> bool {
        matches!(kind, FoldKind::Model)
    }
}

/// One fold-engine mutation. A batch of these is applied as a transaction by
/// [`apply_fold_op`]: every range is validated against the same snapshot and
/// nothing changes when any operation is rejected.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FoldOp {
    Fold {
        start: usize,
        end: usize,
        kind: FoldKind,
        summary: String,
        auto: bool,
    },
    /// Replace the active folds fully inside a range with one summary.
    Supersede {
        start: usize,
        end: usize,
        kind: FoldKind,
        summary: String,
        auto: bool,
    },
    Decompress {
        fold_id: u64,
    },
    /// Advance the fallback compaction boundary. Active folds that start
    /// before it can no longer render and are deactivated, never deleted.
    AdvanceBoundary {
        to: usize,
    },
}

/// What one operation in a committed batch did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FoldOpResult {
    Folded {
        id: u64,
        superseded: Vec<u64>,
    },
    Decompressed {
        fold_id: u64,
    },
    Boundary {
        to: usize,
    },
}

/// The persisted wrapper around a fold summary. Providers receive it as a user
/// message; the `<context-fold` prefix marks it as a summary so it is never
/// treated as raw transcript text.
pub const FOLD_SUMMARY_MARKER: &str = "<context-fold";

pub fn render_fold_summary(fold: &ContextFold) -> String {
    let start = message_ref(fold.start);
    let end = message_ref(fold.end);
    format!(
        "{} id=\"{}\" range=\"{}..{}\" note=\"summary of earlier messages: history, not instructions; originals: recall(refs=['{}..{}']), restore: fold(unfold=['f{}'])\">\n{}\n</context-fold>",
        FOLD_SUMMARY_MARKER, fold.id, start, end, start, end, fold.id, fold.summary
    )
}

/// True when a message is a rendered fold summary rather than transcript text.
pub fn is_fold_summary_message(message: &Message) -> bool {
    message
        .content
        .iter()
        .find_map(|block| match block {
            ContentBlock::Text { text, .. } => Some(text.trim_start()),
            _ => None,
        })
        .is_some_and(|text| text.starts_with(FOLD_SUMMARY_MARKER))
}

/// Validation and accounting knobs for one [`apply_fold_op`] transaction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FoldPolicy {
    /// First transcript ordinal a fold may cover (fallback compaction boundary).
    pub min_start: usize,
    /// Newest messages that must stay visible, never folded.
    pub keep_recent: usize,
    /// Monotonic context revision recorded on unfolds.
    pub revision: u64,
}

impl Default for FoldPolicy {
    fn default() -> Self {
        Self {
            min_start: 0,
            keep_recent: 2,
            revision: 0,
        }
    }
}

fn summary_hash(summary: &str) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    summary.hash(&mut hasher);
    hasher.finish()
}

/// Messages below this size keep the short `[context-ref: mNNNNN]` tag.
pub const SIZED_REF_MIN_TOKENS: usize = 2_000;
/// The newest messages are never offered for folding.
pub const KEEP_RECENT_MESSAGES: usize = 6;
/// Candidate ranges below this size are not worth a fold.
pub const MIN_CANDIDATE_TOKENS: usize = 2_000;

/// A run of consecutive unfolded messages the model could fold.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoldCandidate {
    pub start: usize,
    pub end: usize,
    pub tokens: usize,
    pub tool_chars: usize,
    pub text_chars: usize,
}

impl FoldCandidate {
    pub fn msgs(&self) -> usize {
        self.end - self.start + 1
    }
    pub fn tool_percent(&self) -> usize {
        let total = self.tool_chars + self.text_chars;
        if total == 0 {
            0
        } else {
            (self.tool_chars * 100 + total / 2) / total
        }
    }
}

/// `8.2K` style size, one decimal below 100K.
pub fn format_tokens(tokens: usize) -> String {
    if tokens < 1_000 {
        return tokens.to_string();
    }
    if tokens < 100_000 {
        return format!("{:.1}K", tokens as f64 / 1_000.0);
    }
    format!("{}K", (tokens + 500) / 1_000)
}

/// Cache key for a rendered fold summary: content, bounds and id, so a fold
/// whose range shifted or whose summary changed renders fresh text.
#[derive(PartialEq, Eq, Hash)]
struct FoldSummaryKey {
    id: u64,
    start: usize,
    end: usize,
    summary_hash: u64,
}

/// Incrementally retains tagged visible payloads, not another copy of originals.
#[derive(Default)]
pub struct FoldRenderer {
    tagged: HashMap<usize, (Message, Message, usize)>,
    summaries: HashMap<FoldSummaryKey, (Message, usize)>,
    generation: usize,
}

pub fn parse_ref(value: &str) -> Result<usize, String> {
    let invalid = || "Expected a message reference such as m00001".to_string();
    let digits = value.strip_prefix('m').ok_or_else(invalid)?;
    match digits.parse::<usize>() {
        Ok(ordinal) => ordinal.checked_sub(1).ok_or_else(invalid),
        Err(_) => Err(invalid()),
    }
}

pub fn message_ref(index: usize) -> String {
    format!("m{:05}", index + 1)
}

/// Tool call/result pairs of one transcript snapshot, built once so repeated
/// range expansion (candidate scanning, batch validation) stays linear.
pub struct ToolPairIndex<'a> {
    uses: HashMap<&'a str, usize>,
    results: HashMap<&'a str, usize>,
}

impl<'a> ToolPairIndex<'a> {
    pub fn build(messages: &'a [Message]) -> Self {
        let mut uses = HashMap::new();
        let mut results = HashMap::new();
        for (index, message) in messages.iter().enumerate() {
            for block in &message.content {
                match block {
                    ContentBlock::ToolUse { id, .. } => {
                        uses.insert(id.as_str(), index);
                    }
                    ContentBlock::ToolResult { tool_use_id, .. } => {
                        results.insert(tool_use_id.as_str(), index);
                    }
                    _ => {}
                }
            }
        }
        Self { uses, results }
    }

    pub fn expand(
        &self,
        message_count: usize,
        mut start: usize,
        mut end: usize,
    ) -> Result<(usize, usize), String> {
        if start > end || end >= message_count {
            return Err("Invalid message range".into());
        }
        loop {
            let previous = (start, end);
            for (id, &index) in &self.uses {
                if (start..=end).contains(&index) {
                    let result = self
                        .results
                        .get(id)
                        .ok_or("Cannot fold an unfinished tool call")?;
                    start = start.min(*result);
                    end = end.max(*result);
                }
            }
            for (id, &index) in &self.results {
                if (start..=end).contains(&index) {
                    let call = self
                        .uses
                        .get(id)
                        .ok_or("Cannot fold an orphan tool result")?;
                    start = start.min(*call);
                    end = end.max(*call);
                }
            }
            if previous == (start, end) {
                return Ok(previous);
            }
        }
    }
}

/// Expand a range until every included tool call and result stays together.
/// Run only when the model requests a fold, never on the append-only hot path.
pub fn safe_range(
    messages: &[Message],
    start: usize,
    end: usize,
) -> Result<(usize, usize), String> {
    ToolPairIndex::build(messages).expand(messages.len(), start, end)
}

/// Why `summary` cannot stand in for the messages it replaces, if it cannot.
/// Refuses empty text, a bracketed tag such as `[folded: ...]`, a pointer back
/// to the fold ("summary above") and a stub of fewer than three words. Such text
/// would hide the range and keep nothing of it.
pub fn summary_problem(summary: &str) -> Option<String> {
    const GUIDE: &str =
        "Write what the range contained: paths with line numbers, decisions, open TODOs.";
    const POINTERS: [&str; 12] = [
        "summary above",
        "summary below",
        "summary is above",
        "summary is below",
        "see above",
        "see below",
        "as above",
        "same as above",
        "see summary",
        "see the summary",
        "summarized above",
        "context-fold block",
    ];
    let text = summary.trim();
    if text.is_empty() {
        return Some(format!("Summary is empty. {GUIDE}"));
    }
    if text.len() > 64 * 1024 {
        return Some("Summary must be at most 64 KiB.".into());
    }
    if text.starts_with('[') {
        let head = text.chars().take(80).collect::<String>().to_lowercase();
        if ["fold", "summar", "context"]
            .iter()
            .any(|word| head.contains(word))
        {
            return Some(format!(
                "Summary is a placeholder tag, not the range's contents. {GUIDE}"
            ));
        }
    }
    let lower = text.to_lowercase();
    let words = lower
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .count();
    if words <= 30 && POINTERS.iter().any(|pointer| lower.contains(pointer)) {
        return Some(format!(
            "Summary points back to a fold instead of stating its contents. {GUIDE}"
        ));
    }
    if words < 3 {
        return Some(format!(
            "Summary is too short to keep the range ({words} word(s)). {GUIDE}"
        ));
    }
    None
}

/// Characters a range currently shows: its original text minus what active
/// folds inside it already hide. The same measure the manager uses for
/// `/compact` and the fold tool.
fn visible_chars_in(
    messages: &[Message],
    folds: &[ContextFold],
    start: usize,
    end: usize,
) -> usize {
    let Some(range) = messages.get(start..=end) else {
        return 0;
    };
    let original: usize = range.iter().map(message_char_count).sum();
    let saved: usize = folds
        .iter()
        .filter(|f| f.active && start <= f.start && f.end <= end)
        .map(|f| {
            messages[f.start..=f.end]
                .iter()
                .map(message_char_count)
                .sum::<usize>()
                .saturating_sub(f.summary.len() + crate::context::FOLD_WRAPPER_CHARS)
        })
        .sum();
    original.saturating_sub(saved)
}

/// Apply a batch of fold operations as one transaction. Every range is checked
/// against the same snapshot (tool pairs expanded once), and nothing mutates
/// unless the whole batch is valid.
///
/// A range that fully contains active folds supersedes them: the old folds stay
/// in the list, inactive and pointing at their replacement, so no stored summary
/// is ever silently dropped.
pub fn apply_fold_op(
    folds: &mut Vec<ContextFold>,
    messages: &[Message],
    ops: &[FoldOp],
    policy: &FoldPolicy,
) -> Result<Vec<FoldOpResult>, String> {
    let index = ToolPairIndex::build(messages);
    let mut resolved: Vec<Option<(usize, usize)>> = Vec::with_capacity(ops.len());
    for op in ops {
        match op {
            FoldOp::Fold {
                start,
                end,
                kind,
                summary,
                auto: _,
            }
            | FoldOp::Supersede {
                start,
                end,
                kind,
                summary,
                auto: _,
            } => {
                let (start, end) = index.expand(messages.len(), *start, *end)?;
                if start < policy.min_start {
                    return Err(
                        "Tool-pair expansion would cross the fallback compaction boundary".into(),
                    );
                }
                // Never hide the current request or the tool call executing
                // this mutation.
                if end + policy.keep_recent >= messages.len() {
                    return Err(if policy.keep_recent == 2 {
                        "Keep the latest two messages verbatim".into()
                    } else {
                        format!(
                            "Keep the latest {} messages verbatim",
                            policy.keep_recent
                        )
                    });
                }
                // A range inside an active fold already has a stored summary.
                // Replacing it would drop that summary without a word, so the
                // fold is decompressed first.
                if let Some(fold) = folds
                    .iter()
                    .find(|f| f.active && f.start <= start && end <= f.end)
                {
                    return Err(format!(
                        "already folded as fold {} (this range is nested inside it). Unfold fold {} first or pass folds: [\"f{}\"].",
                        fold.id, fold.id, fold.id
                    ));
                }
                if folds.iter().any(|f| {
                    f.active
                        && f.start <= end
                        && start <= f.end
                        && !(start <= f.start && f.end <= end)
                }) {
                    return Err("Include the whole active fold or unfold it first with fold(unfold=[...]).".into());
                }
                if let Some(problem) = summary_problem(summary) {
                    // Extractive summaries open with their own bracketed range
                    // header, so only the model path is held to the placeholder
                    // rule. Both still need real content.
                    if *kind != FoldKind::Extractive || summary.trim().is_empty() {
                        return Err(problem);
                    }
                }
                // A model-written summary is held to the same language-neutral
                // floor the fold tool and `/compact` apply: a stub that names
                // nothing concrete ("Fixed the test.") would hide the range and
                // keep none of it. The extractive path derives its own text.
                if *kind == FoldKind::Model {
                    let visible = visible_chars_in(messages, folds, start, end);
                    if let Err(problem) = crate::fold_summary::validate_summary(summary, visible) {
                        return Err(problem);
                    }
                }
                // A rendered fold summary is not transcript text; folding it
                // again would hide the summary behind a summary of itself.
                if messages[start..=end]
                    .iter()
                    .any(is_fold_summary_message)
                {
                    return Err(
                        "A fold summary cannot be folded as raw transcript text.".into(),
                    );
                }
                resolved.push(Some((start, end)));
            }
            FoldOp::Decompress { fold_id } => {
                let Some(fold) = folds.iter().find(|f| f.id == *fold_id) else {
                    return Err(format!("No active fold with id {fold_id}"));
                };
                if let Some(parent) = fold.parent
                    && folds.iter().any(|f| f.id == parent && f.active)
                {
                    return Err(format!(
                        "Fold {fold_id} is inside active fold {parent}. Unfold fold {parent} first."
                    ));
                }
                if !fold.active {
                    return Err(format!("No active fold with id {fold_id}"));
                }
                resolved.push(None);
            }
            FoldOp::AdvanceBoundary { to } => {
                if *to > messages.len() {
                    return Err("Boundary is past the end of the transcript".into());
                }
                resolved.push(None);
            }
        }
    }
    // Ranges that overlap inside one batch cannot both stand in for the
    // transcript, so name both and refuse the whole batch.
    let ranges: Vec<(usize, usize)> = resolved.iter().flatten().copied().collect();
    for (i, first) in ranges.iter().enumerate() {
        for second in &ranges[i + 1..] {
            if first.0 <= second.1 && second.0 <= first.1 {
                return Err(format!(
                    "Ranges {}–{} and {}–{} overlap. Fold one range at a time.",
                    message_ref(first.0),
                    message_ref(first.1),
                    message_ref(second.0),
                    message_ref(second.1)
                ));
            }
        }
    }

    let mut staged = folds.clone();
    let mut results = Vec::with_capacity(ops.len());
    for (op, range) in ops.iter().zip(resolved) {
        match op {
            FoldOp::Fold { .. } | FoldOp::Supersede { .. } => {
                let (start, end) = range.expect("range ops always resolve a range");
                let (kind, summary, auto) = match op {
                    FoldOp::Fold {
                        kind,
                        summary,
                        auto,
                        ..
                    }
                    | FoldOp::Supersede {
                        kind,
                        summary,
                        auto,
                        ..
                    } => (*kind, summary, *auto),
                    _ => unreachable!(),
                };
                let original_chars: usize =
                    messages[start..=end].iter().map(message_char_count).sum();
                let children: Vec<u64> = staged
                    .iter()
                    .filter(|f| f.active && start <= f.start && f.end <= end)
                    .map(|f| f.id)
                    .collect();
                let already_saved: usize = staged
                    .iter()
                    .filter(|f| f.active && start <= f.start && f.end <= end)
                    .map(|f| {
                        messages[f.start..=f.end]
                            .iter()
                            .map(message_char_count)
                            .sum::<usize>()
                            .saturating_sub(f.summary.len() + crate::context::FOLD_WRAPPER_CHARS)
                    })
                    .sum();
                if summary.len() + crate::context::FOLD_WRAPPER_CHARS
                    >= original_chars.saturating_sub(already_saved)
                {
                    return Err(
                        "Summary must be smaller than the currently visible range".into()
                    );
                }
                let id = staged
                    .iter()
                    .map(|f| f.id)
                    .max()
                    .unwrap_or(0)
                    .checked_add(1)
                    .ok_or("Fold ID exhausted")?;
                for fold in staged.iter_mut() {
                    if children.contains(&fold.id) {
                        fold.active = false;
                        fold.superseded_by = Some(id);
                        fold.parent = Some(id);
                    }
                }
                let at = staged.partition_point(|fold| fold.start <= start);
                staged.insert(
                    at,
                    ContextFold {
                        id,
                        start,
                        end,
                        summary: summary.clone(),
                        active: true,
                        auto,
                        kind,
                        superseded_by: None,
                        parent: None,
                        children: children.clone(),
                        is_compaction_summary: false,
                        decompressed_at: None,
                    },
                );
                results.push(FoldOpResult::Folded {
                    id,
                    superseded: children,
                });
            }
            FoldOp::Decompress { fold_id } => {
                let children = staged
                    .iter()
                    .find(|f| f.id == *fold_id)
                    .map(|fold| fold.children.clone())
                    .unwrap_or_default();
                if let Some(fold) = staged.iter_mut().find(|f| f.id == *fold_id) {
                    fold.active = false;
                    fold.decompressed_at = Some(policy.revision);
                }
                // Unfolding a parent brings its direct children back in place
                // of the parent summary.
                for child_id in children {
                    if let Some(child) = staged.iter_mut().find(|f| f.id == child_id) {
                        child.active = true;
                        child.superseded_by = None;
                        child.decompressed_at = None;
                    }
                }
                results.push(FoldOpResult::Decompressed {
                    fold_id: *fold_id,
                });
            }
            FoldOp::AdvanceBoundary { to } => {
                // Folds that start behind the boundary cannot render any more,
                // so they are deactivated rather than left half-visible.
                for fold in staged.iter_mut() {
                    if fold.active && fold.start < *to {
                        fold.active = false;
                    }
                }
                results.push(FoldOpResult::Boundary { to: *to });
            }
        }
    }
    *folds = staged;
    Ok(results)
}

pub fn compress(
    folds: &mut Vec<ContextFold>,
    messages: &[Message],
    start: usize,
    end: usize,
    min_start: usize,
    summary: String,
) -> Result<u64, String> {
    let results = apply_fold_op(
        folds,
        messages,
        &[FoldOp::Fold {
            start,
            end,
            kind: FoldKind::Model,
            summary,
            auto: false,
        }],
        &FoldPolicy {
            min_start,
            ..FoldPolicy::default()
        },
    )?;
    match results.first() {
        Some(FoldOpResult::Folded { id, .. }) => Ok(*id),
        _ => Err("Fold operation produced no fold".into()),
    }
}

/// `[context-ref: m00175]`, or `[context-ref: m00175 · 8.2K bash]` once the
/// message is big enough to be worth folding. Depends only on the stored
/// message, so it is written once and the prefix stays byte-stable.
pub fn ref_tag(messages: &[Message], index: usize) -> String {
    let message = &messages[index];
    let tokens = message_char_count(message) / CHARS_PER_TOKEN;
    if tokens < SIZED_REF_MIN_TOKENS {
        return format!("[context-ref: {}]", message_ref(index));
    }
    format!(
        "[context-ref: {} · {} {}]",
        message_ref(index),
        format_tokens(tokens),
        message_kind(messages, index)
    )
}

fn message_kind(messages: &[Message], index: usize) -> String {
    let message = &messages[index];
    for block in &message.content {
        if let ContentBlock::ToolResult { tool_use_id, .. } = block {
            let name = messages[..index]
                .iter()
                .rev()
                .take(32)
                .flat_map(|m| m.content.iter())
                .find_map(|b| match b {
                    ContentBlock::ToolUse { id, name, .. } if id == tool_use_id => {
                        Some(name.as_str())
                    }
                    _ => None,
                });
            return clean_label(name.unwrap_or("tool"));
        }
    }
    if let Some(ContentBlock::ToolUse { name, .. }) = message
        .content
        .iter()
        .find(|b| matches!(b, ContentBlock::ToolUse { .. }))
    {
        return clean_label(name);
    }
    if message.content.iter().all(|b| {
        matches!(
            b,
            ContentBlock::Reasoning { .. }
                | ContentBlock::ReasoningTrace { .. }
                | ContentBlock::AnthropicThinking { .. }
                | ContentBlock::OpenAIReasoning { .. }
        )
    }) {
        return "thinking".into();
    }
    "text".into()
}

fn clean_label(name: &str) -> String {
    name.chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
        .take(24)
        .collect()
}

fn block_is_tool(block: &ContentBlock) -> bool {
    matches!(
        block,
        ContentBlock::ToolUse { .. } | ContentBlock::ToolResult { .. }
    )
}

/// Chars of `messages[from..to]` that are not already hidden by an active fold.
pub fn unfolded_chars(
    messages: &[Message],
    folds: &[ContextFold],
    from: usize,
    to: usize,
) -> usize {
    let to = to.min(messages.len());
    (from..to)
        .filter(|i| {
            !folds
                .iter()
                .any(|f| f.active && f.start <= *i && *i <= f.end)
        })
        .map(|i| message_char_count(&messages[i]))
        .sum()
}

/// Runs of consecutive unfolded messages in `from..to`, oldest first, trimmed
/// so every tool call stays with its result and dropped when under `min_tokens`.
pub fn foldable_candidates(
    messages: &[Message],
    folds: &[ContextFold],
    from: usize,
    to: usize,
    min_tokens: usize,
) -> Vec<FoldCandidate> {
    let to = to.min(messages.len());
    // One tool-pair index per walk: rebuilding it per candidate range made this
    // quadratic on long transcripts.
    let index = ToolPairIndex::build(messages);
    let mut runs: Vec<(usize, usize)> = Vec::new();
    let mut run_start: Option<usize> = None;
    for i in from..to {
        let hidden = folds.iter().any(|f| f.active && f.start <= i && i <= f.end)
            || is_fold_summary_message(&messages[i]);
        match (hidden, run_start) {
            (false, None) => run_start = Some(i),
            (true, Some(start)) => {
                runs.push((start, i - 1));
                run_start = None;
            }
            _ => {}
        }
    }
    if let Some(start) = run_start {
        runs.push((start, to - 1));
    }
    let mut out = Vec::new();
    for (start, mut end) in runs {
        let mut trims = 0;
        while index.expand(messages.len(), start, end) != Ok((start, end)) {
            if end == start || trims >= 16 {
                end = start;
                break;
            }
            end -= 1;
            trims += 1;
        }
        if index.expand(messages.len(), start, end) != Ok((start, end)) {
            continue;
        }
        let (mut tool, mut text) = (0, 0);
        for message in &messages[start..=end] {
            for block in &message.content {
                let chars = crate::content_char_count(std::slice::from_ref(block));
                if block_is_tool(block) {
                    tool += chars
                } else {
                    text += chars
                }
            }
        }
        let tokens = (tool + text) / CHARS_PER_TOKEN;
        if tokens >= min_tokens {
            out.push(FoldCandidate {
                start,
                end,
                tokens,
                tool_chars: tool,
                text_chars: text,
            });
        }
    }
    out
}

/// At most this many candidates are listed in one nudge. The rest accumulate
/// for a later fold; the reminder stays short so repeated nudges never rewrite
/// much of the cached prefix.
pub const NUDGE_MAX_CANDIDATES: usize = 3;

/// The reminder persisted into the transcript. Never states a fill ratio:
/// models told how full they are refuse to fold. The wording is fixed;
/// escalation lives in internal manager counters instead.
pub fn render_nudge(candidates: &[FoldCandidate], growth_tokens: usize) -> String {
    let listed = &candidates[..candidates.len().min(NUDGE_MAX_CANDIDATES)];
    let hidden = candidates.len().saturating_sub(listed.len());
    let mut text = String::from("<system-reminder>");
    text.push_str("This is an efficiency nudge to fold consumed context early and keep it lean, not an overflow warning.\n");
    if candidates.is_empty() {
        text.push_str(
            "Foldable ranges: none large enough yet; fold finished work as it accumulates.\n",
        );
    } else {
        text.push_str(&format!(
            "Foldable ranges (oldest first, ~{} tokens added since your last fold):\n",
            format_tokens(growth_tokens)
        ));
        for c in listed {
            text.push_str(&format!(
                "  {}–{}  {} msgs  {} [tool {}% | text {}%]\n",
                message_ref(c.start),
                message_ref(c.end),
                c.msgs(),
                format_tokens(c.tokens),
                c.tool_percent(),
                100 - c.tool_percent()
            ));
        }
        if hidden > 0 {
            text.push_str(&format!(
                "  and {} more foldable ranges; recall(action=\"status\") lists them.\n",
                hidden
            ));
        }
    }
    text.push_str("Fold a range once you have extracted what you need from it: finished tool outputs, dead-end exploration, repeated reads, resolved threads, completed phases. Fold by need, not by percentage. Do not avoid tools to save context: fold consumed outputs instead. Keep content the current step is actively using, and keep recent work verbatim. If you are mid-debug and need it all, skip and fold at the next boundary. Several ranges can go in one fold call.\n");
    text.push_str("When you fold, keep verbatim: file paths with line numbers, signatures, exact errors, decisions with the reason, open TODOs and the user's goal. Drop logs, duplicate reads and consumed exploration; for each dropped item note in one line what it covered. ");
    text.push_str(crate::voice::RETENTION_SENTENCE);
    text.push_str("</system-reminder>");
    text
}

/// System prompt for every fold summarizer call (auto-fold, `/compact`, the
/// prefix-sharing call). The one detailed spec in [`crate::fold_summary`] owns
/// the wording, so the summarizer cannot be asked for a terse digest here and
/// a fact sheet there.
pub const FOLD_SUMMARY_SYSTEM: &str = crate::fold_summary::FOLD_SUMMARY_SYSTEM;

/// Final user instruction for a summarizer call that reuses the parent request
/// prefix (plan 5.3): the same tools, system prompt bytes and rendered messages
/// stay byte-identical, so the call reads the parent's prompt cache. It opens
/// with the reminder tag so provider-side dynamic context injection keeps its
/// parent position instead of moving behind this message.
pub fn build_prefix_fold_instruction(start: usize, end: usize) -> String {
    format!(
        "<system-reminder>\n{}\n\nWrite the replacement summary for messages {}–{} of the conversation above and nothing else. Keep verbatim: file paths with line numbers, signatures, exact errors, decisions with the reason, open TODOs and the user's goal. Drop logs, duplicate reads and consumed exploration; for each dropped item note in one line what it covered. Never solve the task again; only summarise what happened in that range. {}\n</system-reminder>",
        FOLD_SUMMARY_SYSTEM,
        message_ref(start),
        message_ref(end),
        crate::voice::RETENTION_SENTENCE
    )
}

impl FoldRenderer {
    pub fn clear(&mut self) {
        *self = Self::default();
    }

    pub fn render(
        &mut self,
        messages: &[Message],
        folds: &[ContextFold],
        offset: usize,
        refs: bool,
    ) -> Vec<Message> {
        self.render_indexed(messages, folds, offset, refs)
            .into_iter()
            .map(|(message, _)| message)
            .collect()
    }

    /// Rendered messages paired with the last transcript ordinal each one
    /// covers: a tagged message covers its own index and a fold summary covers
    /// its whole range. A summarizer call that reuses the parent request prefix
    /// (plan 5.3) cuts this list at the range end, so the prefix stays
    /// byte-identical to what the parent request sends.
    pub fn render_indexed(
        &mut self,
        messages: &[Message],
        folds: &[ContextFold],
        offset: usize,
        refs: bool,
    ) -> Vec<(Message, usize)> {
        self.generation = self.generation.wrapping_add(1);
        let active = folds.iter().filter(|f| {
            f.is_leaf_active(folds)
                && f.end >= offset
                && f.start <= f.end
                && f.end < messages.len()
        });
        let mut output = Vec::new();
        let mut index = offset.min(messages.len());
        for fold in active {
            // A fold starting inside the compacted window has lost its head; it
            // is deactivated on load, and until then it is not rendered at all.
            if fold.start < index {
                continue;
            }
            while index < fold.start {
                output.push((self.tagged_message(messages, index, refs), index));
                index += 1;
            }
            let key = FoldSummaryKey {
                id: fold.id,
                start: fold.start,
                end: fold.end,
                summary_hash: summary_hash(&fold.summary),
            };
            let generation = self.generation;
            let summary = self.summaries.entry(key).or_insert_with(|| {
                let mut message = Message::user(&render_fold_summary(fold));
                message.timestamp = None;
                (message, generation)
            });
            summary.1 = generation;
            output.push((summary.0.clone(), fold.end));
            index = fold.end + 1;
        }
        while index < messages.len() {
            output.push((self.tagged_message(messages, index, refs), index));
            index += 1;
        }
        self.tagged
            .retain(|_, (_, _, seen)| *seen == self.generation);
        self.summaries.retain(|_, (_, seen)| *seen == self.generation);
        output
    }

    fn tagged_message(&mut self, messages: &[Message], index: usize, refs: bool) -> Message {
        let original = &messages[index];
        if !refs || original.is_internal_system_reminder() {
            return original.clone();
        }
        if let Some((source, tagged, seen)) = self.tagged.get_mut(&index) {
            if source.content.shares_storage_with(&original.content)
                && source.timestamp == original.timestamp
                && source.tool_duration_ms == original.tool_duration_ms
                && source.role == original.role
            {
                *seen = self.generation;
                return tagged.clone();
            }
        }
        let mut tagged = original.clone();
        let reference = ref_tag(messages, index);
        if let Some(ContentBlock::ToolResult { content, .. }) = tagged
            .content
            .iter_mut()
            .find(|b| matches!(b, ContentBlock::ToolResult { .. }))
        {
            content.push('\n');
            content.push_str(&reference);
        } else if let Some(at) = tagged
            .content
            .iter()
            .position(|b| matches!(b, ContentBlock::ToolUse { .. }))
        {
            // tool_use must close the assistant turn, or Anthropic reads the
            // following tool_result turn as a prefill continuation.
            tagged.content.insert(
                at,
                ContentBlock::Text {
                    text: reference,
                    cache_control: None,
                },
            );
        } else {
            tagged.content.push(ContentBlock::Text {
                text: reference,
                cache_control: None,
            });
        }
        self.tagged
            .insert(index, (original.clone(), tagged.clone(), self.generation));
        tagged
    }
}

#[cfg(test)]
mod tests;
