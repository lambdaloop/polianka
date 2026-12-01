use super::*;
use crate::session::StoredDisplayRole;
use async_trait::async_trait;

#[derive(Clone)]
struct IdleProvider;

#[async_trait]
impl Provider for IdleProvider {
    async fn complete(
        &self,
        _: &[Message],
        _: &[ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> Result<crate::provider::EventStream> {
        anyhow::bail!("not used")
    }
    fn name(&self) -> &str {
        "test"
    }
    fn model(&self) -> String {
        "test-model".into()
    }
    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(self.clone())
    }
}

#[tokio::test]
async fn echoed_external_wake_notice_is_stored_as_system_entry() {
    let _home = crate::auth::test_sandbox::AuthTestSandbox::new().unwrap();
    let provider: Arc<dyn Provider> = Arc::new(IdleProvider);
    let registry = Registry::new(provider.clone()).await;
    let mut agent = Agent::new(provider, registry);
    let session_id = agent.session_id().to_string();
    let notice = "Agent owl finished their work and is ready for more.\n\nLane plan:\nPhase 1 · x: 1/1 completed\n\nFinal response:\nDone.";
    crate::external_wake_notices::record(&session_id, notice);

    agent
        .append_user_context_message(notice, Vec::new())
        .expect("append echoed notice");
    let stored = agent.session.messages.last().expect("stored notice");
    assert_eq!(stored.role, Role::User, "model still receives the notice");
    assert_eq!(stored.display_role, Some(StoredDisplayRole::System));

    // The same text sent again by the user stays a user message.
    agent
        .append_user_context_message(notice, Vec::new())
        .expect("append user message");
    assert_eq!(agent.session.messages.last().unwrap().display_role, None);
}
