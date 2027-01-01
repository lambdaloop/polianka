//! Context folding for conversation management.
//!
//! Folds are decided by the sweep gate ([`sweep`]): mark candidate ranges
//! without touching the prompt, then commit an extractive fold only at a turn
//! boundary when the cut pays for the cache rewrite or the prompt would
//! overflow the usable window. The standard threshold/semantic/proactive
//! compaction path is gone; manual `/compact` and model-issued folds bypass
//! the gate.
//!
//! The CompactionManager does NOT store its own copy of messages. Instead,
//! callers pass `&[Message]` references when needed. The manager tracks how
//! many messages from the front have been folded via `compacted_count`.

use crate::message::{ContentBlock, Message};
use jcode_compaction_core::folding::ContextFold;
#[cfg(test)]
use crate::message::Role;
use crate::provider::Provider;
use jcode_session_types::StoredCompactionUsage;
use crate::provider::openai_request::{
    openai_encrypted_content_fallback_summary, openai_encrypted_content_is_sendable,
};
use anyhow::Result;
use std::sync::Arc;
mod folding;
pub use folding::{AutoFoldRange, CONSOLIDATE_INSTRUCTIONS, run_auto_fold, summarize_consolidation};
mod sweep;
pub use sweep::{
    ConsolidationGroup, DeferReason, DeferUntil, SweepDecision, SweepGateReport, SweepInputs,
    SweepRange, EXTRACTIVE_SUMMARY_TOKENS, MAX_SWEEP_RANGES, ends_with_tool_result,
    pending_pair_messages,
};
pub mod live_session;

/// Reply for compact requests while standard compaction is disabled.
pub const STANDARD_COMPACTION_DISABLED_MESSAGE: &str = "Standard compaction is disabled. Use the compress tool to fold context (auto-fold also runs near the limit). Set `compaction.standard_enabled = true` to re-enable.";

pub use jcode_compaction_core::{
    CHARS_PER_TOKEN, COMPACTION_THRESHOLD, CRITICAL_THRESHOLD, CompactionEvent,
    CompactionStats, DEFAULT_TOKEN_BUDGET, EMBED_MAX_CHARS_PER_MSG, EMBEDDING_HISTORY_WINDOW,
    EMERGENCY_IMAGE_MAX_CHARS, EMERGENCY_TOOL_RESULT_MAX_CHARS, MANUAL_COMPACT_MIN_THRESHOLD,
    MIN_TURNS_TO_KEEP, PAYLOAD_IMAGE_CHAR_BUDGET, RECENT_TURNS_TO_KEEP,
    SEMANTIC_EMBED_CACHE_CAPACITY, SUMMARY_PROMPT, SYSTEM_OVERHEAD_TOKENS, Summary,
    TOKEN_HISTORY_WINDOW, build_compaction_prompt, build_emergency_summary_text,
    compacted_summary_text_block, content_char_count, effective_context_tokens_from_usage,
    emergency_strip_large_images, emergency_truncate_large_payloads, estimate_compaction_tokens,
    is_image_rejection_error, is_request_payload_too_large_error, mean_embedding,
    message_char_count, reusable_cache_tokens_from_usage, safe_compaction_cutoff,
    semantic_cache_key, semantic_goal_text, semantic_message_text, strip_large_images_in_contents,
    summary_payload_char_count, usage_accounting_for, UsageAccounting,
};
pub use jcode_compaction_core::context::{
    CALIBRATION_SEED, ContextBuckets, ContextInput, ContextSnapshot, ContextSource, StaticPrefix,
    next_calibration,
};
/// The fold kinds a caller may commit through [`CompactionManager`].
pub use jcode_compaction_core::folding::FoldKind;

/// Validate a model-written fold summary against the visible range it replaces.
pub fn validate_fold_summary(summary: &str, visible_chars: usize) -> std::result::Result<(), String> {
    jcode_compaction_core::fold_summary::validate_summary(summary, visible_chars)
}

/// Result from a compaction artifact generation call.
///
/// Only the transfer path reads the summary text today; the remaining fields
/// keep the artifact's billing and coverage numbers available for diagnostics.
#[allow(dead_code)]
struct CompactionResult {
    summary_text: String,
    openai_encrypted_content: Option<String>,
    covers_up_to_turn: usize,
    duration_ms: u64,
    summarized_messages: usize,
    /// Compaction calls billed for this result, including ones whose summary is
    /// later discarded.
    usage: Vec<StoredCompactionUsage>,
}

/// Manages context folding for a conversation.
///
/// Does NOT own message data. The caller owns the messages and passes
/// references into methods that need them. Folds are synchronous: the sweep
/// gate marks ranges and commit applies them, so there is no background
/// compaction task to poll. `compacted_count` is the number of leading
/// messages that have been folded and should be skipped when building API
/// payloads.
pub struct CompactionManager {
    /// Number of leading messages that have been compacted into the summary.
    /// When building API messages, skip the first `compacted_count` messages.
    compacted_count: usize,

    /// Active summary (if we've compacted before)
    active_summary: Option<Summary>,
    folding: folding::FoldingState,

    /// Usage of finished compaction calls that the agent has not recorded yet.
    pending_usage: Vec<StoredCompactionUsage>,

    /// Total turns seen (for tracking)
    total_turns: usize,

    /// When true, session restore/reseed has just loaded old history and
    /// compaction must stay disabled until a genuinely new message is added.
    suppress_compaction_until_new_message: bool,

    /// Token budget
    token_budget: usize,

    /// Model window before the operator cap, retained so removing/raising a cap
    /// can restore the budget without switching models.
    model_token_budget: usize,

    /// Per-session ceiling, replacing the global cap when set.
    context_cap_override: Option<usize>,

    /// Provider-reported input token usage from the latest request.
    /// Used to trigger compaction with real token counts instead of only heuristics.
    observed_input_tokens: Option<u64>,

    /// Last compaction event (if any)
    last_compaction: Option<CompactionEvent>,

    // ── Mode & strategy ────────────────────────────────────────────────────
    /// Active compaction mode (set from config at construction)
    mode: crate::config::CompactionMode,

    /// Config snapshot for mode-specific parameters
    compaction_config: crate::config::CompactionConfig,

    // ── Sweep gate state (plan 5.1) ────────────────────────────────────────
    /// Request assemblies since the last fold commit. The break-even table
    /// keeps automatic sweeps from rewriting the cache too often.
    calls_since_last_fold: u32,

    /// Prompt tokens added since the last fold or nudge.
    tokens_since_nudge: u64,

    /// EWMA of per-assembly prompt growth, used to project the next call.
    gate_growth_tokens: f32,

    /// Effective prompt size at the previous gate evaluation.
    last_gate_effective: Option<usize>,

    /// Tokens the last committed fold removed, for the break-even estimate.
    last_fold_saved_tokens: u64,

    /// Telemetry view of the last gate decision.
    last_gate_report: Option<SweepGateReport>,

    // ── Context accounting ─────────────────────────────────────────────────
    /// Static prefix (system prompt + tool definitions) measured from the real
    /// request. Replaces the flat `SYSTEM_OVERHEAD_TOKENS` fallback once known.
    static_prefix: StaticPrefix,

    /// EWMA factor applied to the raw character estimate so it tracks the
    /// provider's reported prompt size instead of assuming prose `chars / 4`.
    estimate_calibration: f32,

    /// Revision for context-shape changes (folds, summaries, boundary, model
    /// prefix). Display caches and stream reports key on it.
    context_revision: u64,

    /// Revision the stored observed usage was measured against. A report for an
    /// older context shape is stale and must not drive the meter.
    observed_revision: u64,

    /// Model used to summarise folds when the caller routes summarisation
    /// through a dedicated aux model. `None` means the session model.
    aux_summarizer_model: Option<String>,

    /// True when a summarizer model is reachable for model-written fold
    /// summaries. The extractive sweep skips prose ranges while it is true, so
    /// the model route (fold nudge, auto-fold, forced fold turn) owns them.
    summarizer_available: bool,
}

impl CompactionManager {
    pub fn new() -> Self {
        let cfg = crate::config::config().compaction.clone();
        let mode = cfg.mode.clone();
        let aux_model = cfg
            .aux_summarizer_model
            .clone()
            .filter(|model| !model.trim().is_empty());
        let mut manager = Self {
            compacted_count: 0,
            active_summary: None,
            folding: folding::FoldingState::default(),
            pending_usage: Vec::new(),
            total_turns: 0,
            suppress_compaction_until_new_message: false,
            token_budget: Self::capped_budget(&cfg, DEFAULT_TOKEN_BUDGET),
            model_token_budget: DEFAULT_TOKEN_BUDGET,
            context_cap_override: None,
            observed_input_tokens: None,
            last_compaction: None,
            mode,
            compaction_config: cfg.clone(),
            calls_since_last_fold: 0,
            tokens_since_nudge: 0,
            gate_growth_tokens: 0.0,
            last_gate_effective: None,
            last_fold_saved_tokens: 0,
            last_gate_report: None,
            static_prefix: StaticPrefix::unmeasured(),
            estimate_calibration: CALIBRATION_SEED,
            context_revision: 0,
            observed_revision: 0,
            aux_summarizer_model: aux_model
                .clone()
                .filter(|model| !model.trim().is_empty()),
            summarizer_available: true,
        };
        manager.sync_sweep_config();
        manager
    }

    /// Reset all compaction state
    pub fn reset(&mut self) {
        *self = Self::new();
    }

    /// Model that summarises folds, when it is not the session model.
    pub fn aux_summarizer_model(&self) -> Option<&str> {
        self.aux_summarizer_model.as_deref()
    }

    /// Route fold summarisation through a dedicated model. `None` restores the
    /// session model.
    pub fn set_aux_summarizer_model(&mut self, model: Option<String>) {
        self.aux_summarizer_model = model.filter(|model| !model.trim().is_empty());
    }

    /// Tell the sweep gate whether a summarizer model can write fold summaries.
    /// With one, prose ranges wait for the model route instead of being folded
    /// extractively. Without one, everything falls back to extractive.
    pub fn set_summarizer_available(&mut self, available: bool) {
        self.summarizer_available = available;
    }

    pub fn summarizer_available(&self) -> bool {
        self.summarizer_available
    }

    pub fn with_budget(mut self, budget: usize) -> Self {
        self.set_budget(budget);
        self
    }

    /// Update the token budget (e.g., when model changes)
    pub fn set_budget(&mut self, budget: usize) {
        self.model_token_budget = budget;
        self.refresh_context_cap();
    }

    /// Set the per-session context ceiling. `None` or zero restores the global cap.
    pub fn set_context_cap_override(&mut self, cap: Option<usize>) {
        self.context_cap_override = cap.filter(|cap| *cap > 0);
        self.refresh_context_cap();
    }

    /// Return the session override, not the effective model-limited budget.
    pub fn context_cap_override(&self) -> Option<usize> {
        self.context_cap_override
    }

    fn refresh_context_cap(&mut self) {
        self.compaction_config.max_context_tokens =
            crate::config::config().compaction.max_context_tokens;
        let cap = self
            .context_cap_override
            .unwrap_or(self.compaction_config.max_context_tokens);
        self.token_budget = if cap > 0 {
            self.model_token_budget.min(cap)
        } else {
            self.model_token_budget
        };
    }

    /// Apply `[compaction] max_context_tokens` so a large-window model cannot
    /// push per-turn context past the operator's chosen ceiling.
    fn capped_budget(cfg: &crate::config::CompactionConfig, budget: usize) -> usize {
        if cfg.max_context_tokens > 0 {
            budget.min(cfg.max_context_tokens)
        } else {
            budget
        }
    }

    /// Get current token budget
    pub fn token_budget(&self) -> usize {
        self.token_budget
    }

    /// Notify the manager that a message was added.
    ///
    /// Legacy callers that do not provide the message content still keep turn
    /// counts correct.
    pub fn notify_message_added(&mut self) {
        self.total_turns += 1;
        self.suppress_compaction_until_new_message = false;
    }

    /// Notify the manager that a message was added.
    pub fn notify_message_added_with(&mut self, message: &Message) {
        self.notify_message_added_blocks(&message.content);
    }

    pub fn notify_message_added_blocks(&mut self, _content: &[ContentBlock]) {
        self.total_turns += 1;
        self.suppress_compaction_until_new_message = false;
    }

    /// Backward-compatible alias for `notify_message_added`.
    /// Accepts (and ignores) the message — callers that haven't been
    /// updated yet can still call `add_message(msg)`.
    pub fn add_message(&mut self, message: Message) {
        self.notify_message_added_with(&message);
    }

    /// Seed the manager from already-existing history that was restored from
    /// disk or otherwise replayed into memory.
    ///
    /// This updates turn counts but deliberately suppresses compaction until a
    /// genuinely new message is added after the restore. Restoring history must
    /// not itself trigger compaction.
    pub fn seed_restored_messages(&mut self, count: usize) {
        self.total_turns = count;
        self.suppress_compaction_until_new_message = count > 0;
    }

    /// Seed the manager from already-existing history.
    pub fn seed_restored_messages_with(&mut self, all_messages: &[Message]) {
        self.total_turns = all_messages.len();
        self.suppress_compaction_until_new_message = !all_messages.is_empty();
    }

    pub fn seed_restored_stored_messages_with(
        &mut self,
        all_messages: &[crate::session::StoredMessage],
    ) {
        self.total_turns = all_messages.len();
        self.suppress_compaction_until_new_message = !all_messages.is_empty();
    }

    /// Restore a previously persisted compacted view.
    pub fn restore_persisted_state(
        &mut self,
        state: &crate::session::StoredCompactionState,
        total_messages: usize,
    ) {
        self.observed_input_tokens = None;
        self.last_compaction = None;
        self.calls_since_last_fold = 0;
        self.tokens_since_nudge = 0;
        self.gate_growth_tokens = 0.0;
        self.last_gate_effective = None;
        self.last_fold_saved_tokens = 0;
        self.total_turns = total_messages;
        self.compacted_count = state.compacted_count.min(total_messages);
        self.restore_context_folds(state);
        self.record_native_compaction_checkpoint_fold(state);
        // Folds alone are not a summary: an empty summary message in front of the
        // transcript would be sent to the provider on every request.
        let has_summary =
            !state.summary_text.is_empty() || state.openai_encrypted_content.is_some();
        self.active_summary = has_summary.then(|| Summary {
            text: state.summary_text.clone(),
            openai_encrypted_content: state.openai_encrypted_content.clone(),
            covers_up_to_turn: state.covers_up_to_turn,
            original_turn_count: state.original_turn_count,
        });
        self.normalize_summary_coverage(total_messages);
        self.suppress_compaction_until_new_message = total_messages > 0;
        self.bump_context_revision();
    }

    /// Sessions written before the fold engine carried an OpenAI native
    /// compaction checkpoint: a compacted prefix plus an `encrypted_content`
    /// payload. Record that checkpoint as an inactive fold covering the prefix
    /// so the engine accounts for the folded messages, while `FoldRenderer`
    /// keeps emitting the native block from the summary (plan 7.3).
    fn record_native_compaction_checkpoint_fold(
        &mut self,
        state: &crate::session::StoredCompactionState,
    ) {
        let Some(payload) = state.openai_encrypted_content.as_ref() else {
            return;
        };
        let covered = self.compacted_count;
        if covered == 0 {
            return;
        }
        let end = covered - 1;
        let already_recorded = self
            .folding
            .folds
            .iter()
            .any(|fold| fold.start == 0 && fold.end == end && fold.is_compaction_summary);
        if already_recorded {
            return;
        }
        let id = self
            .folding
            .folds
            .iter()
            .map(|fold| fold.id)
            .max()
            .unwrap_or(0)
            .saturating_add(1);
        self.folding.folds.push(ContextFold {
            id,
            start: 0,
            end,
            summary: payload.to_string(),
            active: false,
            auto: false,
            kind: FoldKind::Model,
            superseded_by: None,
            parent: None,
            children: Vec::new(),
            is_compaction_summary: true,
            decompressed_at: None,
        });
        self.folding.folds.sort_unstable_by_key(|fold| fold.start);
    }

    /// A summary that claims to cover every turn of a transcript that is still
    /// fully visible would be sent to the provider next to every original
    /// message. Older transfer states wrote `covers_up_to_turn = total_turns`
    /// with `compacted_count = 0`; drop the coverage claim so the prompt only
    /// carries the summary as preamble, matching the boundary the transcript
    /// actually uses.
    fn normalize_summary_coverage(&mut self, total_messages: usize) {
        let Some(summary) = self.active_summary.as_mut() else {
            return;
        };
        if self.compacted_count == 0
            && total_messages > 0
            && summary.covers_up_to_turn >= total_messages
        {
            crate::logging::warn(&format!(
                "[compaction] Summary claims coverage of {}/{} restored turns at compacted_count 0; resetting coverage",
                summary.covers_up_to_turn, total_messages,
            ));
            summary.covers_up_to_turn = 0;
        }
    }

    /// Restore persisted compaction state and compute the active-suffix char
    /// estimate from the provided full message list.
    pub fn restore_persisted_state_with(
        &mut self,
        state: &crate::session::StoredCompactionState,
        all_messages: &[Message],
    ) {
        self.restore_persisted_state(state, all_messages.len());
    }

    pub fn restore_persisted_stored_state_with(
        &mut self,
        state: &crate::session::StoredCompactionState,
        all_messages: &[crate::session::StoredMessage],
    ) {
        self.restore_persisted_state(state, all_messages.len());
    }

    /// Drop provider-native OpenAI compaction state when it can no longer be
    /// replayed within OpenAI's per-string request limit. The compacted prefix
    /// remains compacted, but future requests use a small text fallback instead
    /// of bricking the session with an oversized `encrypted_content` field.
    pub fn discard_oversized_openai_native_compaction(&mut self) -> bool {
        let Some(summary) = self.active_summary.as_mut() else {
            return false;
        };
        let Some(encrypted_content) = summary.openai_encrypted_content.as_ref() else {
            return false;
        };
        if openai_encrypted_content_is_sendable(encrypted_content) {
            return false;
        }

        let encrypted_content_len = encrypted_content.len();
        crate::logging::warn(&format!(
            "[compaction] Discarding oversized OpenAI native compaction payload ({} chars)",
            encrypted_content_len,
        ));
        summary.openai_encrypted_content = None;
        let fallback = openai_encrypted_content_fallback_summary(encrypted_content_len);
        if summary.text.trim().is_empty() {
            summary.text = fallback;
        } else if !summary
            .text
            .contains("OpenAI native compaction state was discarded")
        {
            summary.text.push_str("\n\n");
            summary.text.push_str(&fallback);
        }
        self.observed_input_tokens = None;
        true
    }

    /// Compatibility shim. The sweep gate owns the counters now, so recording
    /// a provider-reported snapshot has nothing left to do.
    pub fn push_token_snapshot(&mut self, _tokens: u64) {}

    /// Compatibility shim: the semantic compaction mode is gone, so there is
    /// no embedding history to record.
    pub fn push_embedding_snapshot(&mut self, _text: &str) {}

    /// Get the active (uncompacted) messages from a full message list.
    /// Skips the first `compacted_count` messages.
    fn active_messages<'a>(&self, all_messages: &'a [Message]) -> &'a [Message] {
        // If session restore/replay leaves the manager with bookkeeping from a
        // longer message vector, never fall back to the full transcript. That
        // makes already-compacted messages active again and can drive repeated
        // emergency compaction loops. Clamp to the end instead: all available
        // messages are covered by the summary until new turns arrive.
        let start = self.compacted_count.min(all_messages.len());
        &all_messages[start..]
    }

    fn clamp_compacted_count_to_messages(
        &mut self,
        all_messages: &[Message],
        reason: &str,
    ) -> bool {
        // Some backward-compatible call paths intentionally poll/apply without
        // caller-owned message history. An empty slice there means "unknown",
        // not necessarily an empty transcript, so do not treat it as an
        // authoritative upper bound.
        if all_messages.is_empty() {
            return false;
        }
        if self.compacted_count <= all_messages.len() {
            return false;
        }

        crate::logging::warn(&format!(
            "[compaction/invariant] compacted_count_exceeded_messages reason={} compacted_count={} messages_len={} total_turns={} has_summary={} summary_chars={} observed_input_tokens={:?}",
            reason,
            self.compacted_count,
            all_messages.len(),
            self.total_turns,
            self.active_summary.is_some(),
            self.summary_chars(),
            self.observed_input_tokens,
        ));
        self.compacted_count = all_messages.len();
        self.bump_context_revision();
        true
    }

    /// Get current token estimate using the caller's message list.
    ///
    /// This is the single source of truth for "how big is the next request":
    /// fold-aware, including the measured static prefix, scaled by the
    /// observed/estimate calibration.
    pub fn token_estimate_with(&self, all_messages: &[Message]) -> usize {
        let estimated = self.context_snapshot_with(all_messages).estimated_tokens;
        usize::try_from(estimated).unwrap_or(usize::MAX)
    }

    /// Raw, uncalibrated character estimate (chars / CHARS_PER_TOKEN).
    fn raw_token_estimate_with(&self, all_messages: &[Message]) -> u64 {
        jcode_compaction_core::context::context_snapshot(&ContextInput {
            messages: all_messages,
            folds: &self.folding.folds,
            compacted_count: self.compacted_count,
            summary: self.active_summary.as_ref(),
            prefix: self.static_prefix,
            token_budget: self.token_budget,
            calibration: 1.0,
            observed_tokens: None,
            revision: self.context_revision,
        })
        .estimated_tokens
    }

    /// Full fold-aware context measurement for the next request.
    pub fn context_snapshot_with(&self, all_messages: &[Message]) -> ContextSnapshot {
        jcode_compaction_core::context::context_snapshot(&ContextInput {
            messages: all_messages,
            folds: &self.folding.folds,
            compacted_count: self.compacted_count,
            summary: self.active_summary.as_ref(),
            prefix: self.static_prefix,
            token_budget: self.token_budget,
            calibration: self.estimate_calibration,
            observed_tokens: self.fresh_observed_input_tokens(),
            revision: self.context_revision,
        })
    }

    /// Record the static prefix measured from the real request so the estimate
    /// charges actual system prompt and tool definition chars.
    pub fn set_static_prefix(&mut self, system_chars: u64, tools_chars: u64) {
        let prefix = StaticPrefix::measured(system_chars, tools_chars);
        if self.static_prefix != prefix {
            self.static_prefix = prefix;
            self.bump_context_revision();
        }
    }

    /// Revision of the context shape (folds, summary, boundary, prefix).
    pub fn context_revision(&self) -> u64 {
        self.context_revision
    }

    /// Mark the context shape as changed so caches keyed on it go stale.
    pub fn bump_context_revision(&mut self) {
        self.context_revision = self.context_revision.wrapping_add(1);
    }

    /// Calibration factor currently applied to character estimates.
    pub fn estimate_calibration(&self) -> f32 {
        self.estimate_calibration
    }

    /// Fold numbers for the per-turn telemetry row: (folded_chars_saved,
    /// active_folds, summary_chars, token_budget).
    pub fn fold_telemetry_numbers(&self) -> (u64, u32, u64, u64) {
        let active_folds = self
            .folding
            .folds
            .iter()
            .filter(|fold| fold.active && fold.start >= self.compacted_count)
            .count() as u32;
        (
            self.folded_chars_saved() as u64,
            active_folds,
            self.summary_chars() as u64,
            self.token_budget as u64,
        )
    }

    /// Get current token estimate (backward compat — uses 0 messages, only summary + observed)
    pub fn token_estimate(&self) -> usize {
        estimate_compaction_tokens(self.active_summary.as_ref(), 0, self.token_budget)
    }

    /// Provider-reported input usage for the active context shape, or `None`
    /// when the report describes a shape that has since changed.
    pub fn fresh_observed_input_tokens(&self) -> Option<u64> {
        if self.observed_revision == self.context_revision {
            self.observed_input_tokens
        } else {
            None
        }
    }

    /// Store provider-reported input token usage for compaction decisions.
    pub fn update_observed_input_tokens(&mut self, tokens: u64) {
        self.observed_input_tokens = Some(tokens);
        self.observed_revision = self.context_revision;
    }

    /// Store a provider report and re-calibrate the estimator from it.
    ///
    /// Called on the request path where the message list is at hand, so the
    /// `observed / raw estimate` ratio tracks the real tokenizer per session.
    pub fn observe_input_tokens_with(&mut self, tokens: u64, all_messages: &[Message]) {
        if tokens > 0 {
            let raw = self.raw_token_estimate_with(all_messages);
            self.estimate_calibration =
                next_calibration(self.estimate_calibration, tokens, raw);
        }
        self.observed_input_tokens = Some(tokens);
        self.observed_revision = self.context_revision;
    }

    /// Best-effort current token count using the caller's messages.
    pub fn effective_token_count_with(&self, all_messages: &[Message]) -> usize {
        let estimate = self.token_estimate_with(all_messages);
        let observed = self
            .fresh_observed_input_tokens()
            .and_then(|tokens| usize::try_from(tokens).ok())
            .unwrap_or(0);
        estimate.max(observed)
    }

    /// Best-effort token count without message data (uses only observed tokens)
    pub fn effective_token_count(&self) -> usize {
        let estimate = self.token_estimate();
        let observed = self
            .fresh_observed_input_tokens()
            .and_then(|tokens| usize::try_from(tokens).ok())
            .unwrap_or(0);
        estimate.max(observed)
    }

    /// Get current context usage as percentage (using caller's messages)
    pub fn context_usage_with(&self, all_messages: &[Message]) -> f32 {
        self.effective_token_count_with(all_messages) as f32 / self.token_budget as f32
    }

    /// Whether standard (summarizing / hard-drop) compaction may run. Off by
    /// default: context is managed by the model-driven compress tool and
    /// auto-fold. Set `compaction.standard_enabled = true` to re-enable.
    pub fn standard_compaction_enabled(&self) -> bool {
        self.compaction_config.standard_enabled
    }

    pub fn set_standard_compaction_enabled(&mut self, enabled: bool) {
        self.compaction_config.standard_enabled = enabled;
    }

    /// Get current context usage (without messages, uses observed tokens only)
    pub fn context_usage(&self) -> f32 {
        self.effective_token_count() as f32 / self.token_budget as f32
    }

    /// Compaction usage recorded since the last call, for the session to keep.
    pub fn take_compaction_usage(&mut self) -> Vec<StoredCompactionUsage> {
        std::mem::take(&mut self.pending_usage)
    }

    /// Take the last compaction event (if any)
    pub fn take_compaction_event(&mut self) -> Option<CompactionEvent> {
        self.last_compaction.take()
    }

    /// Kept for the TUI status row and `idle_hibernation`: folds are
    /// synchronous now, so this is always `false`. There is no background
    /// compaction task left to poll.
    pub fn is_compacting(&self) -> bool {
        false
    }

    /// Get the active compaction mode
    pub fn mode(&self) -> crate::config::CompactionMode {
        self.mode.clone()
    }

    /// Change the active compaction mode for this session at runtime.
    pub fn set_mode(&mut self, mode: crate::config::CompactionMode) {
        self.mode = mode.clone();
        self.compaction_config.mode = mode;
    }

    /// Get the number of compacted (summarized) messages
    pub fn compacted_count(&self) -> usize {
        self.compacted_count
    }

    /// Get the character count of the active summary (0 if none)
    pub fn summary_chars(&self) -> usize {
        self.active_summary
            .as_ref()
            .map(summary_payload_char_count)
            .unwrap_or(0)
    }

    /// Get the current number of active, un-compacted messages.
    pub fn active_messages_count(&self) -> usize {
        self.total_turns.saturating_sub(self.compacted_count)
    }

    /// Get stats about current state (without message data)
    pub fn stats(&self) -> CompactionStats {
        CompactionStats {
            total_turns: self.total_turns,
            active_messages: 0, // unknown without messages
            has_summary: self.active_summary.is_some(),
            is_compacting: self.is_compacting(),
            token_estimate: self.token_estimate(),
            effective_tokens: self.effective_token_count(),
            observed_input_tokens: self.observed_input_tokens,
            context_usage: self.context_usage(),
        }
    }

    /// Get stats with full message data
    pub fn stats_with(&self, all_messages: &[Message]) -> CompactionStats {
        let active = self.active_messages(all_messages);
        CompactionStats {
            total_turns: self.total_turns,
            active_messages: active.len(),
            has_summary: self.active_summary.is_some(),
            is_compacting: self.is_compacting(),
            token_estimate: self.token_estimate_with(all_messages),
            effective_tokens: self.effective_token_count_with(all_messages),
            observed_input_tokens: self.observed_input_tokens,
            context_usage: self.context_usage_with(all_messages),
        }
    }

}

impl Default for CompactionManager {
    fn default() -> Self {
        Self::new()
    }
}

#[path = "compaction/summary_generation.rs"]
mod summary_generation;
use summary_generation::generate_compaction_artifact;
#[cfg(test)]
use summary_generation::validate_compaction_summary;

#[path = "compaction_transfer.rs"]
mod transfer;
pub use transfer::build_transfer_compaction_state;

#[cfg(test)]
#[path = "compaction_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "compaction_fold_nudge_tests.rs"]
mod fold_nudge_tests;
