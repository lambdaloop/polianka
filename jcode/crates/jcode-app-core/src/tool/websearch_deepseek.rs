//! DeepSeek's standalone Search API (`/v1/tools/search`). It uses the same
//! account key as the DeepSeek model provider (`DEEPSEEK_API_KEY` or
//! `~/.config/jcode/deepseek.env`). Opt-in only: requests may be billed.
use super::{Filters, SearchResult};
use anyhow::{Result, anyhow, bail};
use serde_json::{Value, json};

const SEARCH_URL: &str = "https://api.deepseek.com/v1/tools/search";
/// The API rejects queries over 128 characters, operators included.
const MAX_QUERY_CHARS: usize = 128;
const SNIPPET_CHARS: usize = 800;

pub(super) fn api_key(key_env: &str) -> Option<String> {
    jcode_provider_env::load_api_key_from_env_or_config(key_env, "deepseek.env")
}

pub(super) async fn search(
    client: &reqwest::Client,
    query: &str,
    count: usize,
    filters: &Filters,
    key_env: &str,
) -> Result<Vec<SearchResult>> {
    let key = api_key(key_env).ok_or_else(|| {
        anyhow!(
            "DeepSeek search needs an API key: set {key_env} or put it in ~/.config/jcode/deepseek.env"
        )
    })?;
    search_at(client, SEARCH_URL, &key, query, count, filters).await
}

pub(super) async fn search_at(
    client: &reqwest::Client,
    url: &str,
    key: &str,
    query: &str,
    count: usize,
    filters: &Filters,
) -> Result<Vec<SearchResult>> {
    let query = build_query(query, filters, chrono::Utc::now())?;
    let response = client
        .post(url)
        .bearer_auth(key.trim())
        .header(reqwest::header::ACCEPT, "application/json")
        .json(&json!({"query": query, "count": count.clamp(1, 20)}))
        .send()
        .await
        .map_err(crate::tool::session_http::transport_error)?;
    let status = response.status();
    let body = response
        .text()
        .await
        .map_err(crate::tool::session_http::transport_error)?;
    if !status.is_success() {
        let message = serde_json::from_str::<Value>(&body)
            .ok()
            .and_then(|v| v["error"]["message"].as_str().map(str::to_string))
            .unwrap_or(body);
        bail!(
            "DeepSeek search error {status}: {}",
            message
                .replace(key.trim(), "***")
                .chars()
                .take(300)
                .collect::<String>()
        );
    }
    parse(&body, count)
}

/// DeepSeek takes `site:` (joined with OR), `-site:` and `after:<date>` operators.
fn build_query(
    query: &str,
    filters: &Filters,
    now: chrono::DateTime<chrono::Utc>,
) -> Result<String> {
    let (include, exclude) = filters.split_domains();
    let mut parts = vec![query.trim().to_string()];
    if !include.is_empty() {
        parts.push(
            include
                .iter()
                .map(|d| format!("site:{d}"))
                .collect::<Vec<_>>()
                .join(" OR "),
        );
    }
    parts.extend(exclude.iter().map(|d| format!("-site:{d}")));
    if let Some(days) = filters.recency.map(|r| r.days()) {
        let after = now - chrono::Duration::days(days);
        parts.push(format!("after:{}", after.format("%Y-%m-%d")));
    }
    let built = parts.join(" ");
    let len = built.chars().count();
    if len > MAX_QUERY_CHARS {
        bail!(
            "DeepSeek search accepts at most {MAX_QUERY_CHARS} characters; the query with filters is {len}"
        );
    }
    Ok(built)
}

fn parse(body: &str, count: usize) -> Result<Vec<SearchResult>> {
    let json: Value =
        serde_json::from_str(body).map_err(|_| anyhow!("DeepSeek search returned invalid JSON"))?;
    let entries = json["results"]
        .as_array()
        .ok_or_else(|| anyhow!("DeepSeek search response is missing a results array"))?;
    let clean = |v: &Value| {
        v.as_str()
            .map(|s| s.split_whitespace().collect::<Vec<_>>().join(" "))
            .unwrap_or_default()
    };
    let mut seen = std::collections::HashSet::new();
    let results: Vec<SearchResult> = entries
        .iter()
        .filter_map(|entry| {
            let url = entry["url"].as_str()?.trim();
            if !(url.starts_with("http://") || url.starts_with("https://")) {
                return None;
            }
            if !seen.insert(url.to_string()) {
                return None;
            }
            let summary = clean(&entry["summary"]);
            let snippet = if summary.is_empty() {
                clean(&entry["snippet"])
            } else {
                summary
            };
            Some(SearchResult {
                title: clean(&entry["title"]),
                url: url.to_string(),
                snippet: snippet.chars().take(SNIPPET_CHARS).collect(),
            })
        })
        .take(count)
        .collect();
    if !entries.is_empty() && results.is_empty() {
        bail!("DeepSeek search returned results without usable http(s) URLs");
    }
    Ok(results)
}

#[cfg(test)]
#[path = "websearch_deepseek_tests.rs"]
mod tests;
