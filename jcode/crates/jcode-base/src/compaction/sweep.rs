//! Sweep gate: decides when a context fold is worth its cache-rewrite cost
//! (plan 5.1 / 5.2).
//!
//! Marking recomputes candidates and their eligibility without touching the
//! prompt. The commit only happens when the gate answers
//! [`SweepDecision::FoldNow`]: at a turn boundary, after enough calls since the
//! last fold, with a cut large enough to pay for the rewritten prefix, and
//! never through a pinned range or an unfinished tool pair.
//!
//! Prose ranges (user or assistant text) are not folded here on the normal
//! path: an extractive summary cannot keep a goal, a requirement or a decision
//! with its reason, so those ranges wait for the model route (fold nudge,
//! auto-fold, forced fold turn). The extractive sweep stays as the backstop for
//! tool-only ranges, for a hard overflow and for a manager with no summarizer.

use super::*;
use crate::message::{ContentBlock, Message};
use jcode_compaction_core::folding::{FoldKind, message_ref};
use jcode_provider_core::usable_window;

/// Extractive summaries are derived from the range itself and capped at a few
/// hundred tokens; charge a fixed estimate against the projected prompt.
pub const EXTRACTIVE_SUMMARY_TOKENS: usize = 800;
/// Upper bound on ranges one sweep commits, so a single rewrite stays bounded.
pub const MAX_SWEEP_RANGES: usize = 8;
/// Smallest visible span an automatic consolidation will merge. The extractive
/// summary is capped at a few hundred tokens, so below this the supersede
/// could not clear its 30% cut.
pub const CONSOLIDATE_MIN_VISIBLE_CHARS: usize = 8_000;

/// One candidate range the gate may fold (inclusive, zero-based ordinals).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SweepRange {
    pub start: usize,
    pub end: usize,
    pub tokens: usize,
    /// The range carries prose (user or assistant text), which an extractive
    /// summary cannot keep. Such ranges wait for a model-written summary unless
    /// the window is overflowing or no summarizer model is reachable.
    pub prose: bool,
}

/// The fold group an automatic consolidation would merge, with the range it
/// spans and how many chars that range currently shows. A model-written
/// consolidation is prompted from these child summaries and validated against
/// `visible_chars` before it is committed.
#[derive(Debug, Clone)]
pub struct ConsolidationGroup {
    pub folds: Vec<jcode_compaction_core::folding::ContextFold>,
    pub start: usize,
    pub end: usize,
    pub visible_chars: usize,
}

/// When the gate wants to look again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeferUntil {
    /// Re-evaluate on the next request assembly.
    NextCall,
    /// Wait for the turn boundary (no trailing tool result).
    NextTurnBoundary,
}

/// Why the gate deferred.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeferReason {
    /// `sweep_enabled = false`.
    Disabled,
    /// No candidate clears retention, pins and the 2k token minimum.
    NothingFoldable,
    /// Cooldown: fewer calls since the last fold than the break-even table
    /// requires, so the rewrite has not paid for itself yet.
    Cooldown {
        calls_since_fold: u32,
        needed: u32,
    },
    /// The fold would remove less than `sweep_min_cut_fraction` of the prompt.
    CutTooSmall {
        cut_tokens: usize,
        needed_tokens: usize,
    },
    /// Mid-tool-loop: an automatic sweep waits for the turn boundary.
    SplitTurn { pending_pair_messages: usize },
    /// The only foldable ranges carry prose: they wait for the model-written
    /// fold route instead of being folded extractively.
    ProseNeedsModel,
    /// The projected prompt is under the soft ceiling, so nothing needs folding.
    WithinBudget,
}

impl DeferReason {
    pub fn label(&self) -> &'static str {
        match self {
            DeferReason::Disabled => "disabled",
            DeferReason::NothingFoldable => "nothing_foldable",
            DeferReason::Cooldown { .. } => "cooldown",
            DeferReason::CutTooSmall { .. } => "cut_too_small",
            DeferReason::SplitTurn { .. } => "split_turn",
            DeferReason::ProseNeedsModel => "prose_needs_model",
            DeferReason::WithinBudget => "within_budget",
        }
    }
}

/// The gate's answer for one request assembly.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SweepDecision {
    FoldNow {
        ranges: Vec<SweepRange>,
        projected_before: usize,
        projected_after: usize,
        usable_window: usize,
        /// The prompt would overflow the usable window: cooldown and cut
        /// thresholds were overridden.
        overflow: bool,
        /// Mid-tool-loop overflow: extractive-only fold that leaves the open
        /// tool pair verbatim.
        split_turn: bool,
    },
    Defer {
        until: DeferUntil,
        reason: DeferReason,
        projected: usize,
        usable_window: usize,
    },
    /// The active fold summaries outgrew their share of the ceiling: merge the
    /// oldest contiguous group of folds into one extractive summary. No
    /// provider call; the child folds stay readable through the fold tree.
    ConsolidateNow {
        range: SweepRange,
        active_summary_tokens: usize,
        projected: usize,
        usable_window: usize,
    },
}

impl SweepDecision {
    pub fn is_fold_now(&self) -> bool {
        matches!(self, SweepDecision::FoldNow { .. })
    }

    pub fn is_consolidate_now(&self) -> bool {
        matches!(self, SweepDecision::ConsolidateNow { .. })
    }

    pub fn is_defer(&self) -> bool {
        matches!(self, SweepDecision::Defer { .. })
    }
}

/// Telemetry view of the last gate decision (plan 5.1: `gate: fold_now|defer`,
/// `reason`, `projected`). The session telemetry emitter reads this; the
/// decision itself never enters the model context.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SweepGateReport {
    pub gate: &'static str,
    pub reason: String,
    pub projected: usize,
    pub usable_window: usize,
    pub at_turn_boundary: bool,
    pub calls_since_fold: u32,
    pub ranges: usize,
    pub overflow: bool,
}

/// Inputs for the pure decision function, so gate policy is testable without a
/// manager or a provider.
#[derive(Debug, Clone)]
pub struct SweepInputs {
    pub projected: usize,
    pub usable_window: usize,
    pub target_usage: f32,
    pub min_cut_fraction: f32,
    pub calls_since_fold: u32,
    pub required_calls: u32,
    pub enabled: bool,
    pub at_turn_boundary: bool,
    pub pending_pair_messages: usize,
    pub candidates: Vec<SweepRange>,
    pub summary_tokens: usize,
    pub max_ranges: usize,
    /// Soft prompt ceiling in tokens; 0 = no ceiling beyond the window.
    pub soft_limit_tokens: usize,
    /// Hard prompt ceiling in tokens; 0 = no ceiling beyond the window.
    pub hard_limit_tokens: usize,
    /// Tokens currently spent on active fold summaries.
    pub active_summary_tokens: usize,
    /// Consolidate once active summaries exceed this many tokens; 0 = never.
    pub consolidate_at_tokens: usize,
    /// Oldest contiguous fold group span, when merging it is worth it.
    pub consolidate: Option<SweepRange>,
    /// A summarizer model is reachable: prose ranges can wait for a
    /// model-written summary instead of being folded extractively.
    pub summarizer_available: bool,
    /// Ranges inside the protected tail, offered only when the window is
    /// overflowing and nothing outside the tail is foldable.
    pub overflow_candidates: Vec<SweepRange>,
}

/// The gate itself. `projected` is the prompt size after the next call.
pub fn decide(inputs: &SweepInputs) -> SweepDecision {
    let usable = inputs.usable_window.max(1);
    let projected = inputs.projected;
    if !inputs.enabled {
        return SweepDecision::Defer {
            until: DeferUntil::NextCall,
            reason: DeferReason::Disabled,
            projected,
            usable_window: usable,
        };
    }
    // The ceilings cap the prompt independent of the model window, so a
    // large-window model still keeps a small working context.
    let hard = if inputs.hard_limit_tokens > 0 {
        inputs.hard_limit_tokens.min(usable)
    } else {
        usable
    };
    let soft = if inputs.soft_limit_tokens > 0 {
        inputs.soft_limit_tokens.min(hard)
    } else {
        hard
    };
    let overflow = projected > hard;

    // Fold summaries are charged against the same ceiling: once they grow past
    // their share, merge the oldest folds instead of folding more messages
    // behind them. A supersede is a prefix rewrite like any other fold, so it
    // waits for the turn boundary and never runs mid-tool-loop.
    if !overflow
        && inputs.at_turn_boundary
        && inputs.consolidate_at_tokens > 0
        && inputs.active_summary_tokens >= inputs.consolidate_at_tokens
    {
        if let Some(range) = inputs.consolidate {
            return SweepDecision::ConsolidateNow {
                range,
                active_summary_tokens: inputs.active_summary_tokens,
                projected,
                usable_window: usable,
            };
        }
    }

    // Nothing outside the protected tail is foldable. Overflow still has to be
    // answered, so the oldest tail messages become candidates: without them a
    // few oversized recent outputs push the prompt past the hard ceiling.
    let candidates: &[SweepRange] = if !inputs.candidates.is_empty() {
        &inputs.candidates
    } else if overflow && !inputs.overflow_candidates.is_empty() {
        &inputs.overflow_candidates
    } else {
        return SweepDecision::Defer {
            until: defer_until(inputs),
            reason: DeferReason::NothingFoldable,
            projected,
            usable_window: usable,
        };
    };

    // Under the soft ceiling there is nothing to do: no fold is due just
    // because the cooldown passed.
    if !overflow && projected <= soft {
        return SweepDecision::Defer {
            until: defer_until(inputs),
            reason: DeferReason::WithinBudget,
            projected,
            usable_window: usable,
        };
    }

    let target = ((soft as f64) * (inputs.target_usage as f64).clamp(0.05, 1.0)) as usize;
    // Hard overflow folds until the prompt fits; otherwise pick ranges until
    // the prompt drops back to the target usage.
    let goal = if overflow { (soft * 9) / 10 } else { target };

    // A prose range waits for the model-written summary: an extractive bullet
    // keeps tool facts, not a goal or a decision with its reason. Overflow and
    // a manager without a summarizer model keep the extractive fallback.
    let prose_needs_model = !overflow && inputs.summarizer_available;
    let mut skipped_prose = 0usize;
    let mut ranges = Vec::new();
    let mut cut_tokens = 0usize;
    let mut projected_after = projected;
    for candidate in candidates {
        if ranges.len() >= inputs.max_ranges.max(1) {
            break;
        }
        // Stop only once a range is picked: the starting projection may already
        // sit at the goal (a window at target usage still needs one cut).
        if !ranges.is_empty() && projected_after <= goal {
            break;
        }
        if prose_needs_model && candidate.prose {
            skipped_prose += 1;
            continue;
        }
        ranges.push(*candidate);
        cut_tokens = cut_tokens.saturating_add(candidate.tokens);
        projected_after =
            projected.saturating_sub(cut_tokens) + inputs.summary_tokens * ranges.len();
    }
    if ranges.is_empty() && skipped_prose > 0 {
        return SweepDecision::Defer {
            until: defer_until(inputs),
            reason: DeferReason::ProseNeedsModel,
            projected,
            usable_window: usable,
        };
    }
    if ranges.is_empty() || projected_after >= projected {
        return SweepDecision::Defer {
            until: DeferUntil::NextCall,
            reason: DeferReason::CutTooSmall {
                cut_tokens,
                needed_tokens: 1,
            },
            projected,
            usable_window: usable,
        };
    }

    if overflow {
        // Hard overflow always wins: no cooldown and no cut threshold. A
        // mid-tool-loop overflow folds extractively and leaves the open pair.
        return SweepDecision::FoldNow {
            ranges,
            projected_before: projected,
            projected_after,
            usable_window: usable,
            overflow: true,
            split_turn: !inputs.at_turn_boundary,
        };
    }

    let required = inputs.required_calls.max(1);
    if inputs.calls_since_fold < required {
        return SweepDecision::Defer {
            until: DeferUntil::NextCall,
            reason: DeferReason::Cooldown {
                calls_since_fold: inputs.calls_since_fold,
                needed: required,
            },
            projected,
            usable_window: usable,
        };
    }

    let min_cut = (inputs.min_cut_fraction as f64).clamp(0.0, 1.0);
    let cut_fraction = cut_tokens as f64 / projected.max(1) as f64;
    if cut_fraction + 1e-9 < min_cut {
        return SweepDecision::Defer {
            until: DeferUntil::NextCall,
            reason: DeferReason::CutTooSmall {
                cut_tokens,
                needed_tokens: (min_cut * projected.max(1) as f64).ceil() as usize,
            },
            projected,
            usable_window: usable,
        };
    }

    if !inputs.at_turn_boundary {
        return SweepDecision::Defer {
            until: DeferUntil::NextTurnBoundary,
            reason: DeferReason::SplitTurn {
                pending_pair_messages: inputs.pending_pair_messages,
            },
            projected,
            usable_window: usable,
        };
    }

    SweepDecision::FoldNow {
        ranges,
        projected_before: projected,
        projected_after,
        usable_window: usable,
        overflow: false,
        split_turn: false,
    }
}

fn defer_until(inputs: &SweepInputs) -> DeferUntil {
    if inputs.at_turn_boundary {
        DeferUntil::NextCall
    } else {
        DeferUntil::NextTurnBoundary
    }
}

/// Turn boundary test (plan 5.5): a transcript that ends in a tool result is
/// still inside the tool loop, so folds wait unless overflow forces one.
pub fn ends_with_tool_result(messages: &[Message]) -> bool {
    messages
        .last()
        .map(|message| {
            message
                .content
                .iter()
                .any(|block| matches!(block, ContentBlock::ToolResult { .. }))
        })
        .unwrap_or(false)
}

/// Messages of the still-open tool pair at the tail: the trailing tool results
/// plus the assistant message that issued them. Zero when the transcript does
/// not end in a tool result.
pub fn pending_pair_messages(messages: &[Message]) -> usize {
    let mut count = 0usize;
    for message in messages.iter().rev() {
        let has_result = message
            .content
            .iter()
            .any(|block| matches!(block, ContentBlock::ToolResult { .. }));
        if has_result {
            count += 1;
            continue;
        }
        let has_use = message
            .content
            .iter()
            .any(|block| matches!(block, ContentBlock::ToolUse { .. }));
        if has_use && count > 0 {
            count += 1;
        }
        break;
    }
    count
}

impl CompactionManager {
    /// Wire `[compaction]` retention knobs into the fold engine (plan 5.5/9.5).
    pub(super) fn sync_sweep_config(&mut self) {
        let cfg = self.compaction_config.clone();
        let keep_recent = cfg.fold_keep_recent.max(1);
        self.set_fold_keep_recent(keep_recent);
        self.set_fold_keep_candidate_recent(cfg.fold_keep_candidate_recent.max(keep_recent));
        self.set_fold_keep_tail_tokens(cfg.fold_keep_tail_tokens);
    }

    /// Live `[compaction]` knobs the gate reads. `/autocompact` reports these
    /// instead of guessing from client-side config copies (plan 7.1).
    pub fn compaction_config(&self) -> &crate::config::CompactionConfig {
        &self.compaction_config
    }

    /// Apply wire-supplied policy overrides to the daemon-side config snapshot.
    /// The gate always reads this snapshot, never a client copy (plan 9.5).
    pub fn apply_policy(&mut self, policy: &jcode_config_types::CompactionPolicy) {
        if policy.is_empty() {
            return;
        }
        policy.apply_to(&mut self.compaction_config);
        self.refresh_context_cap();
        self.sync_sweep_config();
    }

    /// Calls a fold has to amortise before the rewrite pays for itself:
    /// `0.9 * missed / (0.1 * saved)`, from measured growth and the last fold's
    /// removal. Never below one call.
    pub fn break_even_calls(&self) -> u32 {
        let saved = self.last_fold_saved_tokens as f64;
        let missed = self.gate_growth_tokens.max(0.0) as f64;
        if saved <= 0.0 || missed <= 0.0 {
            return 1;
        }
        let calls = (0.9 * missed) / (0.1 * saved);
        if !calls.is_finite() {
            return 1;
        }
        calls.ceil().clamp(1.0, 64.0) as u32
    }

    /// Projected prompt tokens after the next call: the current effective
    /// prompt plus the per-call growth measured across request assemblies.
    fn projected_tokens_with(&mut self, all_messages: &[Message], max_output_tokens: u32) -> usize {
        let effective = self.effective_token_count_with(all_messages);
        let growth = match self.last_gate_effective {
            Some(previous) => effective.saturating_sub(previous) as f32,
            None => (max_output_tokens as f32) / 2.0,
        };
        self.gate_growth_tokens = if self.gate_growth_tokens <= 0.0 {
            growth
        } else {
            0.3 * growth + 0.7 * self.gate_growth_tokens
        };
        self.last_gate_effective = Some(effective);
        let growth = self.gate_growth_tokens.max(0.0).round() as usize;
        self.tokens_since_nudge = self.tokens_since_nudge.saturating_add(growth as u64);
        effective.saturating_add(growth)
    }

    /// True when a range is held out of an automatic sweep by a pin or an
    /// unfold hold (plan 3.3/5.2). In-flight auto-fold reservations are not
    /// visible from this module; a collision there is rejected at commit time.
    pub(super) fn sweep_blocked(&self, start: usize, end: usize) -> bool {
        let overlaps = |a: (usize, usize), b: (usize, usize)| a.0 <= b.1 && b.0 <= a.1;
        if self
            .pins()
            .iter()
            .any(|pin| overlaps((start, end), *pin))
        {
            return true;
        }
        self.folds().iter().any(|fold| {
            fold.decompressed_at.is_some()
                && !fold.active
                && fold.superseded_by.is_none()
                && overlaps((start, end), (fold.start, fold.end))
        })
    }

    /// Mark: recompute candidates and their eligibility without mutating the
    /// prompt. Ranges inside a pin, an unfold hold or a reservation, and ranges
    /// that would cut into the still-open tool pair, are dropped here.
    fn mark_sweep_candidates(&self) -> (Vec<SweepRange>, usize) {
        let history = self.history();
        let pending_pair = pending_pair_messages(history);
        let protected_start = history.len().saturating_sub(pending_pair);
        let mut ranges = Vec::new();
        for candidate in self.current_candidates(usize::MAX) {
            if candidate.end >= protected_start {
                continue;
            }
            if self.sweep_blocked(candidate.start, candidate.end) {
                continue;
            }
            ranges.push(self.sweep_range(candidate.start, candidate.end, candidate.tokens));
        }
        (ranges, pending_pair)
    }

    fn sweep_range(&self, start: usize, end: usize, tokens: usize) -> SweepRange {
        let prose = self
            .history()
            .get(start..=end)
            .is_some_and(|range| {
                !jcode_compaction_core::fold_summary::range_is_tool_only(range)
            });
        SweepRange {
            start,
            end,
            // Candidate tokens are a raw chars/CHARS_PER_TOKEN count while the
            // projected prompt is calibrated from provider-reported usage. Scale
            // the cut by the same calibration so both sides are comparable.
            tokens: self.calibrated_tokens(tokens),
            prose,
        }
    }

    /// Scale a raw character estimate into the same calibrated token units the
    /// context snapshot reports for the projected prompt.
    fn calibrated_tokens(&self, raw_tokens: usize) -> usize {
        let calibration = self.estimate_calibration.max(0.0) as f64;
        ((raw_tokens as f64) * calibration).round() as usize
    }

    /// Ranges inside the protected tail, for the hard-overflow backstop only:
    /// when nothing outside the tail is foldable the gate may still fold the
    /// oldest tail messages so the prompt stays under the hard ceiling. Pins,
    /// unfold holds and the open tool pair still hold.
    fn overflow_sweep_candidates(&self, pending_pair: usize) -> Vec<SweepRange> {
        let history = self.history();
        let len = history.len();
        let protected_start = len.saturating_sub(pending_pair);
        // A fold always leaves the newest `keep_recent` messages verbatim.
        let keep = self.fold_keep_recent().max(1);
        let end = len.saturating_sub(keep).min(protected_start);
        let floor = self.fold_boundary().1;
        if end <= floor {
            return Vec::new();
        }
        let mut ranges = Vec::new();
        for candidate in jcode_compaction_core::folding::foldable_candidates(
            history,
            self.folds(),
            floor,
            end,
            jcode_compaction_core::folding::MIN_CANDIDATE_TOKENS,
        ) {
            if self.sweep_blocked(candidate.start, candidate.end) {
                continue;
            }
            ranges.push(self.sweep_range(candidate.start, candidate.end, candidate.tokens));
        }
        ranges
    }

    /// Sweep gate for one request assembly. Marks candidates, then decides
    /// whether to fold now or defer. Does not mutate the prompt.
    pub fn sweep_gate(
        &mut self,
        all_messages: &[Message],
        routed_window: usize,
        max_output_tokens: u32,
        at_turn_boundary: bool,
    ) -> SweepDecision {
        self.refresh_context_cap();
        self.prepare_context_folds(all_messages);
        let usable = usable_window(self.model_token_budget, routed_window, max_output_tokens)
            .min(self.token_budget)
            .max(1);
        let projected = self.projected_tokens_with(all_messages, max_output_tokens);
        let cfg = self.compaction_config.clone();
        let (candidates, pending_pair) = self.mark_sweep_candidates();
        let overflow_candidates = if cfg.sweep_enabled {
            self.overflow_sweep_candidates(pending_pair)
        } else {
            Vec::new()
        };
        let inputs = SweepInputs {
            projected,
            usable_window: usable,
            target_usage: cfg.sweep_target_usage,
            min_cut_fraction: cfg.sweep_min_cut_fraction,
            calls_since_fold: self.calls_since_last_fold,
            required_calls: (cfg.sweep_max_calls_between as u32)
                .max(self.break_even_calls())
                .max(1),
            enabled: cfg.sweep_enabled && self.mode == crate::config::CompactionMode::ModelDriven,
            at_turn_boundary,
            pending_pair_messages: pending_pair,
            candidates,
            summary_tokens: EXTRACTIVE_SUMMARY_TOKENS,
            max_ranges: MAX_SWEEP_RANGES,
            soft_limit_tokens: cfg.sweep_soft_limit_tokens,
            hard_limit_tokens: cfg.sweep_hard_limit_tokens,
            active_summary_tokens: self.context_snapshot().summary_chars as usize / CHARS_PER_TOKEN,
            consolidate_at_tokens: cfg.sweep_consolidate_summary_tokens,
            consolidate: self.consolidation_candidate(),
            summarizer_available: self.summarizer_available,
            overflow_candidates,
        };
        let decision = decide(&inputs);
        if matches!(decision, SweepDecision::Defer { .. }) {
            // Each deferred evaluation is one call that did not fold.
            self.calls_since_last_fold = self.calls_since_last_fold.saturating_add(1);
        }
        self.record_gate_report(&decision, projected, usable, at_turn_boundary);
        decision
    }

    /// Commit the ranges a `FoldNow` decision names as extractive folds. No
    /// provider call, no message is dropped. Resets the two sweep counters.
    ///
    /// The ranges are committed in order; if one fails the folds already
    /// applied stay applied (each one is a valid fold) and the returned error
    /// names the failing range. A failure also charges a full cooldown window so
    /// the gate does not re-decide `FoldNow` on every request assembly.
    pub fn commit_sweep(&mut self, decision: &SweepDecision) -> Result<usize, String> {
        let SweepDecision::FoldNow { ranges, .. } = decision else {
            return Ok(0);
        };
        let mut folded = 0usize;
        let mut saved = 0u64;
        let mut failure: Option<String> = None;
        for range in ranges {
            let start = message_ref(range.start);
            let end = message_ref(range.end);
            // Extractive folds derive their own summary from the range. The
            // trigger names the sweep so the fold offer and nudge state survive.
            match self.compress_context_with_trigger(
                &start,
                &end,
                FoldKind::Extractive,
                String::new(),
                true,
                "sweep_fold",
            ) {
                Ok(_) => {
                    folded += 1;
                    saved = saved.saturating_add(range.tokens as u64);
                }
                Err(err) => {
                    failure = Some(format!("sweep fold {start}..{end} failed: {err}"));
                    break;
                }
            }
        }
        if folded > 0 {
            self.calls_since_last_fold = 0;
            self.tokens_since_nudge = 0;
            self.last_fold_saved_tokens = saved;
            self.last_gate_effective = None;
        }
        if let Some(err) = failure {
            let cooldown = (self.compaction_config.sweep_max_calls_between as u32)
                .max(self.break_even_calls())
                .max(1);
            self.calls_since_last_fold = self.calls_since_last_fold.max(cooldown);
            crate::logging::warn(&format!("[compaction] sweep commit failed: {err}"));
            return Err(err);
        }
        Ok(folded)
    }

    /// Commit a `ConsolidateNow` decision: supersede the oldest contiguous fold
    /// group with one extractive summary. No provider call, and the child folds
    /// stay inactive in the fold tree so their summaries remain recallable.
    pub fn commit_consolidation(&mut self, decision: &SweepDecision) -> Result<usize, String> {
        self.commit_consolidation_with(decision, FoldKind::Extractive, String::new())
    }

    /// Commit a `ConsolidateNow` decision with a caller-written summary. The
    /// model consolidation path writes the merged summary from the child
    /// summaries and calls this; the extractive merge stays the fallback.
    pub fn commit_consolidation_with(
        &mut self,
        decision: &SweepDecision,
        kind: FoldKind,
        summary: String,
    ) -> Result<usize, String> {
        let SweepDecision::ConsolidateNow { range, .. } = decision else {
            return Ok(0);
        };
        let start_ref = message_ref(range.start);
        let end_ref = message_ref(range.end);
        self.supersede_folds(&start_ref, &end_ref, kind, summary)?;
        self.last_gate_effective = None;
        Ok(1)
    }

    /// The active folds a `ConsolidateNow` decision merges, oldest first, with
    /// the range and its visible size. A caller writing a model consolidation
    /// summary needs the child summaries and the visible size to validate it.
    pub fn consolidation_group(&self, decision: &SweepDecision) -> Option<ConsolidationGroup> {
        let SweepDecision::ConsolidateNow { range, .. } = decision else {
            return None;
        };
        let mut folds: Vec<jcode_compaction_core::folding::ContextFold> = self
            .folds()
            .iter()
            .filter(|fold| fold.active && range.start <= fold.start && fold.end <= range.end)
            .cloned()
            .collect();
        folds.sort_by_key(|fold| (fold.start, fold.id));
        if folds.len() < 2 {
            return None;
        }
        Some(ConsolidationGroup {
            folds,
            start: range.start,
            end: range.end,
            visible_chars: self.visible_chars_in(range.start, range.end),
        })
    }

    /// Oldest contiguous run of active folds, never the newest one, when the
    /// span is wide enough that an extractive supersede clears its 30% cut.
    /// Folds overlapping a pin or an unfold hold are never merged away.
    fn consolidation_candidate(&self) -> Option<SweepRange> {
        let mut active: Vec<&jcode_compaction_core::folding::ContextFold> = self
            .folds()
            .iter()
            .filter(|fold| fold.active && !self.sweep_blocked(fold.start, fold.end))
            .collect();
        active.sort_by_key(|fold| (fold.start, fold.id));
        // Two folds to merge plus the newest one left alone.
        if active.len() < 3 {
            return None;
        }
        let mut end = active[0].end;
        let mut group = 1usize;
        for fold in active.iter().take(active.len() - 1).skip(1) {
            if fold.start <= end.saturating_add(1) {
                end = end.max(fold.end);
                group += 1;
            } else {
                break;
            }
        }
        if group < 2 {
            return None;
        }
        let (start, end) =
            jcode_compaction_core::folding::safe_range(self.history(), active[0].start, end).ok()?;
        // A pinned range or an unfold hold anywhere in the merged span keeps
        // the group from collapsing.
        if self.sweep_blocked(start, end) {
            return None;
        }
        let visible = self.visible_chars_in(start, end);
        if visible < CONSOLIDATE_MIN_VISIBLE_CHARS {
            return None;
        }
        let prose = self
            .history()
            .get(start..=end)
            .is_some_and(|range| {
                !jcode_compaction_core::fold_summary::range_is_tool_only(range)
            });
        Some(SweepRange {
            start,
            end,
            tokens: self.calibrated_tokens(visible / CHARS_PER_TOKEN),
            prose,
        })
    }

    /// Manual `/compact`: fold immediately, bypassing the sweep gate. Returns
    /// the number of folded ranges, or an explanation when nothing is foldable.
    pub fn manual_fold(&mut self, all_messages: &[Message]) -> Result<usize, String> {
        self.prepare_context_folds(all_messages);
        let (ranges, _) = self.mark_sweep_candidates();
        if ranges.is_empty() {
            return Err(self.nothing_foldable_reason());
        }
        let projected = self.effective_token_count_with(all_messages);
        let decision = SweepDecision::FoldNow {
            ranges,
            projected_before: projected,
            projected_after: projected,
            usable_window: self.token_budget.max(1),
            overflow: false,
            split_turn: false,
        };
        self.commit_sweep(&decision)
    }

    /// Why `/compact` (or the gate) found nothing to fold. Answers the user
    /// instead of silently doing nothing (plan test 33).
    pub fn nothing_foldable_reason(&self) -> String {
        let history = self.history();
        let len = history.len();
        let (keep_recent, floor, _) = self.fold_boundary();
        let keep = keep_recent.max(self.fold_keep_recent()).max(1);
        if len <= floor || len <= keep {
            return format!(
                "Nothing foldable: only {len} messages are in context and the newest {keep} always stay verbatim."
            );
        }
        let candidates = self.current_candidates(usize::MAX);
        if !candidates.is_empty()
            && candidates
                .iter()
                .all(|c| self.sweep_blocked(c.start, c.end))
        {
            return format!(
                "Nothing foldable: every candidate range is pinned ({} pinned range(s)) or held by an unfold. Unpin it first.",
                self.pins().len()
            );
        }
        let tail = self.fold_keep_tail_tokens();
        format!(
            "Nothing foldable: no range above the 2k token minimum clears the retention tail ({keep} recent messages, {tail} tail tokens)."
        )
    }

    /// Telemetry view of the last gate decision.
    pub fn last_sweep_report(&self) -> Option<&SweepGateReport> {
        self.last_gate_report.as_ref()
    }

    pub fn take_sweep_report(&mut self) -> Option<SweepGateReport> {
        self.last_gate_report.take()
    }

    /// Mark the last gate answer as answered by a forced `fold` turn instead of
    /// an extractive commit (plan 7.2), so telemetry names the path that ran.
    pub fn note_forced_fold_turn(&mut self) {
        if let Some(report) = self.last_gate_report.as_mut() {
            report.reason = "forced_fold_turn".to_string();
        }
    }

    /// Counters the sweep keeps: calls since the last commit and tokens added
    /// since the last fold or nudge.
    pub fn sweep_counters(&self) -> (u32, u64) {
        (self.calls_since_last_fold, self.tokens_since_nudge)
    }

    fn record_gate_report(
        &mut self,
        decision: &SweepDecision,
        projected: usize,
        usable: usize,
        at_turn_boundary: bool,
    ) {
        let (gate, reason, ranges, overflow) = match decision {
            SweepDecision::FoldNow {
                ranges, overflow, ..
            } => (
                "fold_now",
                if *overflow {
                    "hard_overflow".to_string()
                } else {
                    "target_reached".to_string()
                },
                ranges.len(),
                *overflow,
            ),
            SweepDecision::Defer { reason, .. } => ("defer", reason.label().to_string(), 0, false),
            SweepDecision::ConsolidateNow { .. } => {
                ("consolidate_now", "summary_share".to_string(), 0, false)
            }
        };
        crate::logging::info(&format!(
            "sweep gate: {gate} reason={reason} projected={projected} usable={usable} boundary={at_turn_boundary} calls_since_fold={} ranges={ranges}",
            self.calls_since_last_fold
        ));
        self.last_gate_report = Some(SweepGateReport {
            gate,
            reason,
            projected,
            usable_window: usable,
            at_turn_boundary,
            calls_since_fold: self.calls_since_last_fold,
            ranges,
            overflow,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidate(start: usize, end: usize, tokens: usize) -> SweepRange {
        SweepRange {
            start,
            end,
            tokens,
            prose: false,
        }
    }

    fn base_inputs() -> SweepInputs {
        SweepInputs {
            projected: 120_000,
            usable_window: 200_000,
            target_usage: 0.60,
            min_cut_fraction: 0.25,
            calls_since_fold: 1,
            required_calls: 1,
            enabled: true,
            at_turn_boundary: true,
            pending_pair_messages: 0,
            candidates: vec![candidate(0, 9, 80_000)],
            summary_tokens: EXTRACTIVE_SUMMARY_TOKENS,
            max_ranges: MAX_SWEEP_RANGES,
            soft_limit_tokens: 100_000,
            hard_limit_tokens: 200_000,
            active_summary_tokens: 0,
            consolidate_at_tokens: 0,
            consolidate: None,
            summarizer_available: true,
            overflow_candidates: Vec::new(),
        }
    }

    #[test]
    fn usable_window_reserves_the_output_budget() {
        // 0.95 * 200k - min(16k, 50k) = 190k - 16k
        assert_eq!(usable_window(200_000, 200_000, 16_384), 173_616);
        // A small model budget caps the window.
        assert_eq!(usable_window(100_000, 200_000, 16_384), 100_000);
        // Output tokens are capped at a quarter of the routed window.
        assert_eq!(usable_window(1_000_000, 100_000, 50_000), 70_000);
    }

    #[test]
    fn sweep_gate_commits_a_large_cut_at_the_turn_boundary() {
        let decision = decide(&base_inputs());
        match decision {
            SweepDecision::FoldNow {
                ranges,
                overflow,
                split_turn,
                projected_after,
                ..
            } => {
                assert_eq!(ranges.len(), 1);
                assert!(!overflow);
                assert!(!split_turn);
                // 120k - 80k removed + extractive summary cost
                assert_eq!(projected_after, 120_000 - 80_000 + EXTRACTIVE_SUMMARY_TOKENS);
            }
            other => panic!("expected fold_now, got {other:?}"),
        }
    }

    #[test]
    fn sweep_gate_defers_until_break_even_calls_pass() {
        let mut inputs = base_inputs();
        inputs.required_calls = 4;
        for calls in 0..4 {
            inputs.calls_since_fold = calls;
            match decide(&inputs) {
                SweepDecision::Defer { until, reason, .. } => {
                    assert_eq!(until, DeferUntil::NextCall);
                    assert_eq!(
                        reason,
                        DeferReason::Cooldown {
                            calls_since_fold: calls,
                            needed: 4
                        }
                    );
                }
                other => panic!("expected cooldown defer at {calls}, got {other:?}"),
            }
        }
        inputs.calls_since_fold = 4;
        assert!(decide(&inputs).is_fold_now());
    }

    #[test]
    fn sweep_gate_defers_a_cut_below_the_minimum_fraction() {
        let mut inputs = base_inputs();
        inputs.candidates = vec![candidate(0, 3, 10_000)];
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => {
                assert!(matches!(reason, DeferReason::CutTooSmall { .. }));
            }
            other => panic!("expected cut_too_small, got {other:?}"),
        }
    }

    #[test]
    fn sweep_gate_defers_mid_tool_loop_without_overflow() {
        let mut inputs = base_inputs();
        inputs.at_turn_boundary = false;
        inputs.pending_pair_messages = 2;
        match decide(&inputs) {
            SweepDecision::Defer { until, reason, .. } => {
                assert_eq!(until, DeferUntil::NextTurnBoundary);
                assert_eq!(reason, DeferReason::SplitTurn { pending_pair_messages: 2 });
            }
            other => panic!("expected split_turn defer, got {other:?}"),
        }
    }

    #[test]
    fn hard_overflow_overrides_cooldown_and_cut_threshold() {
        let mut inputs = base_inputs();
        inputs.projected = 210_000;
        inputs.calls_since_fold = 0;
        inputs.required_calls = 32;
        inputs.candidates = vec![candidate(0, 5, 30_000), candidate(6, 15, 40_000)];
        inputs.at_turn_boundary = false;
        inputs.pending_pair_messages = 2;
        match decide(&inputs) {
            SweepDecision::FoldNow {
                ranges,
                overflow,
                split_turn,
                projected_after,
                ..
            } => {
                assert!(overflow);
                // Split-turn overflow folds extractively at the same call site.
                assert!(split_turn);
                assert_eq!(ranges.len(), 2);
                assert!(projected_after < inputs.projected);
            }
            other => panic!("expected overflow fold_now, got {other:?}"),
        }
    }

    #[test]
    fn disabled_sweep_never_folds_even_on_overflow() {
        let mut inputs = base_inputs();
        inputs.enabled = false;
        inputs.projected = 400_000;
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => {
                assert_eq!(reason, DeferReason::Disabled)
            }
            other => panic!("expected disabled defer, got {other:?}"),
        }
    }

    #[test]
    fn nothing_foldable_is_named() {
        let mut inputs = base_inputs();
        inputs.candidates.clear();
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => {
                assert_eq!(reason, DeferReason::NothingFoldable)
            }
            other => panic!("expected nothing_foldable, got {other:?}"),
        }
    }

    #[test]
    fn under_the_soft_ceiling_nothing_folds() {
        let mut inputs = base_inputs();
        inputs.projected = 60_000;
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => {
                assert_eq!(reason, DeferReason::WithinBudget)
            }
            other => panic!("expected within_budget defer, got {other:?}"),
        }
    }

    #[test]
    fn ceilings_cap_a_large_window() {
        // A 1M window still folds at the 200k ceiling and back to the 100k
        // soft target, so the working context stays small.
        let mut inputs = base_inputs();
        inputs.usable_window = 1_000_000;
        inputs.candidates = vec![candidate(0, 9, 140_000)];
        inputs.calls_since_fold = 0;
        inputs.required_calls = 32;
        inputs.projected = 210_000;
        match decide(&inputs) {
            SweepDecision::FoldNow {
                overflow,
                projected_after,
                ..
            } => {
                assert!(overflow, "above the hard ceiling the gate overflows");
                assert!(
                    projected_after <= 90_000,
                    "overflow folds back under the soft ceiling, got {projected_after}"
                );
            }
            other => panic!("expected overflow fold_now, got {other:?}"),
        }
        // Between the ceilings the gate folds down to the soft target, and
        // below the soft ceiling it does nothing even at a 1M window.
        inputs.calls_since_fold = 32;
        inputs.projected = 120_000;
        assert!(decide(&inputs).is_fold_now());
        inputs.projected = 90_000;
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => assert_eq!(reason, DeferReason::WithinBudget),
            other => panic!("expected within_budget defer, got {other:?}"),
        }
    }

    #[test]
    fn zero_ceilings_fall_back_to_the_window() {
        let mut inputs = base_inputs();
        inputs.usable_window = 200_000;
        inputs.soft_limit_tokens = 0;
        inputs.hard_limit_tokens = 0;
        inputs.projected = 120_000;
        // The window is the ceiling: nothing folds while it fits.
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => assert_eq!(reason, DeferReason::WithinBudget),
            other => panic!("expected within_budget defer, got {other:?}"),
        }
        inputs.projected = 210_000;
        assert!(decide(&inputs).is_fold_now());
    }

    #[test]
    fn summary_share_consolidates_instead_of_folding() {
        let mut inputs = base_inputs();
        inputs.active_summary_tokens = 25_000;
        inputs.consolidate_at_tokens = 20_000;
        inputs.consolidate = Some(candidate(0, 39, 40_000));
        match decide(&inputs) {
            SweepDecision::ConsolidateNow {
                range,
                active_summary_tokens,
                ..
            } => {
                assert_eq!(range.start, 0);
                assert_eq!(range.end, 39);
                assert_eq!(active_summary_tokens, 25_000);
            }
            other => panic!("expected consolidate_now, got {other:?}"),
        }
        // No contiguous group wide enough, or summaries back under their share:
        // the gate folds messages instead.
        inputs.consolidate = None;
        assert!(decide(&inputs).is_fold_now());
        inputs.consolidate = Some(candidate(0, 39, 40_000));
        inputs.active_summary_tokens = 5_000;
        assert!(decide(&inputs).is_fold_now());
    }

    #[test]
    fn prose_candidates_wait_for_the_model_written_summary() {
        // A prose range folded extractively loses the goal and the reasons
        // behind decisions, so with a summarizer reachable it waits for the
        // model route instead.
        let mut inputs = base_inputs();
        inputs.candidates = vec![SweepRange {
            start: 0,
            end: 9,
            tokens: 80_000,
            prose: true,
        }];
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => {
                assert_eq!(reason, DeferReason::ProseNeedsModel);
            }
            other => panic!("expected prose_needs_model defer, got {other:?}"),
        }
        // A tool-only range still folds on the cheap path, and a prose range
        // next to it does not hold the tool range back.
        inputs.candidates.push(candidate(10, 19, 30_000));
        match decide(&inputs) {
            SweepDecision::FoldNow { ranges, .. } => {
                assert_eq!(ranges.len(), 1);
                assert_eq!(ranges[0].start, 10);
            }
            other => panic!("expected the tool range to fold, got {other:?}"),
        }
    }

    #[test]
    fn without_a_summarizer_prose_folds_extractively() {
        let mut inputs = base_inputs();
        inputs.summarizer_available = false;
        inputs.candidates = vec![SweepRange {
            start: 0,
            end: 9,
            tokens: 80_000,
            prose: true,
        }];
        assert!(decide(&inputs).is_fold_now());
    }

    #[test]
    fn hard_overflow_folds_prose_extractively() {
        let mut inputs = base_inputs();
        inputs.projected = 210_000;
        inputs.candidates = vec![SweepRange {
            start: 0,
            end: 9,
            tokens: 80_000,
            prose: true,
        }];
        match decide(&inputs) {
            SweepDecision::FoldNow { overflow, .. } => assert!(overflow),
            other => panic!("expected overflow fold_now, got {other:?}"),
        }
    }

    #[test]
    fn consolidation_never_runs_mid_tool_loop() {
        let mut inputs = base_inputs();
        inputs.active_summary_tokens = 25_000;
        inputs.consolidate_at_tokens = 20_000;
        inputs.consolidate = Some(candidate(0, 39, 40_000));
        inputs.at_turn_boundary = false;
        inputs.pending_pair_messages = 2;
        let decision = decide(&inputs);
        assert!(!decision.is_consolidate_now(), "{decision:?}");
    }

    #[test]
    fn overflow_reaches_into_the_protected_tail_when_nothing_else_is_foldable() {
        // A few oversized recent tool results can occupy the whole protected
        // tail: the hard ceiling still has to hold.
        let mut inputs = base_inputs();
        inputs.projected = 250_000;
        inputs.candidates.clear();
        inputs.overflow_candidates = vec![SweepRange {
            start: 0,
            end: 3,
            tokens: 45_000,
            prose: true,
        }];
        match decide(&inputs) {
            SweepDecision::FoldNow {
                ranges, overflow, ..
            } => {
                assert!(overflow);
                assert_eq!(ranges.len(), 1);
            }
            other => panic!("expected overflow fold_now, got {other:?}"),
        }
        // Without the tail backstop the same inputs still defer, and under the
        // ceiling the protected tail is never offered.
        inputs.overflow_candidates.clear();
        assert!(decide(&inputs).is_defer());
        inputs.projected = 90_000;
        inputs.candidates = vec![candidate(0, 9, 80_000)];
        match decide(&inputs) {
            SweepDecision::Defer { reason, .. } => {
                assert_eq!(reason, DeferReason::WithinBudget)
            }
            other => panic!("expected within_budget defer, got {other:?}"),
        }
        // Above the soft ceiling the normal candidate folds, never the tail.
        inputs.projected = 120_000;
        match decide(&inputs) {
            SweepDecision::FoldNow { ranges, overflow, .. } => {
                assert!(!overflow);
                assert_eq!(ranges, vec![candidate(0, 9, 80_000)]);
            }
            other => panic!("expected the normal candidate to fold, got {other:?}"),
        }
    }

    #[test]
    fn text_a_tool_range_is_never_offered_for_prose() {
        // `mark_sweep_candidates` marks prose per range; the flag decides which
        // path may fold it.
        let mut inputs = base_inputs();
        inputs.candidates = vec![candidate(0, 9, 80_000)];
        assert!(decide(&inputs).is_fold_now());
    }

    #[test]
    fn overflow_folds_messages_before_consolidating() {
        let mut inputs = base_inputs();
        inputs.projected = 400_000;
        inputs.active_summary_tokens = 50_000;
        inputs.consolidate_at_tokens = 20_000;
        inputs.consolidate = Some(candidate(0, 39, 40_000));
        match decide(&inputs) {
            SweepDecision::FoldNow { overflow, .. } => assert!(overflow),
            other => panic!("expected overflow fold_now, got {other:?}"),
        }
    }
}
