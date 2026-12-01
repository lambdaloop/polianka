//! Harness contract v2 as seen from the Rust SDK, against a scripted bridge.
//!
//! Covers the client half of each cap: what `hello` carries, what the client
//! refuses to send when a cap was not granted, and how numbered frames and
//! message outcomes are tracked. The bridge half is tested against the real
//! bridge in `crates/jcode-harness-api-server/tests/sdk_v2.rs`.

#![cfg(unix)]

use jcode_harness_api::{
    API_VERSION_MAJOR, ApiEvent, ApiRequest, ClientFrame, OnDisconnect, ServerFrame, SessionInfo,
    caps, read_frame, read_frame_with_seq, write_frame,
};
use jcode_sdk::{
    ConnectOptions, CreateSessionOptions, ErrorKind, JcodeClient, MessageOutcome, Transport,
    V2Options,
};
use serde_json::Value;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::sync::mpsc::{Sender, channel};
use std::time::Duration;

struct PairTransport(UnixStream);

impl Transport for PairTransport {
    fn split(
        self: Box<Self>,
    ) -> jcode_sdk::Result<(Box<dyn BufRead + Send>, Box<dyn Write + Send>)> {
        let writer = self.0.try_clone().expect("socket pair must clone");
        Ok((Box::new(BufReader::new(self.0)), Box::new(writer)))
    }
}

/// Writes frames the way the bridge does: `seq` is added to streamed frames.
struct Wire<'a>(&'a mut dyn Write);

impl Wire<'_> {
    fn reply(&mut self, frame: &ClientFrame, event: ApiEvent) {
        let out = ServerFrame {
            v: API_VERSION_MAJOR,
            reply_to: Some(frame.id),
            event,
        };
        write_frame(&mut self.0, &out).expect("reply");
    }

    fn push(&mut self, event: ApiEvent, seq: Option<u64>) {
        let out = ServerFrame {
            v: API_VERSION_MAJOR,
            reply_to: None,
            event,
        };
        let mut value = serde_json::to_value(&out).unwrap();
        if let Some(seq) = seq {
            value["seq"] = Value::from(seq);
        }
        writeln!(self.0, "{value}").expect("push");
        self.0.flush().expect("flush");
    }
}

fn ready_event() -> ApiEvent {
    ApiEvent::Ready {
        daemon_epoch: "epoch-1".into(),
        sessions: vec!["s1".into()],
        version: "9.9.9".into(),
    }
}

struct Script {
    /// Caps the scripted bridge grants.
    granted: Vec<&'static str>,
    /// Send `ready` after `hello_ok`.
    send_ready: bool,
}

impl Script {
    fn granting(granted: &[&'static str]) -> Self {
        Self {
            granted: granted.to_vec(),
            send_ready: granted.contains(&caps::READY),
        }
    }
}

/// Scripted bridge. Records every request after the handshake and the raw
/// `hello` line, then hands the rest to `handle`.
fn bridge(
    script: Script,
    options: ConnectOptions,
    handle: impl Fn(&ClientFrame, &mut Wire) + Send + 'static,
) -> (jcode_sdk::Result<JcodeClient>, Value) {
    let (ours, theirs) = UnixStream::pair().expect("socket pair");
    let (hello_tx, hello_rx): (Sender<Value>, _) = channel();
    std::thread::spawn(move || {
        let mut reader = BufReader::new(theirs.try_clone().expect("clone"));
        let mut writer = theirs;
        let mut line = String::new();
        loop {
            line.clear();
            if reader.read_line(&mut line).unwrap_or(0) == 0 {
                return;
            }
            let frame: ClientFrame = serde_json::from_str(&line).expect("client frame");
            let mut wire = Wire(&mut writer);
            if let ApiRequest::Hello { .. } = frame.request {
                let _ = hello_tx.send(serde_json::from_str(&line).unwrap());
                wire.reply(
                    &frame,
                    ApiEvent::HelloOk {
                        version: API_VERSION_MAJOR,
                        server: "scripted/1".into(),
                        capabilities: vec!["sessions".into()],
                        api_minor: Some(12),
                        granted: script.granted.iter().map(|c| c.to_string()).collect(),
                    },
                );
                if script.send_ready {
                    wire.push(ready_event(), None);
                }
                continue;
            }
            handle(&frame, &mut wire);
        }
    });
    let client = JcodeClient::connect_with(Box::new(PairTransport(ours)), options);
    let hello = hello_rx
        .recv_timeout(Duration::from_secs(5))
        .expect("the client must send hello");
    (client, hello)
}

fn options(v2: V2Options) -> ConnectOptions {
    ConnectOptions {
        request_timeout: Some(Duration::from_secs(5)),
        ensure_runtime: false,
        v2,
        ..Default::default()
    }
}

fn silent(_: &ClientFrame, _: &mut Wire) {}

fn session(id: &str) -> SessionInfo {
    serde_json::from_value(serde_json::json!({
        "session_id": id,
        "status": "idle",
        "saved": false,
        "archived": false,
        "user_connected": false,
    }))
    .expect("session info")
}

#[test]
fn a_default_client_sends_a_v1_hello_with_no_v2_keys() {
    let (client, hello) = bridge(Script::granting(&[]), options(V2Options::default()), silent);
    let client = client.expect("connect");
    for key in ["caps_wanted", "lifetime", "timeouts", "wake_owner"] {
        assert!(
            hello.get(key).is_none(),
            "{key} leaked into v1 hello: {hello}"
        );
    }
    assert!(!client.has_cap(caps::MSG_IDS));
    assert!(client.ready().is_none());
}

#[test]
fn hello_carries_the_requested_caps_lifetime_and_timeouts() {
    let v2 = V2Options {
        caps_wanted: vec![caps::MSG_IDS.into(), caps::WAKE_ACK.into()],
        on_disconnect: Some(OnDisconnect::Continue),
        wake_ack_timeout: Some(Duration::from_millis(1500)),
    };
    let (client, hello) = bridge(
        Script::granting(&[caps::MSG_IDS, caps::WAKE_ACK]),
        options(v2),
        silent,
    );
    client.expect("connect");
    assert_eq!(
        hello["caps_wanted"],
        serde_json::json!(["msg_ids", "wake_ack"])
    );
    assert_eq!(hello["lifetime"]["on_disconnect"], "continue");
    assert_eq!(hello["timeouts"]["wake_ack_ms"], 1500);
}

#[test]
fn connect_waits_for_ready_and_reports_it() {
    let (client, _) = bridge(
        Script::granting(&[caps::READY]),
        options(V2Options::with_caps([caps::READY])),
        silent,
    );
    let client = client.expect("connect");
    assert!(client.has_cap(caps::READY));
    let ready = client.ready().expect("ready is known once connect returns");
    assert_eq!(ready.daemon_epoch, "epoch-1");
    assert_eq!(ready.sessions, vec!["s1".to_string()]);
    assert_eq!(ready.version, "9.9.9");
}

#[test]
fn a_granted_ready_that_never_arrives_fails_connect_instead_of_hanging() {
    let mut script = Script::granting(&[caps::READY]);
    script.send_ready = false;
    let mut opts = options(V2Options::with_caps([caps::READY]));
    opts.request_timeout = Some(Duration::from_millis(300));
    let started = std::time::Instant::now();
    let (client, _) = bridge(script, opts, silent);
    assert!(client.is_err(), "connect must not succeed without ready");
    assert!(started.elapsed() < Duration::from_secs(5));
}

#[test]
fn ungranted_caps_are_refused_locally_without_touching_the_wire() {
    let (sent, received) = channel();
    let (client, _) = bridge(
        Script::granting(&[]),
        options(V2Options::all()),
        move |frame, _| sent.send(frame.request.clone()).unwrap(),
    );
    let client = client.expect("connect");
    for cap in caps::ALL_V2 {
        assert!(!client.has_cap(cap));
    }
    let refused = |result: jcode_sdk::Result<()>, what: &str| {
        let error = result.expect_err(what);
        assert_eq!(error.kind, ErrorKind::InvalidOption, "{what}: {error}");
    };
    refused(
        client
            .send_message_with_id("s", "m1", "hi", vec![], None, None)
            .map(drop),
        "send_message_with_id",
    );
    refused(client.tool_progress("s", "c1", None), "tool_progress");
    refused(client.wake_ack("w1"), "wake_ack");
    refused(
        client.attach_session_resume("s", 4).map(drop),
        "attach_session_resume",
    );
    refused(
        client
            .create_session_with_options(CreateSessionOptions {
                idempotency_key: Some("k".into()),
                ..Default::default()
            })
            .map(drop),
        "idempotency_key",
    );
    assert!(
        received.recv_timeout(Duration::from_millis(200)).is_err(),
        "a refused call must not reach the bridge"
    );
}

#[test]
fn message_ids_ride_the_wire_and_outcomes_are_matched_by_id() {
    let (sent, received) = channel();
    let (client, _) = bridge(
        Script::granting(&[caps::MSG_IDS]),
        options(V2Options::with_caps([caps::MSG_IDS])),
        move |frame, wire| {
            let ApiRequest::SendMessage {
                session_id,
                client_msg_id: Some(id),
                ..
            } = &frame.request
            else {
                return;
            };
            sent.send(frame.request.clone()).unwrap();
            wire.push(
                ApiEvent::MessageAccepted {
                    session_id: session_id.clone(),
                    client_msg_id: Some(id.clone()),
                    disposition: Some("turn".into()),
                    duplicate: None,
                },
                Some(1),
            );
            // An outcome for another message must not satisfy this wait.
            wire.push(
                ApiEvent::MessageDiscarded {
                    session_id: session_id.clone(),
                    client_msg_id: "other".into(),
                    reason: "cancelled".into(),
                },
                Some(2),
            );
            wire.push(
                ApiEvent::MessageInjected {
                    session_id: session_id.clone(),
                    client_msg_id: id.clone(),
                    turn_id: Some("t1".into()),
                },
                Some(3),
            );
        },
    );
    let client = client.expect("connect");
    let pending = client
        .send_message_with_id(
            "s",
            "m1",
            "hello",
            vec![],
            Some("remember"),
            Some(Duration::from_secs(5)),
        )
        .expect("send");
    let ApiRequest::SendMessage {
        content,
        system_reminder,
        client_msg_id,
        ..
    } = received.recv_timeout(Duration::from_secs(5)).unwrap()
    else {
        unreachable!()
    };
    assert_eq!(content, "hello");
    assert_eq!(system_reminder.as_deref(), Some("remember"));
    assert_eq!(client_msg_id.as_deref(), Some("m1"));
    let ack = pending.ack.clone().expect("accept awaited");
    assert_eq!(ack.disposition.as_deref(), Some("turn"));
    assert!(!ack.duplicate);
    assert_eq!(
        pending.wait_outcome(Duration::from_secs(5)).unwrap(),
        Some(MessageOutcome::Injected {
            turn_id: Some("t1".into())
        })
    );
}

#[test]
fn a_discarded_message_reports_its_reason() {
    let (client, _) = bridge(
        Script::granting(&[caps::MSG_IDS]),
        options(V2Options::with_caps([caps::MSG_IDS])),
        |frame, wire| {
            if let ApiRequest::SendMessage {
                session_id,
                client_msg_id: Some(id),
                ..
            } = &frame.request
            {
                wire.push(
                    ApiEvent::MessageDiscarded {
                        session_id: session_id.clone(),
                        client_msg_id: id.clone(),
                        reason: "cleared".into(),
                    },
                    None,
                );
            }
        },
    );
    let client = client.expect("connect");
    let pending = client
        .send_message_with_id("s", "m2", "x", vec![], None, None)
        .unwrap();
    assert_eq!(
        pending.wait_outcome(Duration::from_secs(5)).unwrap(),
        Some(MessageOutcome::Discarded {
            reason: "cleared".into()
        })
    );
}

#[test]
fn a_duplicate_send_is_flagged_and_has_no_outcome_of_its_own() {
    let (client, _) = bridge(
        Script::granting(&[caps::MSG_IDS]),
        options(V2Options::with_caps([caps::MSG_IDS])),
        |frame, wire| {
            if let ApiRequest::SendMessage {
                session_id,
                client_msg_id: Some(id),
                ..
            } = &frame.request
            {
                wire.push(
                    ApiEvent::MessageAccepted {
                        session_id: session_id.clone(),
                        client_msg_id: Some(id.clone()),
                        disposition: None,
                        duplicate: Some(true),
                    },
                    None,
                );
            }
        },
    );
    let client = client.expect("connect");
    let pending = client
        .send_message_with_id("s", "m1", "x", vec![], None, Some(Duration::from_secs(5)))
        .unwrap();
    assert!(pending.ack.as_ref().is_some_and(|ack| ack.duplicate));
    let started = std::time::Instant::now();
    assert_eq!(pending.wait_outcome(Duration::from_secs(5)).unwrap(), None);
    assert!(started.elapsed() < Duration::from_secs(1), "must not wait");
}

#[test]
fn an_outcome_that_beats_the_accept_wait_is_not_lost() {
    let (client, _) = bridge(
        Script::granting(&[caps::MSG_IDS]),
        options(V2Options::with_caps([caps::MSG_IDS])),
        |frame, wire| {
            if let ApiRequest::SendMessage {
                session_id,
                client_msg_id: Some(id),
                ..
            } = &frame.request
            {
                wire.push(
                    ApiEvent::MessageAccepted {
                        session_id: session_id.clone(),
                        client_msg_id: Some(id.clone()),
                        disposition: Some("steer".into()),
                        duplicate: None,
                    },
                    None,
                );
                wire.push(
                    ApiEvent::MessageInjected {
                        session_id: session_id.clone(),
                        client_msg_id: id.clone(),
                        turn_id: None,
                    },
                    None,
                );
            }
        },
    );
    let client = client.expect("connect");
    let pending = client
        .send_message_with_id("s", "m3", "x", vec![], None, Some(Duration::from_secs(5)))
        .unwrap();
    // Let the outcome frame land before anyone asks for it.
    std::thread::sleep(Duration::from_millis(100));
    assert_eq!(
        pending.wait_outcome(Duration::from_secs(5)).unwrap(),
        Some(MessageOutcome::Injected { turn_id: None })
    );
}

#[test]
fn idempotency_key_rides_create_session_when_granted() {
    let (sent, received) = channel();
    let (client, _) = bridge(
        Script::granting(&[caps::IDEMPOTENT_CREATE]),
        options(V2Options::with_caps([caps::IDEMPOTENT_CREATE])),
        move |frame, wire| {
            if let ApiRequest::CreateSession { .. } = &frame.request {
                sent.send(frame.request.clone()).unwrap();
                wire.reply(
                    frame,
                    ApiEvent::Attached {
                        session: session("made"),
                    },
                );
            }
        },
    );
    let client = client.expect("connect");
    client
        .create_session_with_options(CreateSessionOptions {
            idempotency_key: Some("key-1".into()),
            ..Default::default()
        })
        .expect("create");
    let ApiRequest::CreateSession {
        idempotency_key, ..
    } = received.recv_timeout(Duration::from_secs(5)).unwrap()
    else {
        unreachable!()
    };
    assert_eq!(idempotency_key.as_deref(), Some("key-1"));
}

#[test]
fn event_seq_is_tracked_per_session_and_resume_sends_resume_after() {
    let (sent, received) = channel();
    let (client, _) = bridge(
        Script::granting(&[caps::EVENT_SEQ]),
        options(V2Options::with_caps([caps::EVENT_SEQ])),
        move |frame, wire| match &frame.request {
            ApiRequest::AttachSession {
                session_id,
                resume_after,
            } => {
                sent.send(*resume_after).unwrap();
                wire.reply(
                    frame,
                    ApiEvent::Attached {
                        session: session(session_id),
                    },
                );
                wire.push(
                    ApiEvent::MessageInjected {
                        session_id: session_id.clone(),
                        client_msg_id: "a".into(),
                        turn_id: None,
                    },
                    Some(7),
                );
                // Older frames replayed out of order must not lower the mark.
                wire.push(
                    ApiEvent::MessageInjected {
                        session_id: session_id.clone(),
                        client_msg_id: "b".into(),
                        turn_id: None,
                    },
                    Some(5),
                );
            }
            ApiRequest::Ping => wire.reply(frame, ApiEvent::Pong),
            _ => {}
        },
    );
    let client = client.expect("connect");
    assert_eq!(client.last_event_seq("s"), None);
    let stream = client.events(Some("s"));
    client.attach_session_resume("s", 3).expect("attach");
    assert_eq!(
        received.recv_timeout(Duration::from_secs(5)).unwrap(),
        Some(3)
    );
    for _ in 0..2 {
        stream
            .next_timeout(Duration::from_secs(5))
            .expect("replayed event");
    }
    // The reader updates the mark before fanning out, but the second event
    // may still be in flight: a round trip orders us behind it.
    client.ping().expect("ping");
    assert_eq!(client.last_event_seq("s"), Some(7));
    assert_eq!(client.last_event_seq("other"), None);
}

#[test]
fn resync_required_moves_the_mark_to_the_latest_seq() {
    let (client, _) = bridge(
        Script::granting(&[caps::EVENT_SEQ]),
        options(V2Options::with_caps([caps::EVENT_SEQ])),
        |frame, wire| match &frame.request {
            ApiRequest::AttachSession { session_id, .. } => {
                wire.reply(
                    frame,
                    ApiEvent::Attached {
                        session: session(session_id),
                    },
                );
                wire.push(
                    ApiEvent::ResyncRequired {
                        session_id: session_id.clone(),
                        latest_seq: 400,
                    },
                    None,
                );
            }
            ApiRequest::Ping => wire.reply(frame, ApiEvent::Pong),
            _ => {}
        },
    );
    let client = client.expect("connect");
    let stream = client.events(Some("s"));
    client.attach_session_resume("s", 3).unwrap();
    assert!(matches!(
        stream.next_timeout(Duration::from_secs(5)),
        Some(ApiEvent::ResyncRequired {
            latest_seq: 400,
            ..
        })
    ));
    client.ping().unwrap();
    assert_eq!(client.last_event_seq("s"), Some(400));
}

#[test]
fn tool_progress_and_wake_ack_send_their_frames_when_granted() {
    let (sent, received) = channel();
    let (client, _) = bridge(
        Script::granting(&[caps::TOOL_TIMEOUTS, caps::WAKE_ACK]),
        options(V2Options::with_caps([caps::TOOL_TIMEOUTS, caps::WAKE_ACK])),
        move |frame, wire| {
            sent.send(frame.request.clone()).unwrap();
            wire.reply(frame, ApiEvent::Ok);
        },
    );
    let client = client.expect("connect");
    client
        .tool_progress("s", "call-1", Some("half way"))
        .unwrap();
    client.wake_ack("wake-1").unwrap();
    assert_eq!(
        received.recv_timeout(Duration::from_secs(5)).unwrap(),
        ApiRequest::ToolProgress {
            session_id: "s".into(),
            call_id: "call-1".into(),
            note: Some("half way".into()),
        }
    );
    assert_eq!(
        received.recv_timeout(Duration::from_secs(5)).unwrap(),
        ApiRequest::WakeAck {
            wake_id: "wake-1".into()
        }
    );
}

#[test]
fn numbered_frames_parse_with_and_without_the_seq_reader() {
    // The bridge adds `seq` to the JSON. A client that only knows `read_frame`
    // must keep working, and `read_frame_with_seq` must surface the number.
    let numbered = b"{\"v\":1,\"ev\":\"pong\",\"seq\":9}\n";
    let frame: ServerFrame = read_frame(&mut &numbered[..]).expect("numbered frame parses");
    assert_eq!(frame.event, ApiEvent::Pong);
    let (frame, seq) = read_frame_with_seq(&mut &numbered[..]).expect("seq reader");
    assert_eq!(frame.event, ApiEvent::Pong);
    assert_eq!(seq, Some(9));
    let plain = b"{\"v\":1,\"ev\":\"pong\"}\n";
    assert_eq!(read_frame_with_seq(&mut &plain[..]).unwrap().1, None);
}
