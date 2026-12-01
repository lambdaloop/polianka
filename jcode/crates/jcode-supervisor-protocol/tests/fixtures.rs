//! Checks the Rust types, the schema and the fixtures against each other.

use std::collections::BTreeSet;
use std::path::PathBuf;

use jcode_supervisor_protocol::{
    Body, BodyError, ErrorCode, EventBody, Frame, FrameError, HelloReq, HelloRes, LineBuffer,
    MAX_FRAME_BYTES, MESSAGES, PROTOCOL_VERSION, RequestBody, ResponseBody, decode_line,
    encode_line,
};
use serde_json::{Value, json};

fn protocol_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../protocol")
}

fn schema() -> Value {
    let text = std::fs::read_to_string(protocol_dir().join("supervisor.v1.schema.json"))
        .expect("read schema");
    serde_json::from_str(&text).expect("schema is JSON")
}

fn x_messages(schema: &Value) -> &serde_json::Map<String, Value> {
    schema["x-messages"].as_object().expect("x-messages object")
}

#[derive(Debug)]
struct Fixture {
    file: String,
    message_type: String,
    kind: String,
    variant: Option<String>,
    value: Value,
}

fn is_kind(s: &str) -> bool {
    matches!(s, "req" | "res" | "ev")
}

/// Splits `<type>.<kind>[.<variant>].json`.
fn parse_name(file: &str) -> (String, String, Option<String>) {
    let stem = file.strip_suffix(".json").expect(".json file");
    let (rest, last) = stem.rsplit_once('.').expect("kind in name");
    if is_kind(last) {
        return (rest.to_string(), last.to_string(), None);
    }
    let (ty, kind) = rest.rsplit_once('.').expect("kind before variant");
    assert!(is_kind(kind), "{file}: no kind in name");
    (ty.to_string(), kind.to_string(), Some(last.to_string()))
}

fn fixtures() -> Vec<Fixture> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(protocol_dir().join("fixtures")).expect("fixtures dir") {
        let path = entry.expect("dir entry").path();
        let file = path.file_name().unwrap().to_string_lossy().into_owned();
        if !file.ends_with(".json") {
            continue;
        }
        let text = std::fs::read_to_string(&path).expect("read fixture");
        let value: Value =
            serde_json::from_str(&text).unwrap_or_else(|e| panic!("{file}: not JSON: {e}"));
        let (message_type, kind, variant) = parse_name(&file);
        out.push(Fixture {
            file,
            message_type,
            kind,
            variant,
            value,
        });
    }
    out.sort_by(|a, b| a.file.cmp(&b.file));
    assert!(!out.is_empty(), "no fixtures found");
    out
}

fn is_error_fixture(f: &Fixture) -> bool {
    f.kind == "res" && f.value["ok"] == json!(false)
}

/// The fixture file names the schema asks for.
fn expected_fixture_files(schema: &Value) -> BTreeSet<String> {
    let mut files = BTreeSet::new();
    for (name, entry) in x_messages(schema) {
        let variants: Vec<String> = entry
            .get("variants")
            .and_then(Value::as_array)
            .map(|v| v.iter().map(|s| s.as_str().unwrap().to_string()).collect())
            .unwrap_or_default();
        for kind in ["req", "res", "ev"] {
            if entry.get(kind).is_none() {
                continue;
            }
            if variants.is_empty() {
                files.insert(format!("{name}.{kind}.json"));
            } else {
                for variant in &variants {
                    files.insert(format!("{name}.{kind}.{variant}.json"));
                }
            }
        }
    }
    for extra in schema["x-extra-fixtures"]
        .as_array()
        .expect("x-extra-fixtures")
    {
        files.insert(extra.as_str().unwrap().to_string());
    }
    files
}

fn def_ref(name: &str) -> String {
    format!("#/$defs/{name}")
}

fn body_validator(schema: &Value, reference: &str) -> jsonschema::Validator {
    let mut root = schema.clone();
    root["$ref"] = Value::String(reference.to_string());
    jsonschema::validator_for(&root).unwrap_or_else(|e| panic!("compile {reference}: {e}"))
}

fn errors(validator: &jsonschema::Validator, instance: &Value) -> Vec<String> {
    validator
        .iter_errors(instance)
        .map(|e| format!("{} at {}", e, e.instance_path()))
        .collect()
}

fn line(value: &Value) -> Vec<u8> {
    let mut bytes = serde_json::to_vec(value).unwrap();
    bytes.push(b'\n');
    bytes
}

fn body_of(value: &Value) -> Body {
    value["body"].as_object().expect("body object").clone()
}

/// Decodes a fixture through the typed codec and encodes it back.
fn typed_round_trip(f: &Fixture) -> Value {
    let frame = decode_line(&line(&f.value)).unwrap_or_else(|e| panic!("{}: decode: {e}", f.file));
    let rebuilt = match (&frame, f.kind.as_str()) {
        (Frame::Req(req), "req") => {
            assert_eq!(req.message_type, f.message_type, "{}", f.file);
            let typed = req
                .typed_body()
                .unwrap_or_else(|e| panic!("{}: typed: {e}", f.file));
            assert_eq!(typed.message_type(), f.message_type);
            let mut out = Frame::request(req.id.clone(), &typed).unwrap();
            if let Frame::Req(r) = &mut out {
                r.v = req.v;
            }
            out
        }
        (Frame::Res(res), "res") if !res.ok => {
            Frame::response_err(res.id.clone(), res.error.as_ref().unwrap().code, {
                res.error.as_ref().unwrap().message.clone()
            })
        }
        (Frame::Res(res), "res") => {
            let typed = res
                .typed_body(&f.message_type)
                .unwrap_or_else(|e| panic!("{}: typed: {e}", f.file))
                .expect("ok response has a body");
            assert_eq!(typed.message_type(), f.message_type);
            Frame::response_ok(res.id.clone(), &typed).unwrap()
        }
        (Frame::Ev(ev), "ev") => {
            assert_eq!(ev.message_type, f.message_type, "{}", f.file);
            let typed = ev
                .typed_body()
                .unwrap_or_else(|e| panic!("{}: typed: {e}", f.file));
            Frame::event(&typed).unwrap()
        }
        (other, kind) => panic!("{}: decoded {other:?}, expected kind {kind}", f.file),
    };
    let encoded = encode_line(&rebuilt).unwrap();
    assert_eq!(encoded.last(), Some(&b'\n'));
    serde_json::from_slice(&encoded).unwrap()
}

#[test]
fn deliver_redelivery_and_held_fixtures_decode() {
    let by_name = |name: &str| {
        let f = fixtures().into_iter().find(|f| f.file == name).expect(name);
        decode_line(&line(&f.value)).expect("decode")
    };
    let Frame::Req(req) = by_name("deliver.req.redelivery.json") else {
        panic!("not a request");
    };
    let RequestBody::Deliver(deliver) = req.typed_body().expect("typed") else {
        panic!("not a deliver request");
    };
    assert_eq!(deliver.redelivery, Some(true));
    let Frame::Req(req) = by_name("deliver.req.json") else {
        panic!("not a request");
    };
    let RequestBody::Deliver(deliver) = req.typed_body().expect("typed") else {
        panic!("not a deliver request");
    };
    assert_eq!(deliver.redelivery, None);
    let Frame::Res(res) = by_name("deliver.res.held.json") else {
        panic!("not a response");
    };
    let typed = res.typed_body("deliver").expect("typed").expect("body");
    let ResponseBody::Deliver(body) = typed else {
        panic!("not a deliver response");
    };
    assert_eq!(body.result, jcode_supervisor_protocol::DeliverResult::Held);
}

#[test]
fn deliver_schedule_fired_fixture_decodes() {
    let f = fixtures()
        .into_iter()
        .find(|f| f.file == "deliver.req.schedule_fired.json")
        .expect("schedule_fired fixture");
    let Frame::Req(req) = decode_line(&line(&f.value)).expect("decode") else {
        panic!("not a request");
    };
    let RequestBody::Deliver(deliver) = req.typed_body().expect("typed") else {
        panic!("not a deliver request");
    };
    assert_eq!(
        deliver.kind,
        jcode_supervisor_protocol::DeliverKind::ScheduleFired
    );
    let payload = jcode_supervisor_protocol::ScheduleFiredPayload::from_payload(&deliver.payload)
        .expect("typed schedule_fired payload");
    assert_eq!(payload.schedule_id, "sched_0123abcd");
    assert_eq!(payload.at, "2026-12-01T21:30:00Z");
    let mut missing = deliver.payload.clone();
    missing.remove("at");
    assert!(jcode_supervisor_protocol::ScheduleFiredPayload::from_payload(&missing).is_err());
}

// ---- coverage: schema, Rust list and fixtures agree ----

#[test]
fn schema_constants_match_rust() {
    let schema = schema();
    assert_eq!(schema["x-version"], json!(PROTOCOL_VERSION));
    assert_eq!(schema["x-max-frame-bytes"], json!(MAX_FRAME_BYTES));
    assert_eq!(MAX_FRAME_BYTES, 1024 * 1024);

    let codes: Vec<&str> = schema["$defs"]["ErrorCode"]["enum"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c.as_str().unwrap())
        .collect();
    let rust: Vec<&str> = ErrorCode::ALL.iter().map(|c| c.as_str()).collect();
    assert_eq!(codes, rust);
    for code in ErrorCode::ALL {
        assert_eq!(serde_json::to_value(code).unwrap(), json!(code.as_str()));
    }
}

#[test]
fn x_messages_match_rust_list() {
    let schema = schema();
    let table = x_messages(&schema);
    let schema_names: BTreeSet<&str> = table.keys().map(String::as_str).collect();
    let rust_names: BTreeSet<&str> = MESSAGES.iter().map(|m| m.name).collect();
    assert_eq!(rust_names.len(), MESSAGES.len(), "duplicate in MESSAGES");
    assert_eq!(schema_names, rust_names, "x-messages vs MESSAGES");

    let defs = schema["$defs"].as_object().unwrap();
    for spec in MESSAGES {
        let entry = table[spec.name].as_object().unwrap();
        let mut expected = serde_json::Map::new();
        expected.insert("channel".into(), json!(spec.channel));
        expected.insert("direction".into(), json!(spec.direction));
        for (kind, def) in [("req", spec.req), ("res", spec.res), ("ev", spec.ev)] {
            if let Some(def) = def {
                assert!(defs.contains_key(def), "{}: $defs/{def} missing", spec.name);
                expected.insert(kind.into(), json!(def_ref(def)));
            }
        }
        if !spec.variants.is_empty() {
            expected.insert("variants".into(), json!(spec.variants));
        }
        assert_eq!(entry, &expected, "x-messages[{}]", spec.name);
    }

    let with = |pick: fn(&jcode_supervisor_protocol::MessageSpec) -> bool| -> BTreeSet<&str> {
        MESSAGES
            .iter()
            .filter(|m| pick(m))
            .map(|m| m.name)
            .collect()
    };
    let set = |types: &'static [&'static str]| types.iter().copied().collect::<BTreeSet<_>>();
    assert_eq!(set(RequestBody::TYPES), with(|m| m.req.is_some()));
    assert_eq!(set(ResponseBody::TYPES), with(|m| m.res.is_some()));
    assert_eq!(set(EventBody::TYPES), with(|m| m.ev.is_some()));
}

#[test]
fn fixture_set_matches_x_messages() {
    let schema = schema();
    let expected = expected_fixture_files(&schema);
    let actual: BTreeSet<String> = fixtures().into_iter().map(|f| f.file).collect();
    let missing: Vec<_> = expected.difference(&actual).collect();
    let extra: Vec<_> = actual.difference(&expected).collect();
    assert!(
        missing.is_empty() && extra.is_empty(),
        "fixtures out of sync with x-messages: missing {missing:?}, unexpected {extra:?}"
    );

    // Every Rust message has its fixtures too (the same set, built from MESSAGES).
    let mut from_rust = BTreeSet::new();
    for spec in MESSAGES {
        for (kind, def) in [("req", spec.req), ("res", spec.res), ("ev", spec.ev)] {
            if def.is_none() {
                continue;
            }
            if spec.variants.is_empty() {
                from_rust.insert(format!("{}.{kind}.json", spec.name));
            }
            for variant in spec.variants {
                from_rust.insert(format!("{}.{kind}.{variant}.json", spec.name));
            }
        }
    }
    let rust_missing: Vec<_> = from_rust.difference(&actual).collect();
    assert!(rust_missing.is_empty(), "no fixture for {rust_missing:?}");
}

// ---- schema validation ----

#[test]
fn every_fixture_validates_against_schema() {
    let schema = schema();
    let frame_validator = jsonschema::validator_for(&schema).expect("schema compiles");
    let table = x_messages(&schema);
    let mut checked = 0;
    for f in fixtures() {
        let errs = errors(&frame_validator, &f.value);
        assert!(errs.is_empty(), "{}: frame invalid: {errs:?}", f.file);
        if is_error_fixture(&f) {
            checked += 1;
            continue;
        }
        let reference = table[&f.message_type][&f.kind]
            .as_str()
            .unwrap_or_else(|| panic!("{}: no x-messages body for its kind", f.file));
        let errs = errors(&body_validator(&schema, reference), &f.value["body"]);
        assert!(
            errs.is_empty(),
            "{}: body invalid vs {reference}: {errs:?}",
            f.file
        );
        // Schema-declared variants are roles; extra fixtures (e.g.
        // `deliver.req.redelivery.json`) are just named examples.
        let declared = table[&f.message_type]
            .get("variants")
            .and_then(Value::as_array);
        if let (Some(variant), Some(declared)) = (&f.variant, declared)
            && declared.contains(&json!(variant))
        {
            assert_eq!(f.value["body"]["role"], json!(variant), "{}", f.file);
        }
        checked += 1;
    }
    assert_eq!(checked, expected_fixture_files(&schema).len());
}

#[test]
fn schema_rejects_bad_frames_and_bodies() {
    let schema = schema();
    let frame_validator = jsonschema::validator_for(&schema).unwrap();
    let start = serde_json::from_str::<Value>(
        &std::fs::read_to_string(protocol_dir().join("fixtures/task.start.req.json")).unwrap(),
    )
    .unwrap();
    let body_validator = body_validator(&schema, "#/$defs/TaskStartReq");

    let mut no_task_id = start["body"].clone();
    no_task_id.as_object_mut().unwrap().remove("task_id");
    assert!(!body_validator.is_valid(&no_task_id));
    assert!(
        RequestBody::from_parts("task.start", no_task_id.as_object().unwrap().clone()).is_err()
    );

    let mut bad_type = start["body"].clone();
    bad_type["notify"] = json!("yes");
    assert!(!body_validator.is_valid(&bad_type));

    let mut bad_kind = start.clone();
    bad_kind["kind"] = json!("request");
    assert!(!frame_validator.is_valid(&bad_kind));

    let mut bad_version = start.clone();
    bad_version["v"] = json!(2);
    assert!(!frame_validator.is_valid(&bad_version));

    let status_validator = body_validator_for(&schema, "TaskStatus");
    let bad_state = json!({"task_id": "t", "state": "sleeping", "started_at": "now"});
    assert!(!status_validator.is_valid(&bad_state));
    assert!(
        ResponseBody::from_parts("task.status", bad_state.as_object().unwrap().clone()).is_err()
    );
}

fn body_validator_for(schema: &Value, def: &str) -> jsonschema::Validator {
    body_validator(schema, &def_ref(def))
}

// ---- typed round trip ----

#[test]
fn every_fixture_round_trips_through_typed_codec() {
    let fixtures = fixtures();
    for f in &fixtures {
        assert_eq!(
            typed_round_trip(f),
            f.value,
            "{}: round trip changed JSON",
            f.file
        );
    }
    assert_eq!(fixtures.len(), expected_fixture_files(&schema()).len());
}

#[test]
fn hello_variants_pick_the_right_type() {
    for f in fixtures().iter().filter(|f| f.message_type == "hello") {
        let body = body_of(&f.value);
        let variant = f.variant.as_deref().unwrap();
        match f.kind.as_str() {
            "req" => match (RequestBody::from_parts("hello", body).unwrap(), variant) {
                (RequestBody::Hello(HelloReq::Rust(_)), "rust") => {}
                (RequestBody::Hello(HelloReq::Jcode(hello)), "jcode") => {
                    assert_eq!(hello.token.as_deref(), Some("hk_5f1c9a"), "{}", f.file);
                }
                (other, _) => panic!("{}: parsed as {other:?}", f.file),
            },
            "res" => match (ResponseBody::from_parts("hello", body).unwrap(), variant) {
                (ResponseBody::Hello(HelloRes::Rust(_)), "rust")
                | (ResponseBody::Hello(HelloRes::Jcode(_)), "jcode") => {}
                (other, _) => panic!("{}: parsed as {other:?}", f.file),
            },
            kind => panic!("{}: unexpected kind {kind}", f.file),
        }
    }

    // The token is optional: a channel B hello without it still parses.
    let body = json!({
        "role": "jcode", "server_id": "srv_1", "os_pid": 1, "build_id": "b",
        "harness_socket": "/tmp/api.sock", "sessions": []
    });
    match RequestBody::from_parts("hello", body.as_object().unwrap().clone()).unwrap() {
        RequestBody::Hello(HelloReq::Jcode(hello)) => assert_eq!(hello.token, None),
        other => panic!("parsed as {other:?}"),
    }
}

#[test]
fn unknown_fields_are_ignored() {
    for f in fixtures() {
        let mut extended = f.value.clone();
        extended["future_frame_field"] = json!({"x": 1});
        if let Some(body) = extended.get_mut("body").and_then(Value::as_object_mut) {
            body.insert("future_body_field".into(), json!([1, 2]));
        }
        let ext = Fixture {
            value: extended,
            file: f.file.clone(),
            message_type: f.message_type.clone(),
            kind: f.kind.clone(),
            variant: f.variant.clone(),
        };
        assert_eq!(typed_round_trip(&ext), f.value, "{}", f.file);
    }
}

#[test]
fn unknown_types_are_rejected_by_typed_bodies() {
    for spec in MESSAGES {
        if spec.req.is_none() {
            assert!(matches!(
                RequestBody::from_parts(spec.name, Body::new()),
                Err(BodyError::UnknownType { .. })
            ));
        }
        if spec.ev.is_none() {
            assert!(matches!(
                EventBody::from_parts(spec.name, Body::new()),
                Err(BodyError::UnknownType { .. })
            ));
        }
    }
    assert!(matches!(
        RequestBody::from_parts("swarm.spawn", Body::new()),
        Err(BodyError::UnknownType { .. })
    ));
}

// ---- framing ----

fn ping(id: &str) -> Frame {
    Frame::request(id, &RequestBody::Ping(Default::default())).unwrap()
}

fn big_deliver(payload_bytes: usize) -> Frame {
    let body = json!({
        "event_id": "e", "session_id": "s", "kind": "wake", "wake": true,
        "payload": {"blob": "x".repeat(payload_bytes)},
    });
    Frame::request(
        "big",
        &RequestBody::from_parts("deliver", body.as_object().unwrap().clone()).unwrap(),
    )
    .unwrap()
}

#[test]
fn encode_decode_line_round_trip() {
    let frame = ping("e-1");
    let encoded = encode_line(&frame).unwrap();
    assert_eq!(encoded.iter().filter(|&&b| b == b'\n').count(), 1);
    assert_eq!(encoded.last(), Some(&b'\n'));
    assert_eq!(decode_line(&encoded).unwrap(), frame);
    assert_eq!(decode_line(&encoded[..encoded.len() - 1]).unwrap(), frame);
    let mut crlf = encoded[..encoded.len() - 1].to_vec();
    crlf.extend_from_slice(b"\r\n");
    assert_eq!(decode_line(&crlf).unwrap(), frame);
}

#[test]
fn size_cap_is_enforced_both_ways() {
    // Find the payload size that lands exactly on the cap.
    let overhead = encode_line(&big_deliver(0)).unwrap().len() - 1;
    let at_cap = big_deliver(MAX_FRAME_BYTES - overhead);
    let encoded = encode_line(&at_cap).unwrap();
    assert_eq!(encoded.len(), MAX_FRAME_BYTES + 1);
    assert_eq!(decode_line(&encoded).unwrap(), at_cap);

    let over = big_deliver(MAX_FRAME_BYTES - overhead + 1);
    assert!(matches!(
        encode_line(&over),
        Err(FrameError::Oversize { len }) if len == MAX_FRAME_BYTES + 1
    ));
    let mut raw = serde_json::to_vec(&over).unwrap();
    assert!(matches!(
        decode_line(&raw),
        Err(FrameError::Oversize { .. })
    ));
    raw.push(b'\n');
    assert!(matches!(
        decode_line(&raw),
        Err(FrameError::Oversize { .. })
    ));
}

#[test]
fn invalid_lines_are_rejected() {
    let cases: &[(&str, &[u8])] = &[
        ("not json", b"{not json}\n"),
        ("not an object", b"[1,2]\n"),
        (
            "missing kind",
            br#"{"v":1,"id":"a","type":"ping","body":{}}"#,
        ),
        (
            "unknown kind",
            br#"{"v":1,"kind":"call","id":"a","type":"ping","body":{}}"#,
        ),
        (
            "missing id",
            br#"{"v":1,"kind":"req","type":"ping","body":{}}"#,
        ),
        (
            "body not object",
            br#"{"v":1,"kind":"req","id":"a","type":"ping","body":[]}"#,
        ),
        (
            "bad version",
            br#"{"v":2,"kind":"req","id":"a","type":"ping","body":{}}"#,
        ),
        (
            "ok without body",
            br#"{"v":1,"kind":"res","id":"a","ok":true}"#,
        ),
        (
            "error without error",
            br#"{"v":1,"kind":"res","id":"a","ok":false}"#,
        ),
        (
            "bad error code",
            br#"{"v":1,"kind":"res","id":"a","ok":false,"error":{"code":"nope","message":"m"}}"#,
        ),
        (
            "embedded newline",
            b"{\"v\":1,\n\"kind\":\"ev\",\"type\":\"x\",\"body\":{}}\n",
        ),
        (
            "invalid utf-8",
            b"{\"v\":1,\"kind\":\"ev\",\"type\":\"\xff\",\"body\":{}}\n",
        ),
    ];
    for (name, bytes) in cases {
        assert!(decode_line(bytes).is_err(), "{name}: accepted");
    }

    let mut bad = ping("a");
    if let Frame::Req(req) = &mut bad {
        req.v = 2;
    }
    assert!(matches!(encode_line(&bad), Err(FrameError::Envelope(_))));
}

#[test]
fn line_buffer_handles_partial_and_batched_lines() {
    let a = encode_line(&ping("a")).unwrap();
    let b = encode_line(&ping("b")).unwrap();

    // Byte by byte: nothing until the newline.
    let mut buf = LineBuffer::new();
    for (i, byte) in a.iter().enumerate() {
        buf.push(std::slice::from_ref(byte));
        let got = buf.next_frame();
        if i + 1 < a.len() {
            assert!(got.is_none(), "frame before newline at byte {i}");
        } else {
            assert_eq!(got.unwrap().unwrap(), ping("a"));
        }
    }
    assert_eq!(buf.pending(), 0);

    // Two frames and half of a third in one push, blank lines skipped.
    let mut stream = a.clone();
    stream.extend_from_slice(b"\n\r\n");
    stream.extend_from_slice(&b);
    stream.extend_from_slice(&a[..5]);
    buf.push(&stream);
    assert_eq!(buf.next_frame().unwrap().unwrap(), ping("a"));
    assert_eq!(buf.next_frame().unwrap().unwrap(), ping("b"));
    assert!(buf.next_frame().is_none());
    assert_eq!(buf.pending(), 5);
    buf.push(&a[5..]);
    assert_eq!(buf.next_frame().unwrap().unwrap(), ping("a"));
    assert!(buf.next_frame().is_none());
}

#[test]
fn line_buffer_recovers_after_bad_and_oversize_lines() {
    let a = encode_line(&ping("a")).unwrap();
    let mut buf = LineBuffer::new();
    buf.push(b"{broken\n");
    buf.push(&a);
    assert!(matches!(buf.next_frame(), Some(Err(FrameError::Json(_)))));
    assert_eq!(buf.next_frame().unwrap().unwrap(), ping("a"));

    // An oversize line arriving in chunks: one error, the rest is skipped.
    let chunk = vec![b'x'; 256 * 1024];
    let mut errors = 0;
    for _ in 0..6 {
        buf.push(&chunk);
        while let Some(got) = buf.next_frame() {
            assert!(matches!(got, Err(FrameError::Oversize { .. })));
            errors += 1;
        }
        assert!(buf.pending() <= MAX_FRAME_BYTES);
    }
    assert_eq!(errors, 1);
    buf.push(b"tail of the big line\n");
    buf.push(&a);
    assert_eq!(buf.next_frame().unwrap().unwrap(), ping("a"));
    assert!(buf.next_frame().is_none());

    // A complete oversize line in one push is rejected too.
    let big = vec![b' '; MAX_FRAME_BYTES + 10];
    let mut line = b"{".to_vec();
    line.extend_from_slice(&big);
    line.extend_from_slice(b"}\n");
    buf.push(&line);
    assert!(matches!(
        buf.next_frame(),
        Some(Err(FrameError::Oversize { .. }))
    ));
    buf.push(&a);
    assert_eq!(buf.next_frame().unwrap().unwrap(), ping("a"));
}

#[test]
fn typed_helpers_build_valid_frames() {
    let schema = schema();
    let validator = jsonschema::validator_for(&schema).unwrap();
    let err = Frame::response_err("r-1", ErrorCode::NotFound, "no such task");
    let value: Value = serde_json::from_slice(&encode_line(&err).unwrap()).unwrap();
    assert!(validator.is_valid(&value));
    assert_eq!(value["error"]["code"], json!("not_found"));
    assert!(value.get("body").is_none());

    let ok = Frame::response_ok("r-2", &ResponseBody::Ping(Default::default())).unwrap();
    let value: Value = serde_json::from_slice(&encode_line(&ok).unwrap()).unwrap();
    assert!(validator.is_valid(&value));
    assert_eq!(value["body"], json!({}));
    assert!(value.get("error").is_none());
}
