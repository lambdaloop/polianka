//! jcode supervisor protocol v1.
//!
//! Wire format between the jcode Rust server, the jcode Elixir parent
//! (channel A) and the polianka host (channel B). The hand-written schema
//! `protocol/supervisor.v1.schema.json` is the source of truth; the tests in
//! `tests/fixtures.rs` check these types, the schema and the fixtures against
//! each other.
//!
//! Frames are NDJSON (see [`framing`]). Every frame has `v` and `kind`.
//! Bodies stay untyped JSON objects in the envelope; [`messages`] has the typed
//! bodies and [`RequestBody`], [`ResponseBody`] and [`EventBody`] convert
//! between the two. Unknown fields are ignored everywhere.

pub mod framing;
pub mod messages;

pub use framing::{FrameError, LineBuffer, decode_line, encode_line};
pub use messages::*;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// Protocol version carried in every frame's `v`.
pub const PROTOCOL_VERSION: u32 = 1;

/// Largest frame, in bytes, not counting the trailing newline.
pub const MAX_FRAME_BYTES: usize = 1024 * 1024;

/// A JSON object body.
pub type Body = Map<String, Value>;

/// One protocol frame, tagged by `kind`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum Frame {
    Req(Request),
    Res(Response),
    Ev(Event),
}

/// `kind: req`. The receiver answers with exactly one [`Response`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Request {
    pub v: u32,
    pub id: String,
    #[serde(rename = "type")]
    pub message_type: String,
    pub body: Body,
}

/// `kind: res`. Carries `body` when `ok` is true and `error` when false. A
/// response has no `type`: the receiver knows it from the request id.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Response {
    pub v: u32,
    pub id: String,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub body: Option<Body>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<ErrorBody>,
}

/// `kind: ev`. Fire and forget.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Event {
    pub v: u32,
    #[serde(rename = "type")]
    pub message_type: String,
    pub body: Body,
}

/// The `error` object of a failed response.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorBody {
    pub code: ErrorCode,
    pub message: String,
}

/// Error codes of a failed response (`$defs/ErrorCode`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    UnknownType,
    BadRequest,
    SessionGone,
    NotFound,
    Duplicate,
    Busy,
    ShuttingDown,
    Internal,
}

impl ErrorCode {
    /// Every code, in schema order.
    pub const ALL: &'static [ErrorCode] = &[
        ErrorCode::UnknownType,
        ErrorCode::BadRequest,
        ErrorCode::SessionGone,
        ErrorCode::NotFound,
        ErrorCode::Duplicate,
        ErrorCode::Busy,
        ErrorCode::ShuttingDown,
        ErrorCode::Internal,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            ErrorCode::UnknownType => "unknown_type",
            ErrorCode::BadRequest => "bad_request",
            ErrorCode::SessionGone => "session_gone",
            ErrorCode::NotFound => "not_found",
            ErrorCode::Duplicate => "duplicate",
            ErrorCode::Busy => "busy",
            ErrorCode::ShuttingDown => "shutting_down",
            ErrorCode::Internal => "internal",
        }
    }
}

/// Envelope rule violations that serde alone does not catch.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum EnvelopeError {
    #[error("unsupported protocol version {0} (expected {PROTOCOL_VERSION})")]
    Version(u32),
    #[error("response {0} has ok=true but no body")]
    MissingBody(String),
    #[error("response {0} has ok=false but no error")]
    MissingError(String),
}

impl Frame {
    pub fn version(&self) -> u32 {
        match self {
            Frame::Req(r) => r.v,
            Frame::Res(r) => r.v,
            Frame::Ev(e) => e.v,
        }
    }

    /// Checks the envelope rules: `v` is [`PROTOCOL_VERSION`], a successful
    /// response has a `body` and a failed one has an `error`.
    pub fn validate(&self) -> Result<(), EnvelopeError> {
        let v = self.version();
        if v != PROTOCOL_VERSION {
            return Err(EnvelopeError::Version(v));
        }
        if let Frame::Res(res) = self {
            if res.ok && res.body.is_none() {
                return Err(EnvelopeError::MissingBody(res.id.clone()));
            }
            if !res.ok && res.error.is_none() {
                return Err(EnvelopeError::MissingError(res.id.clone()));
            }
        }
        Ok(())
    }

    /// A request frame with a typed body.
    pub fn request(id: impl Into<String>, body: &RequestBody) -> Result<Frame, BodyError> {
        Ok(Frame::Req(Request {
            v: PROTOCOL_VERSION,
            id: id.into(),
            message_type: body.message_type().to_string(),
            body: body.to_body()?,
        }))
    }

    /// A successful response frame with a typed body.
    pub fn response_ok(id: impl Into<String>, body: &ResponseBody) -> Result<Frame, BodyError> {
        Ok(Frame::Res(Response {
            v: PROTOCOL_VERSION,
            id: id.into(),
            ok: true,
            body: Some(body.to_body()?),
            error: None,
        }))
    }

    /// A failed response frame.
    pub fn response_err(
        id: impl Into<String>,
        code: ErrorCode,
        message: impl Into<String>,
    ) -> Frame {
        Frame::Res(Response {
            v: PROTOCOL_VERSION,
            id: id.into(),
            ok: false,
            body: None,
            error: Some(ErrorBody {
                code,
                message: message.into(),
            }),
        })
    }

    /// An event frame with a typed body.
    pub fn event(body: &EventBody) -> Result<Frame, BodyError> {
        Ok(Frame::Ev(Event {
            v: PROTOCOL_VERSION,
            message_type: body.message_type().to_string(),
            body: body.to_body()?,
        }))
    }
}

impl Request {
    pub fn typed_body(&self) -> Result<RequestBody, BodyError> {
        RequestBody::from_parts(&self.message_type, self.body.clone())
    }
}

impl Response {
    /// The typed body of a successful response. `message_type` is the type
    /// of the request this answers.
    pub fn typed_body(&self, message_type: &str) -> Result<Option<ResponseBody>, BodyError> {
        self.body
            .as_ref()
            .map(|body| ResponseBody::from_parts(message_type, body.clone()))
            .transpose()
    }
}

impl Event {
    pub fn typed_body(&self) -> Result<EventBody, BodyError> {
        EventBody::from_parts(&self.message_type, self.body.clone())
    }
}

/// One entry of the schema's `x-messages` table. Body names are `$defs`
/// names.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MessageSpec {
    pub name: &'static str,
    pub channel: &'static str,
    pub direction: &'static str,
    pub req: Option<&'static str>,
    pub res: Option<&'static str>,
    pub ev: Option<&'static str>,
    /// `role` variants of a message whose bodies are a `oneOf` (only `hello`).
    pub variants: &'static [&'static str],
}

const fn req_res(
    name: &'static str,
    channel: &'static str,
    direction: &'static str,
    req: &'static str,
    res: &'static str,
) -> MessageSpec {
    MessageSpec {
        name,
        channel,
        direction,
        req: Some(req),
        res: Some(res),
        ev: None,
        variants: &[],
    }
}

const fn ev(
    name: &'static str,
    channel: &'static str,
    direction: &'static str,
    ev: &'static str,
) -> MessageSpec {
    MessageSpec {
        name,
        channel,
        direction,
        req: None,
        res: None,
        ev: Some(ev),
        variants: &[],
    }
}

const RUST_ELIXIR: &str = "rust->elixir";
const ELIXIR_RUST: &str = "elixir->rust";
const HOST_JCODE: &str = "host->jcode";
const JCODE_HOST: &str = "jcode->host";

/// Every message type, matching the schema's `x-messages` exactly.
pub const MESSAGES: &[MessageSpec] = &[
    MessageSpec {
        name: "hello",
        channel: "A,B",
        direction: "rust->elixir (A), jcode->host (B)",
        req: Some("HelloReq"),
        res: Some("HelloRes"),
        ev: None,
        variants: &["rust", "jcode"],
    },
    req_res("session.open", "A", RUST_ELIXIR, "SessionOpenReq", "Empty"),
    req_res(
        "session.close",
        "A",
        RUST_ELIXIR,
        "SessionCloseReq",
        "Empty",
    ),
    req_res(
        "session.update",
        "A",
        RUST_ELIXIR,
        "SessionUpdateReq",
        "Empty",
    ),
    req_res(
        "session.stop",
        "A",
        ELIXIR_RUST,
        "SessionStopReq",
        "SessionStopRes",
    ),
    req_res(
        "server.shutdown",
        "A",
        RUST_ELIXIR,
        "ServerShutdownReq",
        "Empty",
    ),
    req_res(
        "task.start",
        "A",
        RUST_ELIXIR,
        "TaskStartReq",
        "TaskStartRes",
    ),
    req_res("task.status", "A", RUST_ELIXIR, "TaskIdReq", "TaskStatus"),
    req_res(
        "task.output",
        "A",
        RUST_ELIXIR,
        "TaskOutputReq",
        "TaskOutputRes",
    ),
    req_res("task.wait", "A", RUST_ELIXIR, "TaskWaitReq", "TaskWaitRes"),
    req_res(
        "task.cancel",
        "A",
        RUST_ELIXIR,
        "TaskCancelReq",
        "TaskStatus",
    ),
    req_res("task.list", "A", RUST_ELIXIR, "TaskListReq", "TaskListRes"),
    ev("task.progress", "A", ELIXIR_RUST, "TaskProgressEv"),
    req_res(
        "schedule.create",
        "A",
        RUST_ELIXIR,
        "ScheduleCreateReq",
        "ScheduleCreateRes",
    ),
    req_res(
        "schedule.cancel",
        "A",
        RUST_ELIXIR,
        "ScheduleCancelReq",
        "Empty",
    ),
    req_res(
        "schedule.list",
        "A",
        RUST_ELIXIR,
        "ScheduleListReq",
        "ScheduleListRes",
    ),
    req_res("deliver", "A", ELIXIR_RUST, "DeliverReq", "DeliverRes"),
    req_res(
        "reload.begin",
        "A",
        RUST_ELIXIR,
        "ReloadBeginReq",
        "ReloadBeginRes",
    ),
    req_res(
        "reload.cancel",
        "A",
        RUST_ELIXIR,
        "ReloadCancelReq",
        "Empty",
    ),
    req_res("ping", "A", ELIXIR_RUST, "Empty", "Empty"),
    req_res("records.hint", "A", RUST_ELIXIR, "RecordsHintReq", "Empty"),
    req_res("jcode.stop", "B", HOST_JCODE, "JcodeStopReq", "Empty"),
    req_res("work.list", "B", HOST_JCODE, "WorkListReq", "WorkListRes"),
    ev("jcode.state", "B", JCODE_HOST, "JcodeStateEv"),
    ev("session.opened", "B", JCODE_HOST, "SessionOpenedEv"),
    ev("session.closed", "B", JCODE_HOST, "SessionClosedEv"),
];

/// Looks up a message type.
pub fn message_spec(name: &str) -> Option<&'static MessageSpec> {
    MESSAGES.iter().find(|spec| spec.name == name)
}
