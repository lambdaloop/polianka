//! Typed message bodies. Names follow the schema's `$defs`.
//!
//! Unknown fields are ignored on input (no `deny_unknown_fields`). Optional
//! fields are `Option` and left out of the output when `None`.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::Body;

/// Errors turning an envelope body into a typed body and back.
#[derive(Debug, thiserror::Error)]
pub enum BodyError {
    #[error("unknown {kind} type {message_type:?}")]
    UnknownType {
        kind: &'static str,
        message_type: String,
    },
    #[error("invalid {kind} body for {message_type}: {source}")]
    Invalid {
        kind: &'static str,
        message_type: &'static str,
        #[source]
        source: serde_json::Error,
    },
    #[error("{message_type} body did not serialize to a JSON object")]
    NotObject { message_type: &'static str },
}

/// `$defs/Empty`: no fields.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Empty {}

// ---- lifecycle ----

/// `$defs/HelloReq`: one of two variants, picked by `role`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "role", rename_all = "lowercase")]
pub enum HelloReq {
    /// Channel A: jcode Rust to jcode Elixir.
    Rust(HelloRustReq),
    /// Channel B: jcode Elixir to the polianka host.
    Jcode(HelloJcodeReq),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StartKind {
    Fresh,
    Reload,
}

/// `$defs/HelloRustReq` without `role`. `reload_token` is set when `start`
/// is `reload` (checked by the receiver).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloRustReq {
    pub pid: u64,
    pub build_id: String,
    pub generation: u64,
    pub start: StartKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reload_token: Option<String>,
    pub sessions: Vec<String>,
    pub caps: Vec<String>,
}

/// `$defs/HelloJcodeReq` without `role`. `token` is the host-issued launch
/// token, optional so that a hello without it still parses.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloJcodeReq {
    pub server_id: String,
    pub os_pid: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rust_pid: Option<u64>,
    pub build_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub topic_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hub_session: Option<String>,
    pub harness_socket: String,
    pub sessions: Vec<String>,
    /// The launch token the host issued (`POLIANKA_HOST_TOKEN`); the host
    /// identifies the connection by it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
}

/// `$defs/HelloRes`: one of two variants, picked by `role`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "role", rename_all = "lowercase")]
pub enum HelloRes {
    Rust(HelloRustRes),
    Jcode(HelloJcodeRes),
}

/// `$defs/HelloRustRes` without `role`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloRustRes {
    pub server_id: String,
    pub generation: u64,
    pub granted: Vec<String>,
    pub held_events: u64,
    pub heartbeat_ms: u64,
}

/// `$defs/HelloJcodeRes` without `role`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloJcodeRes {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_pid: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionOpenReq {
    pub session_id: String,
    pub cwd: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionCloseReason {
    Closed,
    Deleted,
    Crashed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionCloseReq {
    pub session_id: String,
    pub reason: SessionCloseReason,
}

/// The hello caps, one per kind, for running that kind on the local records
/// store (`$JCODE_HOME/supervisor/records.db`). Rust sends every kind it can
/// write; the supervisor grants exactly the kinds it runs `new` after the
/// hello's reload. A kind is `new` on both sides iff its cap is granted.
pub const RECORDS_TASK_CAP: &str = "records:task";
pub const RECORDS_SCHEDULE_CAP: &str = "records:schedule";

/// The records cap of `kind` (`"task"` or `"schedule"`).
pub fn records_cap(kind: &str) -> String {
    format!("records:{kind}")
}

/// `$defs/RecordsHintReq`: Rust wrote record `kind`/`id` in the local store.
/// Only a nudge: the supervisor also pulls by cursor on a timer, so a lost
/// hint costs one tick, never a record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordsHintReq {
    pub kind: String,
    pub id: String,
}

/// `$defs/SessionUpdateReq`: swarm facts about a session, sent after a swarm
/// spawn registers the worker. `spawned_by` is the coordinator session.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionUpdateReq {
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawned_by: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawn_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionStopReason {
    ParentClosed,
}

/// `$defs/SessionStopReq`: Elixir asks Rust to close a session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionStopReq {
    pub session_id: String,
    pub reason: SessionStopReason,
}

/// `$defs/SessionStopRes`: `stopped` is false when the session was not live.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionStopRes {
    pub stopped: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ShutdownReason {
    LastWindowClosed,
    UserQuit,
    Signal,
    HostStop,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerShutdownReq {
    pub reason: ShutdownReason,
}

// ---- tasks ----

/// `$defs/TaskState`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskState {
    Running,
    Completed,
    Failed,
    Cancelled,
    TimedOut,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct TaskProgress {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pct: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub eta_s: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskCommand {
    pub shell: String,
    pub cwd: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub env: Option<Map<String, Value>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskFiles {
    pub status: String,
    pub output: String,
}

/// `progress` of [`TaskStartReq`]: how to read progress from output lines.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProgressMatcher {
    pub regex: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskStartReq {
    pub session_id: String,
    pub task_id: String,
    pub command: TaskCommand,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
    pub notify: bool,
    pub wake: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<ProgressMatcher>,
    pub files: TaskFiles,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskStartRes {
    pub task_id: String,
    pub os_pid: u64,
    pub started_at: String,
}

/// `$defs/TaskStatus`: answer to `task.status` and `task.cancel`, and the
/// items of task lists.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskStatus {
    pub task_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub state: TaskState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os_pid: Option<u64>,
    pub started_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<TaskProgress>,
}

/// `$defs/TaskIdReq`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskIdReq {
    pub task_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskOutputReq {
    pub task_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tail_lines: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskOutputRes {
    pub tail: String,
    pub bytes_total: u64,
    pub output_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskWaitReq {
    pub task_id: String,
    pub timeout_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub return_on_progress: Option<bool>,
}

/// `$defs/TaskWaitRes`: [`TaskStatus`] plus `timed_out_waiting`, true when
/// the wait ended before the task did.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskWaitRes {
    #[serde(flatten)]
    pub status: TaskStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timed_out_waiting: Option<bool>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CancelSignal {
    Term,
    Kill,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskCancelReq {
    pub task_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signal: Option<CancelSignal>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskListReq {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub state: Option<TaskState>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskListRes {
    pub tasks: Vec<TaskStatus>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TaskProgressEv {
    pub task_id: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pct: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub eta_s: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<String>,
}

// ---- schedules ----

/// `$defs/ScheduleTarget`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScheduleTarget {
    Resume,
    Spawn,
    Ambient,
}

/// `$defs/Priority`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Priority {
    Low,
    Normal,
    High,
}

/// One of `at` (RFC 3339) or `every` (a duration such as `30m`) is set
/// (checked by the receiver).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleCreateReq {
    pub session_id: String,
    pub schedule_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub every: Option<String>,
    pub task: String,
    pub target: ScheduleTarget,
    pub priority: Priority,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleCreateRes {
    pub next_fire_at: String,
}

/// `$defs/Schedule`: an item of schedule lists.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Schedule {
    pub session_id: String,
    pub schedule_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub every: Option<String>,
    pub task: String,
    pub target: ScheduleTarget,
    pub priority: Priority,
    pub next_fire_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleCancelReq {
    pub schedule_id: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleListReq {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleListRes {
    pub schedules: Vec<Schedule>,
}

// ---- delivery and reload ----

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeliverKind {
    TaskDone,
    ScheduleFired,
    Wake,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeliverReq {
    pub event_id: String,
    pub session_id: String,
    pub kind: DeliverKind,
    pub wake: bool,
    pub payload: Map<String, Value>,
    /// Set when the supervisor resends an event it was told to hold.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub redelivery: Option<bool>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeliverResult {
    Accepted,
    Duplicate,
    SessionGone,
    /// Applied (status file final) but the wake waits until the session is open.
    Held,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeliverRes {
    pub result: DeliverResult,
}

/// `$defs/ScheduleFiredPayload`: the payload of a `deliver` with kind
/// `schedule_fired`. `at` is the RFC 3339 time the schedule was due.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleFiredPayload {
    pub schedule_id: String,
    pub at: String,
}

impl ScheduleFiredPayload {
    /// Parses a deliver payload; fails on a missing or mistyped field.
    pub fn from_payload(payload: &Map<String, Value>) -> Result<Self, serde_json::Error> {
        serde_json::from_value(Value::Object(payload.clone()))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReloadBeginReq {
    pub binary: String,
    pub build_id: String,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReloadBeginRes {
    pub reload_token: String,
    pub deadline_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReloadCancelReq {
    pub reload_token: String,
}

// ---- host (channel B) ----

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JcodeStopReason {
    TopicClosed,
    HubStop,
    User,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JcodeStopReq {
    pub reason: JcodeStopReason,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkListReq {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WorkListRes {
    pub tasks: Vec<TaskStatus>,
    pub schedules: Vec<Schedule>,
    /// Live sessions with swarm facts. Optional for older jcodes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sessions: Option<Vec<SessionInfo>>,
}

/// `$defs/SessionInfo`: an item of `work.list` sessions.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionInfo {
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawned_by: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawn_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JcodeState {
    Up,
    Reloading,
    Stopping,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JcodeStateEv {
    pub state: JcodeState,
    pub generation: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionOpenedEv {
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawned_by: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawn_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionClosedEv {
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

// ---- typed body unions ----

macro_rules! body_union {
    ($(#[$meta:meta])* $name:ident, $kind:literal { $($variant:ident($ty:ty) = $wire:literal,)* }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, PartialEq)]
        pub enum $name {
            $($variant($ty),)*
        }

        impl $name {
            /// Every message type that has this kind of body.
            pub const TYPES: &'static [&'static str] = &[$($wire,)*];

            /// The wire `type` of this body.
            pub fn message_type(&self) -> &'static str {
                match self {
                    $(Self::$variant(_) => $wire,)*
                }
            }

            /// Parses `body` as the body of `message_type`.
            pub fn from_parts(message_type: &str, body: Body) -> Result<Self, BodyError> {
                match message_type {
                    $($wire => serde_json::from_value::<$ty>(Value::Object(body))
                        .map(Self::$variant)
                        .map_err(|source| BodyError::Invalid {
                            kind: $kind,
                            message_type: $wire,
                            source,
                        }),)*
                    other => Err(BodyError::UnknownType {
                        kind: $kind,
                        message_type: other.to_string(),
                    }),
                }
            }

            /// Serializes back into an envelope body.
            pub fn to_body(&self) -> Result<Body, BodyError> {
                let (message_type, value) = match self {
                    $(Self::$variant(body) => ($wire, serde_json::to_value(body)),)*
                };
                match value {
                    Ok(Value::Object(map)) => Ok(map),
                    Ok(_) => Err(BodyError::NotObject { message_type }),
                    Err(source) => Err(BodyError::Invalid {
                        kind: $kind,
                        message_type,
                        source,
                    }),
                }
            }
        }
    };
}

body_union! {
    /// The typed body of a request, by message type.
    RequestBody, "request" {
        Hello(HelloReq) = "hello",
        SessionOpen(SessionOpenReq) = "session.open",
        SessionClose(SessionCloseReq) = "session.close",
        SessionUpdate(SessionUpdateReq) = "session.update",
        SessionStop(SessionStopReq) = "session.stop",
        ServerShutdown(ServerShutdownReq) = "server.shutdown",
        TaskStart(TaskStartReq) = "task.start",
        TaskStatus(TaskIdReq) = "task.status",
        TaskOutput(TaskOutputReq) = "task.output",
        TaskWait(TaskWaitReq) = "task.wait",
        TaskCancel(TaskCancelReq) = "task.cancel",
        TaskList(TaskListReq) = "task.list",
        ScheduleCreate(ScheduleCreateReq) = "schedule.create",
        ScheduleCancel(ScheduleCancelReq) = "schedule.cancel",
        ScheduleList(ScheduleListReq) = "schedule.list",
        Deliver(DeliverReq) = "deliver",
        ReloadBegin(ReloadBeginReq) = "reload.begin",
        ReloadCancel(ReloadCancelReq) = "reload.cancel",
        Ping(Empty) = "ping",
        RecordsHint(RecordsHintReq) = "records.hint",
        JcodeStop(JcodeStopReq) = "jcode.stop",
        WorkList(WorkListReq) = "work.list",
    }
}

body_union! {
    /// The typed body of a successful response, by the request's type.
    ResponseBody, "response" {
        Hello(HelloRes) = "hello",
        SessionOpen(Empty) = "session.open",
        SessionClose(Empty) = "session.close",
        SessionUpdate(Empty) = "session.update",
        SessionStop(SessionStopRes) = "session.stop",
        ServerShutdown(Empty) = "server.shutdown",
        TaskStart(TaskStartRes) = "task.start",
        TaskStatus(TaskStatus) = "task.status",
        TaskOutput(TaskOutputRes) = "task.output",
        TaskWait(TaskWaitRes) = "task.wait",
        TaskCancel(TaskStatus) = "task.cancel",
        TaskList(TaskListRes) = "task.list",
        ScheduleCreate(ScheduleCreateRes) = "schedule.create",
        ScheduleCancel(Empty) = "schedule.cancel",
        ScheduleList(ScheduleListRes) = "schedule.list",
        Deliver(DeliverRes) = "deliver",
        ReloadBegin(ReloadBeginRes) = "reload.begin",
        ReloadCancel(Empty) = "reload.cancel",
        Ping(Empty) = "ping",
        RecordsHint(Empty) = "records.hint",
        JcodeStop(Empty) = "jcode.stop",
        WorkList(WorkListRes) = "work.list",
    }
}

body_union! {
    /// The typed body of an event, by message type.
    EventBody, "event" {
        TaskProgress(TaskProgressEv) = "task.progress",
        JcodeState(JcodeStateEv) = "jcode.state",
        SessionOpened(SessionOpenedEv) = "session.opened",
        SessionClosed(SessionClosedEv) = "session.closed",
    }
}
