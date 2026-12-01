#[test]
fn swarm_spawn_effort_prefers_explicit_then_config_pin_then_family_default() {
    use super::super::resolve_swarm_spawn_effort;

    // Explicit spawn argument wins over the config pin (#1165).
    assert_eq!(
        resolve_swarm_spawn_effort(
            Some("low"),
            Some("medium"),
            Some("claude-opus-5-5"),
            None,
            None
        ),
        Some("low".to_string())
    );
    // A missing or blank spawn argument falls back to `agents.swarm_effort`.
    assert_eq!(
        resolve_swarm_spawn_effort(None, Some("medium"), Some("claude-opus-5-5"), None, None),
        Some("medium".to_string())
    );
    assert_eq!(
        resolve_swarm_spawn_effort(Some("  "), Some(" medium "), None, None, None),
        Some("medium".to_string())
    );
    assert_eq!(
        resolve_swarm_spawn_effort(Some(""), Some(""), Some("claude-haiku-5-5"), None, None),
        Some(
            crate::config::config()
                .provider
                .effort_defaults
                .for_model("claude-haiku-5-5")
        )
    );
}

#[test]
fn swarm_spawn_effort_without_pin_follows_worker_family_default_not_low() {
    use super::super::resolve_swarm_spawn_effort;

    for model in [
        "claude-opus-5-5",
        "claude-sonnet-5-5",
        "claude-haiku-5-5",
        "gpt-5.6-sol",
    ] {
        let expected = crate::config::config()
            .provider
            .effort_defaults
            .for_model(model);
        assert_ne!(
            expected, "low",
            "family default for {model} must not be low"
        );
        assert_eq!(
            resolve_swarm_spawn_effort(None, None, Some(model), None, None),
            Some(expected),
            "unset spawn effort for {model} should follow its family default"
        );
    }
}

#[test]
fn per_call_auto_spawn_mode_defers_to_configured_mode() {
    use super::super::resolve_swarm_spawn_mode;
    use crate::config::SwarmSpawnMode::{Auto, Headless, Inline, Visible};

    // A model passing `auto` must not override an inline config with a
    // visible-terminal attempt (workers opened outside VS Code).
    assert_eq!(resolve_swarm_spawn_mode(Some(Auto), Inline), Inline);
    assert_eq!(resolve_swarm_spawn_mode(Some(Auto), Headless), Headless);
    assert_eq!(resolve_swarm_spawn_mode(None, Inline), Inline);
    // A configured `auto` keeps its visible-then-headless behavior.
    assert_eq!(resolve_swarm_spawn_mode(Some(Auto), Auto), Auto);
    assert_eq!(resolve_swarm_spawn_mode(None, Auto), Auto);
    // Explicit concrete modes still win over config.
    assert_eq!(resolve_swarm_spawn_mode(Some(Visible), Inline), Visible);
    assert_eq!(resolve_swarm_spawn_mode(Some(Headless), Visible), Headless);
    assert_eq!(resolve_swarm_spawn_mode(Some(Inline), Visible), Inline);
}

/// Provider whose models accept only `low` and `high` effort.
struct EffortProvider {
    model: std::sync::Mutex<String>,
    effort: std::sync::Mutex<Option<String>>,
}

impl EffortProvider {
    fn new(model: &str) -> Self {
        Self {
            model: std::sync::Mutex::new(model.to_string()),
            effort: std::sync::Mutex::new(None),
        }
    }
}

#[async_trait::async_trait]
impl crate::provider::Provider for EffortProvider {
    async fn complete(
        &self,
        _: &[crate::message::Message],
        _: &[crate::message::ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> anyhow::Result<crate::provider::EventStream> {
        anyhow::bail!("effort tests must not make model calls")
    }
    fn name(&self) -> &str {
        "mock"
    }
    fn model(&self) -> String {
        self.model.lock().unwrap().clone()
    }
    fn set_model(&self, model: &str) -> anyhow::Result<()> {
        *self.model.lock().unwrap() = model.to_string();
        Ok(())
    }
    fn available_efforts(&self) -> Vec<&'static str> {
        vec!["low", "high"]
    }
    fn reasoning_effort(&self) -> Option<String> {
        self.effort.lock().unwrap().clone()
    }
    fn set_reasoning_effort(&self, effort: &str) -> anyhow::Result<()> {
        anyhow::ensure!(self.available_efforts().contains(&effort), "bad effort");
        *self.effort.lock().unwrap() = Some(effort.to_string());
        Ok(())
    }
    fn fork(&self) -> std::sync::Arc<dyn crate::provider::Provider> {
        std::sync::Arc::new(Self::new(&self.model()))
    }
}

async fn spawn_with_effort(
    effort: Option<&str>,
) -> (
    anyhow::Result<String>,
    crate::server::SwarmState,
    super::super::SessionAgents,
) {
    use std::collections::{HashMap, VecDeque};
    use std::sync::Arc;
    use std::sync::atomic::AtomicU64;
    use tokio::sync::{RwLock, broadcast};

    let temp = tempfile::TempDir::new().unwrap().keep();
    let agent = super::test_agent_with_working_dir("effort_coord", "/tmp/coord").await;
    let sessions = Arc::new(crate::server::session_manager::SessionManager::from_agents(
        HashMap::from([("effort_coord".to_string(), agent)]),
    ));
    let provider: Arc<dyn crate::provider::Provider> =
        Arc::new(EffortProvider::new("effort-model"));
    let state = crate::server::SwarmState::new(
        HashMap::new(),
        HashMap::new(),
        HashMap::new(),
        HashMap::new(),
    );
    let mcp = Arc::new(crate::mcp::SharedMcpPool::new(
        crate::mcp::McpConfig::default(),
    ));
    let result = super::super::spawn_swarm_agent(
        "effort_coord",
        "effort-swarm",
        None,
        Some(temp.to_string_lossy().into_owned()),
        None,
        Some(crate::config::SwarmSpawnMode::Headless),
        None,
        effort.map(str::to_string),
        Some("effort test".into()),
        &sessions,
        &Arc::new(RwLock::new(String::new())),
        &provider,
        &state.members,
        &state.swarms_by_id,
        &state.coordinators,
        &state.plans,
        &Arc::new(RwLock::new(VecDeque::new())),
        &Arc::new(AtomicU64::new(0)),
        &broadcast::channel(16).0,
        &mcp,
        &Arc::new(RwLock::new(HashMap::new())),
        &Arc::new(RwLock::new(HashMap::new())),
    )
    .await;
    (result, state, sessions)
}

#[tokio::test]
async fn swarm_spawn_rejects_effort_the_worker_model_does_not_allow() {
    let _env = crate::storage::lock_test_env();
    let home = tempfile::TempDir::new().unwrap();
    let previous = std::env::var_os("JCODE_HOME");
    crate::env::set_var("JCODE_HOME", home.path());

    let (result, state, _sessions) = spawn_with_effort(Some("xhigh")).await;
    let error = result.expect_err("disallowed effort must fail the spawn");
    let message = error.to_string();
    assert!(message.contains("'xhigh'"), "{message}");
    assert!(message.contains("low, high"), "{message}");
    assert!(
        state.members.read().await.is_empty(),
        "a rejected spawn must not register a worker"
    );

    match previous {
        Some(previous) => crate::env::set_var("JCODE_HOME", previous),
        None => crate::env::remove_var("JCODE_HOME"),
    }
}

#[tokio::test]
async fn swarm_spawn_records_applied_model_and_effort() {
    let _env = crate::storage::lock_test_env();
    let home = tempfile::TempDir::new().unwrap();
    let previous = std::env::var_os("JCODE_HOME");
    crate::env::set_var("JCODE_HOME", home.path());

    let (result, state, sessions) = spawn_with_effort(Some("HIGH")).await;
    let worker_id = result.expect("allowed effort spawns");
    let worker = sessions.read().await.get(&worker_id).cloned().unwrap();
    let (worker_model, worker_effort) = {
        let worker = worker.lock().await;
        (worker.provider_model(), worker.provider_reasoning_effort())
    };
    assert_eq!(worker_effort.as_deref(), Some("high"));
    let members = state.members.read().await;
    let member = members.get(&worker_id).expect("worker registered");
    assert_eq!(member.runtime.model.as_deref(), Some(worker_model.as_str()));
    assert_eq!(member.runtime.effort.as_deref(), Some("high"));
    assert_eq!(
        member.report_back_to_session_id.as_deref(),
        Some("effort_coord")
    );
    drop(members);

    match previous {
        Some(previous) => crate::env::set_var("JCODE_HOME", previous),
        None => crate::env::remove_var("JCODE_HOME"),
    }
}
