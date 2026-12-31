use super::*;

#[derive(Clone)]
struct OtherProfileProvider;

#[async_trait::async_trait]
impl Provider for OtherProfileProvider {
    async fn complete(
        &self,
        _: &[Message],
        _: &[ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> Result<EventStream> {
        anyhow::bail!("complete is not used in catalog fallback tests")
    }

    fn name(&self) -> &str {
        "openrouter"
    }

    fn display_name(&self) -> String {
        "OpenCode Go".to_string()
    }

    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(self.clone())
    }

    fn model(&self) -> String {
        "deepseek-v4.1-flash".to_string()
    }

    fn available_models_display(&self) -> Vec<String> {
        vec![
            "deepseek-v4.1-flash".to_string(),
            "opencode-go-only-model".to_string(),
        ]
    }

    fn available_service_tiers(&self) -> Vec<&'static str> {
        vec!["priority", "flex"]
    }

    fn service_tier(&self) -> Option<String> {
        Some("flex".to_string())
    }

    fn reasoning_effort(&self) -> Option<String> {
        Some("low".to_string())
    }

    fn oauth_account_label(&self) -> Option<String> {
        Some("opencode-team".to_string())
    }
}

#[tokio::test]
async fn busy_catalog_fallback_uses_persisted_session_provider_not_connection_template() {
    let _guard = crate::storage::lock_test_env();
    let temp_home = tempfile::TempDir::new().expect("create temp home");
    let prev_home = std::env::var_os("JCODE_HOME");
    crate::env::set_var("JCODE_HOME", temp_home.path());

    let session_id = "session_busy_catalog_profile_mismatch";
    let mut session = crate::session::Session::create_with_id(
        session_id.to_string(),
        None,
        Some("busy catalog profile mismatch".to_string()),
    );
    session.provider_key = Some("openai-compatible:architect".to_string());
    session.route_api_method = Some("openai-compatible:architect".to_string());
    session.model = Some("deepseek-v4.1-flash-1214".to_string());
    session.reasoning_effort = Some("session-high".to_string());
    session.save().expect("save session");

    let template_provider: Arc<dyn Provider> = Arc::new(OtherProfileProvider);
    let session_provider: Arc<dyn Provider> = Arc::new(OtherProfileProvider);
    let agent = Arc::new(Mutex::new(Agent::new_with_session(
        session_provider,
        Registry::empty(),
        session.clone(),
        None,
    )));
    let busy_guard = agent.lock().await;

    let (stream_a, mut stream_b) = crate::transport::stream_pair().expect("stream pair");
    let (_reader_a, writer_a) = stream_a.into_split();
    let writer = Arc::new(Mutex::new(writer_a));

    tokio::time::timeout(
        std::time::Duration::from_millis(100),
        handle_get_model_catalog(44, session_id, &agent, &template_provider, &writer),
    )
    .await
    .expect("model catalog must not wait for busy agent mutex")
    .expect("model catalog fallback should write history event");

    drop(busy_guard);
    drop(writer);

    let mut bytes = Vec::new();
    stream_b
        .read_to_end(&mut bytes)
        .await
        .expect("read model catalog event bytes");
    let mut cursor = std::io::Cursor::new(bytes);
    let mut line = String::new();
    cursor.read_line(&mut line).expect("read first line");
    let event: crate::protocol::ServerEvent =
        serde_json::from_str(line.trim()).expect("decode model catalog event");

    match event {
        crate::protocol::ServerEvent::History {
            provider_name,
            provider_model,
            available_models,
            available_model_routes,
            available_service_tiers,
            service_tier,
            reasoning_effort,
            provider_oauth_account_label,
            resolved_credential,
            ..
        } => {
            assert_eq!(provider_name.as_deref(), Some("Architect Inference"));
            assert_eq!(provider_model.as_deref(), Some("deepseek-v4.1-flash-1214"));
            assert!(
                available_models.is_empty(),
                "must not advertise the connection template's models for a different session provider"
            );
            assert!(
                available_model_routes.is_empty(),
                "must not advertise the connection template's routes for a different session provider"
            );
            assert_eq!(available_service_tiers, Some(Vec::new()));
            assert_eq!(service_tier, None);
            assert_eq!(reasoning_effort.as_deref(), Some("session-high"));
            assert_eq!(provider_oauth_account_label, None);
            assert_eq!(resolved_credential, None);
        }
        other => panic!("expected history event, got {:?}", other),
    }

    if let Some(prev_home) = prev_home {
        crate::env::set_var("JCODE_HOME", prev_home);
    } else {
        crate::env::remove_var("JCODE_HOME");
    }
}

#[tokio::test]
async fn handle_get_model_catalog_does_not_wait_for_busy_agent_lock() {
    for tier in [Some("priority"), Some("flex"), None] {
        assert_model_catalog_service_tier(tier, true).await;
    }
}

#[tokio::test]
async fn handle_get_model_catalog_preserves_live_service_tier() {
    for tier in [Some("priority"), Some("flex"), None] {
        assert_model_catalog_service_tier(tier, false).await;
    }
}

#[expect(
    clippy::await_holding_lock,
    reason = "test intentionally keeps the agent busy lock held to exercise model-catalog fallback"
)]
async fn assert_model_catalog_service_tier(tier: Option<&'static str>, busy: bool) {
    let _guard = crate::storage::lock_test_env();
    let temp_home = tempfile::TempDir::new().expect("create temp home");
    let prev_home = std::env::var_os("JCODE_HOME");
    crate::env::set_var("JCODE_HOME", temp_home.path());

    let session_id = "session_busy_model_catalog_fallback";
    let mut session = crate::session::Session::create_with_id(
        session_id.to_string(),
        None,
        Some("busy model catalog".to_string()),
    );
    session.model = Some("persisted-model".to_string());
    session.save().expect("save session");

    let provider: Arc<dyn Provider> = Arc::new(MockProvider(tier));
    let agent = Arc::new(Mutex::new(Agent::new_with_session(
        provider.clone(),
        Registry::empty(),
        session.clone(),
        None,
    )));
    let busy_guard = if busy { Some(agent.lock().await) } else { None };

    let (stream_a, mut stream_b) = crate::transport::stream_pair().expect("stream pair");
    let (_reader_a, writer_a) = stream_a.into_split();
    let writer = Arc::new(Mutex::new(writer_a));

    tokio::time::timeout(
        std::time::Duration::from_millis(100),
        handle_get_model_catalog(43, session_id, &agent, &provider, &writer),
    )
    .await
    .expect("model catalog must not wait for busy agent mutex")
    .expect("model catalog fallback should write history event");

    drop(busy_guard);
    drop(writer);

    let mut bytes = Vec::new();
    stream_b
        .read_to_end(&mut bytes)
        .await
        .expect("read model catalog event bytes");
    let mut cursor = std::io::Cursor::new(bytes);
    let mut line = String::new();
    cursor.read_line(&mut line).expect("read first line");
    let event: crate::protocol::ServerEvent =
        serde_json::from_str(line.trim()).expect("decode model catalog event");

    match event {
        crate::protocol::ServerEvent::History {
            id,
            session_id: returned_session_id,
            provider_name,
            provider_model,
            service_tier,
            available_service_tiers,
            reasoning_effort,
            provider_oauth_account_label,
            ..
        } => {
            assert_eq!(id, 43);
            assert_eq!(
                provider_oauth_account_label.as_deref(),
                tier.map(|_| "daemon-work")
            );
            assert_eq!(returned_session_id, session_id);
            assert_eq!(provider_name.as_deref(), Some("Mock Profile"));
            assert_eq!(
                provider_model.as_deref(),
                Some(if busy {
                    "persisted-model"
                } else {
                    "mock-model"
                })
            );
            assert_eq!(service_tier.as_deref(), tier);
            assert_eq!(
                available_service_tiers,
                Some(if tier.is_some() {
                    vec!["priority".to_string(), "flex".to_string()]
                } else {
                    Vec::new()
                })
            );
            assert_eq!(reasoning_effort.as_deref(), Some("high"));
        }
        other => panic!("expected history event, got {:?}", other),
    }

    if let Some(prev_home) = prev_home {
        crate::env::set_var("JCODE_HOME", prev_home);
    } else {
        crate::env::remove_var("JCODE_HOME");
    }
}
