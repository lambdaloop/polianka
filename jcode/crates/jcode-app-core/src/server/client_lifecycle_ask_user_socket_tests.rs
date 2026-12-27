//! `ask_user` prompts must reach the client that resumed or re-attached to a
//! live session, not only the client that originally created it.
//!
//! A TUI reconnect after a daemon reload resumes an existing session and gets
//! a different live `Agent`, so the per-connection stdin router has to be
//! re-pointed at the new connection. Without that, `ask_user` reports that no
//! interactive client is attached even though one is.
use super::*;
use serde_json::json;
use std::sync::atomic::AtomicUsize;

#[derive(Clone)]
struct AskUserProvider {
    calls: Arc<AtomicUsize>,
}

#[async_trait]
impl Provider for AskUserProvider {
    async fn complete(
        &self,
        _: &[Message],
        _: &[ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> Result<EventStream> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst);
        if call == 0 {
            let args = json!({
                "questions": [{
                    "question": "Which database?",
                    "options": [{"label": "Postgres"}, {"label": "SQLite"}],
                }],
                "intent": "ask the user which database to use",
            });
            return Ok(Box::pin(stream::iter([
                Ok(StreamEvent::ToolUseStart {
                    id: "call-ask-1".into(),
                    name: "ask_user".into(),
                }),
                Ok(StreamEvent::ToolInputDelta(args.to_string())),
                Ok(StreamEvent::ToolUseEnd),
                Ok(StreamEvent::MessageEnd {
                    stop_reason: Some("tool_use".into()),
                }),
            ])));
        }
        Ok(Box::pin(stream::iter([
            Ok(StreamEvent::TextDelta("asked".into())),
            Ok(StreamEvent::MessageEnd {
                stop_reason: Some("end_turn".into()),
            }),
        ])))
    }

    fn name(&self) -> &str {
        "ask-user-socket-test"
    }

    fn supports_compaction(&self) -> bool {
        false
    }

    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(self.clone())
    }
}

async fn send(writer: &mut crate::transport::WriteHalf, value: serde_json::Value) {
    writer
        .write_all(format!("{value}\n").as_bytes())
        .await
        .unwrap();
}

async fn receive(reader: &mut BufReader<crate::transport::ReadHalf>) -> ServerEvent {
    tokio::time::timeout(Duration::from_secs(10), async {
        let mut line = String::new();
        assert!(reader.read_line(&mut line).await.unwrap() > 0);
        serde_json::from_str(&line).unwrap()
    })
    .await
    .expect("daemon socket event timeout")
}

#[tokio::test]
async fn ask_user_prompt_reaches_the_client_that_resumed_the_session() {
    let _lock = crate::storage::lock_test_env();
    let home = IsolatedReloadRecoveryEnv::new();
    let provider = AskUserProvider {
        calls: Arc::new(AtomicUsize::new(0)),
    };
    let sessions: SessionAgents =
        Arc::new(crate::server::SessionManager::from_agents(HashMap::new()));
    let global_session_id = Arc::new(RwLock::new(String::new()));
    let client_count = Arc::new(RwLock::new(0usize));
    let client_connections = Arc::new(RwLock::new(HashMap::new()));
    let swarm_members = Arc::new(RwLock::new(HashMap::new()));
    let swarms_by_id = Arc::new(RwLock::new(HashMap::new()));
    let shared_context = Arc::new(RwLock::new(HashMap::new()));
    let swarm_plans = Arc::new(RwLock::new(HashMap::new()));
    let swarm_coordinators = Arc::new(RwLock::new(HashMap::new()));
    let file_touch = FileTouchService::new();
    let channel_subscriptions = Arc::new(RwLock::new(HashMap::new()));
    let channel_subscriptions_by_session = Arc::new(RwLock::new(HashMap::new()));
    let client_debug_state = Arc::new(RwLock::new(ClientDebugState::default()));
    let (debug_response_tx, _) = broadcast::channel(8);
    let event_history = Arc::new(RwLock::new(std::collections::VecDeque::new()));
    let event_counter = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let (swarm_event_tx, _) = broadcast::channel(8);
    let (global_event_tx, _) = broadcast::channel(8);
    let global_is_processing = Arc::new(RwLock::new(false));
    let shutdown_signals = Arc::new(RwLock::new(HashMap::new()));
    let soft_interrupt_queues: SessionInterruptQueues = Arc::new(RwLock::new(HashMap::new()));
    let mcp_pool = Arc::new(crate::mcp::SharedMcpPool::from_default_config());
    let connect = || {
        let (server, client) = crate::transport::Stream::pair().unwrap();
        let task = tokio::spawn(handle_client(
            server,
            sessions.clone(),
            global_event_tx.clone(),
            Arc::new(provider.clone()),
            global_is_processing.clone(),
            global_session_id.clone(),
            client_count.clone(),
            client_connections.clone(),
            swarm_members.clone(),
            swarms_by_id.clone(),
            shared_context.clone(),
            swarm_plans.clone(),
            swarm_coordinators.clone(),
            file_touch.clone(),
            channel_subscriptions.clone(),
            channel_subscriptions_by_session.clone(),
            client_debug_state.clone(),
            debug_response_tx.clone(),
            event_history.clone(),
            event_counter.clone(),
            swarm_event_tx.clone(),
            "jcode-test".into(),
            "test".into(),
            mcp_pool.clone(),
            shutdown_signals.clone(),
            soft_interrupt_queues.clone(),
            AwaitMembersRuntime::default(),
            SwarmMutationRuntime::default(),
        ));
        let (reader, writer) = client.into_split();
        (task, BufReader::new(reader), writer)
    };

    // The interactive client that owns the session first.
    let (original_task, mut original_reader, mut original_writer) = connect();
    send(
        &mut original_writer,
        json!({"type":"subscribe","id":1,"working_dir":home._home.path(),"supports_ask_user":true}),
    )
    .await;
    while !matches!(
        receive(&mut original_reader).await,
        ServerEvent::Done { id: 1 }
    ) {}
    let session_id = sessions.read().await.keys().next().unwrap().clone();

    // Disconnect it, as a TUI reconnect does, and resume the live session from
    // a brand-new connection that is the only one left to answer prompts.
    original_task.abort();
    let _ = original_task.await;
    let (resumed_task, mut resumed_reader, mut resumed_writer) = connect();
    send(
        &mut resumed_writer,
        json!({
            "type":"subscribe",
            "id":10,
            "target_session_id":session_id,
            "working_dir":home._home.path(),
            "supports_ask_user":true,
        }),
    )
    .await;
    while !matches!(
        receive(&mut resumed_reader).await,
        ServerEvent::Done { id: 10 }
    ) {}

    send(
        &mut resumed_writer,
        json!({"type":"message","id":11,"content":"pick a database"}),
    )
    .await;

    let request_id = loop {
        match turn_payload(receive(&mut resumed_reader).await) {
            ServerEvent::StdinRequest {
                request_id,
                questions,
                ..
            } if !questions.is_empty() => {
                assert_eq!(questions[0].question, "Which database?");
                assert_eq!(questions[0].options.len(), 2);
                break request_id;
            }
            ServerEvent::Error { message, .. } => panic!("unexpected error: {message}"),
            _ => {}
        }
    };
    send(
        &mut resumed_writer,
        json!({
            "type":"stdin_response",
            "id":12,
            "request_id":request_id,
            "input":"",
            "answers":[{"selected_option_ids":["2"]}],
        }),
    )
    .await;
    loop {
        match turn_payload(receive(&mut resumed_reader).await) {
            ServerEvent::Error { message, .. } => panic!("unexpected error: {message}"),
            ServerEvent::Done { id: 11, .. } => break,
            _ => {}
        }
    }
    assert_eq!(provider.calls.load(Ordering::SeqCst), 2);

    resumed_task.abort();
    let _ = resumed_task.await;
}
