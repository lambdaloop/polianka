//! A model / effort switch parked while a turn runs applies before the very
//! next provider request of that same turn, not when the turn ends.

use super::*;
use crate::agent::provider_switch::{
    PendingProviderSwitch, ProviderSwitchKind, ProviderSwitchQueue,
};
use jcode_provider_core::ReasoningReplay;
use serde_json::{Value, json};
use std::sync::Mutex;

#[derive(Debug, Clone, PartialEq)]
struct SeenRequest {
    model: String,
    effort: Option<String>,
    replay: ReasoningReplay,
    anthropic_thinking_blocks: usize,
}

/// `claude-*` models replay Anthropic signed thinking, anything else OpenAI
/// reasoning items, like the real providers behind MultiProvider.
#[derive(Clone)]
struct SwitchingProvider {
    model: Arc<Mutex<String>>,
    effort: Arc<Mutex<Option<String>>>,
    seen: Arc<Mutex<Vec<SeenRequest>>>,
}

#[async_trait]
impl Provider for SwitchingProvider {
    async fn complete(
        &self,
        messages: &[Message],
        _: &[ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> Result<EventStream> {
        let replay = self.reasoning_replay();
        let round = {
            let mut seen = self.seen.lock().unwrap();
            seen.push(SeenRequest {
                model: self.model(),
                effort: self.reasoning_effort(),
                replay,
                anthropic_thinking_blocks: messages
                    .iter()
                    .flat_map(|m| m.content.iter())
                    .filter(|b| matches!(b, ContentBlock::AnthropicThinking { .. }))
                    .count(),
            });
            seen.len()
        };
        let mut events = Vec::new();
        if round <= 2 {
            if replay == ReasoningReplay::AnthropicThinking {
                events.push(StreamEvent::ThinkingStart);
                events.push(StreamEvent::ThinkingDelta(format!("plan {round}")));
                events.push(StreamEvent::ThinkingSignatureDelta(format!("sig{round}")));
                events.push(StreamEvent::ThinkingEnd);
            }
            events.push(StreamEvent::ToolUseStart {
                id: format!("call{round}"),
                name: "switcher".into(),
            });
            events.push(StreamEvent::ToolInputDelta(format!(
                "{{\"round\":{round}}}"
            )));
            events.push(StreamEvent::ToolUseEnd);
            events.push(StreamEvent::MessageEnd {
                stop_reason: Some("tool_use".into()),
            });
        } else {
            events.push(StreamEvent::TextDelta("done".into()));
            events.push(StreamEvent::MessageEnd {
                stop_reason: Some("end_turn".into()),
            });
        }
        Ok(Box::pin(futures::stream::iter(events.into_iter().map(Ok))))
    }
    fn name(&self) -> &str {
        "switching-test"
    }
    fn model(&self) -> String {
        self.model.lock().unwrap().clone()
    }
    fn set_model(&self, model: &str) -> Result<()> {
        *self.model.lock().unwrap() = model.to_string();
        Ok(())
    }
    fn reasoning_effort(&self) -> Option<String> {
        self.effort.lock().unwrap().clone()
    }
    fn set_reasoning_effort(&self, effort: &str) -> Result<()> {
        *self.effort.lock().unwrap() = Some(effort.to_string());
        Ok(())
    }
    fn available_efforts(&self) -> Vec<&'static str> {
        vec!["none", "low", "medium", "high", "xhigh"]
    }
    fn reasoning_replay(&self) -> ReasoningReplay {
        if self.model().starts_with("claude") {
            ReasoningReplay::AnthropicThinking
        } else {
            ReasoningReplay::OpenAiReasoning
        }
    }
    fn supports_compaction(&self) -> bool {
        false
    }
    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(self.clone())
    }
}

/// While it runs, the tool parks the switches that were queued for its round,
/// the way the server does for a set_model that arrives mid-turn.
struct SwitcherTool {
    queue: ProviderSwitchQueue,
    plan: Arc<Mutex<Vec<Vec<ProviderSwitchKind>>>>,
    tx: tokio_mpsc::UnboundedSender<ServerEvent>,
}

#[async_trait]
impl crate::tool::Tool for SwitcherTool {
    fn name(&self) -> &str {
        "switcher"
    }
    fn description(&self) -> &str {
        "Parks the planned switches"
    }
    fn parameters_schema(&self) -> Value {
        json!({"type":"object"})
    }
    async fn execute(&self, _: Value, _: crate::tool::ToolContext) -> Result<ToolOutput> {
        let round = {
            let mut plan = self.plan.lock().unwrap();
            if plan.is_empty() {
                Vec::new()
            } else {
                plan.remove(0)
            }
        };
        for (i, kind) in round.into_iter().enumerate() {
            self.queue.push(PendingProviderSwitch {
                id: 100 + i as u64,
                kind,
                client_event_tx: self.tx.clone(),
            });
        }
        Ok(ToolOutput::new("ok"))
    }
}

async fn run_turn(
    plan: Vec<Vec<ProviderSwitchKind>>,
) -> (Vec<SeenRequest>, Vec<ServerEvent>, Agent, SwitchingProvider) {
    let _guard = crate::storage::lock_test_env();
    let provider = SwitchingProvider {
        model: Arc::new(Mutex::new("claude-a".into())),
        effort: Arc::new(Mutex::new(Some("high".into()))),
        seen: Arc::new(Mutex::new(Vec::new())),
    };
    let registry = Registry::empty();
    let mut agent = Agent::new(Arc::new(provider.clone()), registry.clone());
    let (switch_tx, mut switch_rx) = tokio_mpsc::unbounded_channel();
    registry
        .register(
            "switcher".into(),
            Arc::new(SwitcherTool {
                queue: agent.provider_switch_queue(),
                plan: Arc::new(Mutex::new(plan)),
                tx: switch_tx,
            }),
        )
        .await;
    let (tx, _rx) = tokio_mpsc::unbounded_channel();
    agent
        .run_once_streaming_mpsc("do a long job", Vec::new(), None, tx)
        .await
        .expect("turn completes");
    let mut events = Vec::new();
    while let Ok(event) = switch_rx.try_recv() {
        events.push(event);
    }
    let seen = provider.seen.lock().unwrap().clone();
    (seen, events, agent, provider)
}

#[tokio::test]
async fn model_and_effort_switch_apply_to_the_next_request_of_the_running_turn() {
    let (seen, events, _agent, _p) = run_turn(vec![vec![
        ProviderSwitchKind::Model("claude-b".into()),
        ProviderSwitchKind::ReasoningEffort("low".into()),
    ]])
    .await;

    assert_eq!(seen.len(), 3, "three requests in one turn");
    assert_eq!(
        (seen[0].model.as_str(), seen[0].effort.as_deref()),
        ("claude-a", Some("high"))
    );
    // switched while the first tool ran: the very next request already uses both
    assert_eq!(
        (seen[1].model.as_str(), seen[1].effort.as_deref()),
        ("claude-b", Some("low"))
    );
    assert_eq!(
        (seen[2].model.as_str(), seen[2].effort.as_deref()),
        ("claude-b", Some("low"))
    );
    // each switch is confirmed to the client that asked, with its own request id
    assert!(events.iter().any(|e| matches!(e, ServerEvent::ModelChanged { id: 100, model, error: None, .. } if model == "claude-b")));
    assert!(events.iter().any(|e| matches!(e, ServerEvent::ReasoningEffortChanged { id: 101, effort: Some(effort), error: None } if effort == "low")));
}

#[tokio::test]
async fn cross_provider_switch_mid_turn_does_not_resend_signed_thinking() {
    let (seen, _events, agent, _p) = run_turn(vec![
        vec![ProviderSwitchKind::Model("gpt-x".into())],
        vec![],
    ])
    .await;

    assert_eq!(seen[0].replay, ReasoningReplay::AnthropicThinking);
    assert_eq!(seen[1].model, "gpt-x");
    assert_eq!(seen[1].replay, ReasoningReplay::OpenAiReasoning);
    assert_eq!(
        seen[1].anthropic_thinking_blocks, 0,
        "the first Claude round's signed thinking must not reach the next provider"
    );
    assert_eq!(seen[2].anthropic_thinking_blocks, 0);
    // the session transcript keeps it as readable history
    assert!(
        agent
            .session
            .messages
            .iter()
            .flat_map(|m| &m.content)
            .any(|b| matches!(
                b,
                ContentBlock::AnthropicThinking { .. } | ContentBlock::ReasoningTrace { .. }
            ))
    );
}

#[tokio::test]
async fn same_provider_switch_keeps_replaying_signed_thinking() {
    let (seen, _events, _agent, _p) =
        run_turn(vec![vec![ProviderSwitchKind::Model("claude-b".into())]]).await;
    assert_eq!(seen[1].anthropic_thinking_blocks, 1);
    assert_eq!(seen[2].anthropic_thinking_blocks, 2);
}

#[tokio::test]
async fn restore_saves_the_provider_default_effort_when_the_session_has_none() {
    let _guard = crate::storage::lock_test_env();
    let previous = std::env::var_os("JCODE_HOME");
    let home = tempfile::tempdir().unwrap();
    crate::env::set_var("JCODE_HOME", home.path());
    let provider = SwitchingProvider {
        model: Arc::new(Mutex::new("claude-a".into())),
        effort: Arc::new(Mutex::new(Some("xhigh".into()))),
        seen: Arc::new(Mutex::new(Vec::new())),
    };
    let mut agent = Agent::new(Arc::new(provider), Registry::empty());
    agent.add_message(
        Role::User,
        vec![ContentBlock::Text {
            text: "hello".into(),
            cache_control: None,
        }],
    );
    agent.session.reasoning_effort = None;
    agent.restore_reasoning_effort_from_session();
    let id = agent.session_id().to_string();
    let saved = Session::load(&id).unwrap();
    match previous {
        Some(prev) => crate::env::set_var("JCODE_HOME", prev),
        None => crate::env::remove_var("JCODE_HOME"),
    }
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("xhigh"));
    assert_eq!(saved.reasoning_effort.as_deref(), Some("xhigh"));
}
