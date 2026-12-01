//! Exa search. With an API key (`EXA_API_KEY` or `~/.config/jcode/exa.env`) it
//! calls the Exa API; without one it uses Exa's public MCP endpoint, which
//! needs no account but is rate limited. Both return the same JSON shape, so
//! the same parser serves them. Filters (recency, domains) are native here.
use super::{Filters, SearchResult};
use anyhow::{Result, anyhow, bail};
use serde_json::{Value, json};

const API_URL: &str = "https://api.exa.ai/search";
const MCP_URL: &str = "https://mcp.exa.ai/mcp";
const MCP_ADVANCED: &str = "web_search_advanced_exa";
const MCP_BASIC: &str = "web_search_exa";
/// Characters of page text Exa extracts per result; highlights are cut from it.
const TEXT_CHARS: u32 = 2000;
/// Longest snippet handed to the model per result.
const SNIPPET_CHARS: usize = 700;

pub(super) fn api_key(key_env: &str) -> Option<String> {
    jcode_provider_env::load_api_key_from_env_or_config(key_env, "exa.env")
}

pub(super) async fn search(
    client: &reqwest::Client,
    query: &str,
    count: usize,
    filters: &Filters,
    key_env: &str,
) -> Result<Vec<SearchResult>> {
    search_at(
        client,
        API_URL,
        MCP_URL,
        api_key(key_env),
        query,
        count,
        filters,
    )
    .await
}

pub(super) async fn search_at(
    client: &reqwest::Client,
    api_url: &str,
    mcp_url: &str,
    key: Option<String>,
    query: &str,
    count: usize,
    filters: &Filters,
) -> Result<Vec<SearchResult>> {
    let args = search_args(query, count, filters, chrono::Utc::now());
    let text = match key {
        Some(key) => {
            let response = client
                .post(api_url)
                .header("x-api-key", key.trim())
                .header("x-exa-source", "jcode")
                .json(&api_body(&args))
                .send()
                .await
                .map_err(crate::tool::session_http::transport_error)?;
            let status = response.status();
            let body = response
                .text()
                .await
                .map_err(crate::tool::session_http::transport_error)?;
            if !status.is_success() {
                bail!("Exa API error {status}: {}", clip(&body, 300));
            }
            body
        }
        None => match mcp_call(client, mcp_url, MCP_ADVANCED, &mcp_args(&args)).await {
            Ok(text) => text,
            // The advanced tool is not on every deployment. The basic tool only
            // honors the query, so the filters are folded into it.
            Err(err) if err.to_string().contains("rate limit") => return Err(err),
            Err(_) => {
                let basic = json!({"query": basic_query(query, filters), "numResults": count});
                mcp_call(client, mcp_url, MCP_BASIC, &basic).await?
            }
        },
    };
    parse(&text, count)
}

fn search_args(
    query: &str,
    count: usize,
    filters: &Filters,
    now: chrono::DateTime<chrono::Utc>,
) -> Value {
    let mut args = json!({"query": query, "type": "auto", "numResults": count.clamp(1, 20)});
    let (include, exclude) = filters.split_domains();
    if !include.is_empty() {
        args["includeDomains"] = json!(include);
    }
    if !exclude.is_empty() {
        args["excludeDomains"] = json!(exclude);
    }
    if let Some(days) = filters.recency.map(|r| r.days()) {
        let start = now - chrono::Duration::days(days);
        args["startPublishedDate"] = json!(start.format("%Y-%m-%dT%H:%M:%S.000Z").to_string());
    }
    args
}

/// The API nests content options; the MCP advanced tool takes them flat.
fn api_body(args: &Value) -> Value {
    let mut body = args.clone();
    body["contents"] = json!({
        "text": {"maxCharacters": TEXT_CHARS},
        "highlights": {"maxCharacters": SNIPPET_CHARS},
    });
    body
}

fn mcp_args(args: &Value) -> Value {
    let mut flat = args.clone();
    flat["enableHighlights"] = json!(true);
    flat["textMaxCharacters"] = json!(TEXT_CHARS);
    flat
}

fn basic_query(query: &str, filters: &Filters) -> String {
    let mut parts = vec![query.to_string()];
    parts.extend(filters.site_terms());
    parts.join(" ")
}

async fn mcp_call(client: &reqwest::Client, url: &str, tool: &str, args: &Value) -> Result<String> {
    let response = client
        .post(format!("{url}?tools={tool}"))
        .header(
            reqwest::header::ACCEPT,
            "application/json, text/event-stream",
        )
        .header("x-exa-source", "jcode")
        .json(&json!({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": tool, "arguments": args},
        }))
        .send()
        .await
        .map_err(crate::tool::session_http::transport_error)?;
    let status = response.status();
    let body = response
        .text()
        .await
        .map_err(crate::tool::session_http::transport_error)?;
    if status.as_u16() == 429 {
        bail!(
            "Exa keyless search hit its rate limit. Set EXA_API_KEY (or put it in ~/.config/jcode/exa.env) for unthrottled search"
        );
    }
    if !status.is_success() {
        bail!("Exa MCP error {status}: {}", clip(&body, 300));
    }
    mcp_text(&body)
}

/// Pull the tool's text out of an SSE (`data: {...}`) or plain JSON-RPC reply.
fn mcp_text(body: &str) -> Result<String> {
    let rpc = body
        .lines()
        .filter_map(|line| line.strip_prefix("data:"))
        .filter_map(|payload| serde_json::from_str::<Value>(payload.trim()).ok())
        .find(|v| v.get("result").is_some() || v.get("error").is_some())
        .or_else(|| serde_json::from_str::<Value>(body).ok())
        .ok_or_else(|| anyhow!("Exa MCP returned an empty response"))?;
    if let Some(err) = rpc.get("error") {
        bail!(
            "Exa MCP error: {}",
            err["message"].as_str().unwrap_or("unknown")
        );
    }
    let result = &rpc["result"];
    // The free endpoint reports its rate limit as a 200 with this flag.
    if result["_meta"]["ai.exa/rateLimited"] == json!(true) {
        bail!(
            "Exa keyless search hit its rate limit. Set EXA_API_KEY (or put it in ~/.config/jcode/exa.env) for unthrottled search"
        );
    }
    let text = result["content"]
        .as_array()
        .and_then(|items| {
            items
                .iter()
                .find_map(|item| item["text"].as_str().filter(|t| !t.trim().is_empty()))
        })
        .unwrap_or("");
    if result["isError"] == json!(true) {
        bail!(
            "{}",
            if text.is_empty() {
                "Exa MCP returned an error"
            } else {
                text.trim()
            }
        );
    }
    Ok(text.to_string())
}

fn parse(text: &str, count: usize) -> Result<Vec<SearchResult>> {
    let results = match serde_json::from_str::<Value>(text) {
        Ok(json) => parse_json(&json),
        Err(_) => parse_text(text),
    };
    if results.is_empty() && !text.contains("\"results\"") && !text.contains("URL: ") {
        bail!(
            "Exa returned no parseable results: {}",
            clip(text.trim(), 200)
        );
    }
    Ok(results.into_iter().take(count).collect())
}

fn parse_json(json: &Value) -> Vec<SearchResult> {
    json["results"]
        .as_array()
        .map(|items| {
            items
                .iter()
                .filter_map(|item| {
                    let url = item["url"].as_str()?.trim();
                    if url.is_empty() {
                        return None;
                    }
                    let highlights: Vec<&str> = item["highlights"]
                        .as_array()
                        .map(|h| h.iter().filter_map(Value::as_str).collect())
                        .unwrap_or_default();
                    let body = if highlights.is_empty() {
                        item["text"].as_str().unwrap_or("").to_string()
                    } else {
                        highlights.join(" ... ")
                    };
                    Some(SearchResult {
                        title: item["title"].as_str().unwrap_or("").trim().to_string(),
                        url: url.to_string(),
                        snippet: with_meta(
                            &body,
                            item["publishedDate"].as_str(),
                            item["author"].as_str(),
                        ),
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

/// The basic MCP tool answers with `Title:/URL:/Published:/Author:/Highlights:` blocks.
fn parse_text(text: &str) -> Vec<SearchResult> {
    text.split("\n---")
        .filter_map(|block| {
            let field = |name: &str| {
                block
                    .lines()
                    .find_map(|l| l.strip_prefix(name))
                    .map(str::trim)
                    .filter(|v| !v.is_empty() && *v != "N/A")
            };
            let url = field("URL: ")?;
            let content = block
                .split_once("\nHighlights:")
                .or_else(|| block.split_once("\nText:"))
                .map(|(_, rest)| rest.trim())
                .unwrap_or("");
            Some(SearchResult {
                title: field("Title: ").unwrap_or("").to_string(),
                url: url.to_string(),
                snippet: with_meta(content, field("Published: "), field("Author: ")),
            })
        })
        .collect()
}

fn with_meta(body: &str, published: Option<&str>, author: Option<&str>) -> String {
    let body = clip(
        &body.split_whitespace().collect::<Vec<_>>().join(" "),
        SNIPPET_CHARS,
    );
    let mut meta = Vec::new();
    if let Some(date) = published.filter(|d| !d.is_empty()) {
        meta.push(date.get(..10).unwrap_or(date).to_string());
    }
    if let Some(author) = author.filter(|a| !a.is_empty()) {
        meta.push(author.to_string());
    }
    match (meta.is_empty(), body.is_empty()) {
        (true, _) => body,
        (false, true) => format!("[{}]", meta.join(", ")),
        (false, false) => format!("[{}] {body}", meta.join(", ")),
    }
}

fn clip(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_string();
    }
    let cut: String = text.chars().take(max).collect();
    format!("{}...", cut.trim_end())
}

#[cfg(test)]
#[path = "websearch_exa_tests.rs"]
mod tests;
