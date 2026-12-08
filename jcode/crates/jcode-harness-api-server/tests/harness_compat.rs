#![cfg(unix)]
//! Compatibility matrix for the v2 harness caps: old clients against a new
//! bridge (nothing changes) and new clients against old and new daemons (caps
//! the daemon cannot back are refused, never silently half-granted).

use jcode_harness_api_server::run_bridge_stream;
use serde_json::{Value, json};
use std::path::PathBuf;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;

const ALL_CAPS: &[&str] = &[
    "ready",
    "lifetime",
    "idempotent_create",
    "msg_ids",
    "tool_timeouts",
    "call_ids_v2",
    "wake_ack",
    "event_seq",
];

const NEW_DAEMON: &[&str] = &["harness_v2_tools", "host_wake_owner"];

/// A daemon that answers the capability probe and otherwise just holds
/// connections open.
fn fake_daemon(daemon_caps: &'static [&'static str]) -> (PathBuf, tokio::task::JoinHandle<()>) {
    let path = std::env::temp_dir().join(format!(
        "jcode-compat-{}-{}.sock",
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
                let mut reader = BufReader::new(read);
                let mut line = String::new();
                while reader.read_line(&mut line).await.unwrap_or(0) > 0 {
                    if let Ok(v) = serde_json::from_str::<Value>(&line)
                        && v["type"] == "ping"
                    {
                        let pong = json!({"type":"pong","id":v["id"],"capabilities":daemon_caps});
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

struct Session {
    reader: BufReader<tokio::io::ReadHalf<tokio::io::DuplexStream>>,
    writer: tokio::io::WriteHalf<tokio::io::DuplexStream>,
}

impl Session {
    async fn send(&mut self, value: Value) {
        self.writer
            .write_all(format!("{value}\n").as_bytes())
            .await
            .unwrap();
    }
    async fn line(&mut self) -> String {
        let mut line = String::new();
        tokio::time::timeout(
            std::time::Duration::from_secs(5),
            self.reader.read_line(&mut line),
        )
        .await
        .expect("bridge reply deadline")
        .unwrap();
        line.trim_end().to_string()
    }
}

/// Run hello then ping; return the raw hello_ok line and whether a `ready`
/// frame sat between hello_ok and the pong.
async fn handshake(daemon: &'static [&'static str], hello: Value) -> (String, bool) {
    let (socket, daemon_task) = fake_daemon(daemon);
    let (client, bridge) = tokio::io::duplex(1 << 16);
    let (read, write) = tokio::io::split(bridge);
    let bridge_task = tokio::spawn(run_bridge_stream(read, write, socket.clone()));
    let (client_read, client_write) = tokio::io::split(client);
    let mut session = Session {
        reader: BufReader::new(client_read),
        writer: client_write,
    };
    session.send(hello).await;
    let hello_ok = session.line().await;
    session.send(json!({"v":1,"id":2,"req":"ping"})).await;
    let next: Value = serde_json::from_str(&session.line().await).unwrap();
    let ready = next["ev"] == "ready";
    if ready {
        let pong: Value = serde_json::from_str(&session.line().await).unwrap();
        assert_eq!(pong["ev"], "pong");
    } else {
        assert_eq!(next["ev"], "pong");
    }
    drop(session);
    let _ = tokio::time::timeout(std::time::Duration::from_secs(2), bridge_task).await;
    daemon_task.abort();
    let _ = std::fs::remove_file(socket);
    (hello_ok, ready)
}

fn plain_hello(client: &str) -> Value {
    json!({"v":1,"id":1,"req":"hello","min_version":1,"max_version":1,"client":client})
}

fn granted(hello_ok: &str) -> Vec<String> {
    let v: Value = serde_json::from_str(hello_ok).unwrap();
    v["granted"]
        .as_array()
        .map(|a| a.iter().map(|c| c.as_str().unwrap().to_string()).collect())
        .unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread")]
async fn old_clients_get_byte_identical_hello_ok_from_a_new_daemon() {
    let mut seen = Vec::new();
    for client in [
        "jcode-tui",
        "jcode-ios",
        "jcode-android",
        "jcode-desktop-linux",
        "polianka-elixir",
        "0.1.0",
        "",
    ] {
        let (hello_ok, ready) = handshake(NEW_DAEMON, plain_hello(client)).await;
        assert!(!ready, "{client}: ready sent without caps_wanted");
        let v: Value = serde_json::from_str(&hello_ok).unwrap();
        assert_eq!(v["ev"], "hello_ok", "{client}");
        assert!(v.get("api_minor").is_none(), "{client}: {hello_ok}");
        assert!(v.get("granted").is_none(), "{client}: {hello_ok}");
        seen.push(hello_ok);
    }
    assert!(
        seen.windows(2).all(|w| w[0] == w[1]),
        "hello_ok must not depend on the client name: {seen:#?}"
    );
    assert_eq!(
        seen[0],
        format!(
            r#"{{"v":1,"reply_to":1,"ev":"hello_ok","version":1,"server":"jcode-harness-api-bridge/{}","capabilities":["sessions","streaming","text_framing","turn_stop_reasons","side_panel","persisted_session_discovery","runtime_info","api_key_provisioning","auth_changed_notification","usage_invalidation","session_archive","session_retention","session_files","session_fork","todo_state","continue_on_disconnect"]}}"#,
            env!("CARGO_PKG_VERSION")
        )
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn old_client_against_an_old_daemon_is_unchanged_too() {
    let (new_daemon, _) = handshake(NEW_DAEMON, plain_hello("jcode-ios")).await;
    let (old_daemon, _) = handshake(&[], plain_hello("jcode-ios")).await;
    assert_eq!(
        new_daemon, old_daemon,
        "v2 daemon caps must not leak into v1 hello_ok"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn new_client_gets_every_cap_from_a_new_daemon() {
    let mut hello = plain_hello("polianka-elixir");
    hello["caps_wanted"] = json!(ALL_CAPS);
    let (hello_ok, ready) = handshake(NEW_DAEMON, hello).await;
    let mut got = granted(&hello_ok);
    let mut want: Vec<String> = ALL_CAPS.iter().map(|s| s.to_string()).collect();
    got.sort();
    want.sort();
    assert_eq!(got, want, "{hello_ok}");
    assert!(ready, "ready frame follows hello_ok when granted");
}

#[tokio::test(flavor = "multi_thread")]
async fn new_client_against_an_old_daemon_has_daemon_backed_caps_refused() {
    let mut hello = plain_hello("polianka-elixir");
    hello["caps_wanted"] = json!(ALL_CAPS);
    let (hello_ok, _) = handshake(&[], hello).await;
    let got = granted(&hello_ok);
    for refused in ["tool_timeouts", "call_ids_v2", "wake_ack"] {
        assert!(
            !got.iter().any(|c| c == refused),
            "{refused} granted by old daemon: {hello_ok}"
        );
    }
    for kept in [
        "ready",
        "lifetime",
        "idempotent_create",
        "msg_ids",
        "event_seq",
    ] {
        assert!(got.iter().any(|c| c == kept), "{kept} missing: {hello_ok}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn unknown_caps_are_ignored_and_never_granted() {
    let mut hello = plain_hello("future-client");
    hello["caps_wanted"] = json!(["msg_ids", "telepathy"]);
    let (hello_ok, _) = handshake(NEW_DAEMON, hello).await;
    assert_eq!(granted(&hello_ok), vec!["msg_ids".to_string()]);
}
