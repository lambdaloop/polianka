//! Link from the jcode Rust server to its jcode Elixir supervisor (channel A
//! of supervisor protocol v1, `protocol/supervisor.v1.schema.json`).
//!
//! The supervisor starts the server with `JCODE_SUPERVISOR_SOCK` (unix socket
//! path), `JCODE_GENERATION` and, after a reload, `JCODE_RELOAD_TOKEN`. When
//! `JCODE_SUPERVISOR_SOCK` is unset every function here is a no-op and the
//! server behaves exactly as an unsupervised server.
//!
//! Wire handling stays off the agent loop: one reader task answers `ping`
//! immediately and routes responses by id to their waiters, and one writer
//! task owns the write half. Losing the supervisor after the handshake runs
//! the disconnect hook, which drives the server's normal SIGTERM shutdown.

use std::path::PathBuf;
use std::time::Duration;

/// Hello handshake timeout. A supervised server must not run unsupervised.
pub const HELLO_TIMEOUT: Duration = Duration::from_secs(10);
/// `reload.begin` timeout.
pub const RELOAD_BEGIN_TIMEOUT: Duration = Duration::from_secs(5);
/// `task.start` / `task.cancel` / `task.list` timeout.
pub const TASK_REQUEST_TIMEOUT: Duration = Duration::from_secs(10);
/// Best-effort `server.shutdown` timeout.
pub const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(1);
/// After a supervisor disconnect, force the exit if graceful shutdown stalls.
pub const DISCONNECT_FORCE_EXIT_AFTER: Duration = Duration::from_secs(4);

pub const ENV_SOCK: &str = "JCODE_SUPERVISOR_SOCK";
pub const ENV_GENERATION: &str = "JCODE_GENERATION";
pub const ENV_RELOAD_TOKEN: &str = "JCODE_RELOAD_TOKEN";
#[cfg(unix)]
const ENV_SUPERVISOR_PID: &str = "JCODE_SUPERVISOR_PID";

pub use jcode_supervisor_protocol::{
    CancelSignal, DeliverReq, DeliverResult, ScheduleCreateReq, ScheduleCreateRes,
    SessionCloseReason, SessionStopReason, SessionUpdateReq, ShutdownReason, TaskCommand,
    TaskFiles, TaskListReq, TaskStartReq, TaskStartRes, TaskState, TaskStatus,
};

/// `schedule.create` / `schedule.cancel` timeout.
pub const SCHEDULE_REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

/// Outcome of a `schedule_fired` delivery once the server tried to claim
/// the schedule.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScheduleFireResult {
    /// The item was claimed from the queue; its delivery is running.
    Accepted,
    /// No direct-delivery item with that id is queued (fired, cancelled
    /// or delivered already): nothing to do.
    Duplicate,
}

/// Server-side handler for `deliver` kind `schedule_fired`. Gets the
/// schedule id, claims the queued item and starts its delivery. `Err` means
/// the claim itself failed (queue unreadable); the supervisor keeps the
/// event and retries.
pub type ScheduleFireHandler = std::sync::Arc<
    dyn Fn(
            String,
        ) -> std::pin::Pin<
            Box<dyn std::future::Future<Output = Result<ScheduleFireResult, String>> + Send>,
        > + Send
        + Sync,
>;

/// Process-wide `schedule_fired` handler. Installed by the server before it
/// connects, so a fire that arrives right after `hello` finds it.
static SCHEDULE_FIRE_HANDLER: std::sync::Mutex<Option<ScheduleFireHandler>> =
    std::sync::Mutex::new(None);

/// Installs the process-wide `schedule_fired` handler (used by every link
/// that has no handler of its own).
pub fn set_schedule_fire_handler(handler: ScheduleFireHandler) {
    *SCHEDULE_FIRE_HANDLER
        .lock()
        .unwrap_or_else(|e| e.into_inner()) = Some(handler);
}

fn global_schedule_fire_handler() -> Option<ScheduleFireHandler> {
    SCHEDULE_FIRE_HANDLER
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
}

/// The `schedule.create` body for a queued item, `None` for an ambient item
/// (those stay with the ambient cycle). Only one-shot `at` schedules exist
/// on the Rust side.
pub fn schedule_create_req(item: &crate::ambient::ScheduledItem) -> Option<ScheduleCreateReq> {
    use crate::ambient::{Priority as AmbientPriority, ScheduleTarget as AmbientTarget};
    use jcode_supervisor_protocol::{Priority, ScheduleTarget};
    let (target, session_id) = match &item.target {
        AmbientTarget::Ambient => return None,
        AmbientTarget::Session { session_id } => (ScheduleTarget::Resume, session_id.clone()),
        AmbientTarget::Spawn { parent_session_id } => {
            (ScheduleTarget::Spawn, parent_session_id.clone())
        }
    };
    let priority = match item.priority {
        AmbientPriority::Low => Priority::Low,
        AmbientPriority::Normal => Priority::Normal,
        AmbientPriority::High => Priority::High,
    };
    Some(ScheduleCreateReq {
        session_id,
        schedule_id: item.id.clone(),
        at: Some(
            item.scheduled_for
                .to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        ),
        every: None,
        task: item
            .task_description
            .clone()
            .unwrap_or_else(|| item.context.clone()),
        target,
        priority,
    })
}

/// Server-side handler for the supervisor's `session.stop` request. Gets the
/// session id and reason, stops the session, and resolves to whether a live
/// session or swarm member was found and stopped.
pub type StopSessionHandler = std::sync::Arc<
    dyn Fn(
            String,
            SessionStopReason,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = bool> + Send>>
        + Send
        + Sync,
>;

/// Server-side check whether a completion for this session would reach
/// anyone now. Gets the session id and whether the event wakes the session.
/// Unset means "yes" (only the open-session check applies).
pub type ReceiverCheck = std::sync::Arc<
    dyn Fn(String, bool) -> std::pin::Pin<Box<dyn std::future::Future<Output = bool> + Send>>
        + Send
        + Sync,
>;

use crate::background::{
    BackgroundTaskManager, SupervisedFinalize, SupervisedTaskOutcome, SupervisedTaskState,
};

/// Parses a `deliver` `task_done` payload `{task_id, state, exit_code,
/// duration_ms, tail}` into the task id and its outcome.
pub fn task_done_outcome(
    payload: &serde_json::Map<String, serde_json::Value>,
) -> Result<(String, SupervisedTaskOutcome), String> {
    let task_id = payload
        .get("task_id")
        .and_then(|v| v.as_str())
        .filter(|id| !id.is_empty())
        .ok_or("task_done payload has no task_id")?
        .to_string();
    let state = match payload.get("state").and_then(|v| v.as_str()) {
        Some("completed") => SupervisedTaskState::Completed,
        Some("failed") => SupervisedTaskState::Failed,
        Some("cancelled") => SupervisedTaskState::Cancelled,
        Some("timed_out") => SupervisedTaskState::TimedOut,
        other => return Err(format!("task_done payload has bad state {other:?}")),
    };
    let exit_code = payload
        .get("exit_code")
        .and_then(|v| v.as_i64())
        .and_then(|code| i32::try_from(code).ok());
    let duration_ms = payload.get("duration_ms").and_then(|v| v.as_u64());
    let tail = payload
        .get("tail")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    Ok((
        task_id,
        SupervisedTaskOutcome {
            state,
            exit_code,
            duration_ms,
            tail,
        },
    ))
}

/// Applies a `task_done` delivery to the background task's status file:
/// a terminal file means a redelivery (`duplicate`), a missing file means
/// no session here owns the task (`session_gone`).
pub async fn apply_task_done(
    manager: &BackgroundTaskManager,
    task_id: &str,
    outcome: &SupervisedTaskOutcome,
) -> DeliverResult {
    match manager.finalize_supervised_task(task_id, outcome).await {
        SupervisedFinalize::Finalized(_) => DeliverResult::Accepted,
        SupervisedFinalize::AlreadyTerminal(_) => DeliverResult::Duplicate,
        SupervisedFinalize::Missing => DeliverResult::SessionGone,
    }
}

/// Applies a `task_done` delivery that a [`ForegroundWatch`] handed back
/// after its task's status file was written.
pub async fn apply_delivery(
    manager: &BackgroundTaskManager,
    deliver: &DeliverReq,
) -> DeliverResult {
    match task_done_outcome(&deliver.payload) {
        Ok((task_id, outcome)) => apply_task_done(manager, &task_id, &outcome).await,
        Err(error) => {
            crate::logging::warn(&format!("Ignoring bad supervisor task_done: {error}"));
            DeliverResult::Duplicate
        }
    }
}

/// Supervisor settings handed over through the environment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SupervisorConfig {
    pub socket: PathBuf,
    pub generation: u64,
    pub reload_token: Option<String>,
}

impl SupervisorConfig {
    pub fn from_env() -> Option<Self> {
        Self::from_values(
            std::env::var_os(ENV_SOCK),
            std::env::var(ENV_GENERATION).ok(),
            std::env::var(ENV_RELOAD_TOKEN).ok(),
        )
    }

    /// `None` when no (non-empty) socket path is given. A missing or invalid
    /// generation counts as 0, an empty reload token as absent.
    pub fn from_values(
        socket: Option<std::ffi::OsString>,
        generation: Option<String>,
        reload_token: Option<String>,
    ) -> Option<Self> {
        let socket = socket.filter(|s| !s.is_empty())?;
        let generation = generation
            .and_then(|g| g.trim().parse::<u64>().ok())
            .unwrap_or(0);
        let reload_token = reload_token.filter(|t| !t.trim().is_empty());
        Some(Self {
            socket: PathBuf::from(socket),
            generation,
            reload_token,
        })
    }
}

/// Server state reported in `hello`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HelloInfo {
    pub build_id: String,
    pub sessions: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkError {
    /// No supervisor link (unsupervised server).
    NotSupervised,
    /// The link is closed or closed while waiting.
    Closed,
    Timeout,
    /// The supervisor answered with an error response.
    Rejected {
        code: String,
        message: String,
    },
    Protocol(String),
    Io(String),
}

impl std::fmt::Display for LinkError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotSupervised => write!(f, "server is not supervised"),
            Self::Closed => write!(f, "supervisor link closed"),
            Self::Timeout => write!(f, "supervisor did not answer in time"),
            Self::Rejected { code, message } => {
                write!(f, "supervisor rejected the request ({code}): {message}")
            }
            Self::Protocol(message) => write!(f, "supervisor protocol error: {message}"),
            Self::Io(message) => write!(f, "supervisor socket error: {message}"),
        }
    }
}

impl std::error::Error for LinkError {}

#[cfg(unix)]
pub use link::{DisconnectHook, ForegroundWatch, SupervisorLink};

#[cfg(unix)]
mod link {
    use super::*;
    use jcode_supervisor_protocol::{
        DeliverKind, DeliverRes, Empty, ErrorCode, Frame, HelloReq, HelloRes, HelloRustReq,
        HelloRustRes, LineBuffer, ReloadBeginReq, ReloadCancelReq, Request, RequestBody, Response,
        ResponseBody, ScheduleCancelReq, ScheduleFiredPayload, ServerShutdownReq, SessionCloseReq,
        SessionOpenReq, SessionStopRes, StartKind, TaskCancelReq, encode_line,
    };
    use serde_json::Value;
    use std::collections::{HashMap, HashSet};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::{Arc, Mutex};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::UnixStream;
    use tokio::sync::{mpsc, oneshot};

    /// Called once when the supervisor goes away after the handshake.
    pub type DisconnectHook = Box<dyn FnOnce() + Send + 'static>;

    type Reply = Result<Response, LinkError>;

    enum Waiter {
        Async(oneshot::Sender<Reply>),
        Blocking(std::sync::mpsc::SyncSender<Reply>),
        /// Fire-and-forget request: log an error response, drop the rest.
        Log(&'static str),
    }

    impl Waiter {
        fn deliver(self, reply: Reply) {
            match self {
                Waiter::Async(tx) => {
                    let _ = tx.send(reply);
                }
                Waiter::Blocking(tx) => {
                    let _ = tx.try_send(reply);
                }
                Waiter::Log(message_type) => {
                    if let Ok(response) = reply
                        && !response.ok
                    {
                        let detail = response
                            .error
                            .map(|e| format!("{}: {}", e.code.as_str(), e.message))
                            .unwrap_or_default();
                        crate::logging::warn(&format!(
                            "Supervisor rejected {message_type}: {detail}"
                        ));
                    }
                }
            }
        }
    }

    #[derive(Default)]
    struct Waiters {
        closed: bool,
        map: HashMap<String, Waiter>,
    }

    struct Inner {
        tx: mpsc::UnboundedSender<Vec<u8>>,
        waiters: Mutex<Waiters>,
        next_id: AtomicU64,
        /// Set before an intentional exit so a closing socket is not treated
        /// as a lost supervisor.
        expect_close: AtomicBool,
        hook: Mutex<Option<DisconnectHook>>,
        /// Background task manager that `deliver` finalizes tasks in.
        manager: &'static BackgroundTaskManager,
        /// Foreground commands waiting in-process for their `task_done`.
        foreground: Mutex<HashMap<String, oneshot::Sender<DeliverReq>>>,
        /// Stops a session on the supervisor's `session.stop`. Unset means
        /// nothing is stopped (`stopped: false`).
        stop_handler: Mutex<Option<StopSessionHandler>>,
        /// Sessions open here: the hello list plus this link's own
        /// `session.open` minus `session.close`. A wake for a session not in
        /// it is held by the supervisor until the session opens.
        open_sessions: Mutex<HashSet<String>>,
        /// Event ids of redeliveries whose completion event was published,
        /// so a repeated redelivery cannot wake the session twice.
        redelivered: Mutex<HashSet<String>>,
        /// cwd and parent of each session this link announced, so a held
        /// session can be announced again when a client attaches.
        open_info: Mutex<HashMap<String, (String, Option<String>)>>,
        /// Sessions with a held delivery; a client attaching to one of them
        /// re-sends `session.open` so the supervisor redelivers.
        held_sessions: Mutex<HashSet<String>>,
        /// Whether a completion would reach a client or live agent now.
        receiver_check: Mutex<Option<ReceiverCheck>>,
        /// Claims and delivers a fired schedule. Unset falls back to the
        /// process-wide handler.
        schedule_fire_handler: Mutex<Option<ScheduleFireHandler>>,
    }

    impl Inner {
        fn next_id(&self) -> String {
            format!("r-{}", self.next_id.fetch_add(1, Ordering::Relaxed) + 1)
        }

        /// Registers `waiter` and queues `body`. Never logs.
        fn send(&self, body: &RequestBody, waiter: Waiter) -> Result<String, LinkError> {
            let id = self.next_id();
            let frame =
                Frame::request(id.clone(), body).map_err(|e| LinkError::Protocol(e.to_string()))?;
            let line = encode_line(&frame).map_err(|e| LinkError::Protocol(e.to_string()))?;
            {
                let mut waiters = self.waiters.lock().unwrap_or_else(|e| e.into_inner());
                if waiters.closed {
                    return Err(LinkError::Closed);
                }
                waiters.map.insert(id.clone(), waiter);
            }
            if self.tx.send(line).is_err() {
                self.forget(&id);
                return Err(LinkError::Closed);
            }
            Ok(id)
        }

        fn forget(&self, id: &str) {
            let mut waiters = self.waiters.lock().unwrap_or_else(|e| e.into_inner());
            waiters.map.remove(id);
        }

        fn deliver(&self, response: Response) {
            let waiter = {
                let mut waiters = self.waiters.lock().unwrap_or_else(|e| e.into_inner());
                waiters.map.remove(&response.id)
            };
            if let Some(waiter) = waiter {
                waiter.deliver(Ok(response));
            }
        }

        /// Marks the link closed, fails pending waiters and runs the hook
        /// unless the close was expected.
        fn disconnected(&self, why: &str) {
            let pending = {
                let mut waiters = self.waiters.lock().unwrap_or_else(|e| e.into_inner());
                if waiters.closed {
                    return;
                }
                waiters.closed = true;
                std::mem::take(&mut waiters.map)
            };
            for (_, waiter) in pending {
                waiter.deliver(Err(LinkError::Closed));
            }
            if self.expect_close.load(Ordering::SeqCst) {
                return;
            }
            let hook = self.hook.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(hook) = hook {
                crate::logging::warn(&format!(
                    "Supervisor link lost ({why}); shutting the server down"
                ));
                hook();
            }
        }

        fn is_closed(&self) -> bool {
            self.waiters
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .closed
        }
    }

    /// A live, handshaken connection to the supervisor.
    #[derive(Clone)]
    pub struct SupervisorLink {
        inner: Arc<Inner>,
        hello: Arc<HelloRustRes>,
        /// The local records store and this link's modes, read once after
        /// the hello (`new` needs the supervisor's `records` cap).
        records: Option<Arc<super::records::Store>>,
        modes: super::records::Modes,
    }

    impl SupervisorLink {
        /// Connects, sends `hello` and waits for its answer. `on_disconnect`
        /// is armed only after a successful handshake.
        pub async fn connect(
            config: &SupervisorConfig,
            info: HelloInfo,
            on_disconnect: DisconnectHook,
        ) -> Result<Self, LinkError> {
            Self::connect_with_timeout(config, info, on_disconnect, HELLO_TIMEOUT).await
        }

        pub async fn connect_with_timeout(
            config: &SupervisorConfig,
            info: HelloInfo,
            on_disconnect: DisconnectHook,
            timeout: Duration,
        ) -> Result<Self, LinkError> {
            Self::connect_with_manager(
                config,
                info,
                on_disconnect,
                timeout,
                crate::background::global(),
            )
            .await
        }

        /// Like [`Self::connect_with_timeout`], finalizing delivered tasks
        /// in `manager` instead of the process-wide one.
        pub async fn connect_with_manager(
            config: &SupervisorConfig,
            info: HelloInfo,
            on_disconnect: DisconnectHook,
            timeout: Duration,
            manager: &'static BackgroundTaskManager,
        ) -> Result<Self, LinkError> {
            let stream = tokio::time::timeout(timeout, UnixStream::connect(&config.socket))
                .await
                .map_err(|_| LinkError::Timeout)?
                .map_err(|e| LinkError::Io(format!("{}: {e}", config.socket.display())))?;
            let (read_half, write_half) = stream.into_split();
            let (tx, rx) = mpsc::unbounded_channel();
            let inner = Arc::new(Inner {
                tx,
                waiters: Mutex::new(Waiters::default()),
                next_id: AtomicU64::new(0),
                expect_close: AtomicBool::new(false),
                hook: Mutex::new(None),
                manager,
                foreground: Mutex::new(HashMap::new()),
                stop_handler: Mutex::new(None),
                open_sessions: Mutex::new(info.sessions.iter().cloned().collect()),
                redelivered: Mutex::new(HashSet::new()),
                open_info: Mutex::new(HashMap::new()),
                held_sessions: Mutex::new(HashSet::new()),
                receiver_check: Mutex::new(None),
                schedule_fire_handler: Mutex::new(None),
            });
            tokio::spawn(writer_task(Arc::clone(&inner), write_half, rx));
            tokio::spawn(reader_task(Arc::clone(&inner), read_half));

            let start = if config.reload_token.is_some() {
                StartKind::Reload
            } else {
                StartKind::Fresh
            };
            let hello = RequestBody::Hello(HelloReq::Rust(HelloRustReq {
                pid: u64::from(std::process::id()),
                build_id: info.build_id,
                generation: config.generation,
                start,
                reload_token: config.reload_token.clone(),
                sessions: info.sessions,
                caps: vec![
                    jcode_supervisor_protocol::RECORDS_TASK_CAP.to_string(),
                    jcode_supervisor_protocol::RECORDS_SCHEDULE_CAP.to_string(),
                ],
            }));
            let result = request(&inner, &hello, timeout).await;
            let hello = match result.and_then(|r| expect_ok(r, "hello")) {
                Ok(Some(ResponseBody::Hello(HelloRes::Rust(hello)))) => hello,
                Ok(other) => {
                    close(&inner);
                    return Err(LinkError::Protocol(format!(
                        "unexpected hello response: {other:?}"
                    )));
                }
                Err(error) => {
                    close(&inner);
                    return Err(error);
                }
            };
            *inner.hook.lock().unwrap_or_else(|e| e.into_inner()) = Some(on_disconnect);
            // The supervisor may have gone away between the reply and arming.
            if inner.is_closed()
                && let Some(hook) = inner.hook.lock().unwrap_or_else(|e| e.into_inner()).take()
            {
                hook();
            }
            // Unit tests never touch the user's store: they pass their own
            // through `with_records`.
            let store = if cfg!(test) {
                None
            } else {
                tokio::task::spawn_blocking(super::records::shared)
                    .await
                    .ok()
                    .flatten()
            };
            Ok(Self {
                inner,
                hello: Arc::new(hello),
                records: None,
                modes: super::records::Modes::default(),
            }
            .with_records(store)
            .await)
        }

        /// Uses `store` for this link's records and reads its modes now
        /// (production passes the process store at connect; tests a temp
        /// one). `None`: every kind runs `old`.
        pub async fn with_records(mut self, store: Option<Arc<super::records::Store>>) -> Self {
            let granted = self.hello.granted.clone();
            self.modes = match &store {
                Some(s) => super::records::blocking(s, "modes", move |s| s.modes(&granted))
                    .await
                    .unwrap_or_default(),
                None => super::records::Modes::default(),
            };
            if self.modes.any_writes() {
                crate::logging::info(&format!(
                    "Supervisor records: task {:?}, schedule {:?}",
                    self.modes.task, self.modes.schedule
                ));
            }
            self.records = store;
            self
        }

        /// This link's records modes.
        pub fn records_modes(&self) -> super::records::Modes {
            self.modes
        }

        fn store_for(&self, mode: super::records::Mode) -> Option<&Arc<super::records::Store>> {
            self.records.as_ref().filter(|_| mode.writes())
        }

        /// Tells the supervisor a record changed (it also pulls on a timer).
        fn hint(&self, kind: &str, id: &str) {
            let body = RequestBody::RecordsHint(jcode_supervisor_protocol::RecordsHintReq {
                kind: kind.to_string(),
                id: id.to_string(),
            });
            let _ = self.inner.send(&body, Waiter::Log("records.hint"));
        }

        /// Polls `kind:id`'s `half` until `done` maps it to an answer, or
        /// the timeout passes.
        async fn await_row<T>(
            &self,
            store: &Arc<super::records::Store>,
            (kind, id, half): (&'static str, String, &'static str),
            timeout: Duration,
            done: impl Fn(&super::records::Row) -> Option<T>,
        ) -> Result<T, LinkError> {
            let until = tokio::time::Instant::now() + timeout;
            loop {
                let key = id.clone();
                let row = super::records::blocking(store, "poll", move |s| s.get(kind, &key, half))
                    .await
                    .flatten();
                if let Some(out) = row.as_ref().and_then(&done) {
                    return Ok(out);
                }
                if self.inner.is_closed() {
                    return Err(LinkError::Closed);
                }
                if tokio::time::Instant::now() >= until {
                    return Err(LinkError::Timeout);
                }
                tokio::time::sleep(RECORDS_POLL).await;
            }
        }

        /// The supervisor's hello answer.
        pub fn hello(&self) -> &HelloRustRes {
            &self.hello
        }

        pub fn is_closed(&self) -> bool {
            self.inner.is_closed()
        }

        /// The supervisor's stable server id (same across reloads).
        pub fn server_id(&self) -> &str {
            &self.hello.server_id
        }

        /// Asks the supervisor to run a command as a task. In records `new`
        /// the `task` request row is the message: the answer is the row
        /// moving to `running` (or `failed`/`cancelled`).
        pub async fn start_task(&self, req: TaskStartReq) -> Result<TaskStartRes, LinkError> {
            let task_id = req.task_id.clone();
            let store = self.store_for(self.modes.task).cloned();
            if self.modes.task == super::records::Mode::New
                && let Some(store) = store
            {
                let wanted = req.clone();
                match super::records::blocking(&store, "task.start", move |s| {
                    s.task_requested(&wanted)
                })
                .await
                {
                    Some(Ok(_)) => {}
                    Some(Err(why)) => return Err(records_rejected(&why)),
                    None => return Err(LinkError::Io("records write failed".into())),
                }
                self.hint("task", &task_id);
                let id = task_id.clone();
                return self
                    .await_row(
                        &store,
                        ("task", task_id, "request"),
                        TASK_REQUEST_TIMEOUT,
                        move |r| match r.state.as_deref() {
                            Some("running" | "done") => Some(Ok(TaskStartRes {
                                task_id: id.clone(),
                                os_pid: r.data.get("os_pid").and_then(Value::as_u64).unwrap_or(0),
                                started_at: r
                                    .data
                                    .get("started_at")
                                    .and_then(Value::as_str)
                                    .unwrap_or_default()
                                    .to_string(),
                            })),
                            Some(state @ ("failed" | "cancelled")) => {
                                Some(Err(LinkError::Rejected {
                                    code: state.to_string(),
                                    message: r.reason.clone().unwrap_or_default(),
                                }))
                            }
                            _ => None,
                        },
                    )
                    .await?;
            }
            if let Some(store) = &store {
                let wanted = req.clone();
                super::records::shadow(store, "task.start", move |s| s.task_requested(&wanted))
                    .await;
            }
            let body = RequestBody::TaskStart(req);
            let result = match request(&self.inner, &body, TASK_REQUEST_TIMEOUT)
                .await
                .and_then(|res| expect_ok(res, "task.start"))
            {
                Ok(Some(ResponseBody::TaskStart(res))) => Ok(res),
                Ok(other) => Err(LinkError::Protocol(format!(
                    "unexpected task.start response: {other:?}"
                ))),
                Err(error) => Err(error),
            };
            // Only a refusal is certain: after a timeout the task may run.
            if let (Some(store), Err(error @ LinkError::Rejected { .. })) = (&store, &result) {
                let reason = format!("task.start refused: {error}");
                super::records::shadow(store, "task.start refused", move |s| {
                    s.task_cancelled(&task_id, None, &reason)
                })
                .await;
            }
            result
        }

        /// Asks the supervisor to stop a task; its `task_done` follows. In
        /// records `new` the sender cancels its request row (the supervisor
        /// kills the task when it sees it); a task without a Rust request
        /// (started before the flip) is cancelled over the socket.
        pub async fn cancel_task(
            &self,
            task_id: &str,
            signal: Option<CancelSignal>,
        ) -> Result<TaskStatus, LinkError> {
            let store = self.store_for(self.modes.task).cloned();
            if let Some(store) = &store {
                let id = task_id.to_string();
                let out = super::records::blocking(store, "task.cancel", move |s| {
                    let out = s.task_cancelled(&id, None, "task.cancel");
                    (out, s.get("task", &id, "request"))
                })
                .await;
                if self.modes.task == super::records::Mode::New
                    && let Some((Ok(_), Some(row))) = out
                {
                    self.hint("task", task_id);
                    return Ok(status_of(&row));
                }
                if let Some((Err(why), _)) = &out
                    && self.modes.task == super::records::Mode::Shadow
                    && !why.starts_with("not_found")
                {
                    crate::logging::warn(&format!("records: task.cancel not written: {why}"));
                }
            }
            let body = RequestBody::TaskCancel(TaskCancelReq {
                task_id: task_id.to_string(),
                signal,
            });
            match expect_ok(
                request(&self.inner, &body, TASK_REQUEST_TIMEOUT).await?,
                "task.cancel",
            )? {
                Some(ResponseBody::TaskCancel(status)) => Ok(status),
                other => Err(LinkError::Protocol(format!(
                    "unexpected task.cancel response: {other:?}"
                ))),
            }
        }

        pub async fn list_tasks(&self, req: TaskListReq) -> Result<Vec<TaskStatus>, LinkError> {
            let body = RequestBody::TaskList(req);
            match expect_ok(
                request(&self.inner, &body, TASK_REQUEST_TIMEOUT).await?,
                "task.list",
            )? {
                Some(ResponseBody::TaskList(res)) => Ok(res.tasks),
                other => Err(LinkError::Protocol(format!(
                    "unexpected task.list response: {other:?}"
                ))),
            }
        }

        /// Routes the `task_done` of `task_id` to the returned watch instead
        /// of the status file, for a command that runs in the foreground.
        /// Register it before `task.start` so no delivery can be missed.
        pub fn watch_foreground(&self, task_id: &str) -> ForegroundWatch {
            let (tx, rx) = oneshot::channel();
            self.inner
                .foreground
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(task_id.to_string(), tx);
            ForegroundWatch {
                inner: Arc::clone(&self.inner),
                task_id: task_id.to_string(),
                rx: Some(rx),
            }
        }

        pub fn session_opened(&self, session_id: &str, cwd: &str, parent: Option<&str>) {
            self.inner
                .open_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(session_id.to_string());
            self.inner
                .open_info
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(
                    session_id.to_string(),
                    (cwd.to_string(), parent.map(str::to_string)),
                );
            let body = RequestBody::SessionOpen(SessionOpenReq {
                session_id: session_id.to_string(),
                cwd: cwd.to_string(),
                parent_session_id: parent.map(str::to_string),
            });
            let _ = self.inner.send(&body, Waiter::Log("session.open"));
        }

        /// Reports a session's swarm metadata (spawner, applied model and
        /// effort, spawn mode, label). Fire-and-forget like `session.open`.
        pub fn session_update(&self, update: SessionUpdateReq) {
            let body = RequestBody::SessionUpdate(update);
            let _ = self.inner.send(&body, Waiter::Log("session.update"));
        }

        /// Installs the check that tells whether a completion would reach a
        /// client or live agent now (see [`ReceiverCheck`]).
        pub fn set_receiver_check(&self, check: ReceiverCheck) {
            *self
                .inner
                .receiver_check
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = Some(check);
        }

        /// A client attached to `session_id`. If a delivery for it is held,
        /// announce the session again: the supervisor answers by redelivering.
        pub fn client_attached(&self, session_id: &str) {
            let held = self
                .inner
                .held_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(session_id);
            if !held {
                return;
            }
            let open = self
                .inner
                .open_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .contains(session_id);
            if !open {
                // session_opened will announce it (and trigger redelivery).
                return;
            }
            let (cwd, parent) = self
                .inner
                .open_info
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(session_id)
                .cloned()
                .unwrap_or_default();
            let body = RequestBody::SessionOpen(SessionOpenReq {
                session_id: session_id.to_string(),
                cwd,
                parent_session_id: parent,
            });
            let _ = self.inner.send(&body, Waiter::Log("session.open"));
        }

        /// Asks the supervisor to fire `req` once at `req.at`. Idempotent by
        /// schedule id on the supervisor side. In records `new` the
        /// `schedule` wanted row is the message: the answer is the
        /// supervisor's seen row at its version (`armed`, or `error`).
        pub async fn create_schedule(
            &self,
            req: ScheduleCreateReq,
        ) -> Result<ScheduleCreateRes, LinkError> {
            let store = self.store_for(self.modes.schedule).cloned();
            if self.modes.schedule == super::records::Mode::New
                && let Some(store) = store
            {
                let wanted = req.clone();
                let id = req.schedule_id.clone();
                let version = match super::records::blocking(&store, "schedule.create", move |s| {
                    s.schedule_wanted(&wanted)?;
                    s.get("schedule", &wanted.schedule_id, "wanted")
                        .filter(|w| w.state.as_deref() == Some("active"))
                        .map(|w| w.version)
                        .ok_or_else(|| "ending: schedule is cancelled".to_string())
                })
                .await
                {
                    Some(Ok(version)) => version,
                    Some(Err(why)) => return Err(records_rejected(&why)),
                    None => return Err(LinkError::Io("records write failed".into())),
                };
                self.hint("schedule", &id);
                let at = req.at.clone().unwrap_or_default();
                return self
                    .await_row(
                        &store,
                        ("schedule", id, "seen"),
                        SCHEDULE_REQUEST_TIMEOUT,
                        move |seen| {
                            if seen.seen_version.unwrap_or(0) < version {
                                return None;
                            }
                            match seen.state.as_deref() {
                                Some("error") => Some(Err(LinkError::Rejected {
                                    code: "bad_request".into(),
                                    message: seen.reason.clone().unwrap_or_default(),
                                })),
                                _ => Some(Ok(ScheduleCreateRes {
                                    next_fire_at: seen
                                        .data
                                        .get("next_fire_at")
                                        .and_then(Value::as_str)
                                        .map_or_else(|| at.clone(), str::to_string),
                                })),
                            }
                        },
                    )
                    .await?;
            }
            if let Some(store) = &store {
                let wanted = req.clone();
                super::records::shadow(store, "schedule.create", move |s| {
                    s.schedule_wanted(&wanted)
                })
                .await;
            }
            let body = RequestBody::ScheduleCreate(req);
            match expect_ok(
                request(&self.inner, &body, SCHEDULE_REQUEST_TIMEOUT).await?,
                "schedule.create",
            )? {
                Some(ResponseBody::ScheduleCreate(res)) => Ok(res),
                other => Err(LinkError::Protocol(format!(
                    "unexpected schedule.create response: {other:?}"
                ))),
            }
        }

        /// Drops a schedule on the supervisor side (records `new`: ends its
        /// wanted row; the supervisor disarms it when it sees `ending`).
        pub async fn cancel_schedule(&self, schedule_id: &str) -> Result<(), LinkError> {
            if let Some(store) = self.store_for(self.modes.schedule) {
                let id = schedule_id.to_string();
                if self.modes.schedule == super::records::Mode::New {
                    match super::records::blocking(store, "schedule.cancel", move |s| {
                        s.schedule_ended(&id)
                    })
                    .await
                    {
                        Some(Ok(_)) => {
                            self.hint("schedule", schedule_id);
                            return Ok(());
                        }
                        Some(Err(why)) => return Err(records_rejected(&why)),
                        None => return Err(LinkError::Io("records write failed".into())),
                    }
                }
                super::records::shadow(store, "schedule.cancel", move |s| s.schedule_ended(&id))
                    .await;
            }
            let body = RequestBody::ScheduleCancel(ScheduleCancelReq {
                schedule_id: schedule_id.to_string(),
            });
            expect_ok(
                request(&self.inner, &body, SCHEDULE_REQUEST_TIMEOUT).await?,
                "schedule.cancel",
            )?;
            Ok(())
        }

        /// Sends `schedule.create` for every request in order, logging
        /// failures. Returns how many the supervisor accepted.
        pub async fn resync_schedules(&self, reqs: Vec<ScheduleCreateReq>) -> usize {
            let total = reqs.len();
            let mut accepted = 0;
            for req in reqs {
                let id = req.schedule_id.clone();
                match self.create_schedule(req).await {
                    Ok(_) => accepted += 1,
                    Err(error) => crate::logging::warn(&format!(
                        "Supervisor schedule resync failed for {id}: {error}"
                    )),
                }
            }
            crate::logging::info(&format!(
                "Supervisor schedule resync: {accepted}/{total} schedules registered"
            ));
            accepted
        }

        /// Records `new` at connect: every queued direct-delivery item with
        /// no `schedule` wanted row gets one (an item queued while the link
        /// was down or before the flip), then a hint, so the supervisor arms
        /// it without a resync. Returns how many rows were written.
        pub async fn adopt_queued_schedules(&self, reqs: Vec<ScheduleCreateReq>) -> usize {
            if self.modes.schedule != super::records::Mode::New {
                return 0;
            }
            let Some(store) = self.records.clone() else {
                return 0;
            };
            let written = super::records::blocking(&store, "schedule.adopt", move |s| {
                let mut written = Vec::new();
                for req in &reqs {
                    if s.get("schedule", &req.schedule_id, "wanted").is_some() {
                        continue;
                    }
                    match s.schedule_wanted(req) {
                        Ok(_) => written.push(req.schedule_id.clone()),
                        Err(why) => crate::logging::warn(&format!(
                            "Supervisor records: queued schedule {} not recorded: {why}",
                            req.schedule_id
                        )),
                    }
                }
                written
            })
            .await
            .unwrap_or_default();
            for id in &written {
                self.hint("schedule", id);
            }
            if !written.is_empty() {
                crate::logging::info(&format!(
                    "Supervisor records: {} queued schedule(s) recorded at connect",
                    written.len()
                ));
            }
            written.len()
        }

        /// Installs this link's `schedule_fired` handler (overrides the
        /// process-wide one). Production installs the process-wide handler
        /// before connecting; this per-link seam is for tests.
        #[cfg_attr(not(test), allow(dead_code))]
        pub fn set_schedule_fire_handler(&self, handler: ScheduleFireHandler) {
            *self
                .inner
                .schedule_fire_handler
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = Some(handler);
        }

        /// Installs the handler that answers the supervisor's `session.stop`.
        pub fn set_stop_session_handler(&self, handler: StopSessionHandler) {
            *self
                .inner
                .stop_handler
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = Some(handler);
        }

        pub fn session_closed(&self, session_id: &str, reason: SessionCloseReason) {
            self.inner
                .open_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(session_id);
            self.inner
                .open_info
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(session_id);
            self.inner
                .held_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(session_id);
            // The session's open task requests are cancelled by their sender
            // (the supervisor, their owner, stops the running ones).
            if let Some(store) = self.store_for(self.modes.task).cloned()
                && let Ok(rt) = tokio::runtime::Handle::try_current()
            {
                let link = self.clone();
                let sid = session_id.to_string();
                rt.spawn(async move {
                    let id = sid.clone();
                    match super::records::blocking(&store, "session.close", move |s| {
                        s.session_closed(&id, "session closed")
                    })
                    .await
                    {
                        Some(Ok(ids)) if link.modes.task == super::records::Mode::New => {
                            for id in ids {
                                link.hint("task", &id);
                            }
                        }
                        Some(Err(why)) => crate::logging::warn(&format!(
                            "records: session.close of {sid} not written: {why}"
                        )),
                        _ => {}
                    }
                });
            }
            let body = RequestBody::SessionClose(SessionCloseReq {
                session_id: session_id.to_string(),
                reason,
            });
            let _ = self.inner.send(&body, Waiter::Log("session.close"));
        }

        /// Announces an intentional exit (best effort). The socket closing
        /// afterwards no longer runs the disconnect hook.
        pub async fn shutdown(&self, reason: ShutdownReason) -> Result<(), LinkError> {
            self.inner.expect_close.store(true, Ordering::SeqCst);
            let body = RequestBody::ServerShutdown(ServerShutdownReq { reason });
            request(&self.inner, &body, SHUTDOWN_TIMEOUT)
                .await
                .and_then(|r| expect_ok(r, "server.shutdown"))
                .map(|_| ())
        }

        /// Asks the supervisor to start `binary` as the next generation.
        /// Returns the reload token. On success the caller must exit 0.
        pub async fn begin_reload(
            &self,
            binary: &str,
            build_id: &str,
            reason: &str,
        ) -> Result<String, LinkError> {
            self.begin_reload_with_timeout(binary, build_id, reason, RELOAD_BEGIN_TIMEOUT)
                .await
        }

        pub async fn begin_reload_with_timeout(
            &self,
            binary: &str,
            build_id: &str,
            reason: &str,
            timeout: Duration,
        ) -> Result<String, LinkError> {
            let body = reload_begin_body(binary, build_id, reason);
            let response = request(&self.inner, &body, timeout).await?;
            self.reload_token_from(response)
        }

        /// Synchronous `begin_reload` for code that may not await (it must
        /// not run on a current-thread runtime). Never logs.
        pub fn begin_reload_blocking(
            &self,
            binary: &str,
            build_id: &str,
            reason: &str,
        ) -> Result<String, LinkError> {
            let body = reload_begin_body(binary, build_id, reason);
            let (tx, rx) = std::sync::mpsc::sync_channel(1);
            let id = self.inner.send(&body, Waiter::Blocking(tx))?;
            let response = match rx.recv_timeout(RELOAD_BEGIN_TIMEOUT) {
                Ok(reply) => reply?,
                Err(_) => {
                    self.inner.forget(&id);
                    return Err(LinkError::Timeout);
                }
            };
            self.reload_token_from(response)
        }

        #[allow(dead_code)] // contract API: no in-tree caller aborts after reload.begin yet
        pub fn cancel_reload(&self, reload_token: &str) {
            let body = RequestBody::ReloadCancel(ReloadCancelReq {
                reload_token: reload_token.to_string(),
            });
            let _ = self.inner.send(&body, Waiter::Log("reload.cancel"));
        }

        fn reload_token_from(&self, response: Response) -> Result<String, LinkError> {
            match expect_ok(response, "reload.begin")? {
                Some(ResponseBody::ReloadBegin(res)) => {
                    // The process exits next; the supervisor closing the
                    // socket is part of the handover, not a lost supervisor.
                    self.inner.expect_close.store(true, Ordering::SeqCst);
                    Ok(res.reload_token)
                }
                other => Err(LinkError::Protocol(format!(
                    "unexpected reload.begin response: {other:?}"
                ))),
            }
        }
    }

    fn reload_begin_body(binary: &str, build_id: &str, reason: &str) -> RequestBody {
        RequestBody::ReloadBegin(ReloadBeginReq {
            binary: binary.to_string(),
            build_id: build_id.to_string(),
            reason: reason.to_string(),
        })
    }

    /// In-process receiver of a foreground task's `task_done`. Dropping it
    /// (or [`Self::release`]) routes later deliveries to the status file.
    pub struct ForegroundWatch {
        inner: Arc<Inner>,
        task_id: String,
        rx: Option<oneshot::Receiver<DeliverReq>>,
    }

    impl ForegroundWatch {
        /// Waits up to `wait` for the delivery. `None` on timeout or once the
        /// link is gone (check [`Self::is_closed`]).
        pub async fn recv_timeout(&mut self, wait: Duration) -> Option<DeliverReq> {
            let rx = self.rx.as_mut()?;
            match tokio::time::timeout(wait, rx).await {
                Ok(Ok(delivery)) => {
                    self.rx = None;
                    Some(delivery)
                }
                Ok(Err(_)) => {
                    self.rx = None;
                    None
                }
                Err(_) => None,
            }
        }

        pub fn is_closed(&self) -> bool {
            self.rx.is_none() || self.inner.is_closed()
        }

        /// Stops routing to this watch. Returns a delivery that arrived
        /// before the release, which the caller must still apply. Call it
        /// only after the task's status file exists, so no delivery is lost.
        pub fn release(mut self) -> Option<DeliverReq> {
            self.unregister();
            self.rx.take().and_then(|mut rx| rx.try_recv().ok())
        }

        fn unregister(&self) {
            self.inner
                .foreground
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&self.task_id);
        }
    }

    impl Drop for ForegroundWatch {
        fn drop(&mut self) {
            self.unregister();
        }
    }

    /// How often a records `new` caller looks at its row while it waits.
    const RECORDS_POLL: Duration = Duration::from_millis(25);

    /// A refused records write (`<code>: <message>`) as a [`LinkError`].
    fn records_rejected(why: &str) -> LinkError {
        let (code, message) = why.split_once(": ").unwrap_or(("records", why));
        LinkError::Rejected {
            code: code.to_string(),
            message: message.to_string(),
        }
    }

    /// A task request row as the `task.cancel` answer.
    fn status_of(row: &super::records::Row) -> TaskStatus {
        let data = |k: &str| row.data.get(k);
        let state = match row.state.as_deref() {
            Some("done") => TaskState::Completed,
            Some("failed") => TaskState::Failed,
            Some("cancelled") => TaskState::Cancelled,
            _ => TaskState::Running,
        };
        TaskStatus {
            task_id: row.id.clone(),
            session_id: data("session_id")
                .and_then(Value::as_str)
                .map(str::to_string),
            state,
            exit_code: data("exit_code").and_then(Value::as_i64),
            os_pid: data("os_pid").and_then(Value::as_u64),
            started_at: data("started_at")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string(),
            finished_at: None,
            progress: None,
        }
    }

    fn close(inner: &Inner) {
        inner.expect_close.store(true, Ordering::SeqCst);
        inner.disconnected("handshake failed");
    }

    async fn request(inner: &Inner, body: &RequestBody, timeout: Duration) -> Reply {
        let (tx, rx) = oneshot::channel();
        let id = inner.send(body, Waiter::Async(tx))?;
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(reply)) => reply,
            Ok(Err(_)) => Err(LinkError::Closed),
            Err(_) => {
                inner.forget(&id);
                Err(LinkError::Timeout)
            }
        }
    }

    fn expect_ok(
        response: Response,
        message_type: &str,
    ) -> Result<Option<ResponseBody>, LinkError> {
        if !response.ok {
            let (code, message) = response
                .error
                .map(|e| (e.code.as_str().to_string(), e.message))
                .unwrap_or_else(|| ("internal".to_string(), "no error body".to_string()));
            return Err(LinkError::Rejected { code, message });
        }
        response
            .typed_body(message_type)
            .map_err(|e| LinkError::Protocol(e.to_string()))
    }

    async fn writer_task(
        inner: Arc<Inner>,
        mut write_half: tokio::net::unix::OwnedWriteHalf,
        mut rx: mpsc::UnboundedReceiver<Vec<u8>>,
    ) {
        while let Some(line) = rx.recv().await {
            if let Err(error) = write_half.write_all(&line).await {
                inner.disconnected(&format!("write failed: {error}"));
                return;
            }
        }
    }

    async fn reader_task(inner: Arc<Inner>, mut read_half: tokio::net::unix::OwnedReadHalf) {
        let mut buffer = LineBuffer::new();
        let mut chunk = vec![0u8; 16 * 1024];
        loop {
            let n = match read_half.read(&mut chunk).await {
                Ok(0) => {
                    inner.disconnected("socket closed");
                    return;
                }
                Ok(n) => n,
                Err(error) => {
                    inner.disconnected(&format!("read failed: {error}"));
                    return;
                }
            };
            buffer.push(&chunk[..n]);
            while let Some(frame) = buffer.next_frame() {
                match frame {
                    Ok(Frame::Req(request)) if request.message_type == "deliver" => {
                        // Finalizing touches files: keep it off the reader.
                        tokio::spawn(answer_deliver(Arc::clone(&inner), request));
                    }
                    Ok(Frame::Req(request)) if request.message_type == "session.stop" => {
                        // Stopping takes server locks: keep it off the reader.
                        tokio::spawn(answer_session_stop(Arc::clone(&inner), request));
                    }
                    Ok(Frame::Req(request)) => answer(&inner, &request),
                    Ok(Frame::Res(response)) => inner.deliver(response),
                    Ok(Frame::Ev(_)) => {}
                    Err(error) => {
                        crate::logging::warn(&format!("Supervisor sent a bad frame: {error}"))
                    }
                }
            }
        }
    }

    /// Answers supervisor requests from the reader task without touching
    /// any server state.
    fn answer(inner: &Inner, request: &Request) {
        let frame = if request.message_type == "ping" {
            Frame::response_ok(request.id.clone(), &ResponseBody::Ping(Empty {})).unwrap_or_else(
                |e| Frame::response_err(request.id.clone(), ErrorCode::Internal, e.to_string()),
            )
        } else {
            Frame::response_err(
                request.id.clone(),
                ErrorCode::UnknownType,
                format!("jcode rust does not handle {}", request.message_type),
            )
        };
        if let Ok(line) = encode_line(&frame) {
            let _ = inner.tx.send(line);
        }
    }

    async fn answer_deliver(inner: Arc<Inner>, request: Request) {
        let frame = match handle_deliver(&inner, &request).await {
            Ok(result) => Frame::response_ok(
                request.id.clone(),
                &ResponseBody::Deliver(DeliverRes { result }),
            )
            .unwrap_or_else(|e| {
                Frame::response_err(request.id.clone(), ErrorCode::Internal, e.to_string())
            }),
            Err((code, message)) => {
                crate::logging::warn(&format!("Supervisor deliver rejected: {message}"));
                Frame::response_err(request.id.clone(), code, message)
            }
        };
        if let Ok(line) = encode_line(&frame) {
            let _ = inner.tx.send(line);
        }
    }

    async fn answer_session_stop(inner: Arc<Inner>, request: Request) {
        let frame = match request.typed_body() {
            Ok(RequestBody::SessionStop(stop)) => {
                let handler = inner
                    .stop_handler
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone();
                let stopped = match handler {
                    Some(handler) => handler(stop.session_id.clone(), stop.reason).await,
                    None => false,
                };
                crate::logging::info(&format!(
                    "Supervisor session.stop session={} reason={:?} stopped={stopped}",
                    stop.session_id, stop.reason
                ));
                Frame::response_ok(
                    request.id.clone(),
                    &ResponseBody::SessionStop(SessionStopRes { stopped }),
                )
                .unwrap_or_else(|e| {
                    Frame::response_err(request.id.clone(), ErrorCode::Internal, e.to_string())
                })
            }
            Ok(other) => Frame::response_err(
                request.id.clone(),
                ErrorCode::BadRequest,
                format!("unexpected session.stop body: {other:?}"),
            ),
            Err(error) => {
                Frame::response_err(request.id.clone(), ErrorCode::BadRequest, error.to_string())
            }
        };
        if let Ok(line) = encode_line(&frame) {
            let _ = inner.tx.send(line);
        }
    }

    /// `schedule_fired`: the supervisor's timer for a queued item ran out.
    /// The handler claims the item (removes it from the queue under the
    /// queue lock), so a repeated or late fire is `duplicate`. Without a
    /// handler the item stays queued and the reply is `busy`: the
    /// supervisor keeps the event and fires it again later.
    async fn schedule_fired(
        inner: &Inner,
        deliver: &DeliverReq,
    ) -> Result<DeliverResult, (ErrorCode, String)> {
        let payload = ScheduleFiredPayload::from_payload(&deliver.payload).map_err(|e| {
            (
                ErrorCode::BadRequest,
                format!("schedule_fired payload: {e}"),
            )
        })?;
        let handler = inner
            .schedule_fire_handler
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .or_else(global_schedule_fire_handler);
        let Some(handler) = handler else {
            return Err((
                ErrorCode::Busy,
                format!(
                    "no schedule handler installed yet for {}",
                    payload.schedule_id
                ),
            ));
        };
        let result = handler(payload.schedule_id.clone())
            .await
            .map_err(|e| (ErrorCode::Internal, e))?;
        crate::logging::info(&format!(
            "Supervisor schedule_fired event={} schedule={} due={} result={result:?}",
            deliver.event_id, payload.schedule_id, payload.at
        ));
        Ok(match result {
            ScheduleFireResult::Accepted => DeliverResult::Accepted,
            ScheduleFireResult::Duplicate => DeliverResult::Duplicate,
        })
    }

    async fn handle_deliver(
        inner: &Inner,
        request: &Request,
    ) -> Result<DeliverResult, (ErrorCode, String)> {
        let deliver = match request.typed_body() {
            Ok(RequestBody::Deliver(deliver)) => deliver,
            Ok(other) => {
                return Err((
                    ErrorCode::BadRequest,
                    format!("unexpected deliver body: {other:?}"),
                ));
            }
            Err(error) => return Err((ErrorCode::BadRequest, error.to_string())),
        };
        if deliver.kind == DeliverKind::ScheduleFired {
            return schedule_fired(inner, &deliver).await;
        }
        if deliver.kind != DeliverKind::TaskDone {
            return Err((
                ErrorCode::UnknownType,
                format!("jcode rust does not handle deliver kind {:?}", deliver.kind),
            ));
        }
        let (task_id, outcome) =
            task_done_outcome(&deliver.payload).map_err(|e| (ErrorCode::BadRequest, e))?;

        let waiter = inner
            .foreground
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&task_id);
        let deliver = match waiter {
            Some(waiter) => match waiter.send(deliver) {
                Ok(()) => return Ok(DeliverResult::Accepted),
                // The foreground command went away without releasing its
                // watch; fall back to the status file below.
                Err(deliver) => deliver,
            },
            None => deliver,
        };
        let notify = deliver
            .payload
            .get("notify")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let open = inner
            .open_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(&deliver.session_id);
        // Open is not enough: after a reload the server restores a session
        // before any client is back, and an external-mode wake sent then
        // reaches nobody. Ask the server whether someone would get it.
        // Mark the session held before asking, so a client that attaches
        // while we decide finds the mark and triggers the redelivery.
        let holdable = deliver.wake || notify;
        // Only the call that set the mark may clear it: another held
        // delivery for this session may rely on it.
        let marked = holdable
            && inner
                .held_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(deliver.session_id.clone());
        let open = open && (!holdable || has_receiver(inner, &deliver).await);
        let result = if deliver.redelivery == Some(true) {
            redeliver(inner, &deliver.event_id, open, &task_id, &outcome).await
        } else if (deliver.wake || notify) && !open {
            // Finalize now so `bg` shows the result, but keep the wake with
            // the supervisor until the session can receive it.
            match inner
                .manager
                .finalize_supervised_task_quiet(&task_id, &outcome)
                .await
            {
                SupervisedFinalize::Finalized(_) => DeliverResult::Held,
                // Finalized quietly before (a reload between the finalize
                // and our reply): the completion was never published, so
                // keep holding it rather than letting the supervisor drop it.
                SupervisedFinalize::AlreadyTerminal(_) => DeliverResult::Held,
                SupervisedFinalize::Missing => DeliverResult::SessionGone,
            }
        } else {
            apply_task_done(inner.manager, &task_id, &outcome).await
        };
        if marked && result != DeliverResult::Held {
            inner
                .held_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&deliver.session_id);
        }
        Ok(result)
    }

    async fn has_receiver(inner: &Inner, deliver: &DeliverReq) -> bool {
        let check = inner
            .receiver_check
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        match check {
            Some(check) => check(deliver.session_id.clone(), deliver.wake).await,
            None => true,
        }
    }

    /// A held delivery sent again (`redelivery: true`): publish the
    /// completion event once the session is open, hold it again otherwise.
    async fn redeliver(
        inner: &Inner,
        event_id: &str,
        open: bool,
        task_id: &str,
        outcome: &SupervisedTaskOutcome,
    ) -> DeliverResult {
        if !open {
            return match inner
                .manager
                .finalize_supervised_task_quiet(task_id, outcome)
                .await
            {
                SupervisedFinalize::Missing => DeliverResult::SessionGone,
                _ => DeliverResult::Held,
            };
        }
        // Claim the event id first so concurrent copies cannot both publish.
        if !inner
            .redelivered
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(event_id.to_string())
        {
            return DeliverResult::Duplicate;
        }
        let published = match inner
            .manager
            .finalize_supervised_task(task_id, outcome)
            .await
        {
            SupervisedFinalize::Finalized(_) => true,
            SupervisedFinalize::AlreadyTerminal(_) => {
                inner
                    .manager
                    .publish_supervised_completion(task_id, outcome)
                    .await
            }
            SupervisedFinalize::Missing => false,
        };
        if !published {
            inner
                .redelivered
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(event_id);
            return DeliverResult::SessionGone;
        }
        DeliverResult::Accepted
    }
}

// ---- process-wide link ----

#[cfg(unix)]
static LINK: std::sync::OnceLock<SupervisorLink> = std::sync::OnceLock::new();

/// True when this process was started by the supervisor named in
/// `JCODE_SUPERVISOR_PID`: its parent, or its grandparent when the parent is
/// the VM's `erl_child_setup` helper (an Erlang Port forks through it, so a
/// supervised server's parent is never the VM itself). Without that variable
/// (older supervisors) there is nothing to check.
#[cfg(unix)]
fn parent_is_supervisor(
    supervisor_pid: Option<&str>,
    ppid: libc::pid_t,
    grandparent: Option<libc::pid_t>,
) -> bool {
    match supervisor_pid {
        None => true,
        Some(value) => value
            .trim()
            .parse::<libc::pid_t>()
            .is_ok_and(|pid| pid == ppid || grandparent == Some(pid)),
    }
}

/// The parent pid of `pid` when `pid` is an `erl_child_setup` process, read
/// from `/proc/<pid>/stat`. None otherwise or when /proc is unreadable.
#[cfg(unix)]
fn erl_child_setup_parent(pid: libc::pid_t) -> Option<libc::pid_t> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let (head, rest) = stat.rsplit_once(')')?;
    let comm = head.split_once('(')?.1;
    if comm != "erl_child_setup" {
        return None;
    }
    rest.split_whitespace().nth(1)?.parse().ok()
}

/// Connects to the supervisor named in the environment, if any. Returns
/// `Ok(false)` when unsupervised. On a lost supervisor the server gets
/// SIGTERM (its normal graceful shutdown) and a forced exit after
/// [`DISCONNECT_FORCE_EXIT_AFTER`].
#[cfg(unix)]
pub async fn connect_from_env(info: HelloInfo) -> Result<bool, LinkError> {
    let Some(config) = SupervisorConfig::from_env() else {
        return Ok(false);
    };
    // A process that only inherited the supervisor's environment (a test run, a
    // tool child) must not hello the live supervisor: its hello would take over
    // the link. SAFETY: getppid(2) takes no arguments and cannot fail.
    let ppid = unsafe { libc::getppid() };
    let supervisor_pid = std::env::var(ENV_SUPERVISOR_PID).ok();
    let grandparent = erl_child_setup_parent(ppid);
    if !parent_is_supervisor(supervisor_pid.as_deref(), ppid, grandparent) {
        crate::logging::warn(&format!(
            "Not connecting to the supervisor socket: parent pid {ppid} is not {ENV_SUPERVISOR_PID}={}",
            supervisor_pid.as_deref().unwrap_or("")
        ));
        return Ok(false);
    }
    let hook: DisconnectHook = Box::new(|| {
        std::thread::spawn(|| {
            std::thread::sleep(DISCONNECT_FORCE_EXIT_AFTER);
            std::process::exit(1);
        });
        // SAFETY: kill(2) on our own pid with a valid signal number.
        unsafe {
            libc::kill(libc::getpid(), libc::SIGTERM);
        }
    });
    let link = SupervisorLink::connect(&config, info, hook).await?;
    crate::logging::info(&format!(
        "Supervisor link up: server_id={} generation={} socket={}",
        link.hello().server_id,
        config.generation,
        config.socket.display()
    ));
    crate::background::global().set_supervisor_id(Some(link.server_id().to_string()));
    let records_only = link.records_modes().schedule == records::Mode::New;
    let _ = LINK.set(link);
    // Every accepted hello (fresh start and reload) re-registers the queued
    // direct-delivery schedules: the supervisor's timers are the only ones
    // that fire them while the link is up. In records `new` the wanted rows
    // are the registrations and the supervisor pulls them: no resync, but
    // queued items with no wanted row yet get one.
    if records_only {
        tokio::spawn(adopt_queued_schedules());
    } else {
        tokio::spawn(resync_schedules());
    }
    Ok(true)
}

/// Direct-delivery items of the persisted ambient queue as `schedule.create`
/// bodies.
pub fn queued_schedule_reqs() -> anyhow::Result<Vec<ScheduleCreateReq>> {
    let manager = crate::ambient::AmbientManager::new()?;
    Ok(manager
        .queue()
        .items()
        .iter()
        .filter_map(schedule_create_req)
        .collect())
}

#[cfg(unix)]
async fn resync_schedules() {
    let Some(link) = link() else {
        return;
    };
    let reqs = match tokio::task::spawn_blocking(queued_schedule_reqs).await {
        Ok(Ok(reqs)) => reqs,
        Ok(Err(error)) => {
            crate::logging::warn(&format!(
                "Supervisor schedule resync: reading the queue failed: {error}"
            ));
            return;
        }
        Err(error) => {
            crate::logging::warn(&format!("Supervisor schedule resync task failed: {error}"));
            return;
        }
    };
    link.resync_schedules(reqs).await;
}

#[cfg(unix)]
async fn adopt_queued_schedules() {
    let Some(link) = link() else {
        return;
    };
    match tokio::task::spawn_blocking(queued_schedule_reqs).await {
        Ok(Ok(reqs)) => {
            link.adopt_queued_schedules(reqs).await;
        }
        Ok(Err(error)) => crate::logging::warn(&format!(
            "Supervisor records: reading the queue failed: {error}"
        )),
        Err(error) => crate::logging::warn(&format!(
            "Supervisor records: queue adopt task failed: {error}"
        )),
    }
}

#[cfg(not(unix))]
pub async fn connect_from_env(_info: HelloInfo) -> Result<bool, LinkError> {
    Ok(false)
}

#[cfg(unix)]
fn link() -> Option<&'static SupervisorLink> {
    LINK.get()
}

pub fn is_supervised() -> bool {
    #[cfg(unix)]
    {
        link().is_some()
    }
    #[cfg(not(unix))]
    {
        false
    }
}

pub fn session_opened(session_id: &str, cwd: &str, parent: Option<&str>) {
    #[cfg(unix)]
    if let Some(link) = link() {
        link.session_opened(session_id, cwd, parent);
    }
    #[cfg(not(unix))]
    let _ = (session_id, cwd, parent);
}

/// Reports a spawned session's swarm metadata to the supervisor. No-op when
/// unsupervised.
pub fn session_update(
    session_id: &str,
    spawned_by: Option<&str>,
    model: Option<&str>,
    effort: Option<&str>,
    spawn_mode: Option<&str>,
    label: Option<&str>,
) {
    #[cfg(unix)]
    if let Some(link) = link() {
        link.session_update(session_update_req(
            session_id, spawned_by, model, effort, spawn_mode, label,
        ));
    }
    #[cfg(not(unix))]
    let _ = (session_id, spawned_by, model, effort, spawn_mode, label);
}

/// Builds a `session.update` body, dropping blank optional values.
pub fn session_update_req(
    session_id: &str,
    spawned_by: Option<&str>,
    model: Option<&str>,
    effort: Option<&str>,
    spawn_mode: Option<&str>,
    label: Option<&str>,
) -> SessionUpdateReq {
    let owned = |value: Option<&str>| {
        value
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_string)
    };
    SessionUpdateReq {
        session_id: session_id.to_string(),
        spawned_by: owned(spawned_by),
        model: owned(model),
        effort: owned(effort),
        spawn_mode: owned(spawn_mode),
        label: owned(label),
    }
}

/// Installs the server's receiver check on the process-wide link.
/// No-op when unsupervised.
pub fn set_receiver_check(check: ReceiverCheck) {
    #[cfg(unix)]
    if let Some(link) = link() {
        link.set_receiver_check(check);
    }
    #[cfg(not(unix))]
    let _ = check;
}

/// A client attached to a session (see [`SupervisorLink::client_attached`]).
/// No-op when unsupervised.
pub fn client_attached(session_id: &str) {
    #[cfg(unix)]
    if let Some(link) = link() {
        link.client_attached(session_id);
    }
    #[cfg(not(unix))]
    let _ = session_id;
}

/// Installs the server's `session.stop` handler on the process-wide link.
/// No-op when unsupervised.
pub fn set_stop_session_handler(handler: StopSessionHandler) {
    #[cfg(unix)]
    if let Some(link) = link() {
        link.set_stop_session_handler(handler);
    }
    #[cfg(not(unix))]
    let _ = handler;
}

pub fn session_closed(session_id: &str, reason: SessionCloseReason) {
    #[cfg(unix)]
    if let Some(link) = link() {
        link.session_closed(session_id, reason);
    }
    #[cfg(not(unix))]
    let _ = (session_id, reason);
}

/// Best-effort `server.shutdown` before an intentional exit.
pub async fn shutdown(reason: ShutdownReason) {
    #[cfg(unix)]
    if let Some(link) = link()
        && !link.is_closed()
        && let Err(error) = link.shutdown(reason).await
    {
        crate::logging::warn(&format!("Supervisor shutdown notice failed: {error}"));
    }
    #[cfg(not(unix))]
    let _ = reason;
}

pub async fn begin_reload(binary: &str, build_id: &str, reason: &str) -> Result<String, LinkError> {
    #[cfg(unix)]
    if let Some(link) = link() {
        return link.begin_reload(binary, build_id, reason).await;
    }
    let _ = (binary, build_id, reason);
    Err(LinkError::NotSupervised)
}

/// See [`SupervisorLink::begin_reload_blocking`]. Never logs.
pub fn begin_reload_blocking(
    binary: &str,
    build_id: &str,
    reason: &str,
) -> Result<String, LinkError> {
    #[cfg(unix)]
    if let Some(link) = link() {
        return link.begin_reload_blocking(binary, build_id, reason);
    }
    let _ = (binary, build_id, reason);
    Err(LinkError::NotSupervised)
}

#[allow(dead_code)] // contract API: no in-tree caller aborts after reload.begin yet
pub fn cancel_reload(reload_token: &str) {
    #[cfg(unix)]
    if let Some(link) = link() {
        link.cancel_reload(reload_token);
    }
    #[cfg(not(unix))]
    let _ = reload_token;
}

/// Server id of the live supervisor link, `None` when unsupervised or the
/// link is gone. Commands run through `task.start` only while this is set.
pub fn supervisor_server_id() -> Option<String> {
    #[cfg(unix)]
    if let Some(link) = link()
        && !link.is_closed()
    {
        return Some(link.server_id().to_string());
    }
    None
}

/// Registers a queued direct-delivery item with the supervisor. No-op for
/// ambient items and when unsupervised. Failures are logged, never
/// returned: the next hello resyncs the queue anyway.
pub async fn create_schedule(item: &crate::ambient::ScheduledItem) {
    #[cfg(unix)]
    if let Some(link) = link()
        && !link.is_closed()
        && let Some(req) = schedule_create_req(item)
    {
        let id = req.schedule_id.clone();
        match link.create_schedule(req).await {
            Ok(res) => crate::logging::info(&format!(
                "Supervisor schedule.create {id}: next fire {}",
                res.next_fire_at
            )),
            Err(error) => {
                crate::logging::warn(&format!("Supervisor schedule.create {id} failed: {error}"))
            }
        }
    }
    #[cfg(not(unix))]
    let _ = item;
}

/// Drops a schedule on the supervisor side. No-op when unsupervised.
/// Failures are logged: a fire for an id no longer queued is a duplicate.
pub async fn cancel_schedule(schedule_id: &str) {
    #[cfg(unix)]
    if let Some(link) = link()
        && !link.is_closed()
        && let Err(error) = link.cancel_schedule(schedule_id).await
    {
        crate::logging::warn(&format!(
            "Supervisor schedule.cancel {schedule_id} failed: {error}"
        ));
    }
    #[cfg(not(unix))]
    let _ = schedule_id;
}

/// Whether the supervisor link is up, so its timers fire scheduled items.
pub fn schedules_fired_by_supervisor() -> bool {
    supervisor_server_id().is_some()
}

/// Whether schedules run records-only (`new`): the supervisor fires every
/// direct item from its wanted row, so the runner keeps no local fallback.
pub fn schedules_records_only() -> bool {
    #[cfg(unix)]
    {
        link().is_some_and(|l| l.records_modes().schedule == records::Mode::New)
    }
    #[cfg(not(unix))]
    {
        false
    }
}

pub async fn start_task(req: TaskStartReq) -> Result<TaskStartRes, LinkError> {
    #[cfg(unix)]
    if let Some(link) = link() {
        return link.start_task(req).await;
    }
    let _ = req;
    Err(LinkError::NotSupervised)
}

pub async fn cancel_task(
    task_id: &str,
    signal: Option<CancelSignal>,
) -> Result<TaskStatus, LinkError> {
    #[cfg(unix)]
    if let Some(link) = link() {
        return link.cancel_task(task_id, signal).await;
    }
    let _ = (task_id, signal);
    Err(LinkError::NotSupervised)
}

#[allow(dead_code)] // contract API: reconciliation uses status files for now
pub async fn list_tasks(req: TaskListReq) -> Result<Vec<TaskStatus>, LinkError> {
    #[cfg(unix)]
    if let Some(link) = link() {
        return link.list_tasks(req).await;
    }
    let _ = req;
    Err(LinkError::NotSupervised)
}

#[cfg(unix)]
pub fn watch_foreground(task_id: &str) -> Option<ForegroundWatch> {
    link().map(|link| link.watch_foreground(task_id))
}

#[path = "supervisor_link_records.rs"]
pub mod records;

#[cfg(test)]
#[path = "supervisor_link_tests.rs"]
mod tests;
