use super::*;
use jcode_supervisor_protocol::{
    encode_line, Empty, ErrorCode, Frame, HelloReq, HelloRes, HelloRustRes, LineBuffer,
    ReloadBeginRes, Request, RequestBody, Response, ResponseBody, StartKind,
};
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};

const WAIT: Duration = Duration::from_secs(5);

struct FakeSupervisor {
    _dir: tempfile::TempDir,
    listener: UnixListener,
    socket: PathBuf,
}

impl FakeSupervisor {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        let socket = dir.path().join("sup.sock");
        let listener = UnixListener::bind(&socket).expect("bind fake supervisor");
        Self {
            _dir: dir,
            listener,
            socket,
        }
    }

    fn config(&self, generation: u64, reload_token: Option<&str>) -> SupervisorConfig {
        SupervisorConfig {
            socket: self.socket.clone(),
            generation,
            reload_token: reload_token.map(str::to_string),
        }
    }

    async fn accept(&self) -> Peer {
        let (stream, _) = tokio::time::timeout(WAIT, self.listener.accept())
            .await
            .expect("accept timeout")
            .expect("accept");
        Peer {
            stream,
            buffer: LineBuffer::new(),
        }
    }
}

struct Peer {
    stream: UnixStream,
    buffer: LineBuffer,
}

impl Peer {
    async fn next(&mut self) -> Frame {
        let mut chunk = [0u8; 4096];
        loop {
            if let Some(frame) = self.buffer.next_frame() {
                return frame.expect("valid frame from rust");
            }
            let n = tokio::time::timeout(WAIT, self.stream.read(&mut chunk))
                .await
                .expect("read timeout")
                .expect("read");
            assert!(n > 0, "rust side closed the link");
            self.buffer.push(&chunk[..n]);
        }
    }

    async fn next_request(&mut self) -> Request {
        match self.next().await {
            Frame::Req(request) => request,
            other => panic!("expected a request, got {other:?}"),
        }
    }

    async fn next_response(&mut self) -> Response {
        match self.next().await {
            Frame::Res(response) => response,
            other => panic!("expected a response, got {other:?}"),
        }
    }

    async fn send(&mut self, frame: &Frame) {
        let line = encode_line(frame).expect("encode");
        self.stream.write_all(&line).await.expect("write");
    }

    async fn answer_hello(&mut self) -> Request {
        let request = self.next_request().await;
        assert_eq!(request.message_type, "hello");
        let body = ResponseBody::Hello(HelloRes::Rust(HelloRustRes {
            server_id: "srv-1".to_string(),
            generation: 3,
            granted: Vec::new(),
            held_events: 0,
            heartbeat_ms: 10_000,
        }));
        self.send(&Frame::response_ok(request.id.clone(), &body).unwrap())
            .await;
        request
    }
}

fn info() -> HelloInfo {
    HelloInfo {
        build_id: "v1.2.3-test".to_string(),
        sessions: vec!["s-a".to_string(), "s-b".to_string()],
    }
}

fn no_hook() -> DisconnectHook {
    Box::new(|| {})
}

fn channel_hook() -> (DisconnectHook, tokio::sync::oneshot::Receiver<()>) {
    let (tx, rx) = tokio::sync::oneshot::channel();
    (
        Box::new(move || {
            let _ = tx.send(());
        }),
        rx,
    )
}

async fn connected(fake: &FakeSupervisor, hook: DisconnectHook) -> (SupervisorLink, Peer) {
    let config = fake.config(3, None);
    let (link, peer) = tokio::join!(SupervisorLink::connect(&config, info(), hook), async {
        let mut peer = fake.accept().await;
        peer.answer_hello().await;
        peer
    });
    (link.expect("connect"), peer)
}

#[test]
fn supervisor_link_config_requires_socket() {
    assert_eq!(
        SupervisorConfig::from_values(None, Some("2".into()), None),
        None
    );
    assert_eq!(
        SupervisorConfig::from_values(Some("".into()), Some("2".into()), None),
        None
    );
    let fresh = SupervisorConfig::from_values(
        Some("/tmp/s.sock".into()),
        Some("2".into()),
        Some("".into()),
    )
    .unwrap();
    assert_eq!(fresh.socket, PathBuf::from("/tmp/s.sock"));
    assert_eq!(fresh.generation, 2);
    assert_eq!(fresh.reload_token, None);
    let reload =
        SupervisorConfig::from_values(Some("/tmp/s.sock".into()), None, Some("tok".into()))
            .unwrap();
    assert_eq!(reload.generation, 0);
    assert_eq!(reload.reload_token.as_deref(), Some("tok"));
}

#[tokio::test]
async fn supervisor_link_unsupervised_is_noop() {
    // The tests never install the process-wide link.
    assert!(!is_supervised());
    session_opened("s-1", "/tmp", None);
    session_closed("s-1", SessionCloseReason::Closed);
    session_update("s-1", Some("s-0"), Some("m"), Some("high"), None, None);
    set_stop_session_handler(Arc::new(|_, _| Box::pin(async { true })));
    cancel_reload("tok");
    shutdown(ShutdownReason::Signal).await;
    assert_eq!(
        begin_reload("/bin/jcode", "b", "test").await,
        Err(LinkError::NotSupervised)
    );
    assert_eq!(
        begin_reload_blocking("/bin/jcode", "b", "test"),
        Err(LinkError::NotSupervised)
    );
    if std::env::var_os(ENV_SOCK).is_none() {
        assert_eq!(connect_from_env(info()).await, Ok(false));
        assert!(!is_supervised());
    }
}

#[tokio::test]
async fn supervisor_link_hello_fresh_fields() {
    let fake = FakeSupervisor::new();
    let config = fake.config(4, None);
    let (link, hello) = tokio::join!(SupervisorLink::connect(&config, info(), no_hook()), async {
        let mut peer = fake.accept().await;
        let hello = peer.answer_hello().await;
        (peer, hello)
    });
    let link = link.expect("connect");
    let (_peer, hello) = hello;
    assert!(hello.id.starts_with("r-"), "rust ids use r-: {}", hello.id);
    let body = serde_json::Value::Object(hello.body.clone());
    assert_eq!(body["role"], "rust");
    assert_eq!(body["pid"], u64::from(std::process::id()));
    assert_eq!(body["build_id"], "v1.2.3-test");
    assert_eq!(body["generation"], 4);
    assert_eq!(body["start"], "fresh");
    assert!(body.get("reload_token").is_none());
    assert_eq!(body["sessions"], serde_json::json!(["s-a", "s-b"]));
    assert_eq!(
        body["caps"],
        serde_json::json!(["records:task", "records:schedule"])
    );
    assert_eq!(link.hello().server_id, "srv-1");
}

#[tokio::test]
async fn supervisor_link_hello_reload_fields() {
    let fake = FakeSupervisor::new();
    let config = fake.config(5, Some("rt-9"));
    let (link, hello) = tokio::join!(SupervisorLink::connect(&config, info(), no_hook()), async {
        let mut peer = fake.accept().await;
        let hello = peer.answer_hello().await;
        (peer, hello)
    });
    link.expect("connect");
    let (_peer, hello) = hello;
    match hello.typed_body().expect("typed hello") {
        RequestBody::Hello(HelloReq::Rust(req)) => {
            assert_eq!(req.generation, 5);
            assert_eq!(req.start, StartKind::Reload);
            assert_eq!(req.reload_token.as_deref(), Some("rt-9"));
        }
        other => panic!("unexpected hello body {other:?}"),
    }
}

#[tokio::test]
async fn supervisor_link_hello_error_fails_connect() {
    let fake = FakeSupervisor::new();
    let config = fake.config(1, None);
    let (hook, mut hook_rx) = channel_hook();
    let (link, _peer) = tokio::join!(SupervisorLink::connect(&config, info(), hook), async {
        let mut peer = fake.accept().await;
        let request = peer.next_request().await;
        peer.send(&Frame::response_err(
            request.id,
            ErrorCode::Duplicate,
            "already have a rust server",
        ))
        .await;
        peer
    });
    match link {
        Err(LinkError::Rejected { code, .. }) => assert_eq!(code, "duplicate"),
        Err(other) => panic!("unexpected error {other:?}"),
        Ok(_) => panic!("connect must fail"),
    }
    assert!(hook_rx.try_recv().is_err(), "hook must not run");
}

#[tokio::test]
async fn supervisor_link_hello_timeout_fails_connect() {
    let fake = FakeSupervisor::new();
    let config = fake.config(1, None);
    let (link, _peer) = tokio::join!(
        SupervisorLink::connect_with_timeout(
            &config,
            info(),
            no_hook(),
            Duration::from_millis(200)
        ),
        async {
            let mut peer = fake.accept().await;
            let _ = peer.next_request().await;
            peer
        }
    );
    assert!(matches!(link, Err(LinkError::Timeout)));
}

#[tokio::test]
async fn supervisor_link_connect_without_listener_fails() {
    let dir = tempfile::tempdir().unwrap();
    let config = SupervisorConfig {
        socket: dir.path().join("missing.sock"),
        generation: 0,
        reload_token: None,
    };
    assert!(matches!(
        SupervisorLink::connect(&config, info(), no_hook()).await,
        Err(LinkError::Io(_))
    ));
}

#[tokio::test]
async fn supervisor_link_ping_answered_while_request_pending() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected(&fake, no_hook()).await;
    let reload = tokio::spawn({
        let link = link.clone();
        async move { link.begin_reload("/opt/jcode", "v2", "selfdev").await }
    });
    let begin = peer.next_request().await;
    assert_eq!(begin.message_type, "reload.begin");
    match begin.typed_body().unwrap() {
        RequestBody::ReloadBegin(req) => {
            assert_eq!(req.binary, "/opt/jcode");
            assert_eq!(req.build_id, "v2");
            assert_eq!(req.reason, "selfdev");
        }
        other => panic!("unexpected body {other:?}"),
    }
    // reload.begin is still unanswered: ping must be answered regardless.
    peer.send(&Frame::request("e-1", &RequestBody::Ping(Empty {})).unwrap())
        .await;
    let pong = peer.next_response().await;
    assert_eq!(pong.id, "e-1");
    assert!(pong.ok);
    assert!(!reload.is_finished());
    // Unknown requests get an error, not silence.
    peer.send(&Frame::Req(Request {
        v: 1,
        id: "e-2".to_string(),
        message_type: "nope".to_string(),
        body: Default::default(),
    }))
    .await;
    let unknown = peer.next_response().await;
    assert_eq!(unknown.id, "e-2");
    assert!(!unknown.ok);
    assert_eq!(unknown.error.unwrap().code, ErrorCode::UnknownType);

    let res = ResponseBody::ReloadBegin(ReloadBeginRes {
        reload_token: "tok-7".to_string(),
        deadline_ms: 30_000,
    });
    peer.send(&Frame::response_ok(begin.id, &res).unwrap())
        .await;
    let token = tokio::time::timeout(WAIT, reload).await.unwrap().unwrap();
    assert_eq!(token, Ok("tok-7".to_string()));
}

#[tokio::test]
async fn supervisor_link_begin_reload_error_response() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected(&fake, no_hook()).await;
    let reload = tokio::spawn({
        let link = link.clone();
        async move { link.begin_reload("/opt/jcode", "v2", "selfdev").await }
    });
    let begin = peer.next_request().await;
    peer.send(&Frame::response_err(
        begin.id,
        ErrorCode::Busy,
        "reload in progress",
    ))
    .await;
    let result = tokio::time::timeout(WAIT, reload).await.unwrap().unwrap();
    assert_eq!(
        result,
        Err(LinkError::Rejected {
            code: "busy".to_string(),
            message: "reload in progress".to_string(),
        })
    );
    // An error leaves the link usable.
    assert!(!link.is_closed());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn supervisor_link_begin_reload_blocking_returns_token() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected(&fake, no_hook()).await;
    let reload = tokio::task::spawn_blocking({
        let link = link.clone();
        move || link.begin_reload_blocking("/opt/jcode", "v2", "upgrade")
    });
    let begin = peer.next_request().await;
    let res = ResponseBody::ReloadBegin(ReloadBeginRes {
        reload_token: "tok-b".to_string(),
        deadline_ms: 1_000,
    });
    peer.send(&Frame::response_ok(begin.id, &res).unwrap())
        .await;
    let token = tokio::time::timeout(WAIT, reload).await.unwrap().unwrap();
    assert_eq!(token, Ok("tok-b".to_string()));
}

#[tokio::test]
async fn supervisor_link_eof_runs_disconnect_hook() {
    let fake = FakeSupervisor::new();
    let (hook, hook_rx) = channel_hook();
    let (link, peer) = connected(&fake, hook).await;
    let pending = tokio::spawn({
        let link = link.clone();
        async move { link.begin_reload("/opt/jcode", "v2", "x").await }
    });
    drop(peer);
    tokio::time::timeout(WAIT, hook_rx)
        .await
        .expect("hook ran in time")
        .expect("hook sent");
    assert!(link.is_closed());
    let result = tokio::time::timeout(WAIT, pending).await.unwrap().unwrap();
    assert_eq!(result, Err(LinkError::Closed));
    assert_eq!(
        link.begin_reload("/opt/jcode", "v2", "x").await,
        Err(LinkError::Closed)
    );
}

#[tokio::test]
async fn supervisor_link_notifications_and_shutdown() {
    let fake = FakeSupervisor::new();
    let (hook, mut hook_rx) = channel_hook();
    let (link, mut peer) = connected(&fake, hook).await;
    link.session_opened("s-1", "/work", Some("s-0"));
    link.session_closed("s-1", SessionCloseReason::Closed);
    link.cancel_reload("tok-x");
    let open = peer.next_request().await;
    assert_eq!(open.message_type, "session.open");
    let open_body = serde_json::Value::Object(open.body.clone());
    assert_eq!(open_body["session_id"], "s-1");
    assert_eq!(open_body["cwd"], "/work");
    assert_eq!(open_body["parent_session_id"], "s-0");
    let close = peer.next_request().await;
    assert_eq!(close.message_type, "session.close");
    assert_eq!(
        serde_json::Value::Object(close.body.clone())["reason"],
        "closed"
    );
    let cancel = peer.next_request().await;
    assert_eq!(cancel.message_type, "reload.cancel");

    let shutdown = tokio::spawn({
        let link = link.clone();
        async move { link.shutdown(ShutdownReason::UserQuit).await }
    });
    let req = peer.next_request().await;
    assert_eq!(req.message_type, "server.shutdown");
    assert_eq!(
        serde_json::Value::Object(req.body.clone())["reason"],
        "user_quit"
    );
    peer.send(&Frame::response_ok(req.id, &ResponseBody::ServerShutdown(Empty {})).unwrap())
        .await;
    assert_eq!(
        tokio::time::timeout(WAIT, shutdown).await.unwrap().unwrap(),
        Ok(())
    );
    // An announced shutdown makes the closing socket expected.
    drop(peer);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(link.is_closed());
    assert!(
        hook_rx.try_recv().is_err(),
        "hook must not run after shutdown"
    );
}

#[test]
fn session_update_req_drops_blank_fields() {
    let req = session_update_req(
        "w-1",
        Some("c-1"),
        Some(" claude-opus-4-6 "),
        Some(""),
        Some("headless"),
        None,
    );
    assert_eq!(req.session_id, "w-1");
    assert_eq!(req.spawned_by.as_deref(), Some("c-1"));
    assert_eq!(req.model.as_deref(), Some("claude-opus-4-6"));
    assert_eq!(req.effort, None);
    assert_eq!(req.spawn_mode.as_deref(), Some("headless"));
    assert_eq!(req.label, None);
}

#[tokio::test]
async fn supervisor_link_sends_session_update() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected(&fake, no_hook()).await;
    link.session_update(session_update_req(
        "w-1",
        Some("c-1"),
        Some("claude-opus-4-6"),
        Some("high"),
        Some("headless"),
        Some("parser"),
    ));
    let req = peer.next_request().await;
    assert_eq!(req.message_type, "session.update");
    let body = serde_json::Value::Object(req.body.clone());
    assert_eq!(
        body,
        serde_json::json!({
            "session_id": "w-1",
            "spawned_by": "c-1",
            "model": "claude-opus-4-6",
            "effort": "high",
            "spawn_mode": "headless",
            "label": "parser"
        })
    );
    peer.send(&Frame::response_ok(req.id, &ResponseBody::SessionUpdate(Empty {})).unwrap())
        .await;
}

fn stop_request(id: &str, session_id: &str) -> Frame {
    Frame::request(
        id,
        &RequestBody::SessionStop(jcode_supervisor_protocol::SessionStopReq {
            session_id: session_id.to_string(),
            reason: SessionStopReason::ParentClosed,
        }),
    )
    .unwrap()
}

#[tokio::test]
async fn supervisor_link_session_stop_without_handler_reports_not_stopped() {
    let fake = FakeSupervisor::new();
    let (_link, mut peer) = connected(&fake, no_hook()).await;
    peer.send(&stop_request("e-1", "w-1")).await;
    let res = peer.next_response().await;
    assert_eq!(res.id, "e-1");
    assert!(res.ok);
    assert_eq!(
        res.typed_body("session.stop").unwrap(),
        Some(ResponseBody::SessionStop(
            jcode_supervisor_protocol::SessionStopRes { stopped: false }
        ))
    );
}

#[tokio::test]
async fn supervisor_link_session_stop_calls_handler() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected(&fake, no_hook()).await;
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    link.set_stop_session_handler(Arc::new(move |session_id: String, reason| {
        let tx = tx.clone();
        Box::pin(async move {
            let known = session_id == "w-1";
            let _ = tx.send((session_id, reason));
            known
        })
    }));
    for (id, session, expected) in [("e-1", "w-1", true), ("e-2", "nope", false)] {
        peer.send(&stop_request(id, session)).await;
        let res = peer.next_response().await;
        assert_eq!(res.id, id);
        assert_eq!(
            res.typed_body("session.stop").unwrap(),
            Some(ResponseBody::SessionStop(
                jcode_supervisor_protocol::SessionStopRes { stopped: expected }
            ))
        );
        let (seen, reason) = rx.recv().await.unwrap();
        assert_eq!(seen, session);
        assert_eq!(reason, SessionStopReason::ParentClosed);
    }
}

// ---- step 6: supervised tasks ----

use crate::background::BackgroundTaskManager;
use crate::bus::BackgroundTaskStatus;
use jcode_supervisor_protocol::{
    DeliverKind, DeliverRes, TaskListRes, TaskStartRes as StartRes, TaskState as State,
    TaskStatus as Status,
};

fn leaked_manager() -> &'static BackgroundTaskManager {
    let dir = tempfile::tempdir().expect("tempdir").keep();
    let manager: &'static BackgroundTaskManager =
        Box::leak(Box::new(BackgroundTaskManager::with_output_dir(dir)));
    manager.set_supervisor_id(Some("srv-1".to_string()));
    manager
}

async fn connected_with(
    fake: &FakeSupervisor,
    manager: &'static BackgroundTaskManager,
) -> (SupervisorLink, Peer) {
    let config = fake.config(3, None);
    let (link, peer) = tokio::join!(
        SupervisorLink::connect_with_manager(&config, info(), no_hook(), WAIT, manager),
        async {
            let mut peer = fake.accept().await;
            peer.answer_hello().await;
            peer
        }
    );
    (link.expect("connect"), peer)
}

fn task_done(event_id: &str, task_id: &str, state: &str, exit_code: i64) -> Frame {
    task_done_for(event_id, "s-a", task_id, state, exit_code, None)
}

fn task_done_for(
    event_id: &str,
    session_id: &str,
    task_id: &str,
    state: &str,
    exit_code: i64,
    redelivery: Option<bool>,
) -> Frame {
    let payload = serde_json::json!({
        "task_id": task_id,
        "state": state,
        "exit_code": exit_code,
        "duration_ms": 42,
        "tail": "hello\n",
    });
    let body = RequestBody::Deliver(DeliverReq {
        event_id: event_id.to_string(),
        session_id: session_id.to_string(),
        kind: DeliverKind::TaskDone,
        wake: true,
        payload: payload.as_object().cloned().unwrap(),
        redelivery,
    });
    Frame::request(format!("req-{event_id}"), &body).unwrap()
}

async fn deliver_result(peer: &mut Peer, frame: Frame) -> DeliverResult {
    peer.send(&frame).await;
    let response = peer.next_response().await;
    assert!(response.ok, "deliver failed: {response:?}");
    match response.typed_body("deliver").unwrap() {
        Some(ResponseBody::Deliver(DeliverRes { result })) => result,
        other => panic!("unexpected deliver response: {other:?}"),
    }
}

async fn register_running(manager: &'static BackgroundTaskManager) -> String {
    let info = manager.reserve_task_info();
    tokio::fs::write(
        &info.output_file,
        "hello\n\n--- Command finished with exit code: 0 ---\n",
    )
    .await
    .unwrap();
    manager
        .register_supervised_task(
            &info,
            "bash",
            Some("echo hello".to_string()),
            "s-a",
            std::process::id(),
            &chrono::Utc::now().to_rfc3339(),
            true,
            true,
            "srv-1",
        )
        .await;
    info.task_id
}

#[tokio::test]
async fn supervisor_link_start_task_round_trip() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (link, mut peer) = connected_with(&fake, manager).await;
    assert_eq!(link.server_id(), "srv-1");

    let req = TaskStartReq {
        session_id: "s-a".to_string(),
        task_id: "t-1".to_string(),
        command: TaskCommand {
            shell: "echo hi".to_string(),
            cwd: "/tmp".to_string(),
            env: None,
        },
        timeout_ms: Some(1_000),
        notify: true,
        wake: false,
        progress: None,
        files: TaskFiles {
            status: "/tmp/t-1.status.json".to_string(),
            output: "/tmp/t-1.output".to_string(),
        },
    };
    let (result, ()) = tokio::join!(link.start_task(req), async {
        let request = peer.next_request().await;
        assert_eq!(request.message_type, "task.start");
        match request.typed_body().unwrap() {
            RequestBody::TaskStart(body) => {
                assert_eq!(body.task_id, "t-1");
                assert_eq!(body.command.shell, "echo hi");
                assert_eq!(body.timeout_ms, Some(1_000));
            }
            other => panic!("unexpected body {other:?}"),
        }
        let res = ResponseBody::TaskStart(StartRes {
            task_id: "t-1".to_string(),
            os_pid: 4242,
            started_at: "2026-12-01T00:00:00Z".to_string(),
        });
        peer.send(&Frame::response_ok(request.id, &res).unwrap())
            .await;
    });
    let res = result.expect("start_task");
    assert_eq!(res.os_pid, 4242);
    assert_eq!(res.task_id, "t-1");
}

#[tokio::test]
async fn supervisor_link_cancel_and_list_tasks() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_with(&fake, leaked_manager()).await;
    let status = Status {
        task_id: "t-2".to_string(),
        session_id: Some("s-a".to_string()),
        state: State::Cancelled,
        exit_code: Some(143),
        os_pid: Some(7),
        started_at: "2026-12-01T00:00:00Z".to_string(),
        finished_at: Some("2026-12-01T00:00:01Z".to_string()),
        progress: None,
    };
    let (result, ()) = tokio::join!(link.cancel_task("t-2", Some(CancelSignal::Kill)), async {
        let request = peer.next_request().await;
        assert_eq!(request.message_type, "task.cancel");
        let res = ResponseBody::TaskCancel(status.clone());
        peer.send(&Frame::response_ok(request.id, &res).unwrap())
            .await;
    });
    assert_eq!(result.expect("cancel").state, State::Cancelled);

    let (result, ()) = tokio::join!(link.list_tasks(TaskListReq::default()), async {
        let request = peer.next_request().await;
        assert_eq!(request.message_type, "task.list");
        let res = ResponseBody::TaskList(TaskListRes {
            tasks: vec![status.clone()],
        });
        peer.send(&Frame::response_ok(request.id, &res).unwrap())
            .await;
    });
    assert_eq!(result.expect("list").len(), 1);
}

#[tokio::test]
async fn supervisor_link_deliver_finalizes_then_dedupes() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (_link, mut peer) = connected_with(&fake, manager).await;
    let task_id = register_running(manager).await;

    let result = deliver_result(&mut peer, task_done("ev-1", &task_id, "completed", 0)).await;
    assert_eq!(result, DeliverResult::Accepted);
    let status = manager.status(&task_id).await.expect("status");
    assert_eq!(status.status, BackgroundTaskStatus::Completed);
    assert_eq!(status.exit_code, Some(0));

    // A redelivery (same task, new event id) finds a terminal status file.
    let result = deliver_result(&mut peer, task_done("ev-2", &task_id, "completed", 0)).await;
    assert_eq!(result, DeliverResult::Duplicate);
}

#[tokio::test]
async fn supervisor_link_deliver_failed_exit_code() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (_link, mut peer) = connected_with(&fake, manager).await;
    let task_id = register_running(manager).await;

    let result = deliver_result(&mut peer, task_done("ev-3", &task_id, "failed", 3)).await;
    assert_eq!(result, DeliverResult::Accepted);
    let status = manager.status(&task_id).await.expect("status");
    assert_eq!(status.status, BackgroundTaskStatus::Failed);
    assert_eq!(status.exit_code, Some(3));
}

#[tokio::test]
async fn supervisor_link_deliver_without_status_file_is_session_gone() {
    let fake = FakeSupervisor::new();
    let (_link, mut peer) = connected_with(&fake, leaked_manager()).await;
    let result = deliver_result(&mut peer, task_done("ev-4", "missing-task", "completed", 0)).await;
    assert_eq!(result, DeliverResult::SessionGone);
}

#[tokio::test]
async fn supervisor_link_deliver_feeds_foreground_watch() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (link, mut peer) = connected_with(&fake, manager).await;
    let mut watch = link.watch_foreground("fg-1");

    let result = deliver_result(&mut peer, task_done("ev-5", "fg-1", "completed", 0)).await;
    assert_eq!(result, DeliverResult::Accepted);
    let delivered = watch.recv_timeout(WAIT).await.expect("delivery");
    assert_eq!(delivered.event_id, "ev-5");
    // No status file was written for the foreground task.
    assert!(manager.status("fg-1").await.is_none());
}

// ---- step 8b: held wakes ----

/// Completion events published for `task_id` so far (drains `events`).
fn completions_for(
    events: &mut tokio::sync::broadcast::Receiver<crate::bus::BusEvent>,
    task_id: &str,
) -> Vec<crate::bus::BackgroundTaskCompleted> {
    let mut found = Vec::new();
    loop {
        match events.try_recv() {
            Ok(crate::bus::BusEvent::BackgroundTaskCompleted(event))
                if event.task_id == task_id =>
            {
                found.push(event)
            }
            Ok(_) | Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => {}
            Err(_) => return found,
        }
    }
}

#[tokio::test]
async fn supervisor_link_deliver_holds_wake_for_closed_session() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (link, mut peer) = connected_with(&fake, manager).await;
    let mut events = crate::bus::Bus::global().subscribe();

    // Never opened.
    let task_id = register_running(manager).await;
    let frame = task_done_for("ev-h1", "s-z", &task_id, "completed", 0, None);
    assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);
    let status = manager.status(&task_id).await.expect("status");
    assert_eq!(status.status, BackgroundTaskStatus::Completed);
    assert_eq!(status.exit_code, Some(0));
    assert!(completions_for(&mut events, &task_id).is_empty());

    // Open in the hello, then closed by this link.
    link.session_closed("s-b", SessionCloseReason::Closed);
    assert_eq!(peer.next_request().await.message_type, "session.close");
    let task_id = register_running(manager).await;
    let frame = task_done_for("ev-h2", "s-b", &task_id, "failed", 2, None);
    assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);
    let status = manager.status(&task_id).await.expect("status");
    assert_eq!(status.status, BackgroundTaskStatus::Failed);
    assert!(completions_for(&mut events, &task_id).is_empty());
}

#[tokio::test]
async fn supervisor_link_redelivery_publishes_once_after_open() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (link, mut peer) = connected_with(&fake, manager).await;
    let mut events = crate::bus::Bus::global().subscribe();
    let task_id = register_running(manager).await;

    let frame = task_done_for("ev-r1", "s-y", &task_id, "completed", 0, None);
    assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);
    assert!(completions_for(&mut events, &task_id).is_empty());

    link.session_opened("s-y", "/work", None);
    assert_eq!(peer.next_request().await.message_type, "session.open");
    let frame = task_done_for("ev-r1", "s-y", &task_id, "completed", 0, Some(true));
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::Accepted
    );
    let published = completions_for(&mut events, &task_id);
    assert_eq!(published.len(), 1, "{published:?}");
    assert_eq!(published[0].status, BackgroundTaskStatus::Completed);
    assert_eq!(published[0].exit_code, Some(0));
    assert_eq!(published[0].session_id, "s-a");
    assert!(published[0].notify && published[0].wake);
    assert!(published[0].output_preview.contains("hello"));

    // The same redelivery again publishes nothing.
    let frame = task_done_for("ev-r1", "s-y", &task_id, "completed", 0, Some(true));
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::Duplicate
    );
    assert!(completions_for(&mut events, &task_id).is_empty());
}

#[tokio::test]
async fn supervisor_link_redelivery_for_closed_session_is_held_again() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (_link, mut peer) = connected_with(&fake, manager).await;
    let mut events = crate::bus::Bus::global().subscribe();
    let task_id = register_running(manager).await;

    let frame = task_done_for("ev-c1", "s-x", &task_id, "completed", 0, None);
    assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);
    for _ in 0..2 {
        let frame = task_done_for("ev-c1", "s-x", &task_id, "completed", 0, Some(true));
        assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);
    }
    assert!(completions_for(&mut events, &task_id).is_empty());
    let status = manager.status(&task_id).await.expect("status");
    assert_eq!(status.status, BackgroundTaskStatus::Completed);

    // A redelivery whose status file is gone, open session or not.
    let frame = task_done_for("ev-c2", "s-x", "missing-task", "completed", 0, Some(true));
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::SessionGone
    );
    let frame = task_done_for("ev-c3", "s-a", "missing-task", "completed", 0, Some(true));
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::SessionGone
    );
}

#[tokio::test]
async fn supervisor_link_deliver_to_open_session_publishes_at_once() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (_link, mut peer) = connected_with(&fake, manager).await;
    let mut events = crate::bus::Bus::global().subscribe();
    let task_id = register_running(manager).await;

    // "s-a" is open from the hello.
    let frame = task_done_for("ev-o1", "s-a", &task_id, "completed", 0, None);
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::Accepted
    );
    let published = completions_for(&mut events, &task_id);
    assert_eq!(published.len(), 1, "{published:?}");
    assert!(published[0].wake);
    let frame = task_done_for("ev-o2", "s-a", &task_id, "completed", 0, None);
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::Duplicate
    );
    assert!(completions_for(&mut events, &task_id).is_empty());
}

#[test]
fn supervisor_link_task_start_omits_missing_timeout() {
    let req = TaskStartReq {
        session_id: "s-a".to_string(),
        task_id: "t-3".to_string(),
        command: TaskCommand {
            shell: "true".to_string(),
            cwd: "/".to_string(),
            env: None,
        },
        timeout_ms: None,
        notify: false,
        wake: false,
        progress: None,
        files: TaskFiles {
            status: "/tmp/t-3.status.json".to_string(),
            output: "/tmp/t-3.output".to_string(),
        },
    };
    let frame = Frame::request("r-1", &RequestBody::TaskStart(req)).unwrap();
    let line = String::from_utf8(encode_line(&frame).unwrap()).unwrap();
    assert!(!line.contains("timeout_ms"), "{line}");
    assert!(!line.contains("progress"), "{line}");
}

#[tokio::test]
async fn supervisor_link_holds_wake_for_open_session_without_receiver() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (link, mut peer) = connected_with(&fake, manager).await;
    let mut events = crate::bus::Bus::global().subscribe();
    let receiver = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = receiver.clone();
    link.set_receiver_check(std::sync::Arc::new(move |_session, _wake| {
        let flag = flag.clone();
        Box::pin(async move { flag.load(std::sync::atomic::Ordering::SeqCst) })
    }));

    // Open, but nobody to receive the wake (as right after a reload).
    link.session_opened("s-q", "/work/q", Some("s-parent"));
    assert_eq!(peer.next_request().await.message_type, "session.open");
    let task_id = register_running(manager).await;
    let frame = task_done_for("ev-q1", "s-q", &task_id, "completed", 0, None);
    assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);
    assert!(completions_for(&mut events, &task_id).is_empty());

    // A client attaches: the link announces the session again, with its cwd.
    receiver.store(true, std::sync::atomic::Ordering::SeqCst);
    link.client_attached("s-q");
    let open = peer.next_request().await;
    assert_eq!(open.message_type, "session.open");
    let body = serde_json::to_value(&open.body).expect("body");
    assert!(body.to_string().contains("/work/q"), "{body}");
    assert!(body.to_string().contains("s-parent"), "{body}");
    let frame = task_done_for("ev-q1", "s-q", &task_id, "completed", 0, Some(true));
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::Accepted
    );
    assert_eq!(completions_for(&mut events, &task_id).len(), 1);

    // Attaching again with nothing held sends nothing (next frame is ours).
    link.client_attached("s-q");
    link.session_closed("s-q", SessionCloseReason::Closed);
    assert_eq!(peer.next_request().await.message_type, "session.close");
}

fn task_done_flags(
    event_id: &str,
    session_id: &str,
    task_id: &str,
    wake: bool,
    notify: bool,
) -> Frame {
    let payload = serde_json::json!({
        "task_id": task_id,
        "state": "completed",
        "exit_code": 0,
        "duration_ms": 42,
        "notify": notify,
        "tail": "hello\n",
    });
    let body = RequestBody::Deliver(DeliverReq {
        event_id: event_id.to_string(),
        session_id: session_id.to_string(),
        kind: DeliverKind::TaskDone,
        wake,
        payload: payload.as_object().cloned().unwrap(),
        redelivery: None,
    });
    Frame::request(format!("req-{event_id}"), &body).unwrap()
}

#[tokio::test]
async fn supervisor_link_hold_depends_on_wake_or_notify() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (_link, mut peer) = connected_with(&fake, manager).await;

    // Notify only, session not open: held.
    let task_id = register_running(manager).await;
    let frame = task_done_flags("ev-n1", "s-n", &task_id, false, true);
    assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);
    // The same plain delivery again (a reload lost our reply): still held.
    let frame = task_done_flags("ev-n1", "s-n", &task_id, false, true);
    assert_eq!(deliver_result(&mut peer, frame).await, DeliverResult::Held);

    // Neither wake nor notify: nothing to hold, applied as before.
    let task_id = register_running(manager).await;
    let frame = task_done_flags("ev-n2", "s-n", &task_id, false, false);
    assert_eq!(
        deliver_result(&mut peer, frame).await,
        DeliverResult::Accepted
    );
    let status = manager.status(&task_id).await.expect("status");
    assert_eq!(status.status, BackgroundTaskStatus::Completed);
}

#[tokio::test]
async fn supervisor_link_client_attaching_during_hold_decision_gets_resend() {
    let fake = FakeSupervisor::new();
    let manager = leaked_manager();
    let (link, mut peer) = connected_with(&fake, manager).await;
    link.session_opened("s-w", "/work/w", None);
    assert_eq!(peer.next_request().await.message_type, "session.open");
    let link = std::sync::Arc::new(link);
    let inside = link.clone();
    // The client attaches while the link is still deciding (no receiver yet).
    link.set_receiver_check(std::sync::Arc::new(move |session, _wake| {
        let inside = inside.clone();
        Box::pin(async move {
            inside.client_attached(&session);
            false
        })
    }));
    let task_id = register_running(manager).await;
    let frame = task_done_for("ev-w1", "s-w", &task_id, "completed", 0, None);
    peer.send(&frame).await;
    // The attach found the session marked and announced it again.
    let mut saw_open = false;
    let mut result = None;
    while result.is_none() || !saw_open {
        match peer.next().await {
            Frame::Req(request) if request.message_type == "session.open" => saw_open = true,
            Frame::Res(response) => {
                let body = serde_json::to_value(response.body.expect("body")).unwrap();
                result = Some(body["result"].as_str().unwrap_or_default().to_string());
            }
            other => panic!("unexpected frame {other:?}"),
        }
    }
    assert_eq!(result.as_deref(), Some("held"));
}

// ---- step 8c: scheduled tasks fired by the supervisor ----

use jcode_supervisor_protocol::{Priority as WirePriority, ScheduleTarget as WireTarget};

fn schedule_fired(event_id: &str, schedule_id: &str) -> Frame {
    let payload = serde_json::json!({
        "schedule_id": schedule_id,
        "at": "2026-12-01T21:30:00Z",
    });
    let body = RequestBody::Deliver(DeliverReq {
        event_id: event_id.to_string(),
        session_id: "s-a".to_string(),
        kind: DeliverKind::ScheduleFired,
        wake: true,
        payload: payload.as_object().cloned().unwrap(),
        redelivery: None,
    });
    Frame::request(format!("req-{event_id}"), &body).unwrap()
}

fn scheduled_item(
    id: &str,
    target: crate::ambient::ScheduleTarget,
) -> crate::ambient::ScheduledItem {
    let at = chrono::DateTime::parse_from_rfc3339("2026-12-01T21:30:00Z")
        .unwrap()
        .with_timezone(&chrono::Utc);
    crate::ambient::ScheduledItem {
        id: id.to_string(),
        scheduled_for: at,
        context: "context text".to_string(),
        priority: crate::ambient::Priority::High,
        target,
        created_by_session: "s-creator".to_string(),
        created_at: at,
        working_dir: None,
        task_description: Some("run the report".to_string()),
        relevant_files: Vec::new(),
        git_branch: None,
        additional_context: None,
    }
}

#[test]
fn supervisor_link_schedule_create_req_maps_targets() {
    use crate::ambient::ScheduleTarget as Target;
    let resume = schedule_create_req(&scheduled_item(
        "sched_1",
        Target::Session {
            session_id: "s-target".to_string(),
        },
    ))
    .expect("direct item");
    assert_eq!(resume.schedule_id, "sched_1");
    assert_eq!(resume.session_id, "s-target");
    assert_eq!(resume.target, WireTarget::Resume);
    assert_eq!(resume.priority, WirePriority::High);
    assert_eq!(resume.at.as_deref(), Some("2026-12-01T21:30:00Z"));
    assert_eq!(resume.every, None);
    assert_eq!(resume.task, "run the report");

    let mut spawn_item = scheduled_item(
        "sched_2",
        Target::Spawn {
            parent_session_id: "s-parent".to_string(),
        },
    );
    spawn_item.task_description = None;
    let spawn = schedule_create_req(&spawn_item).expect("direct item");
    assert_eq!(spawn.session_id, "s-parent");
    assert_eq!(spawn.target, WireTarget::Spawn);
    assert_eq!(spawn.task, "context text", "falls back to the context");

    assert!(schedule_create_req(&scheduled_item("sched_3", Target::Ambient)).is_none());
}

#[tokio::test]
async fn supervisor_link_schedule_fired_claims_once() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected(&fake, no_hook()).await;
    let queued = Arc::new(std::sync::Mutex::new(vec!["sched_a".to_string()]));
    let claims = Arc::clone(&queued);
    link.set_schedule_fire_handler(Arc::new(move |schedule_id: String| {
        let claims = Arc::clone(&claims);
        Box::pin(async move {
            let mut queued = claims.lock().unwrap();
            match queued.iter().position(|id| *id == schedule_id) {
                Some(index) => {
                    queued.remove(index);
                    Ok(ScheduleFireResult::Accepted)
                }
                None => Ok(ScheduleFireResult::Duplicate),
            }
        })
    }));

    let first = deliver_result(&mut peer, schedule_fired("ev-1", "sched_a")).await;
    assert_eq!(first, DeliverResult::Accepted);
    let second = deliver_result(&mut peer, schedule_fired("ev-2", "sched_a")).await;
    assert_eq!(second, DeliverResult::Duplicate);
    let unknown = deliver_result(&mut peer, schedule_fired("ev-3", "sched_zz")).await;
    assert_eq!(unknown, DeliverResult::Duplicate);
    assert!(queued.lock().unwrap().is_empty());
}

#[tokio::test]
async fn supervisor_link_schedule_fired_without_handler_is_busy() {
    let fake = FakeSupervisor::new();
    let (_link, mut peer) = connected(&fake, no_hook()).await;
    peer.send(&schedule_fired("ev-1", "sched_a")).await;
    let response = peer.next_response().await;
    assert!(!response.ok, "an unclaimed fire must not be acked");
    assert_eq!(response.error.expect("error").code, ErrorCode::Busy);
}

#[tokio::test]
async fn supervisor_link_schedule_fired_bad_payload_is_bad_request() {
    let fake = FakeSupervisor::new();
    let (_link, mut peer) = connected(&fake, no_hook()).await;
    let body = RequestBody::Deliver(DeliverReq {
        event_id: "ev-1".to_string(),
        session_id: "s-a".to_string(),
        kind: DeliverKind::ScheduleFired,
        wake: true,
        payload: serde_json::Map::new(),
        redelivery: None,
    });
    peer.send(&Frame::request("req-ev-1", &body).unwrap()).await;
    let response = peer.next_response().await;
    assert!(!response.ok);
    assert_eq!(response.error.expect("error").code, ErrorCode::BadRequest);
}

#[tokio::test]
async fn supervisor_link_resync_sends_every_direct_item() {
    let _guard = crate::storage::lock_test_env();
    let temp = tempfile::tempdir().expect("tempdir");
    let previous = std::env::var_os("JCODE_HOME");
    crate::env::set_var("JCODE_HOME", temp.path());

    let mut manager = crate::ambient::AmbientManager::new().expect("manager");
    let mut direct = Vec::new();
    for target in [
        crate::ambient::ScheduleTarget::Session {
            session_id: "s-a".to_string(),
        },
        crate::ambient::ScheduleTarget::Spawn {
            parent_session_id: "s-b".to_string(),
        },
    ] {
        direct.push(
            manager
                .schedule(crate::ambient::ScheduleRequest {
                    wake_in_minutes: Some(5),
                    wake_at: None,
                    context: "later".to_string(),
                    priority: crate::ambient::Priority::Normal,
                    target,
                    created_by_session: "s-a".to_string(),
                    working_dir: None,
                    task_description: None,
                    relevant_files: Vec::new(),
                    git_branch: None,
                    additional_context: None,
                })
                .expect("schedule"),
        );
    }
    manager
        .schedule(crate::ambient::ScheduleRequest {
            wake_in_minutes: Some(5),
            wake_at: None,
            context: "ambient".to_string(),
            priority: crate::ambient::Priority::Low,
            target: crate::ambient::ScheduleTarget::Ambient,
            created_by_session: "s-a".to_string(),
            working_dir: None,
            task_description: None,
            relevant_files: Vec::new(),
            git_branch: None,
            additional_context: None,
        })
        .expect("schedule ambient");
    let reqs = queued_schedule_reqs().expect("queued reqs");
    match previous {
        Some(value) => crate::env::set_var("JCODE_HOME", value),
        None => crate::env::remove_var("JCODE_HOME"),
    }

    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected(&fake, no_hook()).await;
    let (accepted, seen) = tokio::join!(link.resync_schedules(reqs), async {
        let mut seen = Vec::new();
        for _ in 0..2 {
            let request = peer.next_request().await;
            assert_eq!(request.message_type, "schedule.create");
            let RequestBody::ScheduleCreate(req) = request.typed_body().unwrap() else {
                panic!("expected schedule.create");
            };
            seen.push((req.schedule_id.clone(), req.target, req.session_id.clone()));
            let body = ResponseBody::ScheduleCreate(ScheduleCreateRes {
                next_fire_at: req.at.clone().unwrap_or_default(),
            });
            peer.send(&Frame::response_ok(request.id.clone(), &body).unwrap())
                .await;
        }
        seen
    });
    assert_eq!(accepted, 2);
    let mut expected = vec![
        (direct[0].clone(), WireTarget::Resume, "s-a".to_string()),
        (direct[1].clone(), WireTarget::Spawn, "s-b".to_string()),
    ];
    let mut seen = seen;
    seen.sort_by(|a, b| a.0.cmp(&b.0));
    expected.sort_by(|a, b| a.0.cmp(&b.0));
    assert_eq!(seen, expected, "every direct item, and no ambient item");
}

// ---- records modes (lane F): new is records-only, shadow writes next to the socket

const BOTH: &[&str] = &["task", "schedule"];

async fn connected_records(
    fake: &FakeSupervisor,
    granted: &[&str],
    store: Option<Arc<records::Store>>,
) -> (SupervisorLink, Peer) {
    let granted: Vec<String> = granted
        .iter()
        .map(|k| jcode_supervisor_protocol::records_cap(k))
        .collect();
    let config = fake.config(3, None);
    let (link, peer) = tokio::join!(
        SupervisorLink::connect_with_manager(&config, info(), no_hook(), WAIT, leaked_manager()),
        async {
            let mut peer = fake.accept().await;
            let request = peer.next_request().await;
            match request.typed_body().unwrap() {
                RequestBody::Hello(HelloReq::Rust(hello)) => {
                    assert_eq!(
                        hello.caps,
                        vec![
                            jcode_supervisor_protocol::RECORDS_TASK_CAP,
                            jcode_supervisor_protocol::RECORDS_SCHEDULE_CAP
                        ]
                    );
                }
                other => panic!("expected a rust hello, got {other:?}"),
            }
            let body = ResponseBody::Hello(HelloRes::Rust(HelloRustRes {
                server_id: "srv-1".to_string(),
                generation: 3,
                granted,
                held_events: 0,
                heartbeat_ms: 10_000,
            }));
            peer.send(&Frame::response_ok(request.id.clone(), &body).unwrap())
                .await;
            peer
        }
    );
    (link.expect("connect").with_records(store).await, peer)
}

fn records_store(dir: &tempfile::TempDir, mode: &str) -> Arc<records::Store> {
    records::Store::for_test(&dir.path().join("records.db"), "h1", mode)
}

fn records_task(id: &str) -> TaskStartReq {
    TaskStartReq {
        session_id: "s-a".to_string(),
        task_id: id.to_string(),
        command: TaskCommand {
            shell: "sleep 5".to_string(),
            cwd: "/tmp".to_string(),
            env: None,
        },
        timeout_ms: None,
        notify: true,
        wake: false,
        progress: None,
        files: TaskFiles {
            status: format!("/tmp/{id}.status.json"),
            output: format!("/tmp/{id}.output"),
        },
    }
}

fn records_schedule(id: &str) -> ScheduleCreateReq {
    ScheduleCreateReq {
        session_id: "s-a".to_string(),
        schedule_id: id.to_string(),
        at: Some("2030-01-01T00:00:00Z".to_string()),
        every: None,
        task: "check".to_string(),
        target: jcode_supervisor_protocol::ScheduleTarget::Resume,
        priority: jcode_supervisor_protocol::Priority::Normal,
    }
}

/// The next request must be a `records.hint` for `kind:id`.
async fn expect_hint(peer: &mut Peer, kind: &str, id: &str) {
    let request = peer.next_request().await;
    assert_eq!(request.message_type, "records.hint", "only hints in new");
    match request.typed_body().unwrap() {
        RequestBody::RecordsHint(hint) => {
            assert_eq!((hint.kind.as_str(), hint.id.as_str()), (kind, id))
        }
        other => panic!("expected records.hint, got {other:?}"),
    }
}

/// Stands in for the supervisor: `f` moves `kind:id`'s row once it exists.
async fn supervisor_moves(
    store: &Arc<records::Store>,
    (kind, id, half): (&str, &str, &str),
    f: impl FnOnce(&mut records::Row),
) {
    let row = store.get(kind, id, half).expect("rust wrote the row first");
    let mut row = row;
    f(&mut row);
    store.put_row(&row);
}

#[tokio::test]
async fn records_old_without_store_uses_the_socket() {
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, BOTH, None).await;
    assert_eq!(link.records_modes(), records::Modes::default());
    let (result, ()) = tokio::join!(link.start_task(records_task("t-1")), async {
        let request = peer.next_request().await;
        assert_eq!(request.message_type, "task.start");
        let res = ResponseBody::TaskStart(TaskStartRes {
            task_id: "t-1".to_string(),
            os_pid: 1,
            started_at: "x".to_string(),
        });
        peer.send(&Frame::response_ok(request.id, &res).unwrap())
            .await;
    });
    assert_eq!(result.expect("start").os_pid, 1);
}

#[tokio::test]
async fn records_new_task_start_is_records_only() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, BOTH, Some(Arc::clone(&store))).await;
    assert_eq!(link.records_modes().task, records::Mode::New);
    let (result, ()) = tokio::join!(link.start_task(records_task("t-1")), async {
        expect_hint(&mut peer, "task", "t-1").await;
        supervisor_moves(&store, ("task", "t-1", "request"), |r| {
            assert_eq!(r.writer.as_deref(), Some("jcode:s-a"));
            r.state = Some("running".into());
            r.version += 1;
            r.data["os_pid"] = 4242.into();
            r.data["started_at"] = "2026-12-01T00:00:00Z".into();
        })
        .await;
    });
    let res = result.expect("start_task");
    assert_eq!((res.task_id.as_str(), res.os_pid), ("t-1", 4242));
    assert_eq!(res.started_at, "2026-12-01T00:00:00Z");

    // the sender cancels its row: no socket task.cancel
    let (status, ()) = tokio::join!(
        link.cancel_task("t-1", None),
        expect_hint(&mut peer, "task", "t-1")
    );
    let status = status.expect("cancel");
    assert_eq!(
        (status.state, status.os_pid),
        (TaskState::Cancelled, Some(4242))
    );
    let row = store.get("task", "t-1", "request").unwrap();
    assert_eq!(
        (row.state.as_deref(), row.writer.as_deref()),
        (Some("cancelled"), Some("jcode:s-a"))
    );
}

#[tokio::test]
async fn records_new_task_refused_by_the_supervisor_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, BOTH, Some(Arc::clone(&store))).await;
    let (result, ()) = tokio::join!(link.start_task(records_task("t-1")), async {
        expect_hint(&mut peer, "task", "t-1").await;
        supervisor_moves(&store, ("task", "t-1", "request"), |r| {
            r.state = Some("failed".into());
            r.reason = Some("invalid: no_command".into());
        })
        .await;
    });
    match result {
        Err(LinkError::Rejected { code, message }) => {
            assert_eq!(
                (code.as_str(), message.as_str()),
                ("failed", "invalid: no_command")
            );
        }
        other => panic!("expected a refusal, got {other:?}"),
    }
}

#[tokio::test]
async fn records_new_cancel_of_a_task_without_request_uses_the_socket() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, BOTH, Some(store)).await;
    let (result, ()) = tokio::join!(link.cancel_task("t-old", None), async {
        let request = peer.next_request().await;
        assert_eq!(request.message_type, "task.cancel");
        let res = ResponseBody::TaskCancel(TaskStatus {
            task_id: "t-old".to_string(),
            session_id: None,
            state: TaskState::Cancelled,
            exit_code: None,
            os_pid: None,
            started_at: String::new(),
            finished_at: None,
            progress: None,
        });
        peer.send(&Frame::response_ok(request.id, &res).unwrap())
            .await;
    });
    assert_eq!(result.expect("cancel").state, TaskState::Cancelled);
}

#[tokio::test]
async fn records_new_follows_the_grant_per_kind() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    let fake = FakeSupervisor::new();
    let (link, _peer) = connected_records(&fake, &["task"], Some(store)).await;
    let modes = link.records_modes();
    assert_eq!(
        (modes.task, modes.schedule),
        (records::Mode::New, records::Mode::Shadow),
        "schedule is new on this host but the supervisor did not grant it"
    );
}

#[tokio::test]
async fn records_new_adopts_queued_schedules_without_a_wanted_row() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, BOTH, Some(Arc::clone(&store))).await;
    // q-1 is already recorded; q-2 was queued in old mode and has no row
    store.schedule_wanted(&records_schedule("q-1")).unwrap();
    let before = store.get("schedule", "q-1", "wanted").unwrap().version;
    let n = link
        .adopt_queued_schedules(vec![records_schedule("q-1"), records_schedule("q-2")])
        .await;
    assert_eq!(n, 1, "only the item lacking a wanted row");
    expect_hint(&mut peer, "schedule", "q-2").await;
    let w = store.get("schedule", "q-2", "wanted").expect("wanted row");
    assert_eq!(w.state.as_deref(), Some("active"));
    assert_eq!(
        w.writer.as_deref(),
        Some("jcode:s-a"),
        "written by its decider"
    );
    assert_eq!(
        store.get("schedule", "q-1", "wanted").unwrap().version,
        before
    );
    // shadow does not adopt: the resync registers them over the socket
    let dir2 = tempfile::tempdir().unwrap();
    let fake2 = FakeSupervisor::new();
    let (link2, _peer2) = connected_records(&fake2, &[], Some(records_store(&dir2, "new"))).await;
    assert_eq!(
        link2
            .adopt_queued_schedules(vec![records_schedule("q-3")])
            .await,
        0
    );
}

#[tokio::test]
async fn records_new_without_the_cap_runs_shadow() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, &[], Some(Arc::clone(&store))).await;
    assert_eq!(link.records_modes().task, records::Mode::Shadow);
    let (result, ()) = tokio::join!(link.start_task(records_task("t-1")), async {
        let request = peer.next_request().await;
        assert_eq!(
            request.message_type, "task.start",
            "shadow keeps the socket"
        );
        let res = ResponseBody::TaskStart(TaskStartRes {
            task_id: "t-1".to_string(),
            os_pid: 9,
            started_at: "x".to_string(),
        });
        peer.send(&Frame::response_ok(request.id, &res).unwrap())
            .await;
    });
    assert_eq!(result.expect("start").os_pid, 9);
    let row = store.get("task", "t-1", "request").expect("shadow row");
    assert_eq!(
        row.state.as_deref(),
        Some("new"),
        "the supervisor moves it, not rust"
    );
}

#[tokio::test]
async fn records_new_schedule_waits_for_the_seen_row() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, BOTH, Some(Arc::clone(&store))).await;
    let (result, ()) = tokio::join!(link.create_schedule(records_schedule("c-1")), async {
        expect_hint(&mut peer, "schedule", "c-1").await;
        let mut seen = store.get("schedule", "c-1", "wanted").unwrap();
        seen.half = "seen".into();
        seen.writer = Some(records::SUPERVISOR.into());
        seen.seen_version = Some(seen.version);
        seen.state = Some("armed".into());
        seen.data = serde_json::json!({"next_fire_at": "2030-01-01T00:00:00.000Z"});
        store.put_row(&seen);
    });
    assert_eq!(
        result.expect("create").next_fire_at,
        "2030-01-01T00:00:00.000Z"
    );

    // a changed schedule is the next version: its error answers the call
    let mut changed = records_schedule("c-1");
    changed.task = "other".into();
    let (result, ()) = tokio::join!(link.create_schedule(changed), async {
        expect_hint(&mut peer, "schedule", "c-1").await;
        supervisor_moves(&store, ("schedule", "c-1", "seen"), |s| {
            s.seen_version = Some(2);
            s.state = Some("error".into());
            s.reason = Some("bad at".into());
        })
        .await;
    });
    assert!(matches!(result, Err(LinkError::Rejected { code, .. }) if code == "bad_request"));

    let (result, ()) = tokio::join!(
        link.cancel_schedule("c-1"),
        expect_hint(&mut peer, "schedule", "c-1")
    );
    result.expect("cancel");
    let w = store.get("schedule", "c-1", "wanted").unwrap();
    assert_eq!((w.state.as_deref(), w.version), (Some("ending"), 3));
}

#[tokio::test]
async fn records_new_session_close_cancels_its_requests() {
    let dir = tempfile::tempdir().unwrap();
    let store = records_store(&dir, "new");
    store.task_requested(&records_task("t-1")).unwrap();
    let fake = FakeSupervisor::new();
    let (link, mut peer) = connected_records(&fake, BOTH, Some(Arc::clone(&store))).await;
    link.session_closed("s-a", SessionCloseReason::Closed);
    let mut types = Vec::new();
    for _ in 0..2 {
        types.push(peer.next_request().await.message_type);
    }
    types.sort();
    assert_eq!(types, vec!["records.hint", "session.close"]);
    let row = store.get("task", "t-1", "request").unwrap();
    assert_eq!(row.state.as_deref(), Some("cancelled"));
}

#[cfg(unix)]
#[test]
fn only_the_supervisor_child_connects() {
    assert!(parent_is_supervisor(None, 42, None));
    assert!(parent_is_supervisor(Some("42"), 42, None));
    assert!(parent_is_supervisor(Some(" 42\n"), 42, None));
    assert!(!parent_is_supervisor(Some("136"), 42, None));
    assert!(!parent_is_supervisor(Some("junk"), 42, None));
}

// An Erlang Port forks through erl_child_setup, so the supervisor VM is the
// server's grandparent (live: the crash loop after the c0584dc46 deploy).
#[cfg(unix)]
#[test]
fn the_supervisor_behind_erl_child_setup_connects() {
    assert!(parent_is_supervisor(Some("136"), 174, Some(136)));
    assert!(!parent_is_supervisor(Some("136"), 174, Some(99)));
    assert!(erl_child_setup_parent(std::process::id() as libc::pid_t).is_none());
}
