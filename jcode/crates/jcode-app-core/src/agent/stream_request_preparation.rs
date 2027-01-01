//! Provider transport prewarming and post-compaction request metadata.

use super::*;
use jcode_compaction_core::folding::FoldKind;

impl Agent {
    pub(super) async fn prepare_stream_request(
        &mut self,
        event_tx: &crate::stream_batching::BatchingSender,
    ) -> (
        Vec<ToolDefinition>,
        crate::prompt::SplitSystemPrompt,
        Vec<Message>,
    ) {
        // Start provider transport setup before deriving and potentially
        // compacting the request history. This is the first point where the
        // stable request settings are available.
        let mut tools = self.tool_definitions().await;
        let mut split_prompt = self.build_system_prompt_split(None);
        self.provider
            .prewarm(&tools, &split_prompt.static_part)
            .await;
        // Every request starts from plain transport defaults; the sweep gate
        // below may ask for a forced fold turn (plan 7.2).
        self.request_options = jcode_provider_core::RequestOptions::none();
        self.apply_sweep_gate(&tools).await;
        let (mut messages, compaction_event) = self.messages_for_provider();
        self.drop_foreign_replay_blocks(&mut messages);
        if let Some(event) = compaction_event {
            // Reset cache tracker and tool lock on compaction since the message history changes
            self.cache_tracker.reset();
            self.kv_cache_monitor.reset();
            self.locked_tools = None;
            logging::info(&format!(
                "Context compacted ({}{})",
                event.trigger,
                event
                    .pre_tokens
                    .map(|t| format!(" {} tokens", t))
                    .unwrap_or_default()
            ));
            let context_revision = self.context_revision_now();
            let _ = event_tx.send(ServerEvent::Compaction {
                trigger: event.trigger.clone(),
                pre_tokens: event.pre_tokens,
                post_tokens: event.post_tokens,
                tokens_saved: event.tokens_saved,
                duration_ms: event.duration_ms,
                messages_dropped: event.messages_dropped,
                messages_compacted: event.messages_compacted,
                summary_chars: event.summary_chars,
                active_messages: event.active_messages,
                context_revision,
            });
            // Compaction clears the tool lock, so rebuild the foreground
            // request metadata rather than relying on the pre-compaction snapshot.
            tools = self.tool_definitions().await;
            split_prompt = self.build_system_prompt_split(None);
        }

        self.auto_fold_context(&tools, &mut messages).await;
        self.append_context_fold_nudge(&tools, &mut messages);
        self.send_context_state(event_tx);
        (tools, split_prompt, messages)
    }

    /// Sweep gate (plan 5.1/5.2): decide whether a deterministic extractive fold
    /// is due before this request and commit it. Running at the request
    /// boundary keeps folds off mid tool loops unless overflow forces a stricter
    /// split-turn fold. Manual `/compact` and model-issued folds bypass the gate.
    pub(crate) async fn apply_sweep_gate(&mut self, tools: &[ToolDefinition]) {
        let compaction = self.registry.compaction();
        let routed_window = self.provider.context_window();
        let max_output_tokens = self.provider.max_output_tokens();
        let at_turn_boundary =
            !crate::compaction::ends_with_tool_result(self.session.provider_messages());
        // The gate needs to know whether prose ranges can wait for a
        // model-written summary: with a summarizer reachable it skips them and
        // leaves them to the fold nudge / auto-fold / forced fold turn, without
        // one it folds everything extractively.
        let decision = {
            let mut manager = match compaction.try_write() {
                Ok(manager) => manager,
                Err(_) => return,
            };
            let summarizer_available = manager.aux_summarizer_model().is_some()
                || !self.provider.model().trim().is_empty();
            manager.set_summarizer_available(summarizer_available);
            manager.sweep_gate(
                self.session.provider_messages(),
                routed_window,
                max_output_tokens,
                at_turn_boundary,
            )
        };
        if decision.is_consolidate_now() {
            self.commit_sweep_consolidation(&decision, max_output_tokens)
                .await;
            return;
        }
        let mut manager = match compaction.try_write() {
            Ok(manager) => manager,
            Err(_) => return,
        };
        if !decision.is_fold_now() {
            return;
        }
        // Last resort (plan 7.2): when the gate would commit extractive folds
        // and the model already declined the last nudge, force one `fold` turn
        // instead. Hard overflow never waits for the model.
        if self.should_force_fold_turn(&manager, &decision, tools) {
            let crate::compaction::SweepDecision::FoldNow { ranges, .. } = &decision else {
                return;
            };
            self.forced_fold_turn_revision = Some(manager.context_revision());
            self.request_options = jcode_provider_core::RequestOptions::forced_tool("fold");
            manager.note_forced_fold_turn();
            logging::info(&format!(
                "Forced fold turn: sweep gate would fold {} range(s); asking the model to call fold before the extractive fallback",
                ranges.len()
            ));
            return;
        }
        match manager.commit_sweep(&decision) {
            Ok(folded) => logging::info(&format!(
                "Sweep fold committed: {} message(s) folded",
                folded
            )),
            Err(err) => logging::warn(&format!("Sweep fold failed: {}", err)),
        }
    }

    /// Commit a `ConsolidateNow` decision. When the group holds model-written
    /// summaries and a summarizer model is reachable, the merged summary is
    /// written by the model from the child summaries; the extractive merge
    /// stays the fallback when the model is unavailable or its summary is
    /// rejected.
    async fn commit_sweep_consolidation(
        &self,
        decision: &crate::compaction::SweepDecision,
        max_output_tokens: u32,
    ) {
        let compaction = self.registry.compaction();
        let routed_window = self.provider.context_window();
        let (group, prompt_chars) = {
            let manager = match compaction.try_read() {
                Ok(manager) => manager,
                Err(_) => return,
            };
            let usable_window = jcode_provider_core::usable_window(
                manager.token_budget(),
                routed_window,
                max_output_tokens,
            );
            (
                manager.consolidation_group(decision),
                super::compaction::fold_prompt_chars(&manager, usable_window),
            )
        };
        let mut kind = FoldKind::Extractive;
        let mut summary = String::new();
        if let Some(group) = group {
            let model_written = group
                .folds
                .iter()
                .any(|fold| fold.kind == FoldKind::Model);
            if model_written && !self.provider.model().trim().is_empty() {
                match super::compaction::summarize_consolidation(
                    &self.provider,
                    &group.folds,
                    prompt_chars,
                    None,
                )
                .await
                {
                    Ok(text) => {
                        match jcode_compaction_core::fold_summary::validate_summary(
                            &text,
                            group.visible_chars,
                        ) {
                            Ok(()) => {
                                kind = FoldKind::Model;
                                summary = text;
                            }
                            Err(error) => logging::warn(&format!(
                                "Sweep consolidation summary rejected: {}",
                                error
                            )),
                        }
                    }
                    Err(error) => logging::warn(&format!(
                        "Sweep consolidation summarizer failed: {}",
                        error
                    )),
                }
            }
        }
        let mut manager = match compaction.try_write() {
            Ok(manager) => manager,
            Err(_) => return,
        };
        let mut committed = manager.commit_consolidation_with(decision, kind, summary.clone());
        if committed.is_err() && kind == FoldKind::Model {
            // The model summary did not clear the supersede cut: fall back to
            // the deterministic merge instead of leaving the group unmerged.
            logging::warn(&format!(
                "Sweep consolidation rejected the model summary: {}",
                committed.err().unwrap_or_default()
            ));
            committed = manager.commit_consolidation_with(
                decision,
                FoldKind::Extractive,
                String::new(),
            );
        }
        match committed {
            Ok(0) => {}
            Ok(_) => logging::info(if kind == FoldKind::Model {
                "Sweep consolidation committed: oldest fold group merged by the model"
            } else {
                "Sweep consolidation committed: oldest fold group merged extractively"
            }),
            Err(err) => logging::warn(&format!("Sweep consolidation failed: {}", err)),
        }
    }

    /// Whether to replace this assembly's extractive sweep with one forced
    /// `fold` tool call: the config gate is on, the model already declined the
    /// last nudge, the fold tool is exposed, the window is not overflowing, and
    /// this trigger has not been forced yet (one forced turn per trigger).
    fn should_force_fold_turn(
        &self,
        manager: &crate::compaction::CompactionManager,
        decision: &crate::compaction::SweepDecision,
        tools: &[ToolDefinition],
    ) -> bool {
        let crate::compaction::SweepDecision::FoldNow { overflow, .. } = decision else {
            return false;
        };
        super::super::compaction::forced_fold_turn_allowed(
            manager.compaction_config().force_fold_turn,
            *overflow,
            self.fold_nudge_outstanding,
            self.forced_fold_turn_revision == Some(manager.context_revision()),
            tools.iter().any(|tool| tool.name == "fold"),
        )
    }
}
