//! One-shot calls to OpenAI's hosted `web_search` and Anthropic's server-side
//! `web_search`, used by the local `websearch` tool's `openai` and `anthropic`
//! engines. They reuse jcode's own logins (ChatGPT/Codex OAuth or an OpenAI API
//! key, Claude OAuth or an Anthropic API key), so no extra search key is needed.

use super::*;
use serde_json::{Value, json};

/// Default Anthropic web search server tool version.
const BASIC_ANTHROPIC_TOOL: &str = "web_search_20250305";
const SEARCH_MAX_TOKENS: u32 = 2048;
const SEARCH_INSTRUCTIONS: &str = "You are the web search backend of a coding agent. \
Search the web for the user's query, then answer with the key facts (names, versions, \
dates, numbers) in a compact form. Cite sources. Do not ask questions or add pleasantries.";

/// A source returned by a hosted search.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostedSource {
    pub title: String,
    pub url: String,
    pub snippet: String,
}

/// Answer and sources of one hosted search request.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HostedSearchAnswer {
    /// The model's written answer (may be empty).
    pub text: String,
    /// Deduplicated sources, cited ones first.
    pub sources: Vec<HostedSource>,
    /// Queries the provider ran (for diagnostics).
    pub queries: Vec<String>,
}

/// Inputs for a hosted search request.
#[derive(Debug, Clone, Default)]
pub struct HostedSearchRequest<'a> {
    pub query: &'a str,
    /// Model override. Default: the small sidecar model of each provider.
    pub model: Option<&'a str>,
    pub allowed_domains: Vec<String>,
    pub blocked_domains: Vec<String>,
    /// Anthropic `max_uses`.
    pub max_uses: Option<u32>,
    /// Anthropic server tool version (default `web_search_20250305`).
    pub anthropic_tool_version: Option<&'a str>,
}

/// Whether a provider-hosted search credential exists *and* can authenticate.
///
/// [`auth::codex::load_credentials`] and [`auth::claude::load_credentials`] fall
/// back to an expired OAuth credential so a refresh can still be attempted, so
/// "a login is stored" is not the same as "a search can run". An expired access
/// token stays usable only while its refresh token can still be exchanged;
/// reporting a dead login as available makes the websearch tool route to an
/// engine whose only possible answer is 401.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostedSearchAvailability {
    /// A login or API key that can authenticate a search right now.
    Ready,
    /// A credential is stored, but the provider will not accept it until the
    /// user signs in again.
    Expired,
    /// No credential for this provider at all.
    Missing,
}

impl HostedSearchAvailability {
    pub fn is_ready(self) -> bool {
        matches!(self, Self::Ready)
    }
}

/// Credentials that can run a hosted OpenAI search, without making a request.
pub fn openai_login_available() -> bool {
    openai_search_availability().is_ready()
}

/// True when the OpenAI login is a ChatGPT/Codex subscription (OAuth).
pub fn openai_chatgpt_login_available() -> bool {
    auth::codex::load_credentials()
        .map(|creds| !creds.refresh_token.is_empty() || creds.id_token.is_some())
        .unwrap_or(false)
}

/// True when a Claude OAuth login or an Anthropic API key can run a search now.
pub fn anthropic_login_available() -> bool {
    anthropic_search_availability().is_ready()
}

/// Whether the stored OpenAI login can authenticate a hosted search right now.
pub fn openai_search_availability() -> HostedSearchAvailability {
    let Ok(creds) = auth::codex::load_credentials() else {
        return HostedSearchAvailability::Missing;
    };
    let access_token = !creds.access_token.trim().is_empty();
    let is_chatgpt_mode = !creds.refresh_token.is_empty() || creds.id_token.is_some();
    if !is_chatgpt_mode {
        // API-key credential: it never expires and is never refreshed.
        return if access_token {
            HostedSearchAvailability::Ready
        } else {
            HostedSearchAvailability::Missing
        };
    }
    let now_ms = chrono::Utc::now().timestamp_millis();
    let expired = !access_token || creds.expires_at.is_some_and(|at| at <= now_ms);
    classify_hosted_credential(
        access_token,
        expired,
        !creds.refresh_token.trim().is_empty(),
        refresh_history("openai", &creds.refresh_token),
    )
}

/// Whether a Claude OAuth login or Anthropic API key can run a hosted search now.
pub fn anthropic_search_availability() -> HostedSearchAvailability {
    if crate::provider::anthropic::load_anthropic_api_key().is_ok() {
        return HostedSearchAvailability::Ready;
    }
    let Ok(creds) = auth::claude::load_credentials() else {
        return HostedSearchAvailability::Missing;
    };
    let access_token = !creds.access_token.trim().is_empty();
    let now_ms = chrono::Utc::now().timestamp_millis();
    let expired = !access_token || creds.expires_at <= now_ms;
    classify_hosted_credential(
        access_token,
        expired,
        !creds.refresh_token.trim().is_empty(),
        refresh_history("claude", &creds.refresh_token),
    )
}

/// Decide hosted-search usability from the credential facts alone.
///
/// An unexpired access token authenticates on its own. An expired one is
/// refreshed inline before the request, so it is usable while the provider
/// still accepts its refresh token (or, for a static token with no refresh
/// token, while the provider's refresh history shows no refusal).
fn classify_hosted_credential(
    access_token: bool,
    expired: bool,
    refresh_token: bool,
    history: auth::refresh_state::CredState,
) -> HostedSearchAvailability {
    if access_token && !expired {
        return HostedSearchAvailability::Ready;
    }
    if !access_token && !refresh_token {
        return HostedSearchAvailability::Expired;
    }
    match history {
        auth::refresh_state::CredState::Stale | auth::refresh_state::CredState::Rejected => {
            HostedSearchAvailability::Expired
        }
        _ => HostedSearchAvailability::Ready,
    }
}

/// Recorded refresh history for this credential's refresh token.
fn refresh_history(provider_id: &str, refresh_token: &str) -> auth::refresh_state::CredState {
    let token = (!refresh_token.trim().is_empty()).then_some(refresh_token);
    auth::refresh_state::cred_state(provider_id, token)
}

fn clean_domains(domains: &[String]) -> Vec<String> {
    domains
        .iter()
        .map(|domain| domain.trim())
        .filter(|domain| !domain.is_empty())
        .map(str::to_string)
        .collect()
}

// ---------------------------------------------------------------- OpenAI --

/// Reasoning comes from the model's family default in `[provider.effort_defaults]`.
/// `none` is rejected by some models when a hosted tool is attached, so the
/// default keeps some reasoning.
pub(super) fn openai_search_body(
    request: &HostedSearchRequest<'_>,
    model: &str,
    stream: bool,
) -> Value {
    let mut body = build_openai_request(model, SEARCH_INSTRUCTIONS, request.query, stream, None);
    let effort = crate::config::config()
        .provider
        .effort_defaults
        .for_model(model);
    body["reasoning"] = json!({ "effort": effort });
    let mut tool = json!({ "type": "web_search" });
    let allowed = clean_domains(&request.allowed_domains);
    if !allowed.is_empty() {
        tool["filters"] = json!({ "allowed_domains": allowed });
    }
    body["tools"] = json!([tool]);
    body["tool_choice"] = json!("auto");
    body["include"] = json!(["web_search_call.action.sources"]);
    body
}

/// Run one search through OpenAI's hosted `web_search` tool.
pub async fn openai_hosted_search(
    client: &reqwest::Client,
    request: &HostedSearchRequest<'_>,
) -> Result<HostedSearchAnswer> {
    let mut creds = auth::codex::load_credentials()
        .context("No OpenAI login for search. Run `jcode login --provider openai`.")?;
    let is_chatgpt_mode = !creds.refresh_token.is_empty() || creds.id_token.is_some();
    let now_ms = chrono::Utc::now().timestamp_millis();
    if is_chatgpt_mode
        && creds.expires_at.is_some_and(|at| at <= now_ms)
        && !creds.refresh_token.is_empty()
    {
        match auth::oauth::refresh_openai_tokens(&creds.refresh_token).await {
            Ok(tokens) => creds.access_token = tokens.access_token,
            Err(err) => {
                crate::logging::warn(&format!("websearch openai: token refresh failed: {err}"))
            }
        }
    }
    let base = if is_chatgpt_mode {
        CHATGPT_API_BASE.to_string()
    } else {
        crate::provider::openai::resolve_api_base()
    };
    let url = format!("{}/{}", base.trim_end_matches('/'), OPENAI_RESPONSES_PATH);

    let primary = match request.model {
        Some(model) => model.to_string(),
        None => resolve_openai_request_model(SIDECAR_OPENAI_MODEL, is_chatgpt_mode)
            .0
            .to_string(),
    };
    match openai_search_once(client, &url, &creds, is_chatgpt_mode, request, &primary).await {
        Err(OpenAiSidecarError::Api { status, body })
            if request.model.is_none()
                && is_chatgpt_mode
                && primary != SIDECAR_OPENAI_OAUTH_FALLBACK_MODEL
                && is_openai_model_unavailable(status, &body) =>
        {
            crate::provider::record_model_unavailable_for_account(
                &primary,
                &format!("model denied by OpenAI API (status {status})"),
            );
            openai_search_once(
                client,
                &url,
                &creds,
                is_chatgpt_mode,
                request,
                SIDECAR_OPENAI_OAUTH_FALLBACK_MODEL,
            )
            .await
            .map_err(OpenAiSidecarError::into_anyhow)
        }
        other => other.map_err(OpenAiSidecarError::into_anyhow),
    }
}

async fn openai_search_once(
    client: &reqwest::Client,
    url: &str,
    creds: &auth::codex::CodexCredentials,
    is_chatgpt_mode: bool,
    request: &HostedSearchRequest<'_>,
    model: &str,
) -> std::result::Result<HostedSearchAnswer, OpenAiSidecarError> {
    let body = openai_search_body(request, model, is_chatgpt_mode);
    let mut builder = client
        .post(url)
        .header("Authorization", format!("Bearer {}", creds.access_token))
        .header("Content-Type", "application/json");
    if is_chatgpt_mode {
        builder = builder.header("originator", OPENAI_ORIGINATOR);
        if let Some(account_id) = creds.account_id.as_deref() {
            builder = builder.header("chatgpt-account-id", account_id);
        }
    }
    let response = builder
        .json(&body)
        .send()
        .await
        .context("Failed to send search request to OpenAI")
        .map_err(OpenAiSidecarError::other)?;
    if !response.status().is_success() {
        let status = response.status();
        let body = response.text().await.unwrap_or_default();
        return Err(OpenAiSidecarError::Api { status, body });
    }
    let output = if is_chatgpt_mode {
        collect_openai_search_output(response)
            .await
            .map_err(OpenAiSidecarError::other)?
    } else {
        let result: Value = response
            .json()
            .await
            .context("Failed to parse OpenAI search response")
            .map_err(OpenAiSidecarError::other)?;
        result
            .get("output")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default()
    };
    parse_openai_search_output(&output).map_err(OpenAiSidecarError::other)
}

/// Read a Responses SSE stream and return the final `output` items.
async fn collect_openai_search_output(response: reqwest::Response) -> Result<Vec<Value>> {
    use futures::StreamExt;
    let mut stream = response.bytes_stream();
    let mut buf = String::new();
    let mut items: Vec<Value> = Vec::new();
    let mut completed: Option<Vec<Value>> = None;
    'read: while let Some(chunk) = stream.next().await {
        buf.push_str(&String::from_utf8_lossy(
            &chunk.context("Error reading search stream")?,
        ));
        while let Some(pos) = buf.find('\n') {
            let line = buf[..pos].trim_end_matches('\r').to_string();
            buf.drain(..=pos);
            let Some(data) = crate::util::sse_data_line(&line) else {
                continue;
            };
            if data == "[DONE]" {
                break 'read;
            }
            let Ok(event) = serde_json::from_str::<Value>(data) else {
                continue;
            };
            match event.get("type").and_then(Value::as_str).unwrap_or("") {
                "response.output_item.done" => {
                    if let Some(item) = event.get("item") {
                        items.push(item.clone());
                    }
                }
                "response.completed" | "response.incomplete" => {
                    if let Some(record) = event.get("response") {
                        completed = record.get("output").and_then(Value::as_array).cloned();
                    }
                    break 'read;
                }
                "response.failed" | "error" => {
                    let msg = event
                        .pointer("/response/error/message")
                        .or_else(|| event.get("message"))
                        .or_else(|| event.pointer("/error/message"))
                        .and_then(Value::as_str)
                        .unwrap_or("unknown error");
                    anyhow::bail!("OpenAI search error: {msg}");
                }
                _ => {}
            }
        }
    }
    // `response.completed` normally carries every item; the streamed items are
    // the fallback when the backend leaves `output` empty.
    Ok(match completed {
        Some(output) if !output.is_empty() => output,
        _ => items,
    })
}

/// Turn Responses `output` items into an answer. Fails when the model never
/// called the search tool, so a made-up answer is not mistaken for a search.
pub(super) fn parse_openai_search_output(output: &[Value]) -> Result<HostedSearchAnswer> {
    let mut answer = HostedSearchAnswer::default();
    let mut searched = false;
    let mut cited: Vec<HostedSource> = Vec::new();
    let mut other: Vec<HostedSource> = Vec::new();
    for item in output {
        match item.get("type").and_then(Value::as_str).unwrap_or("") {
            "web_search_call" => {
                searched = true;
                if let Some(query) = item.pointer("/action/query").and_then(Value::as_str) {
                    answer.queries.push(query.to_string());
                }
                for source in item
                    .pointer("/action/sources")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    if let Some(url) = source.get("url").and_then(Value::as_str) {
                        other.push(HostedSource {
                            title: source
                                .get("title")
                                .and_then(Value::as_str)
                                .unwrap_or(url)
                                .to_string(),
                            url: url.to_string(),
                            snippet: String::new(),
                        });
                    }
                }
            }
            "message" => {
                for block in item
                    .get("content")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    let Some(text) = block.get("text").and_then(Value::as_str) else {
                        continue;
                    };
                    let chars: Vec<char> = text.chars().collect();
                    for annotation in block
                        .get("annotations")
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                    {
                        if annotation.get("type").and_then(Value::as_str) != Some("url_citation") {
                            continue;
                        }
                        let Some(url) = annotation.get("url").and_then(Value::as_str) else {
                            continue;
                        };
                        let span = |key: &str| {
                            annotation
                                .get(key)
                                .and_then(Value::as_u64)
                                .map(|n| n as usize)
                        };
                        // The citation follows the sentence it supports.
                        let snippet = match span("start_index") {
                            Some(start) if start > 0 && start <= chars.len() => {
                                sentence_before(&chars, start)
                            }
                            _ => String::new(),
                        };
                        cited.push(HostedSource {
                            title: annotation
                                .get("title")
                                .and_then(Value::as_str)
                                .filter(|title| !title.is_empty())
                                .unwrap_or(url)
                                .to_string(),
                            url: strip_utm(url),
                            snippet,
                        });
                    }
                    if !answer.text.is_empty() {
                        answer.text.push('\n');
                    }
                    answer.text.push_str(text);
                }
            }
            _ => {}
        }
    }
    if !searched {
        anyhow::bail!("OpenAI answered without running a web search (no web_search_call)");
    }
    answer.sources = merge_sources(cited, other);
    // Inline citation markers are noise once sources are listed separately.
    answer.text = strip_markdown_links(&answer.text);
    Ok(answer)
}

/// The sentence (up to ~280 chars) that ends at `end` in `chars`.
fn sentence_before(chars: &[char], end: usize) -> String {
    let end = end.min(chars.len());
    let mut start = end.saturating_sub(280);
    for index in (start..end.saturating_sub(1)).rev() {
        if matches!(chars[index], '.' | '!' | '?' | '\n') && chars[index + 1].is_whitespace() {
            start = index + 1;
            break;
        }
    }
    let text: String = chars[start..end].iter().collect();
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn strip_utm(url: &str) -> String {
    match url.split_once("?utm_source=") {
        Some((base, _)) => base.to_string(),
        None => url.split("&utm_source=").next().unwrap_or(url).to_string(),
    }
}

/// Replace `[label](url)` with `label` and drop `([label](url))` wrappers.
fn strip_markdown_links(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let chars: Vec<char> = text.chars().collect();
    let mut index = 0;
    while index < chars.len() {
        if chars[index] == '[' {
            let close = chars[index + 1..].iter().position(|ch| *ch == ']');
            if let Some(close) = close {
                let label_end = index + 1 + close;
                if chars.get(label_end + 1) == Some(&'(')
                    && let Some(paren) = chars[label_end + 2..].iter().position(|ch| *ch == ')')
                {
                    let label: String = chars[index + 1..label_end].iter().collect();
                    // Drop a surrounding "(" ... ")" pair around a bare citation.
                    if out.ends_with('(')
                        && chars.get(label_end + 2 + paren + 1) == Some(&')')
                        && label.contains('.')
                    {
                        out.pop();
                        while out.ends_with(' ') {
                            out.pop();
                        }
                        index = label_end + 2 + paren + 2;
                        continue;
                    }
                    out.push_str(&label);
                    index = label_end + 2 + paren + 1;
                    continue;
                }
            }
        }
        out.push(chars[index]);
        index += 1;
    }
    out
}

fn merge_sources(cited: Vec<HostedSource>, other: Vec<HostedSource>) -> Vec<HostedSource> {
    let mut seen = std::collections::HashSet::new();
    let mut merged: Vec<HostedSource> = Vec::new();
    for source in cited.into_iter().chain(other) {
        if seen.insert(source.url.clone()) {
            merged.push(source);
        } else if let Some(existing) = merged.iter_mut().find(|s| s.url == source.url)
            && existing.snippet.is_empty()
        {
            existing.snippet = source.snippet;
        }
    }
    merged
}

// ------------------------------------------------------------- Anthropic --

/// Server tool definition for one request.
pub(super) fn anthropic_search_tool(request: &HostedSearchRequest<'_>) -> Value {
    let version = request
        .anthropic_tool_version
        .map(str::trim)
        .filter(|version| !version.is_empty())
        .unwrap_or(BASIC_ANTHROPIC_TOOL);
    let mut tool = json!({ "type": version, "name": "web_search" });
    if let Some(max_uses) = request.max_uses.filter(|max| *max > 0) {
        tool["max_uses"] = json!(max_uses);
    }
    // The API rejects both lists together, so allowed wins.
    let allowed = clean_domains(&request.allowed_domains);
    let blocked = clean_domains(&request.blocked_domains);
    if !allowed.is_empty() {
        tool["allowed_domains"] = json!(allowed);
    } else if !blocked.is_empty() {
        tool["blocked_domains"] = json!(blocked);
    }
    if version != BASIC_ANTHROPIC_TOOL {
        tool["allowed_callers"] = json!(["direct"]);
    }
    tool
}

pub(super) fn anthropic_search_body(
    request: &HostedSearchRequest<'_>,
    model: &str,
    oauth: bool,
) -> Value {
    let mut system = Vec::new();
    if oauth {
        system.push(json!({ "type": "text", "text": CLAUDE_OAUTH_BILLING_BLOCK }));
    }
    system.push(json!({ "type": "text", "text": SEARCH_INSTRUCTIONS }));
    json!({
        "model": model,
        "max_tokens": SEARCH_MAX_TOKENS,
        "system": system,
        "messages": [{ "role": "user", "content": request.query }],
        "tools": [anthropic_search_tool(request)],
    })
}

/// Run one search through Anthropic's server-side `web_search` tool.
pub async fn anthropic_hosted_search(
    client: &reqwest::Client,
    request: &HostedSearchRequest<'_>,
) -> Result<HostedSearchAnswer> {
    let model = request.model.unwrap_or(SIDECAR_CLAUDE_MODEL);
    if anthropic_sidecar_prefers_api_key()
        && let Ok(key) = crate::provider::anthropic::load_anthropic_api_key()
    {
        return anthropic_search_api_key(client, request, model, &key).await;
    }
    match anthropic_search_oauth(client, request, model).await {
        Err(err) if is_anthropic_oauth_forbidden(&err) => {
            match crate::provider::anthropic::load_anthropic_api_key() {
                Ok(key) => anthropic_search_api_key(client, request, model, &key).await,
                Err(_) => Err(err),
            }
        }
        other => other,
    }
}

async fn anthropic_search_oauth(
    client: &reqwest::Client,
    request: &HostedSearchRequest<'_>,
    model: &str,
) -> Result<HostedSearchAnswer> {
    let mut creds = auth::claude::load_credentials()
        .context("No Claude login for search. Run `jcode login --provider claude`.")?;
    let now_ms = chrono::Utc::now().timestamp_millis();
    if creds.expires_at <= now_ms && !creds.refresh_token.is_empty() {
        match auth::oauth::refresh_claude_tokens(&creds.refresh_token).await {
            Ok(tokens) => creds.access_token = tokens.access_token,
            Err(err) => {
                crate::logging::warn(&format!("websearch anthropic: token refresh failed: {err}"))
            }
        }
    }
    let body = anthropic_search_body(request, model, true);
    let builder = crate::provider::anthropic::apply_oauth_attribution_headers(
        client
            .post(CLAUDE_API_URL)
            .header("Authorization", format!("Bearer {}", creds.access_token))
            .header(
                "User-Agent",
                crate::provider::anthropic::CLAUDE_CLI_USER_AGENT,
            )
            .header("anthropic-version", "2023-06-01")
            .header("anthropic-beta", OAUTH_BETA_HEADERS)
            .header("content-type", "application/json")
            .json(&body),
        &crate::provider::anthropic::new_oauth_request_id(),
    );
    let response = builder
        .send()
        .await
        .context("Failed to send search request to Claude")?;
    parse_anthropic_search_response(response).await
}

async fn anthropic_search_api_key(
    client: &reqwest::Client,
    request: &HostedSearchRequest<'_>,
    model: &str,
    api_key: &str,
) -> Result<HostedSearchAnswer> {
    let body = anthropic_search_body(request, model, false);
    let response = client
        .post(CLAUDE_API_KEY_URL)
        .header("x-api-key", api_key)
        .header("anthropic-version", "2023-06-01")
        .header("content-type", "application/json")
        .json(&body)
        .send()
        .await
        .context("Failed to send search request to Claude")?;
    parse_anthropic_search_response(response).await
}

async fn parse_anthropic_search_response(
    response: reqwest::Response,
) -> Result<HostedSearchAnswer> {
    if !response.status().is_success() {
        let status = response.status();
        let body = response.text().await.unwrap_or_default();
        return Err(SidecarHttpError {
            provider: "Claude",
            status,
            body,
        }
        .into());
    }
    let result: Value = response
        .json()
        .await
        .context("Failed to parse Claude search response")?;
    parse_anthropic_search_content(&result)
}

/// Turn a Messages response with server-side search blocks into an answer.
pub(super) fn parse_anthropic_search_content(result: &Value) -> Result<HostedSearchAnswer> {
    let mut answer = HostedSearchAnswer::default();
    let mut searched = false;
    let mut cited: Vec<HostedSource> = Vec::new();
    let mut other: Vec<HostedSource> = Vec::new();
    let mut search_error: Option<String> = None;
    for block in result
        .get("content")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        match block.get("type").and_then(Value::as_str).unwrap_or("") {
            "server_tool_use" => {
                searched = true;
                if let Some(query) = block.pointer("/input/query").and_then(Value::as_str) {
                    answer.queries.push(query.to_string());
                }
            }
            "web_search_tool_result" => match block.get("content") {
                Some(Value::Array(results)) => {
                    for item in results {
                        let Some(url) = item.get("url").and_then(Value::as_str) else {
                            continue;
                        };
                        other.push(HostedSource {
                            title: item
                                .get("title")
                                .and_then(Value::as_str)
                                .filter(|title| !title.is_empty())
                                .unwrap_or(url)
                                .to_string(),
                            url: url.to_string(),
                            snippet: String::new(),
                        });
                    }
                }
                Some(error) => {
                    let code = error
                        .get("error_code")
                        .and_then(Value::as_str)
                        .unwrap_or("unknown");
                    search_error = Some(code.to_string());
                }
                None => {}
            },
            "text" => {
                if let Some(text) = block.get("text").and_then(Value::as_str) {
                    answer.text.push_str(text);
                }
                for citation in block
                    .get("citations")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    let Some(url) = citation.get("url").and_then(Value::as_str) else {
                        continue;
                    };
                    let snippet = citation
                        .get("cited_text")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .split_whitespace()
                        .collect::<Vec<_>>()
                        .join(" ");
                    cited.push(HostedSource {
                        title: citation
                            .get("title")
                            .and_then(Value::as_str)
                            .filter(|title| !title.is_empty())
                            .unwrap_or(url)
                            .to_string(),
                        url: url.to_string(),
                        snippet: snippet.chars().take(300).collect(),
                    });
                }
            }
            _ => {}
        }
    }
    if let Some(code) = search_error
        && cited.is_empty()
        && other.is_empty()
    {
        anyhow::bail!("Anthropic web search failed: {code}");
    }
    if !searched {
        anyhow::bail!("Claude answered without running a web search (no server_tool_use)");
    }
    answer.sources = merge_sources(cited, other);
    Ok(answer)
}

#[cfg(test)]
#[path = "hosted_search_tests.rs"]
mod tests;
