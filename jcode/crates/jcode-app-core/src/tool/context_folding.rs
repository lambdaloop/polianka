//! Model-driven folding tools operate only on the live session manager.

use super::{Tool, ToolContext, ToolOutput, WeakRegistry};
use crate::compaction::CompactionManager;
use crate::config::CompactionMode;
use anyhow::Result;
use async_trait::async_trait;
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;
use tokio::sync::RwLock;

#[derive(Clone, Copy)]
pub(super) enum FoldAction {
    Compress,
    Decompress,
    Status,
}

pub(super) struct ContextFoldingTool {
    registry: WeakRegistry,
    action: FoldAction,
}

impl ContextFoldingTool {
    pub(super) fn new(registry: WeakRegistry, action: FoldAction) -> Self {
        Self { registry, action }
    }

    /// Resolve the manager of the registry this call runs in.
    ///
    /// The registry a tool executes on is not always the one the agent tracks:
    /// failover rebuilds an agent on a fresh registry, and per-client registries
    /// keep their own managers. Agents publish theirs per session, so prefer
    /// that and fall back to the executing registry.
    fn manager(&self, session_id: &str) -> Option<Arc<RwLock<CompactionManager>>> {
        crate::compaction::live_session::resolve(session_id).or_else(|| {
            self.registry
                .upgrade()
                .map(|registry| registry.compaction())
        })
    }
}

#[derive(Deserialize)]
struct CompressInput {
    #[serde(default)]
    start: Option<String>,
    #[serde(default)]
    end: Option<String>,
    #[serde(default)]
    summary: Option<String>,
    #[serde(default)]
    ranges: Vec<CompressRange>,
}

#[derive(Deserialize)]
struct CompressRange {
    start: String,
    end: String,
    summary: String,
}

impl CompressInput {
    /// Either one `start`/`end`/`summary` range or a `ranges` array.
    fn into_ranges(self) -> Result<Vec<CompressRange>, String> {
        let mut ranges = self.ranges;
        match (self.start, self.end, self.summary) {
            (Some(start), Some(end), Some(summary)) => ranges.insert(
                0,
                CompressRange {
                    start,
                    end,
                    summary,
                },
            ),
            (None, None, None) => {}
            _ => return Err("Give start, end and summary together, or use ranges".into()),
        }
        if ranges.is_empty() {
            return Err("Nothing to fold: give start/end/summary or a ranges array".into());
        }
        Ok(ranges)
    }
}

#[derive(Deserialize)]
struct DecompressInput {
    fold_id: u64,
}

#[async_trait]
impl Tool for ContextFoldingTool {
    fn name(&self) -> &str {
        match self.action {
            FoldAction::Compress => "compress",
            FoldAction::Decompress => "decompress",
            FoldAction::Status => "context_status",
        }
    }

    fn background_policy(&self) -> jcode_tool_core::BackgroundPolicy {
        jcode_tool_core::BackgroundPolicy::Never
    }

    fn description(&self) -> &str {
        match self.action {
            FoldAction::Compress => {
                "Replace consumed conversation ranges with a self-contained summary you write. Fold a range as soon as you have extracted what you need from it: finished tool outputs, dead-end exploration, repeated reads, resolved threads, completed phases. Fold by need, not by percentage, and prefer folding consumed outputs over avoiding tools. Do not fold work the current step is using. Use start/end context-ref labels (never write them in replies). Several finished ranges can go in one call via ranges. Summary must keep paths with line numbers, signatures, exact errors, decisions with reasons, open TODOs. Once folded, the summary is the only text kept for those messages, so write their contents, never a stub or a pointer to them. Originals stay restorable with decompress."
            }
            FoldAction::Decompress => "Restore the original context covered by a fold ID.",
            FoldAction::Status => "Inspect live context usage and recoverable context folds.",
        }
    }

    fn model_visible(&self) -> bool {
        self.registry.upgrade().is_some_and(|registry| {
            registry
                .compaction()
                .try_read()
                .is_ok_and(|manager| manager.mode() == CompactionMode::ModelDriven)
        })
    }

    fn parameters_schema(&self) -> Value {
        let mut schema = json!({
            "type": "object",
            "properties": {"intent": super::intent_schema_property()},
            "required": ["intent"]
        });
        match self.action {
            FoldAction::Compress => {
                schema["properties"]["start"] = json!({"type": "string", "description": "Inclusive start message anchor (one range)."});
                schema["properties"]["end"] = json!({"type": "string", "description": "Inclusive end message anchor (one range)."});
                schema["properties"]["summary"] = json!({"type": "string", "description": "Replacement summary (one range). Once folded it is the only record: write contents, not a stub."});
                schema["properties"]["ranges"] = json!({"type": "array", "description": "Several ranges folded in one call, instead of start/end/summary.",
                    "items": {"type": "object", "properties": {
                        "start": {"type": "string", "description": "Inclusive start message anchor."},
                        "end": {"type": "string", "description": "Inclusive end message anchor."},
                        "summary": {"type": "string", "description": "Replacement summary. Once folded it is the only record: write the contents, never a stub."}},
                        "required": ["start", "end", "summary"]}});
                schema["required"] = json!(["intent"]);
            }
            FoldAction::Decompress => {
                schema["properties"]["fold_id"] = json!({"type": "integer", "minimum": 0, "description": "Fold ID returned by compress or context_status."});
                schema["required"] = json!(["intent", "fold_id"]);
            }
            FoldAction::Status => {}
        }
        schema
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let manager = self
            .manager(&ctx.session_id)
            .ok_or_else(|| anyhow::anyhow!("This tool is no longer attached to a live session"))?;
        let output = match self.action {
            FoldAction::Compress => {
                let args: CompressInput = serde_json::from_value(input)?;
                let single = args.ranges.is_empty();
                let ranges = args.into_ranges().map_err(anyhow::Error::msg)?;
                let mut manager = manager.write().await;
                let (mut ids, mut stored, mut errors) = (Vec::new(), Vec::new(), Vec::new());
                for range in ranges {
                    // Confirm what was stored: its length, the messages it replaces, and
                    // the summary's first and last 80 chars.
                    let chars: Vec<char> = range.summary.chars().collect();
                    let starts: String = chars.iter().take(80).collect();
                    let ends: String = chars[chars.len().saturating_sub(80)..].iter().collect();
                    match manager.compress_context(&range.start, &range.end, range.summary) {
                        Ok(id) => {
                            let replaces = manager.fold_message_count(id).unwrap_or(0);
                            ids.push(id);
                            stored.push(json!({
                                "fold_id": id,
                                "stored": format!("stored verbatim, {} chars, replaces {replaces} messages", chars.len()),
                                "summary_chars": chars.len(),
                                "replaces_messages": replaces,
                                "summary_starts": starts,
                                "summary_ends": ends,
                            }));
                        }
                        Err(error) => {
                            errors.push(format!("{}-{}: {error}", range.start, range.end))
                        }
                    }
                }
                drop(manager);
                if ids.is_empty() {
                    return Err(anyhow::anyhow!(errors.join("; ")));
                }
                crate::compaction::live_session::mark_dirty(&ctx.session_id);
                if single {
                    stored.remove(0)
                } else {
                    let mut out = json!({"fold_id": ids[0], "fold_ids": ids, "folds": stored});
                    if !errors.is_empty() {
                        out["errors"] = json!(errors);
                    }
                    out
                }
            }
            FoldAction::Decompress => {
                let args: DecompressInput = serde_json::from_value(input)?;
                manager
                    .write()
                    .await
                    .decompress_context(args.fold_id)
                    .map_err(anyhow::Error::msg)?;
                crate::compaction::live_session::mark_dirty(&ctx.session_id);
                json!({"fold_id": args.fold_id, "decompressed": true})
            }
            FoldAction::Status => manager.read().await.context_fold_status(),
        };
        Ok(ToolOutput::new(output.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tool::Registry;

    /// A registry wired like a live session: session tools registered against
    /// its own manager, so resolving through the registry and through a clone
    /// of it agree.
    async fn session_registry() -> Registry {
        let registry = Registry::empty();
        let mut tools = std::collections::HashMap::new();
        registry.insert_session_tools(&mut tools);
        *registry.tools.write().await = tools;
        registry
    }

    async fn registered(registry: &Registry, name: &str) -> Arc<dyn Tool> {
        registry
            .tools
            .read()
            .await
            .get(name)
            .cloned()
            .expect("session tool registered")
    }

    #[tokio::test]
    async fn schemas_expose_required_arguments() {
        let registry = session_registry().await;
        for (name, required) in [
            ("compress", json!(["intent"])),
            ("decompress", json!(["intent", "fold_id"])),
            ("context_status", json!(["intent"])),
        ] {
            let tool = registered(&registry, name).await;
            assert_eq!(tool.name(), name);
            let schema = tool.parameters_schema();
            assert_eq!(schema["required"], required);
            for field in required.as_array().unwrap() {
                assert!(schema["properties"].get(field.as_str().unwrap()).is_some());
            }
        }
    }

    #[tokio::test]
    async fn visibility_is_nonblocking_when_manager_is_locked() {
        let registry = session_registry().await;
        let manager = registry.compaction();
        let tool = registered(&registry, "context_status").await;
        let _guard = manager.write().await;
        assert!(!tool.model_visible());
    }

    fn context() -> ToolContext {
        ToolContext {
            session_id: "fold-tool-unit-test".into(),
            message_id: "message".into(),
            tool_call_id: "call".into(),
            working_dir: None,
            stdin_request_tx: None,
            graceful_shutdown_signal: None,
            execution_mode: super::super::ToolExecutionMode::Direct,
            execution_control: Default::default(),
        }
    }

    /// Registry clones serve one session and must share its manager, otherwise
    /// the agent folds its own copy while every tool context sees an empty one.
    #[test]
    fn registry_clones_share_the_session_manager() {
        let registry = Registry::empty();
        assert!(Arc::ptr_eq(
            &registry.compaction(),
            &registry.clone().compaction()
        ));
        assert!(!Arc::ptr_eq(
            &registry.compaction(),
            &registry.independent().compaction()
        ));
    }

    /// The tool executes inside a registry clone, as it does on the server, and
    /// must still fold the transcript the agent tracks.
    #[tokio::test]
    async fn execution_folds_the_manager_of_its_executing_registry() {
        let registry = session_registry().await;
        let manager = registry.compaction();
        {
            let mut guard = manager.write().await;
            guard.set_mode(CompactionMode::ModelDriven);
            guard.prepare_context_folds(&[
                crate::message::Message::user(&"old detail ".repeat(100)),
                crate::message::Message::assistant_text("done"),
                crate::message::Message::user("next task"),
                crate::message::Message::assistant_text("working"),
            ]);
        }
        let compress = ContextFoldingTool::new(registry.clone().downgrade(), FoldAction::Compress);
        assert!(compress.model_visible());
        let result = compress.execute(json!({"intent":"save space", "start":"m00001", "end":"m00001", "summary":"Old work completed."}), context()).await.unwrap();
        let fold_id = serde_json::from_str::<Value>(&result.output).unwrap()["fold_id"]
            .as_u64()
            .unwrap();
        // The agent owns the session write, so a fold must flag it for persistence.
        assert!(crate::compaction::live_session::take_dirty(
            &context().session_id
        ));
        let status = ContextFoldingTool::new(registry.clone().downgrade(), FoldAction::Status);
        let result = status
            .execute(json!({"intent":"inspect context"}), context())
            .await
            .unwrap();
        let value: Value = serde_json::from_str::<Value>(&result.output).unwrap();
        assert_eq!(value["folds"][0]["id"], fold_id);
        assert_eq!(value["folds"][0]["active"], true);
        let decompress = ContextFoldingTool::new(registry.downgrade(), FoldAction::Decompress);
        decompress
            .execute(json!({"intent":"restore", "fold_id":fold_id}), context())
            .await
            .unwrap();
        assert_eq!(
            manager.read().await.context_fold_status()["folds"][0]["active"],
            false
        );
        assert!(
            decompress
                .execute(json!({"fold_id":fold_id}), context())
                .await
                .is_err()
        );
        manager.write().await.set_mode(CompactionMode::Reactive);
        assert!(!compress.model_visible());
    }

    /// Several finished ranges fold in one call; bad ranges are reported, not fatal.
    #[tokio::test]
    async fn compress_accepts_a_ranges_array() {
        let registry = session_registry().await;
        let manager = registry.compaction();
        let session = "fold-tool-ranges-test";
        {
            let mut guard = manager.write().await;
            guard.set_mode(CompactionMode::ModelDriven);
            let messages: Vec<_> = (0..8)
                .map(|i| {
                    // Early messages are large so the first fold clears the payback guard.
                    let size = if i < 4 { 2000 } else { 200 };
                    crate::message::Message::user(&format!("old detail {i} {}", "x".repeat(size)))
                })
                .collect();
            guard.prepare_context_folds(&messages);
        }
        crate::compaction::live_session::publish(session, &manager);
        let mut ctx = context();
        ctx.session_id = session.to_string();
        let compress = ContextFoldingTool::new(registry.clone().downgrade(), FoldAction::Compress);
        let result = compress
            .execute(
                json!({"intent":"fold", "ranges":[
            {"start":"m00001","end":"m00002","summary":"First range: setup reviewed and config kept."},
            {"start":"m00003","end":"m00004","summary":"Second range: tests read and results recorded."},
            {"start":"m00005","end":"m00099","summary":"bad"}]}),
                ctx.clone(),
            )
            .await
            .unwrap();
        let value: Value = serde_json::from_str(&result.output).unwrap();
        assert_eq!(value["fold_ids"].as_array().unwrap().len(), 2);
        assert_eq!(value["errors"].as_array().unwrap().len(), 1);
        assert_eq!(
            manager.read().await.context_fold_status()["folds"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        assert!(
            compress
                .execute(json!({"intent":"fold"}), ctx.clone())
                .await
                .is_err()
        );
        assert!(
            compress
                .execute(json!({"intent":"fold", "start":"m00001"}), ctx)
                .await
                .is_err()
        );
    }

    /// The result confirms what was stored: the stored line, how many messages it
    /// replaces, and the summary's first and last 80 chars, so the model can check
    /// its text without a stub in its view.
    #[tokio::test]
    async fn compress_result_confirms_the_stored_summary() {
        let registry = session_registry().await;
        let manager = registry.compaction();
        let session = "fold-tool-confirm-test";
        {
            let mut guard = manager.write().await;
            guard.set_mode(CompactionMode::ModelDriven);
            let messages: Vec<_> = (0..8)
                .map(|i| {
                    // Early messages are large so the first fold clears the payback guard.
                    let size = if i < 4 { 2000 } else { 200 };
                    crate::message::Message::user(&format!("old detail {i} {}", "x".repeat(size)))
                })
                .collect();
            guard.prepare_context_folds(&messages);
        }
        crate::compaction::live_session::publish(session, &manager);
        let mut ctx = context();
        ctx.session_id = session.to_string();
        let compress = ContextFoldingTool::new(registry.clone().downgrade(), FoldAction::Compress);
        let summary = format!(
            "Confirmed summary: paths with line numbers, decisions and open TODOs kept. {}END-MARKER",
            "Filler detail for the middle of the summary. ".repeat(4)
        );
        let result = compress
            .execute(
                json!({"intent":"fold", "start":"m00001", "end":"m00002", "summary":summary}),
                ctx,
            )
            .await
            .unwrap();
        let value: Value = serde_json::from_str(&result.output).unwrap();
        assert!(value["fold_id"].is_u64(), "{value}");
        assert_eq!(
            value["summary_chars"],
            json!(summary.chars().count()),
            "{value}"
        );
        let chars: Vec<char> = summary.chars().collect();
        assert_eq!(
            value["summary_starts"],
            json!(chars[..80].iter().collect::<String>()),
            "{value}"
        );
        assert_eq!(
            value["summary_ends"],
            json!(chars[chars.len() - 80..].iter().collect::<String>()),
            "{value}"
        );
        assert_eq!(value["replaces_messages"], json!(2), "{value}");
        assert_eq!(
            value["stored"],
            json!(format!(
                "stored verbatim, {} chars, replaces 2 messages",
                chars.len()
            )),
            "{value}"
        );
    }

    /// A placeholder or a second summary over a folded range must fail through
    /// the tool and leave the fold, its stored summary and the dirty flag alone.
    #[tokio::test]
    async fn compress_refuses_a_placeholder_over_a_folded_range() {
        let registry = session_registry().await;
        let manager = registry.compaction();
        let session = "fold-tool-placeholder-test";
        {
            let mut guard = manager.write().await;
            guard.set_mode(CompactionMode::ModelDriven);
            let messages: Vec<_> = (0..8)
                .map(|i| {
                    // Early messages are large so the first fold clears the payback guard.
                    let size = if i < 4 { 2000 } else { 200 };
                    crate::message::Message::user(&format!("old detail {i} {}", "x".repeat(size)))
                })
                .collect();
            guard.prepare_context_folds(&messages);
        }
        crate::compaction::live_session::publish(session, &manager);
        let mut ctx = context();
        ctx.session_id = session.to_string();
        let compress = ContextFoldingTool::new(registry.clone().downgrade(), FoldAction::Compress);
        compress
            .execute(json!({"intent":"fold", "start":"m00001", "end":"m00002", "summary":"Setup reviewed in src/setup.rs:12, config kept."}), ctx.clone())
            .await
            .unwrap();
        assert!(crate::compaction::live_session::take_dirty(session));
        let before = manager.read().await.context_fold_status();
        for summary in [
            "[folded: the summary is in the context-fold block]",
            "summary above",
            "",
        ] {
            let error = compress
                .execute(
                    json!({"intent":"fold", "start":"m00001", "end":"m00002", "summary":summary}),
                    ctx.clone(),
                )
                .await
                .unwrap_err();
            assert!(
                error.to_string().contains("already folded as fold 1"),
                "{error}"
            );
            assert_eq!(manager.read().await.context_fold_status(), before);
        }
        assert!(!crate::compaction::live_session::take_dirty(session));
    }

    /// A tool can execute on a registry that never tracked the transcript, so the
    /// manager the agent published for its session wins over the registry's.
    #[tokio::test]
    async fn execution_prefers_the_published_session_manager() {
        let registry = session_registry().await;
        let session = "fold-tool-published-manager-test";
        let live = registry.compaction();
        {
            let mut guard = live.write().await;
            guard.set_mode(CompactionMode::ModelDriven);
            guard.prepare_context_folds(&[
                crate::message::Message::user("first"),
                crate::message::Message::assistant_text("second"),
            ]);
        }
        crate::compaction::live_session::publish(session, &live);
        let status = ContextFoldingTool::new(registry.downgrade(), FoldAction::Status);
        let mut ctx = context();
        ctx.session_id = session.to_string();
        let result = status
            .execute(json!({"intent":"inspect context"}), ctx)
            .await
            .unwrap();
        let value: Value = serde_json::from_str(&result.output).unwrap();
        assert_eq!(value["message_count"], 2);
    }

    #[test]
    fn decompress_rejects_invalid_fold_ids() {
        for value in [json!(-1), json!(1.5), json!("1"), Value::Null] {
            assert!(serde_json::from_value::<DecompressInput>(json!({"fold_id": value})).is_err());
        }
    }
}
