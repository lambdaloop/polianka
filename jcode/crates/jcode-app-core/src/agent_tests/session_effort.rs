//! The saved reasoning effort is the session's source of truth. It is kept
//! with the model in the session file, restored exactly on resume and
//! restart, kept across model switches, and mapped to the nearest level a
//! new model offers (that level is what gets saved).

use super::*;
use crate::provider::{EventStream, Provider};
use crate::tool::Registry;
use async_trait::async_trait;
use std::sync::Mutex;

const HAIKU_EFFORTS: &[&str] = &["none", "low", "medium", "high", "xhigh"];
const SONNET_EFFORTS: &[&str] = &["none", "low", "medium", "high"];

/// Effort-aware provider: each model offers its own levels, a model without
/// effort control reports `none`, and the effort is held provider-wide like
/// the real Anthropic provider.
#[derive(Clone)]
struct EffortProvider {
    model: Arc<Mutex<String>>,
    effort: Arc<Mutex<Option<String>>>,
    refuse: Arc<Mutex<bool>>,
}

impl EffortProvider {
    fn new(model: &str, provider_default: Option<&str>) -> Self {
        Self {
            model: Arc::new(Mutex::new(model.to_string())),
            effort: Arc::new(Mutex::new(provider_default.map(str::to_string))),
            refuse: Arc::new(Mutex::new(false)),
        }
    }

    /// Simulate the provider drifting to another effort, e.g. a fresh fork.
    fn reset_effort(&self, effort: Option<&str>) {
        *self.effort.lock().unwrap() = effort.map(str::to_string);
    }

    /// Make `set_reasoning_effort` fail, as a provider that refuses the level.
    fn refuse_effort_changes(&self, refuse: bool) {
        *self.refuse.lock().unwrap() = refuse;
    }

    fn efforts_for(model: &str) -> Vec<&'static str> {
        if model.contains("haiku") {
            HAIKU_EFFORTS.to_vec()
        } else if model.contains("sonnet") {
            SONNET_EFFORTS.to_vec()
        } else {
            Vec::new()
        }
    }
}

#[async_trait]
impl Provider for EffortProvider {
    async fn complete(
        &self,
        _: &[Message],
        _: &[ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> Result<EventStream> {
        Err(anyhow::anyhow!("EffortProvider does not complete requests"))
    }
    fn name(&self) -> &str {
        "effort-test"
    }
    fn model(&self) -> String {
        self.model.lock().unwrap().clone()
    }
    fn set_model(&self, model: &str) -> Result<()> {
        *self.model.lock().unwrap() = model.to_string();
        Ok(())
    }
    fn reasoning_effort(&self) -> Option<String> {
        if Self::efforts_for(&self.model()).is_empty() {
            return Some("none".to_string());
        }
        self.effort.lock().unwrap().clone()
    }
    fn set_reasoning_effort(&self, effort: &str) -> Result<()> {
        let model = self.model();
        if *self.refuse.lock().unwrap() {
            return Err(anyhow::anyhow!("provider refused {effort}"));
        }
        if !Self::efforts_for(&model).contains(&effort) {
            return Err(anyhow::anyhow!("{effort} is not offered by {model}"));
        }
        *self.effort.lock().unwrap() = Some(effort.to_string());
        Ok(())
    }
    fn available_efforts(&self) -> Vec<&'static str> {
        Self::efforts_for(&self.model())
    }
    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(self.clone())
    }
}

fn effort_agent(model: &str, provider_default: Option<&str>) -> (Agent, EffortProvider) {
    let provider = EffortProvider::new(model, provider_default);
    let mut agent = Agent::new(Arc::new(provider.clone()), Registry::empty());
    agent.add_message(
        Role::User,
        vec![ContentBlock::Text {
            text: "hello".into(),
            cache_control: None,
        }],
    );
    (agent, provider)
}

fn use_temp_home(home: &tempfile::TempDir) -> Option<std::ffi::OsString> {
    let previous = std::env::var_os("JCODE_HOME");
    crate::env::set_var("JCODE_HOME", home.path());
    previous
}

fn restore_home(previous: Option<std::ffi::OsString>) {
    match previous {
        Some(prev) => crate::env::set_var("JCODE_HOME", prev),
        None => crate::env::remove_var("JCODE_HOME"),
    }
}

#[tokio::test]
async fn resumed_session_restores_saved_effort_not_provider_default() {
    let _guard = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = use_temp_home(&home);

    let (mut first, _) = effort_agent("claude-haiku-5-5", Some("xhigh"));
    first.set_reasoning_effort("medium").unwrap();
    let id = first.session_id().to_string();
    let saved = Session::load(&id).unwrap();
    assert_eq!(saved.model.as_deref(), Some("claude-haiku-5-5"));
    assert_eq!(saved.reasoning_effort.as_deref(), Some("medium"));

    // Restart: a fresh provider starts at its own default (xhigh), then the
    // session is resumed from disk.
    let restarted = EffortProvider::new("claude-haiku-5-5", Some("xhigh"));
    let mut resumed = Agent::new(Arc::new(restarted.clone()), Registry::empty());
    resumed.restore_session(&id).unwrap();

    let reloaded = Session::load(&id).unwrap();
    restore_home(previous);
    assert_eq!(restarted.reasoning_effort().as_deref(), Some("medium"));
    assert_eq!(resumed.session.reasoning_effort.as_deref(), Some("medium"));
    assert_eq!(reloaded.reasoning_effort.as_deref(), Some("medium"));
}

#[tokio::test]
async fn explicit_low_effort_survives_resume_and_is_not_replaced() {
    let _guard = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = use_temp_home(&home);

    let (mut first, _) = effort_agent("claude-haiku-5-5", Some("xhigh"));
    first.set_reasoning_effort("low").unwrap();
    let id = first.session_id().to_string();

    let restarted = EffortProvider::new("claude-haiku-5-5", Some("xhigh"));
    let mut resumed = Agent::new(Arc::new(restarted.clone()), Registry::empty());
    resumed.restore_session(&id).unwrap();

    restore_home(previous);
    assert_eq!(restarted.reasoning_effort().as_deref(), Some("low"));
    assert_eq!(resumed.session.reasoning_effort.as_deref(), Some("low"));
}

#[tokio::test]
async fn request_reapplies_saved_effort_after_provider_drifts_to_default() {
    let _guard = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = use_temp_home(&home);

    let (mut agent, provider) = effort_agent("claude-haiku-5-5", Some("xhigh"));
    agent.set_reasoning_effort("high").unwrap();
    let id = agent.session_id().to_string();
    // A fork or account switch hands the provider back its own default.
    provider.reset_effort(Some("medium"));
    agent.apply_session_effort();

    let reloaded = Session::load(&id).unwrap();
    restore_home(previous);
    assert_eq!(provider.reasoning_effort().as_deref(), Some("high"));
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("high"));
    assert_eq!(reloaded.reasoning_effort.as_deref(), Some("high"));
}

#[tokio::test]
async fn refused_effort_keeps_saved_value_instead_of_provider_default() {
    let _guard = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = use_temp_home(&home);

    let (mut agent, provider) = effort_agent("claude-haiku-5-5", Some("xhigh"));
    agent.set_reasoning_effort("high").unwrap();
    let id = agent.session_id().to_string();
    provider.reset_effort(Some("medium"));
    provider.refuse_effort_changes(true);
    agent.apply_session_effort();
    // The refused apply must not replace the saved level with the default.
    let while_refused = Session::load(&id).unwrap();
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("high"));
    assert_eq!(while_refused.reasoning_effort.as_deref(), Some("high"));

    provider.refuse_effort_changes(false);
    agent.apply_session_effort();
    restore_home(previous);
    assert_eq!(provider.reasoning_effort().as_deref(), Some("high"));
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("high"));
}

#[tokio::test]
async fn model_switch_keeps_saved_effort_when_new_model_offers_it() {
    let _guard = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = use_temp_home(&home);

    let (mut agent, provider) = effort_agent("claude-haiku-5-5", Some("xhigh"));
    agent.set_reasoning_effort("medium").unwrap();
    agent.set_model("claude-sonnet-5-5").unwrap();

    let id = agent.session_id().to_string();
    let saved = Session::load(&id).unwrap();
    restore_home(previous);
    assert_eq!(provider.reasoning_effort().as_deref(), Some("medium"));
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("medium"));
    assert_eq!(saved.model.as_deref(), Some("claude-sonnet-5-5"));
    assert_eq!(saved.reasoning_effort.as_deref(), Some("medium"));
}

#[tokio::test]
async fn model_switch_maps_unsupported_effort_to_nearest_level_and_saves_it() {
    let _guard = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = use_temp_home(&home);

    let (mut agent, provider) = effort_agent("claude-haiku-5-5", Some("xhigh"));
    agent.set_reasoning_effort("xhigh").unwrap();
    agent.set_model("claude-sonnet-5-5").unwrap();

    let id = agent.session_id().to_string();
    let saved = Session::load(&id).unwrap();
    assert_eq!(provider.reasoning_effort().as_deref(), Some("high"));
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("high"));
    assert_eq!(saved.reasoning_effort.as_deref(), Some("high"));

    // Switching back does not climb to the old xhigh: the mapped level is saved.
    agent.set_model("claude-haiku-5-5").unwrap();
    let saved_back = Session::load(&id).unwrap();
    restore_home(previous);
    assert_eq!(provider.reasoning_effort().as_deref(), Some("high"));
    assert_eq!(saved_back.reasoning_effort.as_deref(), Some("high"));
}

#[tokio::test]
async fn model_without_effort_control_keeps_saved_effort_for_later() {
    let _guard = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = use_temp_home(&home);

    let (mut agent, provider) = effort_agent("claude-haiku-5-5", Some("xhigh"));
    agent.set_reasoning_effort("high").unwrap();
    agent.set_model("gpt-x").unwrap();

    let id = agent.session_id().to_string();
    let while_unsupported = Session::load(&id).unwrap();
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("high"));
    assert_eq!(while_unsupported.reasoning_effort.as_deref(), Some("high"));

    agent.set_model("claude-haiku-5-5").unwrap();
    let back = Session::load(&id).unwrap();
    restore_home(previous);
    assert_eq!(provider.reasoning_effort().as_deref(), Some("high"));
    assert_eq!(agent.session.reasoning_effort.as_deref(), Some("high"));
    assert_eq!(back.reasoning_effort.as_deref(), Some("high"));
}
