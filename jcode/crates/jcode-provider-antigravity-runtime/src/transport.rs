//! Antigravity through the official `agy acp` stdio server (Agent Client
//! Protocol). Each turn runs one `agy acp` process: initialize, session/new,
//! optional model selection, then session/prompt. Tool calls that agy runs
//! itself are shown as status lines only, so jcode never runs them twice.

use anyhow::{Context, Result, bail};
use jcode_message_types::{ContentBlock, Message, Role, StreamEvent};
use jcode_provider_antigravity::{CatalogModel, CatalogSnapshot};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::mpsc;

const STARTUP_TIMEOUT: Duration = Duration::from_secs(30);
const PROMPT_TIMEOUT: Duration = Duration::from_secs(30 * 60);
const SPAWN_RETRIES: u32 = 5;
const ETXTBSY: i32 = 26;

pub(crate) type EventTx = mpsc::Sender<Result<StreamEvent>>;

/// The agy binary to drive: `JCODE_AGY_BIN` wins, else `agy` on PATH. Test
/// builds never search PATH, so native tests cannot reach a real agy.
pub(crate) fn agy_binary() -> Option<PathBuf> {
    let override_value = std::env::var("JCODE_AGY_BIN").ok();
    let path_value = if cfg!(test) {
        None
    } else {
        std::env::var("PATH").ok()
    };
    agy_binary_from(override_value.as_deref(), path_value.as_deref())
}

pub(crate) fn agy_binary_from(
    override_value: Option<&str>,
    path_value: Option<&str>,
) -> Option<PathBuf> {
    if let Some(value) = override_value
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        return Some(PathBuf::from(value));
    }
    path_value?
        .split(':')
        .filter(|dir| !dir.is_empty())
        .map(|dir| Path::new(dir).join("agy"))
        .find(|candidate| candidate.is_file())
}

/// Discover the models agy offers for this account: a fresh session/new,
/// then the process ends.
pub(crate) async fn fetch_catalog(binary: &Path) -> Result<CatalogSnapshot> {
    let session = AcpSession::start(binary).await?;
    Ok(session.catalog)
}

/// Run one prompt through agy and stream its reply into `events`.
pub(crate) async fn run_turn(
    binary: &Path,
    model: Option<&str>,
    system: &str,
    messages: &[Message],
    events: EventTx,
) -> Result<()> {
    let mut session = AcpSession::start(binary).await?;
    if let Some(model) = model {
        session.select_model(model).await?;
    }
    let text = transcript_prompt(system, messages);
    session.prompt(&text, &events).await
}

/// The conversation as one text prompt. agy's session is new for every turn,
/// so the earlier turns travel inside the prompt.
pub(crate) fn transcript_prompt(system: &str, messages: &[Message]) -> String {
    let mut out = String::new();
    if !system.trim().is_empty() {
        out.push_str(system.trim());
        out.push_str("\n\n");
    }
    for message in messages {
        let label = match message.role {
            Role::User => "User",
            Role::Assistant => "Assistant",
        };
        for block in message.content.iter() {
            let line = match block {
                ContentBlock::Text { text, .. } => text.trim().to_string(),
                ContentBlock::ToolUse { name, input, .. } => {
                    format!("[tool call {name} {input}]")
                }
                ContentBlock::ToolResult { content, .. } => format!("[tool result: {content}]"),
                ContentBlock::Image { .. } => "[image omitted]".to_string(),
                _ => continue,
            };
            if !line.is_empty() {
                out.push_str(&format!("{label}: {line}\n\n"));
            }
        }
    }
    out.trim_end().to_string()
}

struct Rpc {
    stdin: ChildStdin,
    stdout: Lines<BufReader<ChildStdout>>,
    next_id: u64,
    session_id: Option<String>,
    tool_titles: HashMap<String, String>,
}

impl Rpc {
    async fn send(&mut self, value: &Value) -> Result<()> {
        let mut line = value.to_string();
        line.push('\n');
        self.stdin
            .write_all(line.as_bytes())
            .await
            .context("write to agy acp")?;
        self.stdin.flush().await.context("flush agy acp stdin")
    }

    /// Send a request and wait for its response. Notifications seen while
    /// waiting stream into `events`; server requests get an answer.
    async fn request(
        &mut self,
        method: &str,
        params: Value,
        events: Option<&EventTx>,
    ) -> Result<Value> {
        self.next_id += 1;
        let id = self.next_id;
        self.send(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
            .await?;
        loop {
            let line = self
                .stdout
                .next_line()
                .await
                .context("read from agy acp")?
                .with_context(|| format!("agy acp closed its output while waiting for {method}"))?;
            let Ok(message) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let message_method = message
                .get("method")
                .and_then(Value::as_str)
                .map(str::to_string);
            match (message_method, message.get("id").cloned()) {
                (Some(name), Some(request_id)) => {
                    self.answer_server_request(&name, request_id, events)
                        .await?;
                }
                (Some(name), None) => self.notification(&name, &message, events).await,
                (None, Some(response_id)) if response_id.as_u64() == Some(id) => {
                    if let Some(error) = message.get("error") {
                        let text = error
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("unknown error");
                        let code = error.get("code").and_then(Value::as_i64).unwrap_or(0);
                        bail!("Antigravity ACP {method} failed ({code}): {text}");
                    }
                    return Ok(message.get("result").cloned().unwrap_or(Value::Null));
                }
                _ => {}
            }
        }
    }

    async fn answer_server_request(
        &mut self,
        method: &str,
        request_id: Value,
        events: Option<&EventTx>,
    ) -> Result<()> {
        let reply = if method == "session/request_permission" {
            if let Some(events) = events {
                let _ = events
                    .send(Ok(StreamEvent::StatusDetail {
                        detail: "Antigravity permission request declined. Configure approvals in the official agy CLI settings".to_string(),
                    }))
                    .await;
            }
            json!({"jsonrpc": "2.0", "id": request_id, "result": {"outcome": {"outcome": "cancelled"}}})
        } else {
            json!({"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "Client method not supported"}})
        };
        self.send(&reply).await
    }

    async fn notification(&mut self, method: &str, message: &Value, events: Option<&EventTx>) {
        let Some(events) = events else {
            return;
        };
        if method != "session/update" {
            return;
        }
        let params = message.get("params").unwrap_or(&Value::Null);
        if params.get("sessionId").and_then(Value::as_str) != self.session_id.as_deref() {
            return;
        }
        let update = params.get("update").unwrap_or(&Value::Null);
        let kind = update
            .get("sessionUpdate")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let event = match kind {
            "agent_message_chunk" => {
                let content = update.get("content");
                let is_text =
                    content.and_then(|c| c.get("type")).and_then(Value::as_str) == Some("text");
                if is_text {
                    content
                        .and_then(|c| c.get("text"))
                        .and_then(Value::as_str)
                        .filter(|text| !text.is_empty())
                        .map(|text| StreamEvent::TextDelta(text.to_string()))
                } else {
                    None
                }
            }
            "tool_call" | "tool_call_update" => {
                let id = update
                    .get("toolCallId")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string();
                if let Some(title) = update.get("title").and_then(Value::as_str) {
                    self.tool_titles.insert(id.clone(), title.to_string());
                }
                let title = self
                    .tool_titles
                    .get(&id)
                    .cloned()
                    .or_else(|| (!id.is_empty()).then(|| id.clone()))
                    .unwrap_or_else(|| "native tool".to_string());
                let status = update
                    .get("status")
                    .and_then(Value::as_str)
                    .unwrap_or("updated");
                Some(StreamEvent::StatusDetail {
                    detail: format!("Antigravity: {title} ({status})"),
                })
            }
            "usage_update" => {
                let used = update.get("used").and_then(Value::as_u64);
                let size = update.get("size").and_then(Value::as_u64);
                match (used, size) {
                    (Some(used), Some(size)) => Some(StreamEvent::StatusDetail {
                        detail: format!("Antigravity context: {used}/{size} tokens"),
                    }),
                    _ => None,
                }
            }
            _ => None,
        };
        if let Some(event) = event {
            let _ = events.send(Ok(event)).await;
        }
    }
}

struct AcpSession {
    _child: Child,
    rpc: Rpc,
    session_id: String,
    catalog: CatalogSnapshot,
    model_option: String,
    selected: Option<String>,
}

impl AcpSession {
    async fn start(binary: &Path) -> Result<Self> {
        let log = std::env::temp_dir().join(format!("jcode-agy-acp-{}.log", uuid::Uuid::new_v4()));
        let mut child = spawn_agy(binary, &log).await?;
        let stdin = child.stdin.take().context("agy acp stdin unavailable")?;
        let stdout = child.stdout.take().context("agy acp stdout unavailable")?;
        let mut rpc = Rpc {
            stdin,
            stdout: BufReader::new(stdout).lines(),
            next_id: 0,
            session_id: None,
            tool_titles: HashMap::new(),
        };
        let cwd = std::env::current_dir().unwrap_or_else(|_| std::env::temp_dir());
        let startup = async {
            rpc.request(
                "initialize",
                json!({
                    "protocolVersion": 1,
                    "clientCapabilities": {},
                    "clientInfo": {"name": "jcode", "version": "jcode"}
                }),
                None,
            )
            .await?;
            rpc.request("session/new", json!({"cwd": cwd, "mcpServers": []}), None)
                .await
        };
        let result = match tokio::time::timeout(STARTUP_TIMEOUT, startup).await {
            Ok(result) => result?,
            Err(_) => bail!("Antigravity ACP startup timed out"),
        };
        let session_id = result
            .get("sessionId")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
            .context("ACP session/new omitted sessionId")?
            .to_string();
        rpc.session_id = Some(session_id.clone());
        let (catalog, model_option) = parse_catalog(&result)?;
        Ok(Self {
            _child: child,
            rpc,
            session_id,
            catalog,
            model_option,
            selected: None,
        })
    }

    async fn select_model(&mut self, requested: &str) -> Result<()> {
        if self.selected.as_deref() == Some(requested) {
            return Ok(());
        }
        let params = json!({
            "sessionId": self.session_id,
            "configId": self.model_option,
            "value": requested,
        });
        self.rpc
            .request("session/set_config_option", params, None)
            .await?;
        self.selected = Some(requested.to_string());
        Ok(())
    }

    async fn prompt(&mut self, text: &str, events: &EventTx) -> Result<()> {
        let params = json!({
            "sessionId": self.session_id,
            "prompt": [{"type": "text", "text": text}],
        });
        let result = match tokio::time::timeout(
            PROMPT_TIMEOUT,
            self.rpc.request("session/prompt", params, Some(events)),
        )
        .await
        {
            Ok(result) => result?,
            Err(_) => bail!("Antigravity ACP prompt timed out"),
        };
        let stop_reason = result
            .get("stopReason")
            .and_then(Value::as_str)
            .filter(|reason| !reason.is_empty())
            .context("ACP prompt omitted stopReason")?
            .to_string();
        if let Some(usage) = result.get("usage") {
            let input_tokens = usage.get("inputTokens").and_then(Value::as_u64);
            let output_tokens = usage.get("outputTokens").and_then(Value::as_u64);
            if input_tokens.is_some() || output_tokens.is_some() {
                let _ = events
                    .send(Ok(StreamEvent::TokenUsage {
                        input_tokens,
                        output_tokens,
                        cache_read_input_tokens: usage
                            .get("cachedReadTokens")
                            .and_then(Value::as_u64),
                        cache_creation_input_tokens: usage
                            .get("cachedWriteTokens")
                            .and_then(Value::as_u64),
                    }))
                    .await;
            }
        }
        let _ = events
            .send(Ok(StreamEvent::MessageEnd {
                stop_reason: Some(stop_reason),
            }))
            .await;
        Ok(())
    }
}

async fn spawn_agy(binary: &Path, log: &Path) -> Result<Child> {
    let mut attempt = 0;
    loop {
        let spawned = Command::new(binary)
            .arg("acp")
            .arg("--stdio")
            .arg("--log-file")
            .arg(log)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn();
        match spawned {
            Ok(child) => return Ok(child),
            // A concurrent fork can hold the freshly written binary open, so
            // exec fails with ETXTBSY for a moment. Retry briefly.
            Err(err) if err.raw_os_error() == Some(ETXTBSY) && attempt < SPAWN_RETRIES => {
                attempt += 1;
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(err) => {
                return Err(err).with_context(|| format!("start {} acp", binary.display()));
            }
        }
    }
}

/// Model ids from a session/new result: `models.availableModels` first, then
/// the model select in `configOptions`. Returns the catalog and the id of the
/// model select, which set_config_option needs.
fn parse_catalog(result: &Value) -> Result<(CatalogSnapshot, String)> {
    let mut models: Vec<CatalogModel> = Vec::new();
    let mut push = |id: &str, name: Option<&str>| {
        if !id.is_empty() && !models.iter().any(|model| model.id == id) {
            models.push(catalog_model(id, name));
        }
    };
    let models_result = result.get("models");
    if let Some(available) = models_result
        .and_then(|models| models.get("availableModels"))
        .and_then(Value::as_array)
    {
        for entry in available {
            if let Some(id) = entry.get("modelId").and_then(Value::as_str) {
                push(id, entry.get("name").and_then(Value::as_str));
            }
        }
    }
    let default_model_id = models_result
        .and_then(|models| models.get("currentModelId"))
        .and_then(Value::as_str)
        .map(str::to_string);

    let mut model_option = None;
    let mut config_default = None;
    if let Some(options) = result.get("configOptions").and_then(Value::as_array) {
        for option in options {
            let is_model = option.get("category").and_then(Value::as_str) == Some("model")
                || option.get("id").and_then(Value::as_str) == Some("model");
            if !is_model {
                continue;
            }
            model_option = option.get("id").and_then(Value::as_str).map(str::to_string);
            config_default = option
                .get("currentValue")
                .and_then(Value::as_str)
                .map(str::to_string);
            collect_choices(option.get("options"), &mut push);
        }
    }
    let model_option = model_option.unwrap_or_else(|| "model".to_string());
    if models.is_empty() {
        bail!("Antigravity ACP session/new listed no models");
    }
    Ok((
        CatalogSnapshot {
            models,
            default_model_id: default_model_id.or(config_default),
        },
        model_option,
    ))
}

fn collect_choices(choices: Option<&Value>, push: &mut impl FnMut(&str, Option<&str>)) {
    let Some(choices) = choices.and_then(Value::as_array) else {
        return;
    };
    for choice in choices {
        if let Some(value) = choice.get("value").and_then(Value::as_str) {
            push(value, choice.get("name").and_then(Value::as_str));
        }
        collect_choices(choice.get("options"), push);
    }
}

pub(crate) fn catalog_model(id: &str, display_name: Option<&str>) -> CatalogModel {
    CatalogModel {
        id: id.to_string(),
        display_name: display_name.map(str::to_string),
        reset_time: None,
        tag_title: None,
        model_provider: None,
        max_tokens: None,
        max_output_tokens: None,
        recommended: false,
        available: true,
        remaining_fraction_milli: None,
    }
}
