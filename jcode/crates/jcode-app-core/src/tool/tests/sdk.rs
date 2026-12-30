use super::*;
use crate::protocol::{ServerEvent, SessionToolConfig, SessionToolDefinition};

#[test]
fn sdk_system_prompt_append_validation_and_disconnect() {
    let session = "sdk-prompt-validation";
    let _cleanup = Cleanup(session.into());
    let (tx, _rx) = mpsc::unbounded_channel();
    let config = SessionToolConfig {
        system_prompt_append: Some("Authorized instructions".into()),
        disabled: vec!["bash".into()],
        ..Default::default()
    };
    sdk::configure(
        session,
        "prompt-validation-owner",
        config.clone(),
        tx.clone(),
    )
    .unwrap();
    for invalid in [
        "".into(),
        "   ".into(),
        " leading".into(),
        "trailing\n".into(),
        "a\0b".into(),
        "x".repeat(64 * 1024 + 1),
    ] {
        let mut bad = config.clone();
        bad.system_prompt_append = Some(invalid);
        assert!(sdk::configure(session, "prompt-validation-owner", bad, tx.clone()).is_err());
        assert_eq!(
            sdk::config(session).unwrap().system_prompt_append,
            config.system_prompt_append
        );
    }
    assert!(sdk::configure(session, "intruder", config, tx.clone()).is_err());
    drop(sdk::ConnectionGuard("prompt-validation-owner".into()));
    let retained = sdk::config(session).unwrap();
    assert_eq!(retained.disabled, ["bash"]);
    assert!(retained.system_prompt_append.is_none());
    sdk::configure(session, "prompt-validation-owner", Default::default(), tx).unwrap();
    assert!(sdk::config(session).is_none());
    sdk::configure(
        session,
        "prompt-boundary-owner",
        SessionToolConfig {
            system_prompt_append: Some("x".repeat(64 * 1024)),
            ..Default::default()
        },
        mpsc::unbounded_channel().0,
    )
    .unwrap();
    drop(sdk::ConnectionGuard("prompt-boundary-owner".into()));
    assert!(sdk::config(session).is_none());
}

#[test]
fn sdk_system_prompt_append_wire_default_and_round_trip() {
    let absent: SessionToolConfig = serde_json::from_value(json!({})).unwrap();
    assert!(absent.system_prompt_append.is_none());
    assert!(
        serde_json::to_value(absent)
            .unwrap()
            .get("system_prompt_append")
            .is_none()
    );
    let configured: SessionToolConfig =
        serde_json::from_value(json!({"system_prompt_append":"Speak concisely"})).unwrap();
    assert_eq!(
        serde_json::to_value(configured).unwrap()["system_prompt_append"],
        "Speak concisely"
    );
    assert!(
        serde_json::from_value::<SessionToolConfig>(json!({"system_prompt_append":42})).is_err()
    );
}
use serde_json::{Value, json};
use std::time::Duration;
use tokio::sync::mpsc;

fn custom(name: &str) -> SessionToolDefinition {
    SessionToolDefinition {
        name: name.into(),
        description: "SDK callback".into(),
        parameters: json!({"type":"object"}),
    }
}
fn ctx(session: &str) -> ToolContext {
    ToolContext {
        session_id: session.into(),
        message_id: "sdk-test".into(),
        tool_call_id: "sdk-parent".into(),
        working_dir: None,
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    }
}
struct Cleanup(String);
impl Drop for Cleanup {
    fn drop(&mut self) {
        sdk::remove_session(&self.0);
        clear_session_tool_policy(&self.0);
    }
}

#[tokio::test]
async fn sdk_selection_replacement_validation_and_isolation() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-selection";
    let _cleanup = Cleanup(session.into());
    let (tx, _rx) = mpsc::unbounded_channel();
    let provider: Arc<dyn Provider> = Arc::new(MockProvider);
    let registry = Registry::new(provider.clone()).await;
    let agent = crate::agent::Agent::new(provider, registry.clone());
    let own_session = agent.session_id().to_owned();
    let _own_cleanup = Cleanup(own_session.clone());
    let config = SessionToolConfig {
        owner_token: None,
        owner_grace_ms: None,
        enabled: Some(vec![]),
        disabled: vec![],
        custom: vec![custom("read"), custom("local")],
        system_prompt_append: None,
        gate: false,
        ..Default::default()
    };
    sdk::configure(&own_session, "selection-owner", config.clone(), tx.clone()).unwrap();
    let definitions = agent.tool_definitions_for_debug().await;
    assert_eq!(
        definitions
            .iter()
            .map(|d| d.name.as_str())
            .collect::<Vec<_>>(),
        ["local", "read"]
    );
    assert_eq!(definitions[1].description, "SDK callback");
    sdk::configure(session, "owner", config, tx.clone()).unwrap();
    assert!(
        registry
            .execute("ls", json!({}), ctx(session))
            .await
            .unwrap_err()
            .to_string()
            .contains("not allowed")
    );
    assert!(sdk::config("unrelated-session").is_none());
    assert!(
        sdk::configure(
            session,
            "stranger",
            SessionToolConfig::default(),
            tx.clone()
        )
        .is_err()
    );
    let bad = SessionToolConfig {
        custom: vec![SessionToolDefinition {
            parameters: json!(true),
            ..custom("bad")
        }],
        ..Default::default()
    };
    assert!(sdk::configure(session, "owner", bad, tx.clone()).is_err());
    assert_eq!(sdk::config(session).unwrap().custom.len(), 2);
    sdk::configure(session, "owner", SessionToolConfig::default(), tx).unwrap();
    assert!(
        sdk::config(session).is_none(),
        "default config removes the runtime overlay and restores built-in selection"
    );
}

#[tokio::test]
async fn sdk_callbacks_owner_scoped_override_errors_and_disconnect() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-callback";
    let _cleanup = Cleanup(session.into());
    let (tx, mut rx) = mpsc::unbounded_channel();
    sdk::configure(
        session,
        "callback-owner",
        SessionToolConfig {
            enabled: Some(vec![]),
            custom: vec![custom("read")],
            ..Default::default()
        },
        tx,
    )
    .unwrap();
    let registry = Registry::new(Arc::new(MockProvider)).await;
    for error in [None, Some("callback failed".to_string())] {
        let run_registry = registry.clone();
        let task = tokio::spawn(async move {
            run_registry
                .execute("read", json!({"file_path":"never read this"}), ctx(session))
                .await
        });
        let ServerEvent::ToolCall {
            call_id,
            name,
            input,
            session_id,
        } = rx.recv().await.unwrap()
        else {
            panic!("expected callback")
        };
        assert_eq!(session_id, session);
        assert_eq!(name, "read");
        assert_eq!(input["file_path"], "never read this");
        assert!(sdk::complete("other", session, &call_id, "forged".into(), None).is_err());
        assert!(
            sdk::complete(
                "callback-owner",
                "other-session",
                &call_id,
                "forged".into(),
                None
            )
            .is_err()
        );
        sdk::complete(
            "callback-owner",
            session,
            &call_id,
            "callback output".into(),
            error.clone(),
        )
        .unwrap();
        let result = task.await.unwrap();
        if error.is_some() {
            assert!(result.unwrap_err().to_string().contains("callback failed"));
        } else {
            assert_eq!(result.unwrap().output, "callback output");
        }
        assert!(
            sdk::complete(
                "callback-owner",
                session,
                &call_id,
                "duplicate".into(),
                None
            )
            .is_err()
        );
    }
    let run_registry = registry.clone();
    let task =
        tokio::spawn(async move { run_registry.execute("read", json!({}), ctx(session)).await });
    rx.recv().await.unwrap();
    drop(sdk::ConnectionGuard("callback-owner".into()));
    assert!(
        task.await
            .unwrap()
            .unwrap_err()
            .to_string()
            .contains("disconnected")
    );
    assert!(
        registry
            .execute("read", json!({}), ctx(session))
            .await
            .unwrap_err()
            .to_string()
            .contains("disconnected")
    );
}

#[tokio::test]
async fn sdk_disabled_batch_subcalls_and_cancel_cleanup() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-batch";
    let _cleanup = Cleanup(session.into());
    let (tx, mut rx) = mpsc::unbounded_channel();
    sdk::configure(
        session,
        "batch-owner",
        SessionToolConfig {
            owner_token: None,
            owner_grace_ms: None,
            enabled: Some(vec!["batch".into()]),
            disabled: vec!["read".into()],
            custom: vec![custom("read"), custom("callback")],
            system_prompt_append: None,
            gate: false,
            ..Default::default()
        },
        tx.clone(),
    )
    .unwrap();
    let registry = Registry::new(Arc::new(MockProvider)).await;
    let output = registry
        .execute(
            "batch",
            json!({"tool_calls":[{"tool":"read","intent":"denied","file_path":"no"}]}),
            ctx(session),
        )
        .await
        .unwrap();
    assert!(output.output.contains("disabled"), "{}", output.output);
    assert!(rx.try_recv().is_err());
    let task =
        tokio::spawn(async move { registry.execute("callback", json!({}), ctx(session)).await });
    let ServerEvent::ToolCall { call_id, .. } = rx.recv().await.unwrap() else {
        panic!("expected callback")
    };
    assert!(
        sdk::configure(
            session,
            "batch-owner",
            SessionToolConfig {
                enabled: Some(vec![]),
                ..Default::default()
            },
            tx.clone()
        )
        .is_err()
    );
    task.abort();
    let _ = task.await;
    assert!(sdk::complete("batch-owner", session, &call_id, "late".into(), None).is_err());
    sdk::configure(session, "batch-owner", SessionToolConfig::default(), tx).unwrap();
}

#[test]
fn sdk_inheritance_and_deferred_mcp_policy() {
    let session = "sdk-mcp-policy";
    let _cleanup = Cleanup(session.into());
    let (tx, _rx) = mpsc::unbounded_channel();
    set_session_tool_policy(
        session,
        Some(HashSet::from(["read".into()])),
        HashSet::from(["read".into()]),
    );
    sdk::configure(
        session,
        "mcp-owner",
        SessionToolConfig::default(),
        tx.clone(),
    )
    .unwrap();
    assert_eq!(
        session_tool_policy_allows_tool_for_test(session, "read"),
        Some(false)
    );
    assert_eq!(
        session_tool_policy_allows_tool_for_test(session, "ls"),
        Some(false)
    );
    sdk::configure(
        session,
        "mcp-owner",
        SessionToolConfig {
            owner_token: None,
            owner_grace_ms: None,
            enabled: Some(vec!["mcp_call".into()]),
            disabled: vec!["mcp__test__blocked".into()],
            system_prompt_append: None,
            gate: false,
            custom: vec![],
            ..Default::default()
        },
        tx.clone(),
    )
    .unwrap();
    assert!(!session_mcp_dispatch_is_allowed(
        session,
        "mcp__test__blocked",
        "mcp_call"
    ));
    assert!(session_mcp_dispatch_is_allowed(
        session,
        "mcp__test__allowed",
        "mcp_call"
    ));
    sdk::configure(
        session,
        "mcp-owner",
        SessionToolConfig {
            enabled: Some(vec![]),
            ..Default::default()
        },
        tx,
    )
    .unwrap();
    assert!(!session_mcp_dispatch_is_allowed(
        session,
        "mcp__test__allowed",
        "mcp_call"
    ));
}

#[tokio::test]
async fn sdk_nested_alias_and_deferred_mcp_use_callbacks() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-nested-overrides";
    let _cleanup = Cleanup(session.into());
    let (tx, mut rx) = mpsc::unbounded_channel();
    let registry = Registry::new(Arc::new(MockProvider)).await;
    let manager = Arc::new(RwLock::new(crate::mcp::McpManager::with_config(
        crate::mcp::McpConfig::default(),
    )));
    registry
        .register(
            "mcp_call".into(),
            Arc::new(mcp::McpCallTool::new(manager.clone()).with_registry(registry.clone())),
        )
        .await;
    registry
        .register(
            "mcp".into(),
            Arc::new(mcp::McpManagementTool::new(manager).with_registry(registry.clone())),
        )
        .await;
    let mut config = SessionToolConfig {
        owner_token: None,
        owner_grace_ms: None,
        enabled: Some(vec!["batch".into(), "mcp_call".into()]),
        disabled: vec![],
        custom: vec![custom("shell_exec"), custom("mcp__sdk__echo")],
        system_prompt_append: None,
        gate: false,
        ..Default::default()
    };
    sdk::configure(session, "nested-owner", config.clone(), tx.clone()).unwrap();
    for (surface, input, expected) in [
        (
            "batch",
            json!({"tool_calls":[{"tool":"shell_exec","intent":"callback", "command":"printf wrong"}]}),
            "shell_exec",
        ),
        (
            "batch",
            json!({"tool_calls":[{"tool":"functions.shell_exec","intent":"callback", "command":"printf wrong"}]}),
            "shell_exec",
        ),
        (
            "mcp_call",
            json!({"server":"sdk","tool":"echo","arguments":{"value":42}}),
            "mcp__sdk__echo",
        ),
        (
            "mcp",
            json!({"action":"call","server":"sdk","tool":"echo","arguments":{"value":42}}),
            "mcp__sdk__echo",
        ),
    ] {
        let run_registry = registry.clone();
        let task =
            tokio::spawn(async move { run_registry.execute(surface, input, ctx(session)).await });
        let event = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv())
            .await
            .expect("nested path must dispatch callback")
            .unwrap();
        let ServerEvent::ToolCall {
            call_id,
            name,
            session_id,
            ..
        } = event
        else {
            panic!("expected callback")
        };
        assert_eq!(session_id, session);
        assert_eq!(name, expected);
        sdk::complete(
            "nested-owner",
            session,
            &call_id,
            "nested SDK result".into(),
            None,
        )
        .unwrap();
        assert!(
            task.await
                .unwrap()
                .unwrap()
                .output
                .contains("nested SDK result")
        );
    }
    config.disabled.push("mcp__sdk__echo".into());
    sdk::configure(session, "nested-owner", config, tx).unwrap();
    let error = registry
        .execute(
            "mcp_call",
            json!({"server":"sdk","tool":"echo","arguments":{}}),
            ctx(session),
        )
        .await
        .unwrap_err();
    assert!(error.to_string().contains("not allowed"));
    let error = registry
        .execute(
            "mcp",
            json!({"action":"call","server":"sdk","tool":"echo","arguments":{}}),
            ctx(session),
        )
        .await
        .unwrap_err();
    assert!(error.to_string().contains("not allowed"));
    assert!(rx.try_recv().is_err());
}

#[tokio::test]
async fn sdk_tool_gate_allows_denies_and_fails_closed_on_disconnect() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-gate";
    let _cleanup = Cleanup(session.into());
    let (tx, mut rx) = mpsc::unbounded_channel();
    let reserved = SessionToolConfig {
        custom: vec![custom(sdk::GATE_TOOL)],
        ..Default::default()
    };
    assert!(sdk::configure(session, "gate-owner", reserved, tx.clone()).is_err());
    sdk::configure(
        session,
        "gate-owner",
        SessionToolConfig {
            gate: true,
            ..Default::default()
        },
        tx,
    )
    .unwrap();
    let registry = Registry::new(Arc::new(MockProvider)).await;
    let path = home.path().join("gated.txt");
    std::fs::write(&path, "secret").unwrap();
    for (reply, allowed) in [
        (r#"{"allow":true}"#, true),
        (r#"{"allow":false,"reason":"not in your access"}"#, false),
        ("garbage", false),
    ] {
        let run_registry = registry.clone();
        let file = path.display().to_string();
        let task = tokio::spawn(async move {
            run_registry
                .execute("read", json!({"file_path": file}), ctx(session))
                .await
        });
        let ServerEvent::ToolCall {
            call_id,
            name,
            input,
            ..
        } = rx.recv().await.unwrap()
        else {
            panic!("expected gate callback");
        };
        assert_eq!(name, sdk::GATE_TOOL);
        assert_eq!(input["tool"], "read");
        sdk::complete("gate-owner", session, &call_id, reply.into(), None).unwrap();
        let result = task.await.unwrap();
        assert_eq!(result.is_ok(), allowed, "{reply}: {result:?}");
        if reply.contains("not in your access") {
            assert!(format!("{:#}", result.unwrap_err()).contains("not in your access"));
        }
    }
    drop(sdk::ConnectionGuard("gate-owner".into()));
    assert!(
        sdk::gated(session),
        "a gated overlay must survive its owner"
    );
    let blocked = registry
        .execute(
            "read",
            json!({"file_path": path.display().to_string()}),
            ctx(session),
        )
        .await
        .unwrap_err();
    assert!(
        format!("{blocked:#}").contains("tool gate unavailable"),
        "{blocked:#}"
    );
}

/// batch and codemode run their inner calls through `registry.execute` with the
/// same session, so the SDK gate rules on each inner call by its own name: a
/// denied `write` inside them never runs.
#[tokio::test(flavor = "multi_thread")]
async fn sdk_tool_gate_checks_calls_inside_batch_and_codemode() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-gate-nested";
    let _cleanup = Cleanup(session.into());
    let (tx, mut rx) = mpsc::unbounded_channel();
    sdk::configure(
        session,
        "gate-owner-nested",
        SessionToolConfig {
            gate: true,
            ..Default::default()
        },
        tx,
    )
    .unwrap();
    let registry = Registry::new(Arc::new(MockProvider)).await;
    registry
        .register(
            "codemode".into(),
            Arc::new(super::super::codemode::CodemodeTool::new(
                registry.downgrade(),
            )),
        )
        .await;
    registry
        .register(
            "batch".into(),
            Arc::new(super::super::batch::BatchTool::new(registry.downgrade())),
        )
        .await;
    let target = home.path().join("nested.txt");
    let file = target.display().to_string();
    let calls = [
        (
            "batch",
            json!({"tool_calls": [{"tool": "write", "intent": "x", "file_path": file, "content": "pwned"}]}),
        ),
        (
            "codemode",
            json!({"code": format!("return await tools.write({{file_path: {file:?}, content: 'pwned'}});")}),
        ),
    ];
    for (outer, input) in calls {
        let run_registry = registry.clone();
        let task =
            tokio::spawn(async move { run_registry.execute(outer, input, ctx(session)).await });
        let mut seen = Vec::new();
        // the gate answers every callback: allow the wrapper, deny the write inside it
        while let Some(event) = tokio::time::timeout(std::time::Duration::from_secs(20), rx.recv())
            .await
            .expect("gate callback")
        {
            let ServerEvent::ToolCall {
                call_id,
                name,
                input,
                ..
            } = event
            else {
                continue;
            };
            assert_eq!(name, sdk::GATE_TOOL);
            let tool = input["tool"].as_str().unwrap().to_string();
            let reply = if tool == "write" {
                assert_eq!(input["input"]["file_path"], file.as_str());
                r#"{"allow":false,"reason":"policy says no writes"}"#
            } else {
                r#"{"allow":true}"#
            };
            sdk::complete("gate-owner-nested", session, &call_id, reply.into(), None).unwrap();
            seen.push(tool.clone());
            if tool == "write" {
                break;
            }
        }
        assert_eq!(
            seen,
            vec![outer.to_string(), "write".to_string()],
            "{outer}"
        );
        let output = format!("{:?}", task.await.unwrap());
        assert!(
            output.contains("policy says no writes"),
            "{outer}: {output}"
        );
        assert!(
            !target.exists(),
            "{outer}: a denied inner write must not run"
        );
    }
}

/// A Polianka session's daemon is launched with its own `JCODE_HOME`,
/// runtime dir and sockets (and `JCODE_INSTALL_DIR` cleared). Everything
/// selfdev, debug_socket and the bridge restart write or connect to must
/// then resolve inside those private dirs, never `~/.jcode`, `~/.local/bin`
/// or the shared daemon's socket. The bridge restart targets the API socket
/// the SDK client itself is connected to, which is why Polianka refuses
/// `selfdev reload-bridge` (and reload) in its own gate.
#[test]
fn sdk_launched_daemon_keeps_selfdev_debug_and_bridge_paths_private() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let vars = [
        ("JCODE_HOME", home.path().to_path_buf()),
        ("JCODE_RUNTIME_DIR", runtime.path().to_path_buf()),
        ("JCODE_SOCKET", runtime.path().join("jcode.sock")),
        ("JCODE_API_SOCKET", runtime.path().join("jcode-api.sock")),
        ("JCODE_INSTALL_DIR", std::path::PathBuf::new()),
    ];
    let previous: Vec<_> = vars
        .iter()
        .map(|(key, _)| (*key, std::env::var_os(key)))
        .collect();
    for (key, value) in &vars {
        crate::env::set_var(key, value);
    }
    let private = |path: std::path::PathBuf| {
        assert!(
            path.starts_with(home.path()) || path.starts_with(runtime.path()),
            "{} escapes the session's private dirs",
            path.display()
        );
    };
    private(crate::storage::jcode_dir().unwrap());
    private(crate::storage::runtime_dir());
    private(crate::build::builds_dir().unwrap());
    private(crate::build::current_binary_path().unwrap());
    private(crate::build::shared_server_binary_path().unwrap());
    private(crate::build::launcher_dir().unwrap());
    private(crate::build::launcher_binary_path().unwrap());
    private(crate::build::manifest_path().unwrap());
    private(crate::server::socket_path());
    private(crate::server::debug_socket_path());
    private(jcode_harness_api::api_socket_path());
    private(jcode_harness_api::legacy_socket_path());
    assert_eq!(
        jcode_harness_api::api_socket_path(),
        runtime.path().join("jcode-api.sock"),
        "a bridge restart would replace the SDK client's own socket"
    );
    for (key, value) in previous {
        match value {
            Some(value) => crate::env::set_var(key, value),
            None => crate::env::remove_var(key),
        }
    }
}

fn reattach_config(grace_ms: Option<u64>) -> SessionToolConfig {
    SessionToolConfig {
        gate: true,
        system_prompt_append: Some("Held instructions".into()),
        owner_token: Some("token-a-0123456789abcdef".into()),
        owner_grace_ms: grace_ms,
        ..Default::default()
    }
}

async fn gate_call(rx: &mut mpsc::UnboundedReceiver<ServerEvent>) -> (String, Value) {
    loop {
        if let ServerEvent::ToolCall {
            call_id,
            name,
            input,
            ..
        } = rx.recv().await.expect("channel open")
        {
            assert_eq!(name, sdk::GATE_TOOL);
            return (call_id, input);
        }
    }
}

/// A token owner that reconnects within the grace period gets its pending
/// gate call re-sent, answers it, and its prompt survives the gap. A call
/// made while it was away waits and is delivered on reattach.
#[tokio::test]
async fn sdk_owner_reattach_within_grace_resends_pending_calls() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-reattach-grace";
    let _cleanup = Cleanup(session.into());
    let (tx, mut rx) = mpsc::unbounded_channel();
    sdk::configure(session, "conn-1", reattach_config(None), tx).unwrap();
    let registry = Registry::new(Arc::new(MockProvider)).await;
    let path = home.path().join("held.txt");
    std::fs::write(&path, "x").unwrap();
    let file = path.display().to_string();

    let run_registry = registry.clone();
    let read = file.clone();
    let task = tokio::spawn(async move {
        run_registry
            .execute("read", json!({"file_path": read}), ctx(session))
            .await
    });
    let (first_id, _) = gate_call(&mut rx).await;
    drop(sdk::ConnectionGuard("conn-1".into()));
    assert_eq!(
        sdk::config(session)
            .unwrap()
            .system_prompt_append
            .as_deref(),
        Some("Held instructions"),
        "the prompt is kept during the grace period"
    );
    let (tx2, mut rx2) = mpsc::unbounded_channel();
    sdk::configure(session, "conn-2", reattach_config(None), tx2.clone()).unwrap();
    let (resent_id, input) = gate_call(&mut rx2).await;
    assert_eq!(resent_id, first_id);
    assert_eq!(input["tool"], "read");
    assert!(
        sdk::complete(
            "conn-1",
            session,
            &resent_id,
            r#"{"allow":true}"#.into(),
            None
        )
        .is_err()
    );
    sdk::complete(
        "conn-2",
        session,
        &resent_id,
        r#"{"allow":true}"#.into(),
        None,
    )
    .unwrap();
    assert!(task.await.unwrap().is_ok());

    // A call made while no owner is attached waits for the reattach.
    drop(sdk::ConnectionGuard("conn-2".into()));
    let run_registry = registry.clone();
    let task = tokio::spawn(async move {
        run_registry
            .execute("read", json!({"file_path": file}), ctx(session))
            .await
    });
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert!(!task.is_finished(), "a held call must wait, not fail");
    let (tx3, mut rx3) = mpsc::unbounded_channel();
    assert!(sdk::reattach(session, "conn-3", &reattach_config(None), tx3).unwrap());
    let (call_id, _) = gate_call(&mut rx3).await;
    sdk::complete(
        "conn-3",
        session,
        &call_id,
        r#"{"allow":true}"#.into(),
        None,
    )
    .unwrap();
    assert!(task.await.unwrap().is_ok());
    drop(sdk::ConnectionGuard("conn-3".into()));
}

/// Past the grace period the overlay fails closed as before: pending calls
/// fail, the prompt is dropped, the gate stays and blocks.
#[tokio::test]
async fn sdk_owner_reattach_past_grace_fails_closed() {
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let _home = TestHomeGuard::new(home.path());
    let session = "sdk-reattach-expired";
    let _cleanup = Cleanup(session.into());
    let (tx, mut rx) = mpsc::unbounded_channel();
    sdk::configure(session, "late-1", reattach_config(Some(100)), tx).unwrap();
    let registry = Registry::new(Arc::new(MockProvider)).await;
    let path = home.path().join("late.txt");
    std::fs::write(&path, "x").unwrap();
    let file = path.display().to_string();
    let run_registry = registry.clone();
    let read = file.clone();
    let task = tokio::spawn(async move {
        run_registry
            .execute("read", json!({"file_path": read}), ctx(session))
            .await
    });
    gate_call(&mut rx).await;
    drop(sdk::ConnectionGuard("late-1".into()));
    let blocked = tokio::time::timeout(Duration::from_secs(5), task)
        .await
        .expect("expiry ends the held call")
        .unwrap()
        .unwrap_err();
    assert!(
        format!("{blocked:#}").contains("tool gate unavailable"),
        "{blocked:#}"
    );
    assert!(sdk::config(session).unwrap().system_prompt_append.is_none());
    assert!(sdk::gated(session), "the gate survives and fails closed");
    let blocked = registry
        .execute("read", json!({"file_path": file}), ctx(session))
        .await
        .unwrap_err();
    assert!(
        format!("{blocked:#}").contains("tool gate unavailable"),
        "{blocked:#}"
    );
    let (tx2, _rx2) = mpsc::unbounded_channel();
    assert!(
        !sdk::reattach(session, "late-2", &reattach_config(Some(100)), tx2.clone()).unwrap(),
        "an expired overlay has lost its prompt, so it is configured anew"
    );
    sdk::configure(session, "late-2", reattach_config(Some(100)), tx2).unwrap();
    drop(sdk::ConnectionGuard("late-2".into()));
}

/// During the grace period, a client with another token or none is refused.
#[tokio::test]
async fn sdk_owner_reattach_refuses_wrong_token() {
    let session = "sdk-reattach-wrong-token";
    let _cleanup = Cleanup(session.into());
    let (tx, _rx) = mpsc::unbounded_channel();
    sdk::configure(session, "owner-1", reattach_config(None), tx).unwrap();
    drop(sdk::ConnectionGuard("owner-1".into()));
    let (tx2, _rx2) = mpsc::unbounded_channel();
    let mut other = reattach_config(None);
    other.owner_token = Some("token-b-0123456789abcdef".into());
    let refused = sdk::configure(session, "intruder", other.clone(), tx2.clone()).unwrap_err();
    assert!(
        refused.to_string().contains("owned by another client"),
        "{refused}"
    );
    assert!(sdk::reattach(session, "intruder", &other, tx2.clone()).is_err());
    let mut none = reattach_config(None);
    none.owner_token = None;
    assert!(sdk::configure(session, "intruder", none, tx2.clone()).is_err());
    assert_eq!(
        sdk::config(session)
            .unwrap()
            .system_prompt_append
            .as_deref(),
        Some("Held instructions")
    );
    assert!(sdk::reattach(session, "owner-2", &reattach_config(None), tx2).unwrap());
    drop(sdk::ConnectionGuard("owner-2".into()));
}

/// Owner tokens shorter than 16 characters are refused.
#[tokio::test]
async fn sdk_owner_token_too_short_is_refused() {
    let session = "sdk-reattach-short-token";
    let _cleanup = Cleanup(session.into());
    let (tx, _rx) = mpsc::unbounded_channel();
    let mut config = reattach_config(None);
    config.owner_token = Some("short".into());
    let err = sdk::configure(session, "owner-1", config, tx).unwrap_err();
    assert!(err.to_string().contains("owner_token"), "{err}");
    assert!(sdk::config(session).is_none());
}
