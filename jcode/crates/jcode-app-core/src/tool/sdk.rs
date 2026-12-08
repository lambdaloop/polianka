//! Session-local SDK overlays and owner-scoped callback rendezvous.
use super::*;
use crate::protocol::{ServerEvent, SessionToolConfig, SessionToolDefinition};
use std::sync::Mutex as StdMutex;
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, oneshot};

#[derive(Clone)]
struct Overlay {
    config: SessionToolConfig,
    owner: String,
    sender: Option<mpsc::UnboundedSender<ServerEvent>>,
    /// Set while a token owner is disconnected and its grace period runs.
    detached_at: Option<Instant>,
}
struct Pending {
    owner: String,
    session: String,
    tx: oneshot::Sender<Result<ToolOutput>>,
    /// Kept for re-delivery to a reattaching owner.
    name: String,
    input: Value,
    /// When the call was last delivered; the callback timeout counts from here.
    since: Arc<StdMutex<Instant>>,
}
#[derive(Default)]
struct State {
    overlays: HashMap<String, Overlay>,
    pending: HashMap<String, Pending>,
}
static STATE: LazyLock<StdRwLock<State>> = LazyLock::new(|| StdRwLock::new(State::default()));
static NEXT_CALL: AtomicU64 = AtomicU64::new(1);
/// Distinguishes call ids of this daemon process from a previous one.
static DAEMON_EPOCH: LazyLock<String> = LazyLock::new(|| {
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let mut n = ms;
    let mut out = Vec::new();
    while n > 0 {
        out.push(std::char::from_digit((n % 36) as u32, 36).unwrap_or('0'));
        n /= 36;
    }
    if out.is_empty() {
        out.push('0');
    }
    out.iter().rev().collect()
});

/// Maximum callback timeout for custom tools.
const MAX_TOOL_TIMEOUT: Duration = Duration::from_secs(3600);

const DEFAULT_OWNER_GRACE: Duration = Duration::from_secs(60);
const MAX_OWNER_GRACE: Duration = Duration::from_secs(600);

fn owner_grace(config: &SessionToolConfig) -> Duration {
    config
        .owner_grace_ms
        .map(Duration::from_millis)
        .unwrap_or(DEFAULT_OWNER_GRACE)
        .min(MAX_OWNER_GRACE)
}

fn in_grace(overlay: &Overlay) -> bool {
    overlay
        .detached_at
        .is_some_and(|at| at.elapsed() < owner_grace(&overlay.config))
}

/// Owner tokens are shared secrets; refuse ones short enough to guess.
const MIN_OWNER_TOKEN_LEN: usize = 16;

/// A detached overlay whose grace ran out but whose timer has not fired yet
/// must not be revived: fail it closed now.
fn expire_if_past_grace(state: &mut State, session: &str) {
    let expired = state
        .overlays
        .get(session)
        .is_some_and(|o| o.sender.is_none() && o.detached_at.is_some() && !in_grace(o));
    if expired {
        fail_closed(state, session);
    }
}

/// Today's fail-closed disconnect for one overlay: drop its instructions,
/// prompt-only overlays and callbacks, keep tool restrictions.
fn fail_closed(state: &mut State, session: &str) {
    let Some(overlay) = state.overlays.get_mut(session) else {
        return;
    };
    // Instructions are authorized only while their client is attached.
    // Tool restrictions below remain fail-closed after disconnection.
    overlay.config.system_prompt_append = None;
    // Retain definitions and denies, but never fall back to a built-in override.
    overlay.sender = None;
    overlay.detached_at = None;
    // Prompt-only overlays and temporary bridges have no built-in override
    // to protect after disconnect. Keeping them would permanently block
    // reload if their grant expires before reconnect. `all` intentionally
    // includes the empty custom-tool list of a prompt-only overlay.
    let removable = !overlay.config.gate
        && overlay.config.enabled.is_none()
        && overlay.config.disabled.is_empty()
        && overlay.config.custom.iter().all(|tool| {
            matches!(
                tool.name.as_str(),
                "cloud_environment" | "speak" | "screen_context"
            )
        });
    if removable {
        state.overlays.remove(session);
    }
    state
        .pending
        .retain(|_, pending| pending.session != session);
}

pub(crate) struct ConnectionGuard(pub String);
impl Drop for ConnectionGuard {
    fn drop(&mut self) {
        crate::screen_context::remove_owner(&self.0);
        let mut state = STATE.write().unwrap_or_else(|e| e.into_inner());
        let runtime = tokio::runtime::Handle::try_current().ok();
        let sessions: Vec<String> = state
            .overlays
            .iter()
            .filter(|(_, o)| o.owner == self.0)
            .map(|(id, _)| id.clone())
            .collect();
        for session in sessions {
            let overlay = state.overlays.get_mut(&session).expect("listed above");
            let grace = owner_grace(&overlay.config);
            let tokened = overlay.config.owner_token.is_some();
            match &runtime {
                Some(runtime) if tokened && !grace.is_zero() => {
                    // Hold the overlay, prompt and callbacks for a reattach.
                    let at = Instant::now();
                    overlay.sender = None;
                    overlay.detached_at = Some(at);
                    runtime.spawn(async move {
                        tokio::time::sleep(grace).await;
                        let mut state = STATE.write().unwrap_or_else(|e| e.into_inner());
                        if state
                            .overlays
                            .get(&session)
                            .is_some_and(|o| o.detached_at == Some(at))
                        {
                            fail_closed(&mut state, &session);
                        }
                    });
                }
                _ => fail_closed(&mut state, &session),
            }
        }
        // Callbacks of sessions this connection did not own the overlay of.
        let held: HashSet<String> = state
            .overlays
            .iter()
            .filter(|(_, o)| o.detached_at.is_some())
            .map(|(id, _)| id.clone())
            .collect();
        state
            .pending
            .retain(|_, p| p.owner != self.0 || held.contains(&p.session));
    }
}

/// Make `owner` the owner of the session's held callbacks and re-send them.
/// The callback timeout restarts at re-delivery.
fn rebind_pending(
    state: &mut State,
    session: &str,
    owner: &str,
    sender: &mpsc::UnboundedSender<ServerEvent>,
) {
    let mut ids: Vec<&String> = state
        .pending
        .iter()
        .filter(|(_, p)| p.session == session)
        .map(|(id, _)| id)
        .collect();
    ids.sort_by_key(|id| {
        id.strip_prefix("sdk-")
            .map(|rest| rest.rsplit('-').next().unwrap_or(rest))
            .and_then(|n| n.parse::<u64>().ok())
            .unwrap_or(u64::MAX)
    });
    let ids: Vec<String> = ids.into_iter().cloned().collect();
    for id in ids {
        let pending = state.pending.get_mut(&id).expect("listed above");
        pending.owner = owner.into();
        *pending.since.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
        let _ = sender.send(ServerEvent::ToolCall {
            session_id: session.into(),
            call_id: id.clone(),
            name: pending.name.clone(),
            input: pending.input.clone(),
        });
    }
}

/// Reattach a reconnecting token owner without changing its configuration.
/// Allowed while a turn runs, since nothing about the tools changes.
/// `Ok(false)`: no held overlay with this exact configuration; use `configure`.
pub(crate) fn reattach(
    session: &str,
    owner: &str,
    config: &SessionToolConfig,
    sender: mpsc::UnboundedSender<ServerEvent>,
) -> Result<bool> {
    let Some(token) = config.owner_token.as_deref() else {
        return Ok(false);
    };
    let mut state = STATE.write().unwrap_or_else(|e| e.into_inner());
    expire_if_past_grace(&mut state, session);
    let Some(overlay) = state.overlays.get_mut(session) else {
        return Ok(false);
    };
    match overlay.config.owner_token.as_deref() {
        Some(held) if held == token => {}
        Some(_) if overlay.sender.is_some() || in_grace(overlay) => {
            anyhow::bail!("Session tools are owned by another client")
        }
        _ => return Ok(false),
    }
    let same = serde_json::to_value(&overlay.config).ok() == serde_json::to_value(config).ok();
    if !same {
        return Ok(false);
    }
    overlay.owner = owner.into();
    overlay.sender = Some(sender.clone());
    overlay.detached_at = None;
    rebind_pending(&mut state, session, owner, &sender);
    Ok(true)
}

pub(crate) fn remove_session(session: &str) {
    crate::screen_context::remove_session(session);
    let mut state = STATE.write().unwrap_or_else(|e| e.into_inner());
    state.overlays.remove(session);
    state
        .pending
        .retain(|_, pending| pending.session != session);
}

pub(crate) fn configure(
    session: &str,
    owner: &str,
    config: SessionToolConfig,
    sender: mpsc::UnboundedSender<ServerEvent>,
) -> Result<()> {
    if let Some(prompt) = &config.system_prompt_append {
        anyhow::ensure!(
            !prompt.is_empty()
                && prompt.trim() == prompt
                && prompt.len() <= 64 * 1024
                && !prompt.contains('\0'),
            "System prompt append must be nonempty, trimmed, NUL-free, and at most 64 KiB"
        );
    }
    let valid_name = |name: &str| {
        !name.is_empty()
            && name.len() <= 128
            && name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
    };
    let mut names = HashSet::new();
    for tool in &config.custom {
        anyhow::ensure!(
            valid_name(&tool.name),
            "Invalid custom tool name: {}",
            tool.name
        );
        anyhow::ensure!(
            tool.parameters.is_object()
                && tool
                    .parameters
                    .get("type")
                    .is_none_or(|kind| kind == "object"),
            "Tool parameters must be a JSON object schema"
        );
        anyhow::ensure!(
            names.insert(&tool.name),
            "Duplicate custom tool: {}",
            tool.name
        );
    }
    for name in config
        .enabled
        .iter()
        .flatten()
        .chain(config.disabled.iter())
    {
        anyhow::ensure!(valid_name(name), "Invalid tool name: {name}");
    }
    if let Some(token) = &config.owner_token {
        anyhow::ensure!(
            token.len() >= MIN_OWNER_TOKEN_LEN && token.len() <= 256,
            "owner_token must be {MIN_OWNER_TOKEN_LEN} to 256 characters"
        );
    }
    let mut state = STATE.write().unwrap_or_else(|e| e.into_inner());
    anyhow::ensure!(
        !config.custom.iter().any(|tool| tool.name == GATE_TOOL),
        "{GATE_TOOL} is reserved for the tool gate"
    );
    if config.enabled.is_none()
        && config.disabled.is_empty()
        && config.custom.is_empty()
        && config.system_prompt_append.is_none()
        && !config.gate
    {
        if let Some(previous) = state.overlays.get(session) {
            anyhow::ensure!(
                previous.owner == owner,
                "Session tools are owned by another client"
            );
            state.overlays.remove(session);
            state
                .pending
                .retain(|_, pending| pending.session != session);
        }
        crate::screen_context::remove_session(session);
        return Ok(());
    }
    expire_if_past_grace(&mut state, session);
    let mut takeover = false;
    if let Some(previous) = state.overlays.get(session) {
        takeover = previous.config.owner_token.is_some()
            && previous.config.owner_token == config.owner_token;
        let held = previous.config.owner_token.is_some() && in_grace(previous);
        anyhow::ensure!(
            takeover || previous.owner == owner || (previous.sender.is_none() && !held),
            "Session tools are owned by another client"
        );
    }
    anyhow::ensure!(
        takeover || !state.pending.values().any(|p| p.session == session),
        "Session tool callbacks are busy"
    );
    if config.system_prompt_append.is_none()
        || !config.custom.iter().any(|tool| tool.name == "speak")
    {
        crate::screen_context::remove_session(session);
    }
    state.overlays.insert(
        session.into(),
        Overlay {
            config,
            owner: owner.into(),
            sender: Some(sender.clone()),
            detached_at: None,
        },
    );
    if takeover {
        rebind_pending(&mut state, session, owner, &sender);
    }
    Ok(())
}

/// Screen opt-in is available only to the live Jarvis overlay owner.
pub(crate) fn owns_jarvis(session: &str, owner: &str) -> bool {
    let state = STATE.read().unwrap_or_else(|e| e.into_inner());
    state.overlays.get(session).is_some_and(|overlay| {
        overlay.owner == owner
            && overlay.sender.is_some()
            && overlay.config.system_prompt_append.is_some()
            && overlay
                .config
                .custom
                .iter()
                .any(|tool| tool.name == "speak")
    })
}

pub(crate) fn config(session: &str) -> Option<SessionToolConfig> {
    STATE
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .overlays
        .get(session)
        .map(|o| o.config.clone())
}

/// These owner-scoped callbacks and tool restrictions are intentionally not
/// persisted. An automatic upgrade must not silently discard or broaden them.
pub(crate) fn has_runtime_overlays() -> bool {
    let state = STATE.read().unwrap_or_else(|e| e.into_inner());
    !state.overlays.is_empty() || !state.pending.is_empty()
}

pub(crate) fn custom(session: &str, name: &str) -> bool {
    config(session).is_some_and(|c| c.custom.iter().any(|t| t.name == name))
}

pub(crate) fn apply_definitions(
    session: &str,
    mut tools: Vec<ToolDefinition>,
) -> Vec<ToolDefinition> {
    if let Some(config) = config(session) {
        let disabled: HashSet<_> = config.disabled.into_iter().collect();
        for custom in config.custom {
            tools.retain(|t| t.name != custom.name);
            tools.push(ToolDefinition {
                name: custom.name,
                description: custom.description,
                input_schema: custom.parameters,
                defer_loading: false,
            });
        }
        tools.retain(|t| !tool_name_is_disabled(&disabled, &t.name));
    }
    tools.sort_by(|a, b| a.name.cmp(&b.name));
    tools
}

pub(crate) fn wire_definitions(tools: Vec<ToolDefinition>) -> Vec<SessionToolDefinition> {
    tools
        .into_iter()
        .map(|t| SessionToolDefinition {
            name: t.name,
            description: t.description,
            parameters: t.input_schema,
        })
        .collect()
}

struct PendingGuard(String);
impl Drop for PendingGuard {
    fn drop(&mut self) {
        STATE
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .pending
            .remove(&self.0);
    }
}

pub(crate) async fn execute(session: &str, name: &str, input: Value) -> Result<ToolOutput> {
    execute_with_timeout(session, name, input, Duration::from_secs(120)).await
}

/// Reserved callback name for the client tool gate.
pub(crate) const GATE_TOOL: &str = "jcode_tool_gate";

/// True when this session's owner gates built-in tool calls. The flag
/// survives an owner disconnect, so a gated session fails closed.
pub(crate) fn gated(session: &str) -> bool {
    config(session).is_some_and(|c| c.gate)
}

/// Ask the owning client whether a built-in tool call may run. `None`
/// allows it; `Some(reason)` blocks it. Every failure blocks.
pub(crate) async fn gate(
    session: &str,
    tool: &str,
    input: &Value,
    cwd: Option<&str>,
    call_id: &str,
) -> Option<String> {
    let request = serde_json::json!({"tool": tool, "input": input, "cwd": cwd, "call_id": call_id});
    match execute_raw(session, GATE_TOOL, request, Duration::from_secs(120)).await {
        Err(error) => Some(format!(
            "tool gate unavailable ({error}); the call was not run"
        )),
        Ok(output) => match serde_json::from_str::<Value>(&output.output) {
            Ok(reply) if reply["allow"] == Value::Bool(true) => None,
            Ok(reply) if reply["allow"] == Value::Bool(false) => Some(
                reply["reason"]
                    .as_str()
                    .unwrap_or("blocked by the session's tool gate")
                    .to_string(),
            ),
            _ => Some("tool gate gave a malformed reply; the call was not run".to_string()),
        },
    }
}

async fn execute_with_timeout(
    session: &str,
    name: &str,
    input: Value,
    timeout: Duration,
) -> Result<ToolOutput> {
    execute_raw(session, name, input, timeout).await
}

async fn execute_raw(
    session: &str,
    name: &str,
    input: Value,
    timeout: Duration,
) -> Result<ToolOutput> {
    let n = NEXT_CALL.fetch_add(1, Ordering::Relaxed);
    let (tx, mut rx) = oneshot::channel();
    let since = Arc::new(StdMutex::new(Instant::now()));
    let started = Instant::now();
    let mut timeout = timeout;
    let call_id;
    {
        let mut state = STATE.write().unwrap_or_else(|e| e.into_inner());
        let overlay = state
            .overlays
            .get(session)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("SDK tool configuration disappeared"))?;
        call_id = if overlay.config.call_ids_v2 {
            format!("sdk-{}-{n}", &*DAEMON_EPOCH)
        } else {
            format!("sdk-{n}")
        };
        if let Some(ms) = overlay.config.tool_timeouts_ms.get(name) {
            timeout = Duration::from_millis(*ms).min(MAX_TOOL_TIMEOUT);
        }
        if name == GATE_TOOL {
            anyhow::ensure!(overlay.config.gate, "SDK tool gate is no longer enabled");
        } else {
            anyhow::ensure!(
                overlay.config.custom.iter().any(|tool| tool.name == name)
                    && !tool_name_is_disabled(
                        &overlay.config.disabled.iter().cloned().collect(),
                        name
                    ),
                "SDK tool is no longer enabled: {name}"
            );
        }
        // A held overlay queues the call for the reattaching owner.
        let held = overlay.sender.is_none() && in_grace(&overlay);
        let sender = match overlay.sender {
            Some(sender) => Some(sender),
            None if held => None,
            None => anyhow::bail!("SDK tool owner disconnected"),
        };
        state.pending.insert(
            call_id.clone(),
            Pending {
                owner: overlay.owner,
                session: session.into(),
                tx,
                name: name.into(),
                input: input.clone(),
                since: since.clone(),
            },
        );
        if let Some(sender) = sender
            && sender
                .send(ServerEvent::ToolCall {
                    session_id: session.into(),
                    call_id: call_id.clone(),
                    name: name.into(),
                    input,
                })
                .is_err()
            && overlay.config.owner_token.is_none()
        {
            state.pending.remove(&call_id);
            anyhow::bail!("SDK tool owner disconnected");
        }
    }
    let _guard = PendingGuard(call_id);
    loop {
        let deadline = *since.lock().unwrap_or_else(|e| e.into_inner()) + timeout;
        match tokio::time::timeout_at(tokio::time::Instant::from_std(deadline), &mut rx).await {
            Ok(result) => {
                return result.map_err(|_| anyhow::anyhow!("SDK tool owner disconnected"))?;
            }
            Err(_) => {
                if started.elapsed() >= MAX_TOOL_TIMEOUT {
                    anyhow::bail!("SDK tool callback exceeded the maximum of 3600 seconds");
                }
                let redelivered =
                    *since.lock().unwrap_or_else(|e| e.into_inner()) + timeout > Instant::now();
                let held = STATE
                    .read()
                    .unwrap_or_else(|e| e.into_inner())
                    .overlays
                    .get(session)
                    .is_some_and(|o| o.sender.is_none() && in_grace(o));
                if held {
                    // Wait out the grace period; reattach or expiry ends it.
                    *since.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
                    continue;
                }
                if redelivered {
                    continue;
                }
                anyhow::bail!(
                    "SDK tool callback timed out after {} seconds",
                    timeout.as_secs()
                );
            }
        }
    }
}

/// Host heartbeat: restart the idle timer of a running callback.
pub(crate) fn progress(owner: &str, session: &str, call_id: &str) -> Result<()> {
    let state = STATE.read().unwrap_or_else(|e| e.into_inner());
    let pending = state
        .pending
        .get(call_id)
        .ok_or_else(|| unknown_call_error(call_id))?;
    anyhow::ensure!(
        pending.owner == owner && pending.session == session,
        "SDK tool call belongs to another owner or session"
    );
    *pending.since.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
    Ok(())
}

/// A call id minted by another daemon process is `stale_call`.
fn unknown_call_error(call_id: &str) -> anyhow::Error {
    let foreign = call_id
        .strip_prefix("sdk-")
        .and_then(|rest| rest.split_once('-'))
        .is_some_and(|(epoch, _)| epoch != DAEMON_EPOCH.as_str());
    if foreign {
        anyhow::anyhow!("stale_call: SDK tool call belongs to a previous daemon")
    } else {
        anyhow::anyhow!("Unknown or expired SDK tool call")
    }
}

pub(crate) fn complete(
    owner: &str,
    session: &str,
    call_id: &str,
    output: String,
    error: Option<String>,
) -> Result<()> {
    let mut state = STATE.write().unwrap_or_else(|e| e.into_inner());
    let pending = state
        .pending
        .get(call_id)
        .ok_or_else(|| unknown_call_error(call_id))?;
    anyhow::ensure!(
        pending.owner == owner && pending.session == session,
        "SDK tool call belongs to another owner or session"
    );
    let pending = state
        .pending
        .remove(call_id)
        .expect("pending checked under lock");
    let result = match error {
        Some(error) => Err(anyhow::anyhow!("{error}")),
        None => Ok(ToolOutput::new(output)),
    };
    pending
        .tx
        .send(result)
        .map_err(|_| anyhow::anyhow!("SDK tool call was cancelled"))
}

/// Execution adapter only, never installed in the shared registry. This keeps
/// hooks and output limits identical to built-in tools.
pub(super) struct CallbackTool(pub String);
#[async_trait::async_trait]
impl Tool for CallbackTool {
    fn name(&self) -> &str {
        &self.0
    }
    fn description(&self) -> &str {
        "SDK callback"
    }
    fn parameters_schema(&self) -> Value {
        serde_json::json!({"type":"object"})
    }
    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        execute(&ctx.session_id, &self.0, input).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn custom_definition(name: &str) -> SessionToolDefinition {
        SessionToolDefinition {
            name: name.into(),
            description: "test callback".into(),
            parameters: serde_json::json!({"type":"object"}),
        }
    }

    #[tokio::test]
    async fn disconnect_removes_temporary_speech_but_preserves_other_overlays() {
        let owner = "speech-disconnect-owner";
        let (tx, _rx) = mpsc::unbounded_channel();
        let cases = [
            (
                "sdk-speech-only-disconnect",
                vec!["speak"],
                None,
                vec![],
                false,
            ),
            (
                "sdk-speech-cloud-disconnect",
                vec!["speak", "cloud_environment"],
                None,
                vec![],
                false,
            ),
            (
                "sdk-speech-enabled-disconnect",
                vec!["speak"],
                Some(vec!["speak".into()]),
                vec![],
                true,
            ),
            (
                "sdk-speech-disabled-disconnect",
                vec!["speak"],
                None,
                vec!["bash".into()],
                true,
            ),
            (
                "sdk-speech-unrelated-disconnect",
                vec!["speak", "unrelated"],
                None,
                vec![],
                true,
            ),
            (
                "sdk-unrelated-disconnect",
                vec!["unrelated"],
                None,
                vec![],
                true,
            ),
        ];
        for (session, names, enabled, disabled, _) in &cases {
            configure(
                session,
                owner,
                SessionToolConfig {
                    owner_token: None,
                    owner_grace_ms: None,
                    custom: names.iter().map(|name| custom_definition(name)).collect(),
                    enabled: enabled.clone(),
                    disabled: disabled.clone(),
                    system_prompt_append: None,
                    gate: false,
                    ..Default::default()
                },
                tx.clone(),
            )
            .unwrap();
        }
        let other_session = "sdk-speech-other-owner-disconnect";
        configure(
            other_session,
            "speech-unaffected-owner",
            SessionToolConfig {
                custom: vec![custom_definition("speak")],
                ..Default::default()
            },
            tx,
        )
        .unwrap();

        drop(ConnectionGuard(owner.into()));
        for (session, names, enabled, disabled, retained) in cases {
            assert_eq!(config(session).is_some(), retained, "{session}");
            if retained {
                let config = config(session).unwrap();
                assert_eq!(config.enabled, enabled);
                assert_eq!(config.disabled, disabled);
                assert_eq!(
                    config
                        .custom
                        .iter()
                        .map(|tool| tool.name.as_str())
                        .collect::<Vec<_>>(),
                    names
                );
                let error = execute(session, names[0], serde_json::json!({}))
                    .await
                    .unwrap_err();
                assert!(error.to_string().contains("owner disconnected"), "{error}");
            }
            remove_session(session);
        }
        assert!(config(other_session).is_some());
        remove_session(other_session);
    }

    #[tokio::test]
    async fn speak_callback_roundtrip_requires_matching_owner_and_session() {
        let session = "sdk-speak-roundtrip-test";
        let owner = "speak-roundtrip-owner";
        let (tx, mut rx) = mpsc::unbounded_channel();
        configure(
            session,
            owner,
            SessionToolConfig {
                custom: vec![custom_definition("speak")],
                ..Default::default()
            },
            tx,
        )
        .unwrap();
        let input = serde_json::json!({"text": "Hello from speech"});
        let task = tokio::spawn(execute(session, "speak", input.clone()));
        let event = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        let ServerEvent::ToolCall {
            session_id,
            call_id,
            name,
            input: received,
        } = event
        else {
            panic!("Expected speech callback");
        };
        assert_eq!(session_id, session);
        assert_eq!(name, "speak");
        assert_eq!(received, input);
        assert!(complete("other-owner", session, &call_id, "forged".into(), None).is_err());
        assert!(complete(owner, "other-session", &call_id, "forged".into(), None).is_err());
        complete(owner, session, &call_id, "spoken".into(), None).unwrap();
        let output = tokio::time::timeout(Duration::from_secs(5), task)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(output.output, "spoken");
        assert!(complete(owner, session, &call_id, "duplicate".into(), None).is_err());
        remove_session(session);
    }

    #[test]
    fn disconnect_removes_only_temporary_cloud_overlay() {
        let (tx, _) = mpsc::unbounded_channel();
        configure(
            "sdk-cloud-disconnect-test",
            "cloud-disconnect-owner",
            SessionToolConfig {
                custom: vec![SessionToolDefinition {
                    name: "cloud_environment".into(),
                    description: "temporary".into(),
                    parameters: serde_json::json!({"type":"object"}),
                }],
                ..Default::default()
            },
            tx.clone(),
        )
        .unwrap();
        configure(
            "sdk-other-disconnect-test",
            "cloud-disconnect-owner",
            SessionToolConfig {
                disabled: vec!["bash".into()],
                ..Default::default()
            },
            tx,
        )
        .unwrap();
        drop(ConnectionGuard("cloud-disconnect-owner".into()));
        assert!(config("sdk-cloud-disconnect-test").is_none());
        assert!(config("sdk-other-disconnect-test").is_some());
        remove_session("sdk-other-disconnect-test");
    }
    #[tokio::test]
    async fn owner_clear_cancels_pending_callbacks() {
        let session = "sdk-clear-busy-test";
        let (tx, mut rx) = mpsc::unbounded_channel();
        configure(
            session,
            "clear-owner",
            SessionToolConfig {
                custom: vec![SessionToolDefinition {
                    name: "callback".into(),
                    description: "test".into(),
                    parameters: serde_json::json!({"type":"object"}),
                }],
                ..Default::default()
            },
            tx.clone(),
        )
        .unwrap();
        let task = tokio::spawn(execute(session, "callback", Value::Null));
        let ServerEvent::ToolCall { call_id, .. } = rx.recv().await.unwrap() else {
            unreachable!()
        };
        configure(session, "clear-owner", SessionToolConfig::default(), tx).unwrap();
        assert!(task.await.unwrap().is_err());
        assert!(config(session).is_none());
        assert!(complete("clear-owner", session, &call_id, "late".into(), None).is_err());
    }
    #[test]
    fn empty_config_only_clears_same_owner() {
        let session = "sdk-clear-owner-test";
        let (tx, _) = mpsc::unbounded_channel();
        configure(
            session,
            "owner",
            SessionToolConfig {
                disabled: vec!["bash".into()],
                ..Default::default()
            },
            tx.clone(),
        )
        .unwrap();
        assert!(configure(session, "other", SessionToolConfig::default(), tx.clone()).is_err());
        drop(ConnectionGuard("owner".into()));
        assert!(configure(session, "other", SessionToolConfig::default(), tx.clone()).is_err());
        assert!(config(session).is_some());
        configure(session, "owner", SessionToolConfig::default(), tx).unwrap();
        assert!(config(session).is_none());
    }
    fn timeout_config(ms: u64, v2: bool) -> SessionToolConfig {
        SessionToolConfig {
            custom: vec![SessionToolDefinition {
                name: "callback".into(),
                description: "test callback".into(),
                parameters: serde_json::json!({"type":"object"}),
            }],
            tool_timeouts_ms: HashMap::from([("callback".to_string(), ms)]),
            call_ids_v2: v2,
            ..Default::default()
        }
    }
    #[tokio::test]
    async fn sdk_progress_extends_per_tool_timeout_and_silence_times_out() {
        let session = "sdk-progress-test";
        let (tx, mut rx) = mpsc::unbounded_channel();
        configure(session, "progress-owner", timeout_config(400, true), tx).unwrap();
        let task = tokio::spawn(async move {
            execute_with_timeout(session, "callback", Value::Null, Duration::from_secs(120)).await
        });
        let ServerEvent::ToolCall { call_id, .. } = rx.recv().await.unwrap() else {
            unreachable!()
        };
        assert!(call_id.starts_with("sdk-") && call_id.matches('-').count() == 2);
        for _ in 0..6 {
            tokio::time::sleep(Duration::from_millis(150)).await;
            progress("progress-owner", session, &call_id).unwrap();
        }
        // 900ms elapsed, well beyond the 400ms timeout, and still pending.
        assert!(!task.is_finished());
        complete("progress-owner", session, &call_id, "ok".into(), None).unwrap();
        assert_eq!(task.await.unwrap().unwrap().output, "ok");
        // Without progress the same tool times out.
        let error =
            execute_with_timeout(session, "callback", Value::Null, Duration::from_secs(120))
                .await
                .unwrap_err();
        assert!(error.to_string().contains("timed out"), "{error}");
        remove_session(session);
    }
    #[tokio::test]
    async fn sdk_foreign_epoch_result_is_stale_call() {
        let session = "sdk-stale-test";
        let (tx, _rx) = mpsc::unbounded_channel();
        configure(session, "stale-owner", timeout_config(400, true), tx).unwrap();
        let error = complete(
            "stale-owner",
            session,
            "sdk-zzzzzzzz-1",
            String::new(),
            None,
        )
        .unwrap_err();
        assert!(error.to_string().starts_with("stale_call"), "{error}");
        let error = complete("stale-owner", session, "sdk-99", String::new(), None).unwrap_err();
        assert!(error.to_string().contains("Unknown or expired"), "{error}");
        remove_session(session);
    }
    #[tokio::test]
    async fn sdk_callback_timeout_removes_pending() {
        let session = "sdk-timeout-test";
        let (tx, mut rx) = mpsc::unbounded_channel();
        configure(
            session,
            "timeout-owner",
            SessionToolConfig {
                custom: vec![SessionToolDefinition {
                    name: "callback".into(),
                    description: "test callback".into(),
                    parameters: serde_json::json!({"type":"object"}),
                }],
                ..Default::default()
            },
            tx.clone(),
        )
        .unwrap();
        let error =
            execute_with_timeout(session, "callback", Value::Null, Duration::from_millis(1))
                .await
                .unwrap_err();
        assert!(error.to_string().contains("timed out"));
        let ServerEvent::ToolCall { call_id, .. } = rx.recv().await.unwrap() else {
            unreachable!()
        };
        assert!(complete("timeout-owner", session, &call_id, "late".into(), None).is_err());
        configure(session, "timeout-owner", SessionToolConfig::default(), tx).unwrap();
        remove_session(session);
    }
}
