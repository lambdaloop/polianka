//! The Rust SDK's capability contract.
//!
//! The capability list below is the contract: a public `JcodeClient` method
//! that is neither listed nor triaged as Rust-specific fails here, so the
//! public surface only grows by a deliberate decision.

/// One capability of the Rust SDK.
struct Capability {
    /// Rust method on `JcodeClient`.
    rust: &'static str,
}

/// The shared surface. Adding a capability means adding it here first.
const CAPABILITIES: &[Capability] = &[
    cap("connect"),
    cap("launch"),
    cap("list_sessions"),
    cap("list_sessions_limited"),
    cap("archive_session"),
    cap("restore_session"),
    cap("set_retention_policy"),
    cap("create_session"),
    cap("create_session_with_options"),
    cap("attach_session"),
    cap("fork_session"),
    cap("transfer_session"),
    cap("detach_session"),
    cap("send_message"),
    cap("send_message_with_reminder"),
    cap("send_system_reminder"),
    cap("cancel"),
    cap("soft_interrupt"),
    cap("soft_interrupt_with_images"),
    cap("get_history"),
    cap("get_history_with_images"),
    cap("peek_session"),
    cap("clear"),
    cap("rewind"),
    cap("rewind_undo"),
    cap("respond_to_permission"),
    cap("list_models"),
    cap("get_runtime_info"),
    cap("runtime_command"),
    cap("set_api_key"),
    cap("clear_api_key"),
    cap("notify_auth_changed"),
    cap("invalidate_usage"),
    cap("read_file"),
    cap("find_files"),
    cap("search_text"),
    cap("file_status"),
    cap("todo_state"),
    cap("ack_todo_follow_up"),
    cap("set_model"),
    cap("set_context_cap"),
    cap("configure_tools"),
    cap("list_tools"),
    cap("submit_tool_result"),
    cap("set_reasoning_effort"),
    cap("compact"),
    cap("rename_session"),
    cap("set_session_env"),
    cap("set_session_saved"),
    cap("applet_action"),
    cap("close_applet"),
    cap("cancel_soft_interrupts"),
    cap("cancel_soft_interrupts_by_id"),
    cap("cancel_soft_interrupt"),
    cap("soft_interrupt_with_id"),
    cap("background_tool"),
    cap("background_tool_result"),
    cap("ping"),
    cap("run"),
    cap("run_structured"),
    cap("events"),
    cap("global_events"),
    cap("request"),
    cap("notify"),
    cap("supports"),
    // Harness contract v2 (docs/HARNESS.md, spec 17).
    cap("has_cap"),
    cap("ready"),
    cap("last_event_seq"),
    cap("attach_session_resume"),
    cap("send_message_with_id"),
    cap("tool_progress"),
    cap("wake_ack"),
];

const fn cap(rust: &'static str) -> Capability {
    Capability { rust }
}

/// Every shared capability exists in the Rust SDK.
#[test]
fn the_rust_sdk_implements_every_shared_capability() {
    let methods = rust_public_methods();
    let missing: Vec<&str> = CAPABILITIES
        .iter()
        .map(|c| c.rust)
        .filter(|name| !methods.iter().any(|method| method == name))
        .collect();
    assert!(
        missing.is_empty(),
        "the shared SDK surface names capabilities the Rust SDK does not have: \
         {missing:?}. Implement them in client.rs, or remove them from \
         CAPABILITIES if the capability is being dropped from both SDKs."
    );
}

/// The SDK has no public capability that is missing from the shared list.
#[test]
fn sdk_has_no_untriaged_public_capability() {
    let rust = rust_public_methods();
    let known: std::collections::BTreeSet<&str> = CAPABILITIES.iter().map(|c| c.rust).collect();
    let untriaged: Vec<&String> = rust
        .iter()
        .filter(|name| !known.contains(name.as_str()))
        .filter(|name| !RUST_ONLY.contains(&name.as_str()))
        .collect();
    assert!(
        untriaged.is_empty(),
        "these public JcodeClient methods are in the Rust SDK but not in the \
         shared capability list: {untriaged:?}. Add each to CAPABILITIES, \
         or to RUST_ONLY with a comment saying why \
         it is Rust-specific."
    );
}

/// Rust-specific members, with the reason each one is not mirrored.
const RUST_ONLY: &[&str] = &[
    // Rust's native process transport/launch strategy. TypeScript accepts a
    // caller-supplied transport; a built-in SSH launcher is not yet mirrored.
    "connect_ssh",
    // Rust-only shared OpenSSH ownership lease for independent reconnects.
    "shared_ssh_transport",
    // `connect_with` is the explicit transport seam Rust tests use; TypeScript
    // accepts its transport through the options passed to `connect`.
    "connect_with",
    // `Drop` closes the connection in Rust, so there is no `close()` to mirror.
    "is_closed",
    // Rust event channels close without an error payload. TS transports expose
    // failures via events; this accessor preserves the Rust reader cause.
    "disconnect_reason",
    // TS reads `client.socketPath` as a field; Rust exposes it as an accessor.
    "socket_path",
];

fn rust_client_source() -> String {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    ["client.rs", "structured.rs"]
        .into_iter()
        .map(|file| {
            std::fs::read_to_string(root.join(file)).unwrap_or_else(|error| {
                panic!("the Rust SDK source {file} must be readable: {error}")
            })
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// Public method names in `impl JcodeClient`.
fn rust_public_methods() -> Vec<String> {
    let source = rust_client_source();
    let mut methods = std::collections::BTreeSet::new();
    let mut remaining = source.as_str();
    while let Some(start) = remaining.find("impl JcodeClient {") {
        let body = &remaining[start..];
        let end = body.find("\n}").unwrap_or(body.len());
        methods.extend(body[..end].lines().filter_map(|line| {
            let rest = line.trim().strip_prefix("pub fn ")?;
            Some(
                rest.chars()
                    .take_while(|ch| ch.is_alphanumeric() || *ch == '_')
                    .collect::<String>(),
            )
        }));
        remaining = &body[end.min(body.len())..];
    }
    methods.into_iter().collect()
}
