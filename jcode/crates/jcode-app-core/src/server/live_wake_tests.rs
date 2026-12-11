use super::super::background_tasks::dispatch_swarm_worker_report;
use super::super::state::queue_soft_interrupt_for_session;
use super::*;
use crate::bus::SwarmWorkerReported;
use crate::message::{Message, ToolDefinition};
use crate::provider::{EventStream, Provider};
use crate::server::SessionInterruptQueues;
use crate::tool::Registry;
use jcode_agent_runtime::{InterruptSignal, SoftInterruptSource};
use std::time::Instant;
use tokio::sync::mpsc;
use tokio::time::{Duration, timeout};

struct WakeProvider;

#[async_trait::async_trait]
impl Provider for WakeProvider {
    async fn complete(
        &self,
        _: &[Message],
        _: &[ToolDefinition],
        _: &str,
        _: Option<&str>,
    ) -> anyhow::Result<EventStream> {
        Ok(Box::pin(futures::stream::iter(vec![
            Ok(crate::message::StreamEvent::TextDelta("done".into())),
            Ok(crate::message::StreamEvent::MessageEnd {
                stop_reason: Some("end_turn".into()),
            }),
        ])))
    }
    fn name(&self) -> &str {
        "mock"
    }
    fn fork(&self) -> Arc<dyn Provider> {
        Arc::new(Self)
    }
}

/// A member whose client channel is already closed and which is not headless:
/// no live turn can be started for it.
fn undrivable_member(session_id: &str) -> SwarmMember {
    let (event_tx, event_rx) = mpsc::unbounded_channel();
    drop(event_rx);
    SwarmMember {
        session_id: session_id.to_string(),
        event_tx,
        event_txs: HashMap::new(),
        working_dir: None,
        swarm_id: None,
        swarm_enabled: false,
        status: "ready".to_string(),
        detail: None,
        task_label: None,
        friendly_name: Some("otter".to_string()),
        report_back_to_session_id: None,
        latest_completion_report: None,
        role: "agent".to_string(),
        joined_at: Instant::now(),
        last_status_change: Instant::now(),
        is_headless: false,
        output_tail: None,
        todo_progress: None,
        todo_items: Vec::new(),
        runtime: crate::protocol::SwarmMemberRuntime::default(),
    }
}

async fn queued_texts(queues: &SessionInterruptQueues, session_id: &str) -> Vec<String> {
    let queue = queues.read().await.get(session_id).cloned();
    queue
        .map(|queue| {
            queue
                .lock()
                .unwrap()
                .iter()
                .map(|message| message.content.clone())
                .collect()
        })
        .unwrap_or_default()
}

/// One coordinator session with its agent, queue and swarm state wired the way
/// the server holds them. The session starts with no client attached.
struct WakeFixture {
    session_id: String,
    agent: Arc<Mutex<Agent>>,
    sessions: SessionAgents,
    queues: SessionInterruptQueues,
    members: Arc<RwLock<HashMap<String, SwarmMember>>>,
    swarms_by_id: Arc<RwLock<HashMap<String, HashSet<String>>>>,
    event_history: Arc<RwLock<VecDeque<SwarmEvent>>>,
    event_counter: Arc<AtomicU64>,
    swarm_tx: broadcast::Sender<SwarmEvent>,
}

impl WakeFixture {
    async fn new() -> Self {
        let provider: Arc<dyn Provider> = Arc::new(WakeProvider);
        let registry = Registry::new(provider.clone()).await;
        let agent = Arc::new(Mutex::new(Agent::new(provider, registry)));
        let session_id = agent.lock().await.session_id().to_string();
        let sessions = Arc::new(crate::server::session_manager::SessionManager::from_agents(
            HashMap::from([(session_id.clone(), agent.clone())]),
        ));
        let members = Arc::new(RwLock::new(HashMap::from([(
            session_id.clone(),
            undrivable_member(&session_id),
        )])));
        let (swarm_tx, _) = broadcast::channel(8);
        Self {
            session_id,
            agent,
            sessions,
            queues: Arc::new(RwLock::new(HashMap::new())),
            members,
            swarms_by_id: Arc::new(RwLock::new(HashMap::new())),
            event_history: Arc::new(RwLock::new(VecDeque::new())),
            event_counter: Arc::new(AtomicU64::new(0)),
            swarm_tx,
        }
    }

    fn swarm(&self) -> LiveTurnSwarmContext {
        LiveTurnSwarmContext::new(
            &self.members,
            &self.swarms_by_id,
            &self.event_history,
            &self.event_counter,
            &self.swarm_tx,
        )
    }

    async fn hold(&self, text: &str) -> bool {
        queue_soft_interrupt_for_session(
            &self.session_id,
            text.to_string(),
            false,
            SoftInterruptSource::BackgroundTask,
            &self.queues,
            &self.sessions,
        )
        .await
    }

    async fn redeliver(&self) -> bool {
        redeliver_held_wakes(&self.session_id, &self.sessions, &self.queues, self.swarm()).await
    }

    /// Attach a client by giving the member an open channel. The receiver is
    /// returned so the caller keeps it alive for the test.
    async fn attach(&self) -> mpsc::UnboundedReceiver<crate::protocol::ServerEvent> {
        let (tx, rx) = mpsc::unbounded_channel();
        self.members
            .write()
            .await
            .get_mut(&self.session_id)
            .expect("member is registered")
            .event_tx = tx;
        rx
    }

    async fn held(&self) -> Vec<String> {
        queued_texts(&self.queues, &self.session_id).await
    }

    /// A started turn holds the agent lock until it finishes.
    async fn settle(&self) -> tokio::sync::MutexGuard<'_, Agent> {
        timeout(Duration::from_secs(5), self.agent.lock())
            .await
            .expect("the started turn should release the agent")
    }
}

#[tokio::test]
async fn worker_report_to_idle_coordinator_without_drivable_member_is_queued_not_dropped() {
    let provider: Arc<dyn Provider> = Arc::new(WakeProvider);
    let registry = Registry::new(provider.clone()).await;
    let agent = Arc::new(Mutex::new(Agent::new(provider, registry)));
    let session_id = agent.lock().await.session_id().to_string();
    let sessions = Arc::new(crate::server::session_manager::SessionManager::from_agents(
        HashMap::from([(session_id.clone(), agent.clone())]),
    ));
    let queues: SessionInterruptQueues = Arc::new(RwLock::new(HashMap::new()));
    let members = Arc::new(RwLock::new(HashMap::from([(
        session_id.clone(),
        undrivable_member(&session_id),
    )])));
    let swarms_by_id = Arc::new(RwLock::new(HashMap::new()));
    let event_history = Arc::new(RwLock::new(VecDeque::new()));
    let event_counter = Arc::new(AtomicU64::new(0));
    let (swarm_tx, _) = broadcast::channel(8);
    let swarm = LiveTurnSwarmContext::new(
        &members,
        &swarms_by_id,
        &event_history,
        &event_counter,
        &swarm_tx,
    );
    let event = SwarmWorkerReported {
        session_id: session_id.clone(),
        worker_session_id: "worker-otter".to_string(),
        notification: "Worker otter reported: tests are green.".to_string(),
    };

    dispatch_swarm_worker_report(&event, &sessions, &queues, swarm).await;

    let texts = queued_texts(&queues, &session_id).await;
    assert_eq!(
        texts.len(),
        1,
        "the worker report must wait in the coordinator's queue, not be dropped: {texts:?}"
    );
    assert!(texts[0].contains("Worker otter reported"));
}

#[tokio::test]
async fn attach_delivers_notice_held_for_idle_coordinator_in_one_turn() {
    let fixture = WakeFixture::new().await;
    assert!(
        fixture
            .hold("Worker otter reported: tests are green.")
            .await,
        "the notice waits in the queue while nothing can drive the session"
    );
    let _client = fixture.attach().await;

    assert!(
        fixture.redeliver().await,
        "an attach must start a turn that carries the held notice"
    );
    assert!(
        fixture.held().await.is_empty(),
        "the notice leaves the queue once a turn carries it"
    );
    let agent = fixture.settle().await;
    assert!(
        agent
            .messages()
            .iter()
            .any(|message| message.content_preview().contains("Worker otter reported")),
        "the started turn must carry the held notice in its messages"
    );
}

#[tokio::test]
async fn attach_with_nothing_held_starts_no_turn() {
    let fixture = WakeFixture::new().await;
    let _client = fixture.attach().await;
    let before = fixture.agent.lock().await.message_count();

    assert!(
        !fixture.redeliver().await,
        "with nothing held, an attach starts no turn"
    );
    assert_eq!(
        fixture.agent.lock().await.message_count(),
        before,
        "no turn means no new messages"
    );
}

#[tokio::test]
async fn two_attaches_deliver_held_notice_exactly_once() {
    let fixture = WakeFixture::new().await;
    assert!(
        fixture
            .hold("Worker otter reported: tests are green.")
            .await
    );
    let _client = fixture.attach().await;

    let (first, second) = tokio::join!(fixture.redeliver(), fixture.redeliver());
    assert_eq!(
        usize::from(first) + usize::from(second),
        1,
        "two concurrent attaches must start one turn, got first={first} second={second}"
    );
    let agent = fixture.settle().await;
    let copies = agent
        .messages()
        .iter()
        .filter(|message| message.content_preview().contains("Worker otter reported"))
        .count();
    assert_eq!(
        copies, 1,
        "the notice must reach the transcript exactly once"
    );
    drop(agent);
    assert!(
        !fixture.redeliver().await,
        "a later attach finds nothing held"
    );
}

#[tokio::test]
async fn attach_leaves_notice_for_running_turn_to_drain() {
    let fixture = WakeFixture::new().await;
    assert!(
        fixture
            .hold("Worker otter reported: tests are green.")
            .await
    );
    let _client = fixture.attach().await;
    let _active = crate::turn_cancel_registry::register_active_turn(
        &fixture.session_id,
        InterruptSignal::new(),
    );

    assert!(
        !fixture.redeliver().await,
        "a session with an active turn drains its own queue at turn boundaries"
    );
    assert_eq!(
        fixture.held().await.len(),
        1,
        "the held notice must stay queued for the running turn"
    );
}
