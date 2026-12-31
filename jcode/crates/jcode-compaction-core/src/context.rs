//! One fold-aware context estimator shared by the compaction engine and every
//! display surface.
//!
//! The estimator answers one question: how many tokens will the next request
//! carry? It walks the append-only transcript, skips the messages an active fold
//! replaced, charges the fold summary plus the renderer wrapper, and adds the
//! static prefix. Every other context number (status line, info widget, fold
//! trigger, `context_status`, telemetry) is derived from this snapshot, so the
//! numbers can no longer disagree.

use crate::folding::ContextFold;
use crate::{
    CHARS_PER_TOKEN, DEFAULT_TOKEN_BUDGET, SYSTEM_OVERHEAD_TOKENS, Summary, content_block_char_count,
    message_char_count, summary_payload_char_count,
};
use jcode_message_types::{ContentBlock, Message, Role};

/// Characters charged for the synthetic `<context-fold ...>` message the
/// renderer substitutes for a folded range (opening tag, note and closing tag).
pub const FOLD_WRAPPER_CHARS: usize = 128;

/// EWMA weight applied to each `observed / estimated` calibration sample.
pub const CALIBRATION_ALPHA: f32 = 0.2;
/// Calibration seed before any provider report arrives.
pub const CALIBRATION_SEED: f32 = 1.0;
pub const CALIBRATION_MIN: f32 = 0.5;
pub const CALIBRATION_MAX: f32 = 2.0;

/// Where the displayed context number came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ContextSource {
    /// Character-derived estimate: no provider report for this revision yet.
    #[default]
    Estimated,
    /// Provider-reported prompt size.
    Observed,
}

impl ContextSource {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Estimated => "estimated",
            Self::Observed => "observed",
        }
    }
}

/// Token split of the next request, so a number can be explained, not just shown.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ContextBuckets {
    pub system: u64,
    pub tools: u64,
    pub user: u64,
    pub assistant: u64,
    pub tool_result: u64,
    pub image: u64,
    pub reasoning: u64,
    pub summaries: u64,
}

impl ContextBuckets {
    pub fn total(&self) -> u64 {
        self.system
            + self.tools
            + self.user
            + self.assistant
            + self.tool_result
            + self.image
            + self.reasoning
            + self.summaries
    }
}

/// Static prefix (system prompt + tool definitions) measured from the real
/// request. Without a measurement the estimator falls back to the flat
/// `SYSTEM_OVERHEAD_TOKENS`, which only applies to large budgets.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct StaticPrefix {
    pub system_chars: u64,
    pub tools_chars: u64,
    pub measured: bool,
}

impl StaticPrefix {
    pub fn measured(system_chars: u64, tools_chars: u64) -> Self {
        Self {
            system_chars,
            tools_chars,
            measured: true,
        }
    }

    pub fn unmeasured() -> Self {
        Self::default()
    }
}

/// One request's context size, expressed honestly.
#[derive(Debug, Clone, PartialEq)]
pub struct ContextSnapshot {
    /// Provider-reported prompt size for this revision, when one exists.
    pub observed_tokens: Option<u64>,
    /// Fold-aware, calibration-scaled character estimate.
    pub estimated_tokens: u64,
    /// Which of the two the UI should prefer.
    pub source: ContextSource,
    /// EWMA factor applied to the raw character estimate.
    pub calibration: f32,
    /// Token split of the next request.
    pub buckets: ContextBuckets,
    /// Characters the active folds removed from the payload.
    pub folded_chars_saved: u64,
    /// Number of folds that will render as summaries in the next request.
    pub active_folds: u32,
    /// Leading messages already replaced by a legacy summary block.
    pub compacted_count: usize,
    /// Characters charged for fold summaries and summary wrappers.
    pub summary_chars: u64,
    /// State revision this measurement was taken at.
    pub revision: u64,
    /// Token budget (context window the caller is budgeting against).
    pub limit: u64,
}

impl ContextSnapshot {
    /// The number to show: observed when available, else the estimate.
    pub fn effective_tokens(&self) -> u64 {
        self.observed_tokens.unwrap_or(self.estimated_tokens)
    }
}

/// Inputs for one measurement.
#[derive(Debug, Clone, Copy)]
pub struct ContextInput<'a> {
    /// The append-only transcript.
    pub messages: &'a [Message],
    /// Persisted folds; inactive folds and folds behind the compaction boundary
    /// do not render and are ignored, exactly like the renderer.
    pub folds: &'a [ContextFold],
    /// Leading messages already replaced by a summary block.
    pub compacted_count: usize,
    /// Legacy summary payload replayed in front of the transcript.
    pub summary: Option<&'a Summary>,
    pub prefix: StaticPrefix,
    pub token_budget: usize,
    pub calibration: f32,
    pub observed_tokens: Option<u64>,
    pub revision: u64,
}

#[derive(Clone, Copy)]
enum Bucket {
    System,
    Tools,
    User,
    Assistant,
    ToolResult,
    Image,
    Reasoning,
    Summaries,
}

/// Buckets accumulate characters so integer division happens once at the end.
const BUCKETS: usize = 8;

fn bucket_index(bucket: Bucket) -> usize {
    match bucket {
        Bucket::System => 0,
        Bucket::Tools => 1,
        Bucket::User => 2,
        Bucket::Assistant => 3,
        Bucket::ToolResult => 4,
        Bucket::Image => 5,
        Bucket::Reasoning => 6,
        Bucket::Summaries => 7,
    }
}

fn block_bucket(block: &ContentBlock, role: &Role) -> Bucket {
    match block {
        ContentBlock::Text { .. } => match role {
            Role::User => Bucket::User,
            Role::Assistant => Bucket::Assistant,
        },
        ContentBlock::Reasoning { .. }
        | ContentBlock::ReasoningTrace { .. }
        | ContentBlock::AnthropicThinking { .. }
        | ContentBlock::OpenAIReasoning { .. } => Bucket::Reasoning,
        ContentBlock::ToolUse { .. } => Bucket::Assistant,
        ContentBlock::ToolResult { .. } => Bucket::ToolResult,
        ContentBlock::Image { .. } => Bucket::Image,
        ContentBlock::OpenAICompaction { .. } => Bucket::Summaries,
        ContentBlock::ToolReference { .. } => Bucket::Tools,
        ContentBlock::ProviderNative { .. } => Bucket::ToolResult,
    }
}

fn into_buckets(chars: &[u64; BUCKETS]) -> ContextBuckets {
    let tokens = |bucket: Bucket| chars[bucket_index(bucket)] / CHARS_PER_TOKEN as u64;
    ContextBuckets {
        system: tokens(Bucket::System),
        tools: tokens(Bucket::Tools),
        user: tokens(Bucket::User),
        assistant: tokens(Bucket::Assistant),
        tool_result: tokens(Bucket::ToolResult),
        image: tokens(Bucket::Image),
        reasoning: tokens(Bucket::Reasoning),
        summaries: tokens(Bucket::Summaries),
    }
}

/// Measure the next request: visible messages, fold summaries in place of the
/// ranges they replaced, and the static prefix.
pub fn context_snapshot(input: &ContextInput<'_>) -> ContextSnapshot {
    let mut chars = [0u64; BUCKETS];
    let mut summary_chars = 0u64;

    if input.prefix.measured {
        chars[bucket_index(Bucket::System)] += input.prefix.system_chars;
        chars[bucket_index(Bucket::Tools)] += input.prefix.tools_chars;
    } else if input.token_budget >= DEFAULT_TOKEN_BUDGET / 2 {
        // No measured prefix: keep the historical flat overhead so estimates do
        // not silently shrink for callers that cannot measure their prompt.
        chars[bucket_index(Bucket::System)] += (SYSTEM_OVERHEAD_TOKENS * CHARS_PER_TOKEN) as u64;
    }

    if let Some(summary) = input.summary {
        let payload = summary_payload_char_count(summary) as u64;
        chars[bucket_index(Bucket::Summaries)] += payload;
        summary_chars += payload;
    }

    let mut active: Vec<&ContextFold> = input
        .folds
        .iter()
        .filter(|fold| {
            fold.active
                && fold.start >= input.compacted_count
                && fold.start <= fold.end
                && fold.end < input.messages.len()
        })
        .collect();
    active.sort_by_key(|fold| fold.start);

    let mut folded_chars_saved = 0u64;
    let mut active_folds = 0u32;
    let mut index = input.compacted_count.min(input.messages.len());
    let mut fold_cursor = 0usize;

    while index < input.messages.len() {
        while fold_cursor < active.len() && active[fold_cursor].start < index {
            fold_cursor += 1;
        }
        if fold_cursor < active.len() && active[fold_cursor].start == index {
            let fold = active[fold_cursor];
            fold_cursor += 1;
            let replacements = fold.summary.len() as u64 + FOLD_WRAPPER_CHARS as u64;
            chars[bucket_index(Bucket::Summaries)] += replacements;
            summary_chars += replacements;
            active_folds += 1;
            let original: u64 = input.messages[fold.start..=fold.end]
                .iter()
                .map(|message| message_char_count(message) as u64)
                .sum();
            folded_chars_saved += original.saturating_sub(replacements);
            index = fold.end + 1;
            continue;
        }
        let message = &input.messages[index];
        for block in &message.content {
            let bucket = block_bucket(block, &message.role);
            chars[bucket_index(bucket)] += content_block_char_count(block) as u64;
        }
        index += 1;
    }

    let buckets = into_buckets(&chars);
    let raw_tokens = buckets.total();
    let calibration = if input.calibration.is_finite() && input.calibration > 0.0 {
        input.calibration
    } else {
        CALIBRATION_SEED
    };
    let estimated_tokens = (raw_tokens as f64 * calibration as f64).round() as u64;

    ContextSnapshot {
        observed_tokens: input.observed_tokens,
        estimated_tokens,
        source: if input.observed_tokens.is_some() {
            ContextSource::Observed
        } else {
            ContextSource::Estimated
        },
        calibration,
        buckets,
        folded_chars_saved,
        active_folds,
        compacted_count: input.compacted_count,
        summary_chars,
        revision: input.revision,
        limit: input.token_budget as u64,
    }
}

/// Calibrate with one provider report: EWMA over `observed / raw estimate`.
///
/// The estimator has no tokenizer, and `chars / 4` is a prose constant that is
/// wrong for code, CJK and JSON. The provider reports the truth every turn, so
/// the ratio between truth and estimate is tracked instead of guessing.
pub fn next_calibration(current: f32, observed_tokens: u64, raw_estimate_tokens: u64) -> f32 {
    if observed_tokens == 0 || raw_estimate_tokens == 0 {
        return current;
    }
    let seed = if current.is_finite() && current > 0.0 {
        current
    } else {
        CALIBRATION_SEED
    };
    let ratio =
        (observed_tokens as f32 / raw_estimate_tokens as f32).clamp(CALIBRATION_MIN, CALIBRATION_MAX);
    ((1.0 - CALIBRATION_ALPHA) * seed + CALIBRATION_ALPHA * ratio).clamp(CALIBRATION_MIN, CALIBRATION_MAX)
}

#[cfg(test)]
mod tests;
