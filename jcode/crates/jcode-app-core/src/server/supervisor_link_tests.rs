use super::*;
use jcode_supervisor_protocol::{
    Empty, ErrorCode, Frame, HelloReq, HelloRes, HelloRustRes, LineBuffer, ReloadBeginRes, Request,
    RequestBody, Response, ResponseBody, StartKind, encode_line,
};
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
    assert_eq!(body["caps"], serde_json::json!([]));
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
