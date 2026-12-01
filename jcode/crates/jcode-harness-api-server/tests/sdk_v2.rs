#![cfg(unix)]
//! The Rust SDK against the real bridge: the two halves of the v2 handshake
//! must agree on names, framing, and what a granted cap lets the client do.

use jcode_harness_api::{ErrorCode, caps};
use jcode_harness_api_server::run_bridge_stream;
use jcode_sdk::{ConnectOptions, ErrorKind, JcodeClient, Transport, V2Options};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader as TokioBufReader};
use tokio::net::UnixListener;

const NEW_DAEMON: &[&str] = &["harness_v2_tools", "host_wake_owner"];

/// A daemon that answers the capability probe and otherwise holds connections.
fn fake_daemon(daemon_caps: &'static [&'static str]) -> (PathBuf, tokio::task::JoinHandle<()>) {
    let path = std::env::temp_dir().join(format!(
        "jcode-sdk-v2-{}-{}.sock",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let listener = UnixListener::bind(&path).unwrap();
    let task = tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                return;
            };
            tokio::spawn(async move {
                let (read, mut write) = stream.into_split();
                let mut reader = TokioBufReader::new(read);
                let mut line = String::new();
                while reader.read_line(&mut line).await.unwrap_or(0) > 0 {
                    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&line)
                        && v["type"] == "ping"
                    {
                        let pong = serde_json::json!({
                            "type": "pong", "id": v["id"], "capabilities": daemon_caps
                        });
                        let _ = write.write_all(format!("{pong}\n").as_bytes()).await;
                        return;
                    }
                    line.clear();
                }
            });
        }
    });
    (path, task)
}

struct PairTransport(UnixStream);

impl Transport for PairTransport {
    fn split(
        self: Box<Self>,
    ) -> jcode_sdk::Result<(Box<dyn BufRead + Send>, Box<dyn Write + Send>)> {
        let writer = self.0.try_clone().expect("socket pair must clone");
        Ok((Box::new(BufReader::new(self.0)), Box::new(writer)))
    }
}

struct Harness {
    daemon: tokio::task::JoinHandle<()>,
    bridge: tokio::task::JoinHandle<anyhow::Result<()>>,
    socket: PathBuf,
}

impl Drop for Harness {
    fn drop(&mut self) {
        self.bridge.abort();
        self.daemon.abort();
        let _ = std::fs::remove_file(&self.socket);
    }
}

/// Connect the blocking SDK client to the real bridge over a socket pair.
/// `connect_with` blocks, so it runs off the async runtime that serves the
/// bridge.
async fn connect(
    daemon_caps: &'static [&'static str],
    v2: V2Options,
) -> (Harness, jcode_sdk::Result<JcodeClient>) {
    let (socket, daemon) = fake_daemon(daemon_caps);
    let (ours, theirs) = UnixStream::pair().unwrap();
    theirs.set_nonblocking(true).unwrap();
    let theirs = tokio::net::UnixStream::from_std(theirs).unwrap();
    let (read, write) = theirs.into_split();
    let bridge = tokio::spawn(run_bridge_stream(read, write, socket.clone()));
    let result = tokio::task::spawn_blocking(move || {
        JcodeClient::connect_with(
            Box::new(PairTransport(ours)),
            ConnectOptions {
                request_timeout: Some(Duration::from_secs(10)),
                ensure_runtime: false,
                client_name: "sdk-v2-test".into(),
                v2,
                ..Default::default()
            },
        )
    })
    .await
    .unwrap();
    (
        Harness {
            daemon,
            bridge,
            socket,
        },
        result,
    )
}

#[tokio::test(flavor = "multi_thread")]
async fn a_plain_sdk_client_gets_no_v2_behavior() {
    let (_harness, client) = connect(NEW_DAEMON, V2Options::default()).await;
    let client = client.expect("v1 connect");
    for cap in caps::ALL_V2 {
        assert!(!client.has_cap(cap), "{cap} granted to a v1 client");
    }
    assert!(
        client.ready().is_none(),
        "ready is never sent to a v1 client"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn asking_for_everything_from_a_new_daemon_grants_everything_and_reports_ready() {
    let (_harness, client) = connect(NEW_DAEMON, V2Options::all()).await;
    let client = client.expect("v2 connect");
    for cap in caps::ALL_V2 {
        assert!(client.has_cap(cap), "{cap} not granted");
    }
    let ready = client.ready().expect("connect returns after ready");
    assert!(!ready.daemon_epoch.is_empty());
    assert!(!ready.version.is_empty());
    assert_eq!(client.last_event_seq("nobody"), None);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_old_daemon_leaves_daemon_backed_caps_ungranted_and_the_sdk_refuses_their_calls() {
    let (_harness, client) = connect(&[], V2Options::all()).await;
    let client = client.expect("v2 connect against an old daemon");
    for refused in [caps::TOOL_TIMEOUTS, caps::CALL_IDS_V2, caps::WAKE_ACK] {
        assert!(!client.has_cap(refused), "{refused} must need the daemon");
    }
    for kept in [
        caps::READY,
        caps::MSG_IDS,
        caps::EVENT_SEQ,
        caps::IDEMPOTENT_CREATE,
    ] {
        assert!(client.has_cap(kept), "{kept} is bridge-side");
    }
    let error = tokio::task::spawn_blocking(move || client.wake_ack("w1"))
        .await
        .unwrap()
        .expect_err("wake_ack needs the cap");
    assert_eq!(error.kind, ErrorKind::InvalidOption);
}

#[tokio::test(flavor = "multi_thread")]
async fn wake_ack_for_an_unknown_wake_is_accepted_and_ignored() {
    let (_harness, client) = connect(NEW_DAEMON, V2Options::all()).await;
    let client = client.expect("v2 connect");
    tokio::task::spawn_blocking(move || client.wake_ack("never-issued"))
        .await
        .unwrap()
        .expect("a late or unknown wake id is a no-op, not an error");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_bridge_refusal_arrives_as_a_typed_error_frame() {
    // A client that skips the SDK guard and sends wake_ack without the cap gets
    // the bridge's own refusal. Prove it arrives typed, not as a hang.
    let (_harness, client) = connect(NEW_DAEMON, V2Options::default()).await;
    let client = client.expect("v1 connect");
    let reply = tokio::task::spawn_blocking(move || {
        client.request(jcode_harness_api::ApiRequest::WakeAck {
            wake_id: "x".into(),
        })
    })
    .await
    .unwrap();
    // `request` hands back the raw reply frame, so the refusal is an event.
    let frame = reply.expect("the bridge must answer, not hang");
    assert!(
        matches!(
            frame.event,
            jcode_harness_api::ApiEvent::Error {
                code: ErrorCode::UnknownRequest,
                ..
            }
        ),
        "{frame:?}"
    );
}
