use super::*;
use jcode_compaction_core::folding::{
    self, ContextFold, FoldKind, FoldOp, FoldOpResult, FoldRenderer,
};
use jcode_message_types::Role;
use std::hash::{Hash, Hasher};

/// One transcript edit the live manager has to mirror.
enum TranscriptEdit {
    Insert(usize),
    Truncate(usize),
    Replace,
}

/// Characters a rendered fold summary adds around the summary text itself
/// (opening tag with id, range and the recall/unfold note, closing tag).
const FOLD_WRAPPER_CHARS: usize = jcode_compaction_core::context::FOLD_WRAPPER_CHARS;

/// A consolidated summary has to hide at least this much of what the range
/// currently shows, so a supersede always shrinks the context.
const MIN_SUPERSEDE_CUT_PERCENT: usize = 30;

/// A range the model unfolded on purpose. Auto-fold holds off on it until new
/// material has piled up after it, so an unfold is never undone next turn.
#[derive(Debug, Clone, Copy)]
pub(super) struct DecompressedRange {
    pub start: usize,
    pub end: usize,
    /// Context revision when the range was unfolded.
    #[allow(dead_code)]
    pub revision: u64,
    /// Transcript length when the range was unfolded. Growth ends the hold.
    pub recorded_len: usize,
}

/// Keep budgets for folding (plan 5.5). The fold engine owns the foldable
/// window, so the budgets live here and the manager exposes plain setters.
#[derive(Debug, Clone, Copy)]
pub(super) struct FoldKeepBudget {
    /// Live messages a single fold must leave verbatim.
    pub keep_recent: usize,
    /// Recent messages the harness never offers as foldable candidates.
    pub candidate_recent: usize,
    /// Tail tokens that always stay verbatim, on top of `keep_recent`.
    pub tail_tokens: usize,
}

impl Default for FoldKeepBudget {
    fn default() -> Self {
        Self {
            keep_recent: 2,
            candidate_recent: folding::KEEP_RECENT_MESSAGES,
            tail_tokens: 64_000,
        }
    }
}

/// The parent request's tools and system prompt bytes, so an auto-fold summary
/// call can reuse the parent prompt prefix and its provider cache (plan 5.3).
#[derive(Debug, Clone, Default)]
pub(super) struct FoldRequestContext {
    pub tools: Vec<crate::message::ToolDefinition>,
    pub system_static: String,
    pub system_dynamic: String,
}

/// Candidates plus the foldable token count for the foldable window, computed
/// once per `(revision, transcript epoch, fold layout)`.
#[derive(Clone)]
struct FoldableView {
    candidates: Vec<folding::FoldCandidate>,
    foldable_tokens: usize,
}

#[derive(PartialEq, Eq, Clone)]
struct CandidateKey {
    revision: u64,
    epoch: u64,
    history_len: usize,
    folds: u64,
    floor: usize,
    end: usize,
}

#[derive(Default)]
struct CandidateCache {
    key: Option<CandidateKey>,
    view: Option<FoldableView>,
}

#[derive(Default)]
pub(super) struct FoldingState {
    pub folds: Vec<ContextFold>,
    history: Vec<Message>,
    /// Bumped whenever the cached transcript snapshot is rebuilt, so derived
    /// candidate data cannot outlive the snapshot it was computed from.
    history_epoch: u64,
    prefix_chars: Vec<usize>,
    renderer: FoldRenderer,
    /// `total_turns` at the last nudge.
    last_nudge: usize,
    /// Messages before this ordinal were already offered at the last nudge.
    pub(in crate::compaction) nudge_baseline: usize,
    /// Transcript length at the last fold. Growth is counted from here.
    fold_baseline: usize,
    /// A nudge went out and the model has not folded since.
    pub(in crate::compaction) nudge_pending: bool,
    /// `total_turns` at the last auto-fold attempt, to rate-limit retries.
    last_auto_attempt: Option<usize>,
    /// `foldable_end` at each nudge since the last fold. Its length counts
    /// nudges the model ignored, and it bounds what an escalated auto-fold may
    /// touch: only ranges the model was offered repeatedly.
    pub(in crate::compaction) offered_ends: Vec<usize>,
    /// Ranges the model unfolded, held out of auto-fold until new material
    /// arrives after them.
    decompressed: Vec<DecompressedRange>,
    /// Ranges the model pinned. Auto-fold never touches them.
    pins: Vec<(usize, usize)>,
    /// Ranges a caller is summarizing right now: no second fold may claim them.
    reserved: Vec<(usize, usize)>,
    /// Keep budgets (plan 5.5).
    budget: FoldKeepBudget,
    /// Fingerprint of the foldable offer behind the last delivered nudge, so the
    /// same offer is never repeated while its ranges and sizes are unchanged.
    nudge_offer: Option<u64>,
    /// Parent request context, used only to reuse its prefix for summaries.
    request_context: Option<FoldRequestContext>,
    candidates: std::sync::Mutex<CandidateCache>,
}

fn ranges_overlap(a: (usize, usize), b: (usize, usize)) -> bool {
    a.0 <= b.1 && b.0 <= a.1
}

/// A range the harness will fold itself, with the prompt that summarises it.
#[derive(Debug, Clone)]
pub struct AutoFoldRange {
    pub start: usize,
    pub end: usize,
    pub prompt: String,
}

const NUDGE_MIN_USAGE: f32 = 0.10;
/// On large windows `NUDGE_MIN_USAGE` alone waits too long (100K on 1M), so a
/// context this large always qualifies.
const NUDGE_MIN_CONTEXT_TOKENS: usize = 80_000;
/// Unheeded nudges before the harness folds old offered ranges itself,
/// regardless of window pressure.
const ESCALATE_AUTO_FOLD_AFTER: usize = 3;
const NUDGE_MIN_TURNS: usize = 3;
const PRESSURE_MIN_TURNS: usize = 8;
const AUTO_FOLD_MAX_RANGES: usize = 4;
const AUTO_FOLD_RETRY_TURNS: usize = 3;
const AUTO_FOLD_TARGET_USAGE: f32 = 0.60;
/// Absolute context size at which the nudge fires regardless of growth, so a
/// session stays under the 150K target even on a large window. The fraction
/// `nudge_pressure` still caps this for small windows.
const PRESSURE_TOKENS: usize = 130_000;
/// Absolute context size at which auto-fold runs, ahead of `auto_fold_pressure`
/// on large windows.
const AUTO_FOLD_TOKENS: usize = 150_000;
/// Auto-fold folds down to this absolute size (capped by
/// `AUTO_FOLD_TARGET_USAGE` on small windows).
const AUTO_FOLD_TARGET_TOKENS: usize = 100_000;

impl CompactionManager {
    pub(super) fn restore_context_folds(&mut self, state: &crate::session::StoredCompactionState) {
        self.folding = FoldingState::default();
        self.folding.folds.clone_from(&state.folds);
        self.folding.folds.sort_unstable_by_key(|fold| fold.start);
        // A fold whose bounds are inverted describes no range and cannot be
        // rendered or repaired. Everything else is kept: folds are records, not
        // caches, so the repair pass deactivates instead of deleting.
        self.folding.folds.retain(|fold| fold.start <= fold.end);
        self.folding.pins.clone_from(&state.pins);
        self.repair_fold_overlaps();
        self.clamp_compacted_count_to_folds();
    }

    /// Two active folds may not claim the same message. Keep the earliest and
    /// deactivate the rest, so a repaired transcript never renders a range
    /// twice and no fold record is lost.
    fn repair_fold_overlaps(&mut self) {
        let mut next = 0usize;
        for fold in self.folding.folds.iter_mut() {
            if !fold.active {
                continue;
            }
            if fold.start < next {
                fold.active = false;
                continue;
            }
            next = fold.end + 1;
        }
    }

    /// A legacy or hand-edited `compacted_count` can land inside a folded
    /// range, hiding half of that fold behind the summary boundary. Clamp the
    /// boundary back to the fold start so the fold stays whole, then deactivate
    /// folds that end up behind the boundary.
    fn clamp_compacted_count_to_folds(&mut self) {
        if let Some(fold) = self
            .folding
            .folds
            .iter()
            .find(|f| f.active && f.start < self.compacted_count && f.end >= self.compacted_count)
            .cloned()
        {
            self.compacted_count = fold.start;
        }
        self.deactivate_folds_behind_boundary();
    }

    /// Active folds that start behind the legacy boundary can never render
    /// again. Deactivate them (records are kept) after the boundary advances.
    pub(super) fn deactivate_folds_behind_boundary(&mut self) -> bool {
        let boundary = self.compacted_count;
        let mut changed = false;
        for fold in self.folding.folds.iter_mut() {
            if fold.active && fold.start < boundary {
                fold.active = false;
                changed = true;
            }
        }
        changed
    }

    /// Refresh only appended payloads. Session reseeds clear this derived cache.
    pub fn prepare_context_folds(&mut self, messages: &[Message]) {
        if self.mode != crate::config::CompactionMode::ModelDriven && self.folding.folds.is_empty()
        {
            return;
        }
        let state = &mut self.folding;
        let len = state.history.len();
        if len > messages.len()
            || (len > 0
                && !state.history[len - 1]
                    .content
                    .shares_storage_with(&messages[len - 1].content))
        {
            state.history.clear();
            state.prefix_chars.clear();
            state.renderer.clear();
            state.history_epoch = state.history_epoch.wrapping_add(1);
        }
        if state.prefix_chars.is_empty() {
            state.prefix_chars.push(0);
        }
        for message in &messages[state.history.len()..] {
            state.prefix_chars.push(
                state
                    .prefix_chars
                    .last()
                    .copied()
                    .unwrap_or(0)
                    .saturating_add(message_char_count(message)),
            );
            state.history.push(message.clone());
        }
        state.folds.retain(|f| f.end < messages.len());
        // Ranges that no longer fit the transcript are meaningless, and a
        // decompressed hold ends once new material has arrived after it.
        let len = messages.len();
        state.decompressed.retain(|d| d.end < len && len <= d.recorded_len);
        state.pins.retain(|p| p.1 < len);
        state.reserved.retain(|r| r.1 < len);
    }

    /// Mirror a transcript edit on the live manager's own bookkeeping.
    ///
    /// Session mutations rewrite the persisted fold bounds; a manager that is
    /// already live holds its own copy plus range state keyed by index. Both
    /// must move together or the next sync overwrites the repair.
    fn on_transcript_edit(&mut self, edit: TranscriptEdit) {
        let state = &mut self.folding;
        match edit {
            TranscriptEdit::Insert(index) => {
                state.folds.retain_mut(|fold| {
                    if index <= fold.start {
                        fold.start = fold.start.saturating_add(1);
                        fold.end = fold.end.saturating_add(1);
                        true
                    } else {
                        index > fold.end
                    }
                });
                for range in state.pins.iter_mut().chain(state.reserved.iter_mut()) {
                    if index <= range.0 {
                        range.0 = range.0.saturating_add(1);
                        range.1 = range.1.saturating_add(1);
                    }
                }
                state.pins.retain(|p| index > p.1 || index <= p.0);
                state.reserved.retain(|r| index > r.1 || index <= r.0);
                // An insert inside a decompressed hold ends the hold, the same
                // way it ends a fold it lands inside.
                state.decompressed.retain_mut(|hold| {
                    if index <= hold.start {
                        hold.start = hold.start.saturating_add(1);
                        hold.end = hold.end.saturating_add(1);
                        hold.recorded_len = hold.recorded_len.saturating_add(1);
                        true
                    } else {
                        index > hold.end
                    }
                });
                // Index-keyed baselines move with the transcript, or the next
                // growth and escalation comparison counts the wrong messages.
                let shift = |n: usize| if index < n { n.saturating_add(1) } else { n };
                state.nudge_baseline = shift(state.nudge_baseline);
                state.fold_baseline = shift(state.fold_baseline);
                for end in state.offered_ends.iter_mut() {
                    *end = shift(*end);
                }
                if index <= state.last_nudge {
                    state.last_nudge = state.last_nudge.saturating_add(1);
                }
            }
            TranscriptEdit::Truncate(len) => {
                state.folds.retain(|fold| fold.start < len && fold.end < len);
                state.pins.retain(|p| p.1 < len);
                state.reserved.retain(|r| r.1 < len);
                state.decompressed.retain(|d| d.end < len);
            }
            TranscriptEdit::Replace => {
                state.folds.clear();
                state.pins.clear();
                state.reserved.clear();
                state.decompressed.clear();
            }
        }
        // The cached transcript snapshot is index-keyed, so any edit makes it
        // stale even when the message count did not change.
        state.history.clear();
        state.prefix_chars.clear();
        state.renderer.clear();
        state.history_epoch = state.history_epoch.wrapping_add(1);
        // The offered ranges moved, so the next nudge may offer them again.
        state.nudge_offer = None;
        self.bump_context_revision();
    }

    /// The live transcript inserted a message at `index`.
    pub fn on_transcript_insert(&mut self, index: usize) {
        self.on_transcript_edit(TranscriptEdit::Insert(index));
    }

    /// The live transcript was truncated to `len` messages.
    pub fn on_transcript_truncate(&mut self, len: usize) {
        self.on_transcript_edit(TranscriptEdit::Truncate(len));
    }

    /// The live transcript was replaced wholesale.
    pub fn on_transcript_replace(&mut self) {
        self.on_transcript_edit(TranscriptEdit::Replace);
    }

    pub(super) fn folded_chars_saved(&self) -> usize {
        // Only wholly visible folds render, so only they save characters. The
        // repair pass deactivates folds that straddle the legacy boundary.
        self.folding
            .folds
            .iter()
            .filter(|f| f.active && f.start >= self.compacted_count && f.end >= self.compacted_count)
            .map(|f| {
                let prefix = &self.folding.prefix_chars;
                prefix
                    .get(f.end + 1)
                    .zip(prefix.get(f.start))
                    .map(|(end, start)| {
                        end.saturating_sub(*start)
                            .saturating_sub(f.summary.len() + 128)
                    })
                    .unwrap_or(0)
            })
            .sum()
    }

    pub fn compress_context(
        &mut self,
        start: &str,
        end: &str,
        summary: String,
    ) -> Result<u64, String> {
        self.compress_context_with(start, end, FoldKind::Model, summary, false)
    }

    /// Fold a range with an explicit kind. An extractive fold needs no summary
    /// from the caller: the summary is derived deterministically from the
    /// validated range so it costs nothing and never varies between runs.
    pub fn compress_context_with(
        &mut self,
        start: &str,
        end: &str,
        kind: FoldKind,
        summary: String,
        auto: bool,
    ) -> Result<u64, String> {
        let trigger = if auto { "auto_fold" } else { "model_driven" };
        self.compress_context_with_trigger(start, end, kind, summary, auto, trigger)
    }

    /// Like [`CompactionManager::compress_context_with`] with an explicit
    /// `fold_changed` trigger. The automatic sweep names itself (`sweep_fold`)
    /// so an extractive sweep does not look like a model fold that answered the
    /// fold offer.
    pub fn compress_context_with_trigger(
        &mut self,
        start: &str,
        end: &str,
        kind: FoldKind,
        summary: String,
        auto: bool,
        trigger: &str,
    ) -> Result<u64, String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        let start = folding::parse_ref(start)?;
        let end = folding::parse_ref(end)?;
        if start < self.compacted_count {
            return Err(format!(
                "Range starts behind the summary boundary. Start at {} or later.",
                folding::message_ref(self.compacted_count)
            ));
        }
        self.ensure_not_reserved(start, end)?;
        let summary = self.fold_summary_for(start, end, kind, summary)?;
        let ops = [FoldOp::Fold {
            start,
            end,
            kind,
            summary,
            auto,
        }];
        let policy = self.fold_policy();
        let pre_tokens = self.token_estimate_with(&self.folding.history);
        let results = folding::apply_fold_op(
            &mut self.folding.folds,
            &self.folding.history,
            &ops,
            &policy,
        )?;
        let id = match results.first() {
            Some(FoldOpResult::Folded { id, .. }) => *id,
            _ => return Err("Fold produced no result".into()),
        };
        let messages_compacted = self.fold_messages_replaced(&results);
        self.fold_changed(trigger, pre_tokens, messages_compacted);
        Ok(id)
    }

    /// Apply a batch of fold-engine operations as one transaction. Every
    /// operation is validated against one snapshot of the transcript, so a
    /// batch commits whole or leaves the fold table untouched.
    pub fn apply_fold_ops(
        &mut self,
        ops: &[folding::FoldOp],
        trigger: &str,
    ) -> Result<Vec<folding::FoldOpResult>, String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        if ops.is_empty() {
            return Ok(Vec::new());
        }
        for op in ops {
            if let FoldOp::Fold { start, end, .. } | FoldOp::Supersede { start, end, .. } = op {
                if *start < self.compacted_count {
                    return Err(format!(
                        "Range starts behind the summary boundary. Start at {} or later.",
                        folding::message_ref(self.compacted_count)
                    ));
                }
                self.ensure_not_reserved(*start, *end)?;
            }
        }
        let policy = self.fold_policy();
        let pre_tokens = self.token_estimate_with(&self.folding.history);
        let results = folding::apply_fold_op(
            &mut self.folding.folds,
            &self.folding.history,
            ops,
            &policy,
        )?;
        let messages_compacted = self.fold_messages_replaced(&results);
        self.fold_changed(trigger, pre_tokens, messages_compacted);
        Ok(results)
    }

    /// Replace a contiguous run of active folds with one summary. The merged
    /// summary has to cut at least 30% of what the range shows today, so a
    /// consolidation never leaves the context the same size.
    pub fn supersede_folds(
        &mut self,
        start: &str,
        end: &str,
        kind: FoldKind,
        summary: String,
    ) -> Result<u64, String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        let start_ref = start;
        let end_ref = end;
        let start = folding::parse_ref(start)?;
        let end = folding::parse_ref(end)?;
        if start < self.compacted_count {
            return Err(format!(
                "Range starts behind the summary boundary. Start at {} or later.",
                folding::message_ref(self.compacted_count)
            ));
        }
        self.ensure_not_reserved(start, end)?;
        let (expanded_start, expanded_end) =
            folding::safe_range(&self.folding.history, start, end)?;
        if self.sweep_blocked(expanded_start, expanded_end) {
            return Err(format!(
                "Range {start_ref}–{end_ref} overlaps a pinned range or an unfolded range; release the pin or drop the hold before consolidating."
            ));
        }
        if !self.folding.folds.iter().any(|f| {
            f.active && expanded_start <= f.start && f.end <= expanded_end
        }) {
            return Err(format!(
                "No active fold inside {start_ref}–{end_ref}. Use fold to summarise raw messages."
            ));
        }
        let summary = self.fold_summary_for(start, end, kind, summary)?;
        let visible = self.visible_chars_in(expanded_start, expanded_end);
        let new_chars = summary.len() + FOLD_WRAPPER_CHARS;
        let cut_percent = visible
            .saturating_sub(new_chars)
            .saturating_mul(100)
            / visible.max(1);
        if cut_percent < MIN_SUPERSEDE_CUT_PERCENT {
            return Err(format!(
                "Consolidated summary would cut only {cut_percent}% of {visible} visible chars (new summary {new_chars} chars). A supersede must cut at least {MIN_SUPERSEDE_CUT_PERCENT}%. Try kind=extractive or narrow the range."
            ));
        }
        let ops = [FoldOp::Supersede {
            start,
            end,
            kind,
            summary,
            auto: false,
        }];
        let policy = self.fold_policy();
        let pre_tokens = self.token_estimate_with(&self.folding.history);
        let results = folding::apply_fold_op(
            &mut self.folding.folds,
            &self.folding.history,
            &ops,
            &policy,
        )?;
        let id = match results.first() {
            Some(FoldOpResult::Folded { id, .. }) => *id,
            _ => return Err("Supersede produced no result".into()),
        };
        let messages_compacted = self.fold_messages_replaced(&results);
        self.fold_changed("model_driven", pre_tokens, messages_compacted);
        Ok(id)
    }

    /// Characters the range currently shows: original text minus what folds
    /// inside it already hide.
    pub(super) fn visible_chars_in(&self, start: usize, end: usize) -> usize {
        let history = &self.folding.history;
        let Some(range) = history.get(start..=end) else {
            return 0;
        };
        let original: usize = range.iter().map(message_char_count).sum();
        let saved: usize = self
            .folding
            .folds
            .iter()
            .filter(|f| f.active && start <= f.start && f.end <= end)
            .map(|f| {
                history[f.start..=f.end]
                    .iter()
                    .map(message_char_count)
                    .sum::<usize>()
                    .saturating_sub(f.summary.len() + FOLD_WRAPPER_CHARS)
            })
            .sum();
        original.saturating_sub(saved)
    }

    /// A model fold uses the summary the caller wrote; an extractive fold builds
    /// one from the validated range so no provider call is required.
    fn fold_summary_for(
        &self,
        start: usize,
        end: usize,
        kind: FoldKind,
        summary: String,
    ) -> Result<String, String> {
        match kind {
            FoldKind::Model => Ok(summary),
            FoldKind::Extractive => {
                let (start, end) = folding::safe_range(&self.folding.history, start, end)?;
                let range = self
                    .folding
                    .history
                    .get(start..=end)
                    .ok_or("Invalid message range")?;
                Ok(jcode_compaction_core::fold_summary::extractive_fold_at(
                    range, start,
                ))
            }
        }
    }

    fn ensure_not_reserved(&self, start: usize, end: usize) -> Result<(), String> {
        if let Some((reserved_start, reserved_end)) = self
            .folding
            .reserved
            .iter()
            .find(|r| ranges_overlap((start, end), **r))
            .copied()
        {
            return Err(format!(
                "Range overlaps {}–{}, which is being folded right now. Retry when it finishes.",
                folding::message_ref(reserved_start),
                folding::message_ref(reserved_end)
            ));
        }
        Ok(())
    }

    /// Foldable candidates for the current foldable window, oldest first.
    pub fn current_candidates(&self, max: usize) -> Vec<folding::FoldCandidate> {
        let mut candidates = self.foldable_view(self.foldable_end()).candidates;
        candidates.truncate(max);
        candidates
    }

    /// First ref a fold may start at: the legacy compaction boundary.
    pub fn first_foldable_ref(&self) -> String {
        folding::message_ref(self.foldable_floor())
    }

    /// Read-only access to the manager's transcript history snapshot.
    pub fn history(&self) -> &[Message] {
        &self.folding.history
    }

    /// Read-only access to all stored folds, active and inactive.
    pub fn folds(&self) -> &[ContextFold] {
        &self.folding.folds
    }

    /// Pinned ranges (inclusive, zero-based transcript ordinals).
    pub fn pins(&self) -> &[(usize, usize)] {
        &self.folding.pins
    }

    /// Foldable window bounds: `(keep_recent_messages, first_foldable_index, message_count)`.
    pub fn fold_boundary(&self) -> (usize, usize, usize) {
        (
            self.folding.budget.candidate_recent,
            self.foldable_floor(),
            self.folding.history.len(),
        )
    }

    /// Messages a single fold has to leave verbatim (plan 5.5, `fold_keep_recent`).
    pub fn fold_keep_recent(&self) -> usize {
        self.folding.budget.keep_recent
    }

    /// Replace `fold_keep_recent`. Config wiring happens outside this module.
    pub fn set_fold_keep_recent(&mut self, keep_recent: usize) {
        self.folding.budget.keep_recent = keep_recent;
        self.invalidate_fold_view();
    }

    /// Recent messages the harness never offers as foldable candidates
    /// (plan 5.5, `fold_keep_candidate_recent`).
    pub fn fold_keep_candidate_recent(&self) -> usize {
        self.folding.budget.candidate_recent
    }

    pub fn set_fold_keep_candidate_recent(&mut self, candidate_recent: usize) {
        self.folding.budget.candidate_recent = candidate_recent;
        self.invalidate_fold_view();
    }

    /// Tail tokens that stay verbatim even when they span few messages
    /// (plan 5.5, `fold_keep_tail_tokens`).
    pub fn fold_keep_tail_tokens(&self) -> usize {
        self.folding.budget.tail_tokens
    }

    pub fn set_fold_keep_tail_tokens(&mut self, tail_tokens: usize) {
        self.folding.budget.tail_tokens = tail_tokens;
        self.invalidate_fold_view();
    }

    /// Remember the parent request's tools and system prompt bytes so an
    /// auto-fold summary call can reuse its prefix and provider cache (5.3).
    pub fn set_fold_request_context(
        &mut self,
        tools: Vec<crate::message::ToolDefinition>,
        system_static: String,
        system_dynamic: String,
    ) {
        self.folding.request_context = Some(FoldRequestContext {
            tools,
            system_static,
            system_dynamic,
        });
    }

    pub fn clear_fold_request_context(&mut self) {
        self.folding.request_context = None;
    }

    /// A caller committed the rendered nudge to the transcript. `nudge_pending`
    /// counts deliveries, not renders (plan 5.4).
    pub fn fold_nudge_delivered(&mut self) {
        self.folding.nudge_pending = true;
    }

    fn fold_policy(&self) -> folding::FoldPolicy {
        folding::FoldPolicy {
            min_start: self.compacted_count,
            keep_recent: self.folding.budget.keep_recent,
            revision: self.context_revision,
        }
    }

    /// Budget changes move the foldable window, so cached candidates and the
    /// pending offer no longer describe it.
    fn invalidate_fold_view(&mut self) {
        if let Ok(mut cache) = self.folding.candidates.lock() {
            cache.key = None;
            cache.view = None;
        }
        self.folding.nudge_offer = None;
    }

    /// Context snapshot computed over the manager's current history snapshot.
    pub fn context_snapshot(&self) -> ContextSnapshot {
        self.context_snapshot_with(&self.folding.history)
    }

    /// Preview a fold range after tool-pair expansion: `(message_count, visible_chars)`.
    pub fn fold_preview(&self, start: &str, end: &str) -> Result<(usize, usize), String> {
        let start = folding::parse_ref(start)?;
        let end = folding::parse_ref(end)?;
        let (start, end) = folding::safe_range(&self.folding.history, start, end)?;
        Ok((end - start + 1, self.visible_chars_in(start, end)))
    }

    /// Messages a stored fold replaces, after the core widened the range.
    pub fn fold_message_count(&self, fold_id: u64) -> Option<usize> {
        self.folding
            .folds
            .iter()
            .find(|f| f.id == fold_id)
            .map(|f| f.end - f.start + 1)
    }

    pub fn decompress_context(&mut self, fold_id: u64) -> Result<(), String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        let Some(fold) = self.folding.folds.iter().find(|f| f.id == fold_id).cloned() else {
            return Err(format!("No fold with id {fold_id}"));
        };
        if fold.start < self.compacted_count {
            return Err(format!(
                "Fold {fold_id} ({}–{}) is before the legacy compaction boundary. Unfold ranges starting at {} or later.",
                folding::message_ref(fold.start),
                folding::message_ref(fold.end),
                folding::message_ref(self.compacted_count)
            ));
        }
        if !fold.active {
            return Err("Active fold not found".into());
        }
        let ops = [FoldOp::Decompress { fold_id }];
        let policy = self.fold_policy();
        let pre_tokens = self.token_estimate_with(&self.folding.history);
        folding::apply_fold_op(
            &mut self.folding.folds,
            &self.folding.history,
            &ops,
            &policy,
        )?;
        if self.token_estimate_with(&self.folding.history) as f32
            >= self.token_budget as f32 * CRITICAL_THRESHOLD
        {
            if let Some(active) = self.folding.folds.iter_mut().find(|f| f.id == fold_id) {
                active.active = true;
            }
            return Err("Restoring this fold would exceed the context budget. Fold other history first or use recall to retrieve a smaller excerpt.".into());
        }
        self.folding.decompressed.push(DecompressedRange {
            start: fold.start,
            end: fold.end,
            revision: self.context_revision,
            recorded_len: self.folding.history.len(),
        });
        self.fold_changed("decompress", pre_tokens, None);
        Ok(())
    }

    /// Pin a range so auto-fold never touches it. Manual folds still may.
    pub fn pin_range(&mut self, start: usize, end: usize) -> Result<(), String> {
        if start > end || end >= self.folding.history.len() {
            return Err("Invalid message range".into());
        }
        if !self.folding.pins.contains(&(start, end)) {
            self.folding.pins.push((start, end));
        }
        Ok(())
    }

    /// Drop a pin so auto-fold may fold the range again.
    pub fn unpin_range(&mut self, start: usize, end: usize) -> bool {
        let before = self.folding.pins.len();
        self.folding
            .pins
            .retain(|p| !ranges_overlap(*p, (start, end)));
        self.folding.pins.len() != before
    }

    /// Pin a ref range (`m00001`–`m00004`).
    pub fn pin_refs(&mut self, start: &str, end: &str) -> Result<(), String> {
        let start = folding::parse_ref(start)?;
        let end = folding::parse_ref(end)?;
        self.pin_range(start, end)
    }

    /// Drop a pin named by refs (`m00001`–`m00004`).
    pub fn unpin_refs(&mut self, start: &str, end: &str) -> Result<bool, String> {
        let start = folding::parse_ref(start)?;
        let end = folding::parse_ref(end)?;
        Ok(self.unpin_range(start, end))
    }

    /// Release a range a fold attempt reserved before calling a summarizer.
    pub fn release_reserved_fold_range(&mut self, start: usize, end: usize) {
        self.folding
            .reserved
            .retain(|r| !ranges_overlap(*r, (start, end)));
    }

    /// Record a provider-reported prompt size, calibrating the character
    /// estimate against the manager's own transcript snapshot. Used when the
    /// caller has no message slice (stream usage arrives between turns).
    pub fn observe_input_tokens_from_snapshot(&mut self, tokens: u64) {
        if tokens > 0 && !self.folding.history.is_empty() {
            let raw = self.raw_token_estimate_with(&self.folding.history);
            self.estimate_calibration = next_calibration(self.estimate_calibration, tokens, raw);
        }
        self.observed_input_tokens = Some(tokens);
        self.observed_revision = self.context_revision;
    }

    /// Messages replaced by the folds a batch of operations created.
    fn fold_messages_replaced(&self, results: &[folding::FoldOpResult]) -> Option<usize> {
        let mut total = 0usize;
        let mut any = false;
        for result in results {
            let folding::FoldOpResult::Folded { id, .. } = result else {
                continue;
            };
            if let Some(fold) = self.folding.folds.iter().find(|f| f.id == *id) {
                total += fold.end.saturating_sub(fold.start) + 1;
                any = true;
            }
        }
        any.then_some(total)
    }

    fn fold_changed(&mut self, trigger: &str, pre_tokens: usize, messages_compacted: Option<usize>) {
        self.observed_input_tokens = None;
        self.bump_context_revision();
        // An extractive sweep fold is not the model answering the fold offer:
        // it folds ranges that are safe to distill mechanically and leaves the
        // offered prose ranges standing, so the offer state survives it.
        if trigger != "decompress" && trigger != "sweep_fold" {
            self.folding.fold_baseline = self.folding.history.len();
            self.folding.nudge_baseline = self.folding.history.len();
            self.folding.nudge_pending = false;
            self.folding.offered_ends.clear();
            self.folding.nudge_offer = None;
        }
        let post_tokens = self.token_estimate_with(&self.folding.history);
        let active_messages = self.folding.history.len().saturating_sub(self.compacted_count);
        self.last_compaction = Some(CompactionEvent {
            trigger: trigger.into(),
            pre_tokens: Some(pre_tokens as u64),
            post_tokens: Some(post_tokens as u64),
            tokens_saved: Some(pre_tokens.saturating_sub(post_tokens) as u64),
            duration_ms: Some(0),
            messages_dropped: None,
            messages_compacted,
            summary_chars: Some(
                self.folding
                    .folds
                    .iter()
                    .filter(|f| f.active)
                    .map(|f| f.summary.len())
                    .sum(),
            ),
            active_messages: Some(active_messages),
        });
    }

    fn foldable_end(&self) -> usize {
        let len = self.folding.history.len();
        let keep = self
            .folding
            .budget
            .candidate_recent
            .max(self.folding.budget.keep_recent);
        len.saturating_sub(keep)
            .min(self.tail_keep_start(len))
    }

    /// First index of the tail that always stays verbatim: the newest messages
    /// down to `fold_keep_tail_tokens` (plan 5.5). A short tail of huge tool
    /// outputs is protected even when it fits `fold_keep_candidate_recent`.
    fn tail_keep_start(&self, len: usize) -> usize {
        let tail_tokens = self.folding.budget.tail_tokens;
        if tail_tokens == 0 {
            return len;
        }
        let prefix = &self.folding.prefix_chars;
        if prefix.len() != len + 1 {
            return len;
        }
        let total = prefix[len];
        let keep_chars = tail_tokens.saturating_mul(CHARS_PER_TOKEN);
        if total <= keep_chars {
            return 0;
        }
        let cut = total - keep_chars;
        prefix[..len].partition_point(|&chars| chars < cut)
    }

    fn foldable_floor(&self) -> usize {
        self.compacted_count
    }

    /// Foldable tokens added since the last nudge or fold.
    fn foldable_growth_tokens(&self) -> usize {
        let from = self
            .foldable_floor()
            .max(self.folding.nudge_baseline)
            .max(self.folding.fold_baseline);
        folding::unfolded_chars(
            &self.folding.history,
            &self.folding.folds,
            from,
            self.foldable_end(),
        ) / CHARS_PER_TOKEN
    }

    /// Fingerprint of the fold layout, so cached candidates cannot outlive a
    /// fold change that did not bump the context revision.
    fn fold_fingerprint(&self) -> u64 {
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        for fold in &self.folding.folds {
            fold.id.hash(&mut hasher);
            fold.start.hash(&mut hasher);
            fold.end.hash(&mut hasher);
            fold.active.hash(&mut hasher);
        }
        hasher.finish()
    }

    /// Candidates and foldable tokens for the foldable window, computed once
    /// per `(revision, transcript snapshot, fold layout)` so status, nudge and
    /// auto-fold planning stay cheap on long transcripts.
    fn foldable_view(&self, end: usize) -> FoldableView {
        let end = end.min(self.foldable_end());
        let key = CandidateKey {
            revision: self.context_revision,
            epoch: self.folding.history_epoch,
            history_len: self.folding.history.len(),
            folds: self.fold_fingerprint(),
            floor: self.foldable_floor(),
            end,
        };
        if let Ok(cache) = self.folding.candidates.lock() {
            if cache.key.as_ref() == Some(&key) {
                if let Some(view) = &cache.view {
                    return view.clone();
                }
            }
        }
        let view = FoldableView {
            candidates: folding::foldable_candidates(
                &self.folding.history,
                &self.folding.folds,
                key.floor,
                key.end,
                folding::MIN_CANDIDATE_TOKENS,
            ),
            foldable_tokens: folding::unfolded_chars(
                &self.folding.history,
                &self.folding.folds,
                key.floor,
                key.end,
            ) / CHARS_PER_TOKEN,
        };
        if let Ok(mut cache) = self.folding.candidates.lock() {
            *cache = CandidateCache {
                key: Some(key),
                view: Some(view.clone()),
            };
        }
        view
    }

    /// True when a range is held out of auto-fold by an unfold, a pin or an
    /// in-flight reservation.
    fn auto_fold_blocked(&self, start: usize, end: usize) -> bool {
        let range = (start, end);
        self.folding
            .decompressed
            .iter()
            .any(|d| ranges_overlap(range, (d.start, d.end)))
            || self
                .folding
                .pins
                .iter()
                .any(|p| ranges_overlap(range, *p))
            || self
                .folding
                .reserved
                .iter()
                .any(|r| ranges_overlap(range, *r))
    }

    pub fn context_fold_status(&self) -> serde_json::Value {
        let history = &self.folding.history;
        let view = self.foldable_view(self.foldable_end());
        let foldable = view.foldable_tokens;
        let since_fold = folding::unfolded_chars(
            history,
            &self.folding.folds,
            self.foldable_floor().max(self.folding.fold_baseline),
            history.len(),
        ) / CHARS_PER_TOKEN;
        serde_json::json!({"mode":self.mode.as_str(), "message_count":history.len(),
            "first_ref":folding::message_ref(self.compacted_count),
            "context_budget":self.token_budget, "estimated_tokens":self.token_estimate_with(history),
            "foldable_tokens":foldable, "tokens_since_last_fold":since_fold,
            "candidates":view.candidates.iter().map(|c| serde_json::json!({"start":folding::message_ref(c.start),"end":folding::message_ref(c.end),
                "messages":c.msgs(),"tokens":c.tokens,"tool_percent":c.tool_percent()})).collect::<Vec<_>>(),
            "folds":self.folding.folds.iter().map(|f| serde_json::json!({"id":f.id,"start":folding::message_ref(f.start),"end":folding::message_ref(f.end),"active":f.active,"auto":f.auto,"kind":f.kind.as_str(),"superseded_by":f.superseded_by,"parent":f.parent,"children":f.children,"rendered":f.is_leaf_active(&self.folding.folds)})).collect::<Vec<_>>(),
            "pinned":self.folding.pins.iter().map(|(s,e)| serde_json::json!({"start":folding::message_ref(*s),"end":folding::message_ref(*e)})).collect::<Vec<_>>()})
    }

    /// A persisted reminder keeps the prefix append-only between fold mutations.
    ///
    /// Fires when enough foldable output piled up since the last nudge or fold
    /// (window-independent), or, as a backstop, when the window is filling.
    pub fn context_fold_nudge(&mut self) -> Option<String> {
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return None;
        }
        let count = self.total_turns;
        if self.folding.last_nudge > count {
            self.folding.last_nudge = 0;
        }
        let since = count - self.folding.last_nudge;
        let usage = self.context_usage_with(&self.folding.history);
        let growth = self.foldable_growth_tokens();
        let cfg = &self.compaction_config;
        let min_usage =
            NUDGE_MIN_USAGE.min(NUDGE_MIN_CONTEXT_TOKENS as f32 / self.token_budget.max(1) as f32);
        let estimated_tokens = self.token_estimate_with(&self.folding.history);
        let growth_fire =
            growth >= cfg.nudge_growth_tokens && usage >= min_usage && since >= NUDGE_MIN_TURNS;
        // 130K tokens (or the fraction on small windows) always fires, so the
        // session does not drift past 150K while waiting for enough growth.
        let pressure_fire = (usage >= cfg.nudge_pressure || estimated_tokens >= PRESSURE_TOKENS)
            && since >= PRESSURE_MIN_TURNS;
        if !growth_fire && !pressure_fire {
            return None;
        }
        let candidates = self.foldable_view(self.foldable_end()).candidates;
        if candidates.is_empty() && !pressure_fire {
            return None;
        }
        // One offer at a time (plan 5.4): the model already has exactly these
        // ranges and sizes pending, so another nudge would just repeat it.
        let offer = candidates_fingerprint(&candidates);
        if self.folding.nudge_offer == Some(offer) {
            return None;
        }
        let text = folding::render_nudge(&candidates, growth);
        self.folding.last_nudge = count;
        self.folding.nudge_baseline = self.foldable_end();
        self.folding.nudge_offer = Some(offer);
        // Escalation is an internal counter, never prose: its length is how many
        // offers the model ignored, which bounds auto-fold.
        self.folding.offered_ends.push(self.foldable_end());
        Some(text)
    }

    /// Ranges to fold without the model. Two triggers:
    /// - pressure: nudged, did not fold, window nearly full. Oldest first, only
    ///   as much as needed.
    /// - escalation: `ESCALATE_AUTO_FOLD_AFTER` nudges ignored. Folds, in one
    ///   batch, only what at least two nudges already offered, so recent work
    ///   stays verbatim and the prompt cache is invalidated once.
    pub fn auto_fold_plan(&mut self) -> Option<Vec<AutoFoldRange>> {
        if self.mode != crate::config::CompactionMode::ModelDriven
            || !self.compaction_config.auto_fold
        {
            return None;
        }
        // An offer is outstanding once it was rendered (or delivered): the model
        // has the ranges and has not folded since.
        if !self.folding.nudge_pending && self.folding.nudge_offer.is_none() {
            return None;
        }
        let usage = self.context_usage_with(&self.folding.history);
        let offered = &self.folding.offered_ends;
        let escalated = offered.len() >= ESCALATE_AUTO_FOLD_AFTER;
        let estimated_tokens = self.token_estimate_with(&self.folding.history);
        let pressure = usage >= self.compaction_config.auto_fold_pressure
            || estimated_tokens >= AUTO_FOLD_TOKENS;
        if !pressure && !escalated {
            return None;
        }
        let count = self.total_turns;
        if self
            .folding
            .last_auto_attempt
            .is_some_and(|at| at <= count && count - at < AUTO_FOLD_RETRY_TURNS)
        {
            return None;
        }
        // When escalated, only ranges offered by at least two nudges may be
        // folded, even under pressure: recent work stays verbatim. Pressure
        // alone may fold up to the foldable end.
        let end = if escalated {
            offered[offered.len() - 2].min(self.foldable_end())
        } else {
            self.foldable_end()
        };
        let candidates: Vec<_> = self
            .foldable_view(end)
            .candidates
            .into_iter()
            .filter(|c| !self.auto_fold_blocked(c.start, c.end))
            .collect();
        if candidates.is_empty() {
            return None;
        }
        self.folding.last_auto_attempt = Some(count);
        let excess = if pressure {
            let target = AUTO_FOLD_TARGET_TOKENS
                .min((AUTO_FOLD_TARGET_USAGE * self.token_budget as f32) as usize);
            estimated_tokens.saturating_sub(target)
        } else {
            usize::MAX
        };
        let max_chars = self.provider_prompt_limit_chars();
        let (mut plan, mut freed) = (Vec::new(), 0usize);
        for c in candidates {
            if plan.len() >= AUTO_FOLD_MAX_RANGES || freed >= excess && !plan.is_empty() {
                break;
            }
            let prompt = jcode_compaction_core::fold_summary::build_fold_summary_prompt_at(
                &self.folding.history[c.start..=c.end],
                None,
                c.start,
                max_chars,
            );
            freed += c.tokens * 9 / 10;
            plan.push(AutoFoldRange {
                start: c.start,
                end: c.end,
                prompt,
            });
        }
        // Reserve before the summarizer runs: two concurrent auto-folds must not
        // summarize the same range. `apply_auto_fold` releases on commit and
        // `release_reserved_fold_range` on failure.
        for range in &plan {
            self.folding.reserved.push((range.start, range.end));
        }
        Some(plan)
    }

    /// A smaller prompt for the same start of a range the provider rejected for
    /// being too long. Returns `None` when the range cannot shrink further.
    pub fn shrink_auto_fold_range(&self, range: &AutoFoldRange) -> Option<AutoFoldRange> {
        let len = range.end.saturating_sub(range.start) + 1;
        if len < 4 || range.end >= self.folding.history.len() {
            return None;
        }
        let end = range.start + (len / 2);
        let prompt = jcode_compaction_core::fold_summary::build_fold_summary_prompt_at(
            &self.folding.history[range.start..=end],
            None,
            range.start,
            self.provider_prompt_limit_chars(),
        );
        Some(AutoFoldRange {
            start: range.start,
            end,
            prompt,
        })
    }

    fn provider_prompt_limit_chars(&self) -> usize {
        self.token_budget.saturating_sub(4000).max(8000) * CHARS_PER_TOKEN
    }

    /// Extractive summary for a planned auto-fold range, used when no
    /// summarizer model exists (plan 4.3). Needs no provider call.
    fn extractive_fold_for_range(&self, start: usize, end: usize) -> Result<String, String> {
        let (start, end) = folding::safe_range(&self.folding.history, start, end)?;
        let range = self
            .folding
            .history
            .get(start..=end)
            .ok_or("Invalid message range")?;
        Ok(jcode_compaction_core::fold_summary::extractive_fold_at(
            range, start,
        ))
    }

    /// Parent request prefix through `range_end` plus the parent tools and
    /// system prompt bytes, for a summarizer call that reuses the parent prefix
    /// and its provider cache (plan 5.3). `None` when no parent context is set
    /// or the provider has no prefix cache, and the caller then falls back to
    /// the standalone range prompt.
    fn summarizer_prefix(
        &mut self,
        range_end: usize,
        provider: &dyn Provider,
    ) -> Option<PrefixFoldRequest> {
        let context = self.folding.request_context.clone()?;
        if !provider_reuses_prefix_cache(provider.name()) {
            return None;
        }
        let model_driven = self.mode == crate::config::CompactionMode::ModelDriven;
        let mut messages = Vec::new();
        if let Some(summary) = &self.active_summary {
            let block = summary
                .openai_encrypted_content
                .as_ref()
                .map(|text| ContentBlock::OpenAICompaction {
                    encrypted_content: text.to_string(),
                })
                .unwrap_or_else(|| ContentBlock::Text {
                    text: compacted_summary_text_block(&summary.text),
                    cache_control: None,
                });
            messages.push(Message {
                role: Role::User,
                content: vec![block].into(),
                timestamp: None,
                tool_duration_ms: None,
            });
        }
        if model_driven || !self.folding.folds.is_empty() {
            let rendered = self.folding.renderer.render_indexed(
                &self.folding.history,
                &self.folding.folds,
                self.compacted_count,
                model_driven,
            );
            for (message, covered) in rendered {
                messages.push(message);
                if covered >= range_end {
                    break;
                }
            }
        }
        Some(PrefixFoldRequest {
            tools: context.tools,
            system_static: context.system_static,
            system_dynamic: context.system_dynamic,
            messages,
        })
    }

    /// Apply a summary written by the harness. Same invariants as `compress_context`.
    pub fn apply_auto_fold(
        &mut self,
        start: usize,
        end: usize,
        summary: String,
        usage: Option<StoredCompactionUsage>,
    ) -> Result<u64, String> {
        self.apply_auto_fold_kind(start, end, FoldKind::Model, summary, usage)
    }

    /// Auto-fold with an explicit kind: a model summary, or the extractive
    /// fallback used when no summarizer model is available (plan 4.3).
    pub fn apply_auto_fold_kind(
        &mut self,
        start: usize,
        end: usize,
        kind: FoldKind,
        summary: String,
        usage: Option<StoredCompactionUsage>,
    ) -> Result<u64, String> {
        self.release_reserved_fold_range(start, end);
        if self.mode != crate::config::CompactionMode::ModelDriven {
            return Err("Enable model_driven compaction first".into());
        }
        if start < self.compacted_count {
            return Err("Range is behind the summary boundary".into());
        }
        let ops = [FoldOp::Fold {
            start,
            end,
            kind,
            summary,
            auto: true,
        }];
        let policy = self.fold_policy();
        let pre_tokens = self.token_estimate_with(&self.folding.history);
        let results = folding::apply_fold_op(
            &mut self.folding.folds,
            &self.folding.history,
            &ops,
            &policy,
        )?;
        let id = match results.first() {
            Some(FoldOpResult::Folded { id, .. }) => *id,
            _ => return Err("Fold produced no result".into()),
        };
        // A model wrote this summary, so it was billed: record it with every
        // other compaction call the session reports.
        if let Some(usage) = usage {
            self.pending_usage.push(usage);
        }
        let messages_compacted = self.fold_messages_replaced(&results);
        self.fold_changed("auto_fold", pre_tokens, messages_compacted);
        Ok(id)
    }

    pub fn persisted_state_matches(
        &self,
        state: Option<&crate::session::StoredCompactionState>,
    ) -> bool {
        match state {
            None => {
                self.active_summary.is_none()
                    && self.folding.folds.is_empty()
                    && self.folding.pins.is_empty()
            }
            Some(state) => {
                // Native compaction checkpoints are represented as an inactive
                // `is_compaction_summary` fold record derived from
                // `openai_encrypted_content` on load; it is regenerated on the
                // next load and must not make the state look dirty.
                let live: Vec<_> = self
                    .folding
                    .folds
                    .iter()
                    .filter(|fold| !fold.is_compaction_summary)
                    .collect();
                let stored: Vec<_> = state
                    .folds
                    .iter()
                    .filter(|fold| !fold.is_compaction_summary)
                    .collect();
                self.compacted_count == state.compacted_count
                    && live == stored
                    && self.folding.pins == state.pins
                    && match &self.active_summary {
                        Some(summary) => {
                            summary.text == state.summary_text
                                && summary.openai_encrypted_content
                                    == state.openai_encrypted_content
                                && summary.covers_up_to_turn == state.covers_up_to_turn
                                && summary.original_turn_count == state.original_turn_count
                        }
                        None => {
                            state.summary_text.is_empty()
                                && state.openai_encrypted_content.is_none()
                                && state.compacted_count == 0
                        }
                    }
            }
        }
    }

    pub fn persisted_state(&self) -> Option<crate::session::StoredCompactionState> {
        if self.active_summary.is_none()
            && self.folding.folds.is_empty()
            && self.folding.pins.is_empty()
        {
            return None;
        }
        let summary = self.active_summary.as_ref();
        Some(crate::session::StoredCompactionState {
            summary_text: summary.map_or_else(String::new, |s| s.text.clone()),
            openai_encrypted_content: summary.and_then(|s| s.openai_encrypted_content.clone()),
            covers_up_to_turn: summary.map(|s| s.covers_up_to_turn).unwrap_or(0),
            original_turn_count: summary.map(|s| s.original_turn_count).unwrap_or(0),
            compacted_count: self.compacted_count,
            // The derived native-checkpoint record is rebuilt from
            // `openai_encrypted_content` on load, so it is not persisted.
            folds: self
                .folding
                .folds
                .iter()
                .filter(|fold| !fold.is_compaction_summary)
                .cloned()
                .collect(),
            pins: self.folding.pins.clone(),
        })
    }

    pub fn messages_for_api_with(&mut self, all_messages: &[Message]) -> Vec<Message> {
        self.clamp_compacted_count_to_messages(all_messages, "messages_for_api");
        self.discard_oversized_openai_native_compaction();
        self.prepare_context_folds(all_messages);
        let mut result = Vec::new();
        if let Some(summary) = &self.active_summary {
            let block = summary
                .openai_encrypted_content
                .as_ref()
                .map(|text| ContentBlock::OpenAICompaction {
                    encrypted_content: text.to_string(),
                })
                .unwrap_or_else(|| ContentBlock::Text {
                    text: compacted_summary_text_block(&summary.text),
                    cache_control: None,
                });
            result.push(Message {
                role: Role::User,
                content: vec![block].into(),
                timestamp: None,
                tool_duration_ms: None,
            });
        }
        if self.mode == crate::config::CompactionMode::ModelDriven || !self.folding.folds.is_empty()
        {
            result.extend(self.folding.renderer.render(
                all_messages,
                &self.folding.folds,
                self.compacted_count,
                self.mode == crate::config::CompactionMode::ModelDriven,
            ));
        } else {
            result.extend(self.active_messages(all_messages).iter().cloned());
        }
        result
    }
}

/// Fold the ranges `plan` names, summarised by `provider`. Fail-open: any error
/// leaves the transcript untouched and is only logged. Returns the fold count.
pub async fn run_auto_fold(
    manager: &std::sync::Arc<tokio::sync::RwLock<CompactionManager>>,
    provider: Arc<dyn Provider>,
) -> usize {
    let (plan, summarizer_model) = match manager.try_write() {
        Ok(mut manager) => (
            manager.auto_fold_plan(),
            manager.aux_summarizer_model().map(str::to_string),
        ),
        Err(_) => return 0,
    };
    let Some(plan) = plan else { return 0 };
    let model_name = summarizer_model
        .clone()
        .unwrap_or_else(|| provider.model());
    // No aux model and no provider-named model at all: nothing can summarise,
    // so fold extractively and still shrink the window (plan 4.3).
    let extractive = model_name.trim().is_empty();
    let mut folded = 0;
    for mut range in plan {
        let mut kind = FoldKind::Model;
        let (summary, usage) = if extractive {
            kind = FoldKind::Extractive;
            let summary = manager
                .try_write()
                .ok()
                .and_then(|manager| manager.extractive_fold_for_range(range.start, range.end).ok());
            match summary {
                Some(summary) => (summary, None),
                None => {
                    release_reservation(manager, &range).await;
                    continue;
                }
            }
        } else {
            let mut prefix = prefix_for_range(manager, &range, &*provider).await;
            let mut outcome = complete_fold_summary(&provider, prefix.as_ref(), &range).await;
            // A window too large for the summarizer model shrinks once instead
            // of failing the whole batch: the older half of the range is folded
            // and the rest is retried on the next turn.
            if let Err(error) = &outcome {
                if is_over_long_input(error) {
                    crate::logging::warn(&format!(
                        "[auto-fold] summary too long for {model_name}: {error}. Retrying with a smaller window."
                    ));
                    if let Some(smaller) = manager
                        .try_write()
                        .ok()
                        .and_then(|manager| manager.shrink_auto_fold_range(&range))
                    {
                        range = smaller;
                        prefix = prefix_for_range(manager, &range, &*provider).await;
                        outcome = complete_fold_summary(&provider, prefix.as_ref(), &range).await;
                    }
                }
            }
            match outcome {
                Ok((text, usage)) => {
                    let text = match super::summary_generation::validate_compaction_summary(text) {
                        Ok(text) => text,
                        Err(error) => {
                            crate::logging::warn(&format!(
                                "[auto-fold] summary rejected by {model_name}: {error}"
                            ));
                            release_reservation(manager, &range).await;
                            continue;
                        }
                    };
                    // Same floor the fold tool and `/compact` apply: a summary
                    // that names nothing concrete ("Fixed the test.") hides the
                    // range and keeps none of it.
                    let problem = {
                        let guard = manager.write().await;
                        let visible = guard.visible_chars_in(range.start, range.end);
                        jcode_compaction_core::fold_summary::validate_summary(&text, visible).err()
                    };
                    if let Some(error) = problem {
                        crate::logging::warn(&format!(
                            "[auto-fold] summary rejected by {model_name}: {error}"
                        ));
                        release_reservation(manager, &range).await;
                        continue;
                    }
                    (
                        text,
                        fold_summary_usage(&*provider, &usage, summarizer_model.as_deref()),
                    )
                }
                Err(error) => {
                    crate::logging::warn(&format!(
                        "[auto-fold] summary failed on {model_name}: {error}"
                    ));
                    release_reservation(manager, &range).await;
                    continue;
                }
            }
        };
        let mut manager = manager.write().await;
        match manager.apply_auto_fold_kind(range.start, range.end, kind, summary, usage) {
            Ok(_) => folded += 1,
            Err(error) => crate::logging::warn(&format!("[auto-fold] fold rejected: {error}")),
        }
    }
    folded
}

/// A summarizer call that reuses the parent request's tools, system prompt
/// bytes and rendered prefix (plan 5.3).
struct PrefixFoldRequest {
    tools: Vec<crate::message::ToolDefinition>,
    system_static: String,
    system_dynamic: String,
    /// Parent messages through the end of the range, without the instruction.
    messages: Vec<Message>,
}

/// Parent prefix for one planned range, when the manager has a parent request
/// context and the provider caches prefixes.
async fn prefix_for_range(
    manager: &std::sync::Arc<tokio::sync::RwLock<CompactionManager>>,
    range: &AutoFoldRange,
    provider: &dyn Provider,
) -> Option<PrefixFoldRequest> {
    manager
        .try_write()
        .ok()
        .and_then(|mut manager| manager.summarizer_prefix(range.end, provider))
}

/// Providers whose transport caches a shared prompt prefix. Unknown providers
/// and test doubles get the standalone range prompt instead.
fn provider_reuses_prefix_cache(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    [
        "anthropic",
        "claude",
        "openai",
        "bedrock",
        "openrouter",
        "vertex",
        "google",
        "gemini",
        "copilot",
    ]
    .iter()
    .any(|needle| name.contains(needle))
}

/// Fingerprint of the foldable offer: its ranges and their sizes (plan 5.4).
fn candidates_fingerprint(candidates: &[folding::FoldCandidate]) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    for candidate in candidates {
        candidate.start.hash(&mut hasher);
        candidate.end.hash(&mut hasher);
        candidate.tokens.hash(&mut hasher);
    }
    hasher.finish()
}

/// One summarizer call, with its failure flattened to the message the logs and
/// the over-long retry inspect. With a parent prefix it reuses the parent
/// request byte for byte and puts the instruction last; otherwise it falls back
/// to the standalone range prompt (plan 5.3).
async fn complete_fold_summary(
    provider: &Arc<dyn Provider>,
    prefix: Option<&PrefixFoldRequest>,
    range: &AutoFoldRange,
) -> Result<(String, jcode_provider_core::SimpleCompletionUsage), String> {
    match prefix {
        Some(prefix) => complete_prefixed_fold_summary(provider, prefix, range).await,
        None => provider
            .complete_simple_with_usage(&range.prompt, folding::FOLD_SUMMARY_SYSTEM)
            .await
            .map_err(|error| error.to_string()),
    }
}

async fn complete_prefixed_fold_summary(
    provider: &Arc<dyn Provider>,
    prefix: &PrefixFoldRequest,
    range: &AutoFoldRange,
) -> Result<(String, jcode_provider_core::SimpleCompletionUsage), String> {
    let mut messages = prefix.messages.clone();
    messages.push(Message::user(&folding::build_prefix_fold_instruction(
        range.start, range.end,
    )));
    let stream = provider
        .complete_split(
            &messages,
            &prefix.tools,
            &prefix.system_static,
            &prefix.system_dynamic,
            None,
        )
        .await
        .map_err(|error| error.to_string())?;
    collect_summary_stream(stream, provider).await
}

/// Collect a summarizer stream exactly like `collect_simple_completion`, so
/// cache reads and writes from a reused prefix land on the fold's usage row.
async fn collect_summary_stream(
    response: jcode_provider_core::EventStream,
    provider: &Arc<dyn Provider>,
) -> Result<(String, jcode_provider_core::SimpleCompletionUsage), String> {
    use futures::StreamExt;
    use jcode_provider_core::SimpleCompletionUsage;

    let model = provider.model();
    let mut result = String::new();
    let mut usage = SimpleCompletionUsage {
        requested_model: Some(model.clone()),
        ..Default::default()
    };
    tokio::pin!(response);
    while let Some(event) = response.next().await {
        match event {
            Ok(crate::message::StreamEvent::TextDelta(text)) => result.push_str(&text),
            Ok(crate::message::StreamEvent::TextSuffixReplace { old_text, new_text }) => {
                jcode_message_types::replace_text_suffix(&mut result, &old_text, &new_text);
            }
            Ok(crate::message::StreamEvent::TokenUsage {
                input_tokens,
                output_tokens,
                cache_read_input_tokens,
                cache_creation_input_tokens,
            }) => usage.observe(
                input_tokens,
                output_tokens,
                cache_read_input_tokens,
                cache_creation_input_tokens,
            ),
            Ok(crate::message::StreamEvent::ResolvedModel { model }) => {
                if let Some(model) = jcode_provider_core::nonempty_response_model(Some(&model)) {
                    usage.resolved_model = Some(model.to_owned());
                }
            }
            Ok(crate::message::StreamEvent::RetryRollback { .. }) => {
                result.clear();
                usage = SimpleCompletionUsage {
                    requested_model: Some(model.clone()),
                    ..Default::default()
                };
            }
            Ok(crate::message::StreamEvent::MessageEnd { stop_reason })
                if jcode_provider_core::is_guardrail_stop_reason(stop_reason.as_deref()) =>
            {
                return Err(format!(
                    "summarizer stopped by provider guardrail (stop_reason={})",
                    stop_reason.as_deref().unwrap_or("")
                ));
            }
            Ok(crate::message::StreamEvent::Error { message, .. }) => return Err(message),
            Ok(_) => {}
            Err(source) => return Err(source.to_string()),
        }
    }
    Ok((result, usage))
}

/// Provider errors that a smaller prompt can fix.
fn is_over_long_input(error: &str) -> bool {
    let error = error.to_lowercase();
    [
        "prompt is too long",
        "context length",
        "context_length",
        "maximum context",
        "input is too long",
        "too many tokens",
        "request too large",
        "payload too large",
    ]
    .iter()
    .any(|needle| error.contains(needle))
}

/// Usage row for one fold summary call. The model the provider reports wins;
/// otherwise the configured summarizer model names the cost.
fn fold_summary_usage(
    provider: &dyn Provider,
    usage: &jcode_provider_core::SimpleCompletionUsage,
    summarizer_model: Option<&str>,
) -> Option<StoredCompactionUsage> {
    let mut billed = super::summary_generation::billed_compaction_usage(provider, Some(usage))?;
    if usage.resolved_model.is_none() {
        if let Some(model) = summarizer_model {
            billed.model = model.to_string();
        }
    }
    Some(billed)
}

/// Instructions for merging several fold summaries into one replacement summary.
pub const CONSOLIDATE_INSTRUCTIONS: &str = "You are consolidating fold summaries from one coding-agent session into a single replacement summary of the whole range.\n\
- Merge the summaries below and de-duplicate.\n\
- Keep every decision, file path, identifier, command, error and unresolved TODO verbatim.\n\
- Keep message references like m00042 that the summaries cite.\n\
- The result must be at most 60% of the combined length of the summaries: a consolidation is only accepted when it cuts at least 30% of the visible range.\n\
- Output only the summary.";

/// Merge a group of fold summaries into one model-written summary. The child
/// summaries are fed to the model as-is so a consolidation keeps their facts
/// instead of re-deriving a bullet outline from the raw range. `None` when the
/// model call fails, so the caller keeps its extractive fallback.
pub async fn summarize_consolidation(
    provider: &Arc<dyn Provider>,
    group: &[jcode_compaction_core::folding::ContextFold],
    prompt_chars: usize,
    focus: Option<&str>,
) -> Result<String, String> {
    let focus = focus.map(str::trim).filter(|focus| !focus.is_empty());
    let mut text = String::new();
    for fold in group {
        text.push_str(&format!(
            "[f{} {}..{} · {} · {} chars]\n{}\n\n",
            fold.id,
            folding::message_ref(fold.start),
            folding::message_ref(fold.end),
            fold.kind.as_str(),
            fold.summary.chars().count(),
            fold.summary
        ));
    }
    let budget = prompt_chars.saturating_sub(CONSOLIDATE_INSTRUCTIONS.len() + 64);
    if text.len() > budget && budget > 0 {
        text.truncate(budget);
    }
    let mut prompt = format!("{CONSOLIDATE_INSTRUCTIONS}\n\n---\n\n{text}");
    if let Some(focus) = focus {
        prompt.push_str(&format!("\n\nFocus this consolidation on: {focus}"));
    }
    let (text, _usage) = provider
        .complete_simple_with_usage(
            &prompt,
            jcode_compaction_core::fold_summary::FOLD_SUMMARY_SYSTEM,
        )
        .await
        .map_err(|error| error.to_string())?;
    Ok(text)
}

/// Release a range reserved for a summarizer call that will never commit.
async fn release_reservation(
    manager: &std::sync::Arc<tokio::sync::RwLock<CompactionManager>>,
    range: &AutoFoldRange,
) {
    manager
        .write()
        .await
        .release_reserved_fold_range(range.start, range.end);
}
