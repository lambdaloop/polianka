//! Scholarly search over OpenAlex as six built-in tools: find papers by
//! keywords, read one record, and follow citation, reference and similarity
//! links. Ported from the former `scripts/scholar_openalex` MCP server.

use super::{Tool, ToolContext, ToolOutput};
use anyhow::{Result, anyhow, bail};
use async_trait::async_trait;
use regex::Regex;
use reqwest::header::{RETRY_AFTER, USER_AGENT};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::LazyLock;
use std::time::{Duration, Instant};

const API_BASE: &str = "https://api.openalex.org";
const DEFAULT_MIN_INTERVAL_SECS: f64 = 0.12;
const MAX_ATTEMPTS: u32 = 4;
const MAX_DELAY_SECS: f64 = 20.0;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
const RETRY_CODES: [u16; 5] = [429, 500, 502, 503, 504];
const USER_AGENT_VALUE: &str = "jcode-scholar/1.0";
const SELECT: &str =
    "id,doi,display_name,publication_year,cited_by_count,authorships,open_access,type";
const ABSTRACT_SELECT: &str = "abstract_inverted_index,referenced_works_count";
const MAX_ERROR_BODY_CHARS: usize = 300;
const AUTHOR_LIMIT: usize = 10;

/// Start time of the last OpenAlex request, shared by every scholar tool call.
static LAST_REQUEST: LazyLock<tokio::sync::Mutex<Option<Instant>>> =
    LazyLock::new(|| tokio::sync::Mutex::new(None));

/// Reserve the next request slot so calls stay `min_interval` apart, even when
/// several scholar calls run at once.
async fn pace(min_interval: Duration) {
    let wait = {
        let mut last = LAST_REQUEST.lock().await;
        let now = Instant::now();
        let slot = match *last {
            Some(prev) => (prev + min_interval).max(now),
            None => now,
        };
        *last = Some(slot);
        slot.saturating_duration_since(now)
    };
    if !wait.is_zero() {
        tokio::time::sleep(wait).await;
    }
}

fn min_interval() -> Duration {
    let secs = std::env::var("OPENALEX_MIN_INTERVAL")
        .ok()
        .and_then(|v| v.trim().parse::<f64>().ok())
        .filter(|s| s.is_finite() && *s >= 0.0)
        .unwrap_or(DEFAULT_MIN_INTERVAL_SECS);
    Duration::from_secs_f64(secs)
}

/// Environment first, then `[scholar] openalex_api_key` from config.toml.
fn pick_api_key(env: Option<&str>, configured: Option<&str>) -> Option<String> {
    [env, configured]
        .into_iter()
        .flatten()
        .map(str::trim)
        .find(|key| !key.is_empty())
        .map(str::to_string)
}

fn scrub(text: &str, key: Option<&str>) -> String {
    match key {
        Some(key) => text.replace(key, "***"),
        None => text.to_string(),
    }
}

/// Wait before a retry: the server's numeric Retry-After, else 2, 4, 8 seconds, capped.
fn retry_delay(retry_after: Option<f64>, attempt: u32) -> Duration {
    let secs = retry_after
        .filter(|s| s.is_finite())
        .unwrap_or_else(|| 2f64.powi(attempt as i32 + 1));
    Duration::from_secs_f64(secs.clamp(0.0, MAX_DELAY_SECS))
}

/// GET one OpenAlex path, retrying rate limits and server errors. The API key
/// is added per call and scrubbed from every error message.
async fn get_json(
    client: &reqwest::Client,
    path: &str,
    mut params: Vec<(&'static str, String)>,
) -> Result<Value> {
    let env_key = std::env::var("OPENALEX_API_KEY").ok();
    let config_key = crate::config::config().scholar.openalex_api_key.clone();
    let key = pick_api_key(env_key.as_deref(), config_key.as_deref());
    if let Some(key) = &key {
        params.push(("api_key", key.clone()));
    }
    if let Some(mailto) = std::env::var("OPENALEX_MAILTO")
        .ok()
        .map(|m| m.trim().to_string())
        .filter(|m| !m.is_empty())
    {
        params.push(("mailto", mailto));
    }
    let url = format!("{API_BASE}{path}");
    let interval = min_interval();
    for attempt in 0..MAX_ATTEMPTS {
        pace(interval).await;
        let last = attempt + 1 == MAX_ATTEMPTS;
        let sent = client
            .get(&url)
            .query(&params)
            .header(USER_AGENT, USER_AGENT_VALUE)
            .timeout(REQUEST_TIMEOUT)
            .send()
            .await;
        match sent {
            Ok(resp) => {
                let status = resp.status();
                if status.is_success() {
                    let body = resp.text().await.map_err(|err| {
                        anyhow!(
                            "OpenAlex {path} read failed: {}",
                            scrub(&err.to_string(), key.as_deref())
                        )
                    })?;
                    return serde_json::from_str(&body)
                        .map_err(|_| anyhow!("OpenAlex {path} returned invalid JSON"));
                }
                let code = status.as_u16();
                let retry_after = resp
                    .headers()
                    .get(RETRY_AFTER)
                    .and_then(|v| v.to_str().ok())
                    .and_then(|v| v.trim().parse::<f64>().ok());
                let body = resp.text().await.unwrap_or_default();
                let snippet: String = scrub(&body, key.as_deref())
                    .chars()
                    .take(MAX_ERROR_BODY_CHARS)
                    .collect();
                if !RETRY_CODES.contains(&code) {
                    bail!("OpenAlex {path} HTTP {code}: {snippet}");
                }
                if last {
                    bail!("OpenAlex {path} HTTP {code} after {MAX_ATTEMPTS} attempts: {snippet}");
                }
                tokio::time::sleep(retry_delay(retry_after, attempt)).await;
            }
            Err(err) => {
                let msg = scrub(&err.to_string(), key.as_deref());
                if last {
                    bail!("OpenAlex {path} unreachable after {MAX_ATTEMPTS} attempts: {msg}");
                }
                tokio::time::sleep(retry_delay(None, attempt)).await;
            }
        }
    }
    bail!("OpenAlex {path} gave up")
}

static DOI_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^10\.\d{4,9}/\S+$").expect("static DOI regex"));
static WORK_ID_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(?:https?://openalex\.org/)?(W\d+)$").expect("static work id regex")
});

/// Turn a DOI (bare, `doi:` or doi.org URL) or an OpenAlex work id (`W...`,
/// optionally as an openalex.org URL) into the key used in `/works/{key}`.
fn normalize_id(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("id is empty");
    }
    let lower = trimmed.to_ascii_lowercase();
    let mut rest = trimmed;
    for prefix in [
        "https://doi.org/",
        "http://doi.org/",
        "https://dx.doi.org/",
        "http://dx.doi.org/",
        "doi:",
    ] {
        if lower.starts_with(prefix) {
            rest = &trimmed[prefix.len()..];
            break;
        }
    }
    if DOI_RE.is_match(rest) {
        return Ok(format!("doi:{rest}"));
    }
    if let Some(caps) = WORK_ID_RE.captures(trimmed) {
        return Ok(caps[1].to_ascii_uppercase());
    }
    bail!("not a DOI or OpenAlex work id: {trimmed}")
}

/// Required `id` input, normalized to a DOI key or an OpenAlex work id.
fn work_key(id: Option<&str>) -> Result<String> {
    normalize_id(id.ok_or_else(|| anyhow!("id is required"))?)
}

/// Percent-encode a work key for a URL path, keeping `:` and `/` readable.
fn encode_key(key: &str) -> String {
    urlencoding::encode(key)
        .replace("%3A", ":")
        .replace("%2F", "/")
}

async fn fetch_work(client: &reqwest::Client, key: &str, select: &str) -> Result<Value> {
    let path = format!("/works/{}", encode_key(key));
    get_json(client, &path, vec![("select", select.to_string())]).await
}

/// Last path segment of an OpenAlex URL, e.g. `W2741809807`.
fn short_id(url: Option<&str>) -> Option<String> {
    url.map(|u| u.trim_end_matches('/'))
        .and_then(|u| u.rsplit('/').next())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn work_short_id(work: &Value) -> Result<String> {
    short_id(work["id"].as_str()).ok_or_else(|| anyhow!("OpenAlex returned a work without an id"))
}

fn plain_doi(doi: Option<&str>) -> Option<String> {
    doi.map(|d| d.replace("https://doi.org/", ""))
        .filter(|d| !d.is_empty())
}

/// Rebuild the abstract text from OpenAlex's word-to-positions index.
fn abstract_text(inverted: &Value) -> Option<String> {
    let index = inverted.as_object()?;
    let mut words: Vec<(u64, &str)> = index
        .iter()
        .flat_map(|(word, positions)| {
            positions
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|p| p.as_u64())
                .map(move |p| (p, word.as_str()))
        })
        .collect();
    if words.is_empty() {
        return None;
    }
    words.sort_by_key(|(pos, _)| *pos);
    Some(
        words
            .iter()
            .map(|(_, word)| *word)
            .collect::<Vec<_>>()
            .join(" "),
    )
}

/// Compact record of one work; `full` adds the abstract and reference count.
fn simplify(work: &Value, full: bool) -> Value {
    let authors: Vec<Value> = work["authorships"]
        .as_array()
        .into_iter()
        .flatten()
        .take(AUTHOR_LIMIT)
        .filter_map(|a| a["author"]["display_name"].as_str())
        .filter(|name| !name.is_empty())
        .map(|name| json!(name))
        .collect();
    let oa = &work["open_access"];
    let mut out = json!({
        "openalex_id": short_id(work["id"].as_str()),
        "doi": plain_doi(work["doi"].as_str()),
        "title": work["display_name"],
        "year": work["publication_year"],
        "cited_by_count": work["cited_by_count"],
        "authors": authors,
        "type": work["type"],
        "is_oa": oa["is_oa"],
        "oa_status": oa["oa_status"],
        "oa_url": oa["oa_url"],
    });
    if full {
        out["abstract"] =
            abstract_text(&work["abstract_inverted_index"]).map_or(Value::Null, Value::String);
        out["referenced_works_count"] = work["referenced_works_count"].clone();
    }
    out
}

fn works_from(data: &Value) -> Vec<Value> {
    data["results"]
        .as_array()
        .map(|items| items.iter().map(|w| simplify(w, false)).collect())
        .unwrap_or_default()
}

fn clamp_limit(value: Option<i64>, default: i64, min: i64, max: i64) -> i64 {
    value.unwrap_or(default).clamp(min, max)
}

/// Full records for the first `limit` work links in `field`, in one OpenAlex call.
async fn linked_works(
    client: &reqwest::Client,
    work: &Value,
    field: &str,
    limit: usize,
) -> Result<Vec<Value>> {
    let ids: Vec<String> = work[field]
        .as_array()
        .into_iter()
        .flatten()
        .take(limit)
        .filter_map(|u| short_id(u.as_str()))
        .collect();
    if ids.is_empty() {
        return Ok(Vec::new());
    }
    let data = get_json(
        client,
        "/works",
        vec![
            ("filter", format!("openalex:{}", ids.join("|"))),
            ("per-page", ids.len().to_string()),
            ("select", SELECT.to_string()),
        ],
    )
    .await?;
    Ok(works_from(&data))
}

#[derive(Deserialize)]
struct ScholarInput {
    query: Option<String>,
    id: Option<String>,
    limit: Option<i64>,
    year_from: Option<i64>,
}

async fn run_search(client: &reqwest::Client, input: &ScholarInput) -> Result<Value> {
    let query = input
        .query
        .as_deref()
        .map(str::trim)
        .filter(|q| !q.is_empty())
        .ok_or_else(|| anyhow!("query is required"))?;
    let limit = clamp_limit(input.limit, 10, 1, 25);
    let mut params = vec![
        ("search", query.to_string()),
        ("per-page", limit.to_string()),
        ("select", SELECT.to_string()),
    ];
    if let Some(year) = input.year_from {
        let year = year.clamp(1000, 9999);
        params.push(("filter", format!("from_publication_date:{year}-01-01")));
    }
    let data = get_json(client, "/works", params).await?;
    Ok(json!({
        "query": query,
        "total": data["meta"]["count"],
        "results": works_from(&data),
    }))
}

async fn run_lookup(client: &reqwest::Client, input: &ScholarInput) -> Result<Value> {
    let key = work_key(input.id.as_deref())?;
    let select = format!("{SELECT},{ABSTRACT_SELECT}");
    let work = fetch_work(client, &key, &select).await?;
    Ok(simplify(&work, true))
}

async fn run_citations(client: &reqwest::Client, input: &ScholarInput) -> Result<Value> {
    let limit = clamp_limit(input.limit, 10, 1, 50);
    let key = work_key(input.id.as_deref())?;
    let work = fetch_work(client, &key, "id,cited_by_count").await?;
    let wid = work_short_id(&work)?;
    let data = get_json(
        client,
        "/works",
        vec![
            ("filter", format!("cites:{wid}")),
            ("sort", "cited_by_count:desc".to_string()),
            ("per-page", limit.to_string()),
            ("select", SELECT.to_string()),
        ],
    )
    .await?;
    Ok(json!({
        "id": wid,
        "cited_by_count": work["cited_by_count"],
        "results": works_from(&data),
    }))
}

async fn run_references(client: &reqwest::Client, input: &ScholarInput) -> Result<Value> {
    let limit = clamp_limit(input.limit, 20, 1, 100) as usize;
    let key = work_key(input.id.as_deref())?;
    let work = fetch_work(client, &key, "id,referenced_works_count,referenced_works").await?;
    let results = linked_works(client, &work, "referenced_works", limit).await?;
    Ok(json!({
        "id": work_short_id(&work)?,
        "referenced_works_count": work["referenced_works_count"],
        "note": "OpenAlex order, not ranked by importance",
        "results": results,
    }))
}

async fn run_related(client: &reqwest::Client, input: &ScholarInput) -> Result<Value> {
    let limit = clamp_limit(input.limit, 10, 1, 50) as usize;
    let key = work_key(input.id.as_deref())?;
    let work = fetch_work(client, &key, "id,related_works").await?;
    let results = linked_works(client, &work, "related_works", limit).await?;
    Ok(json!({
        "id": work_short_id(&work)?,
        "note": "OpenAlex similarity order, not reviewed for topic fit",
        "results": results,
    }))
}

fn is_open_location(loc: &Value) -> bool {
    loc["is_oa"].as_bool().unwrap_or(false)
        || loc["pdf_url"].as_str().is_some_and(|url| !url.is_empty())
}

async fn run_fulltext(client: &reqwest::Client, input: &ScholarInput) -> Result<Value> {
    let key = work_key(input.id.as_deref())?;
    let work = fetch_work(
        client,
        &key,
        "id,doi,display_name,open_access,best_oa_location,locations",
    )
    .await?;
    let open_locations: Vec<Value> = work["locations"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|loc| is_open_location(loc))
        .map(|loc| {
            json!({
                "landing_page_url": loc["landing_page_url"],
                "pdf_url": loc["pdf_url"],
                "version": loc["version"],
                "license": loc["license"],
                "source": loc["source"]["display_name"],
            })
        })
        .collect();
    let oa = &work["open_access"];
    Ok(json!({
        "openalex_id": work_short_id(&work)?,
        "doi": plain_doi(work["doi"].as_str()),
        "title": work["display_name"],
        "oa_status": oa["oa_status"],
        "oa_url": oa["oa_url"],
        "best_pdf_url": work["best_oa_location"]["pdf_url"],
        "open_locations": open_locations,
        "note": "Gives where open copies are, not article text. Paywalled papers have no open locations.",
    }))
}

#[derive(Debug, Clone, Copy)]
enum Op {
    Search,
    Lookup,
    Citations,
    References,
    Related,
    Fulltext,
}

const ID_DESCRIPTION: &str =
    "DOI (10.1038/nature11558) or work id (W2741809807), from an earlier result.";

impl Op {
    fn name(self) -> &'static str {
        match self {
            Op::Search => "scholar_search",
            Op::Lookup => "scholar_lookup",
            Op::Citations => "scholar_citations",
            Op::References => "scholar_references",
            Op::Related => "scholar_related",
            Op::Fulltext => "scholar_fulltext",
        }
    }

    fn description(self) -> &'static str {
        match self {
            Op::Search => {
                "Find papers by keywords. Costs 10 OpenAlex credits per call: send one query."
            }
            Op::Lookup => "Full record of one paper: abstract, citations, DOI, work id.",
            Op::Citations => "Papers that cite one paper, most cited first.",
            Op::References => "Papers one paper cites, in OpenAlex order, not by importance.",
            Op::Related => {
                "Papers OpenAlex rates similar in topic. Not citations, not fit-checked."
            }
            Op::Fulltext => {
                "Links to free copies and OA status, not article text. Read with webfetch."
            }
        }
    }

    fn schema(self) -> Value {
        let id = json!({"type": "string", "description": ID_DESCRIPTION});
        let limit = |max: u32, default: u32| {
            json!({
                "type": "integer",
                "minimum": 1,
                "maximum": max,
                "description": format!("Results to return, default {default}"),
            })
        };
        let (mut properties, required) = match self {
            Op::Search => (
                json!({
                    "query": {"type": "string", "description": "Keywords, e.g. CRISPR Cas9 structure"},
                    "limit": limit(25, 10),
                    "year_from": {"type": "integer", "description": "Earliest publication year"},
                }),
                json!(["query"]),
            ),
            Op::Lookup | Op::Fulltext => (json!({"id": id}), json!(["id"])),
            Op::Citations => (json!({"id": id, "limit": limit(50, 10)}), json!(["id"])),
            Op::References => (json!({"id": id, "limit": limit(100, 20)}), json!(["id"])),
            Op::Related => (json!({"id": id, "limit": limit(50, 10)}), json!(["id"])),
        };
        properties["intent"] = super::intent_schema_property();
        json!({"type": "object", "properties": properties, "required": required})
    }
}

pub struct ScholarTool {
    op: Op,
    client: reqwest::Client,
}

impl ScholarTool {
    fn new(op: Op) -> Self {
        Self {
            op,
            client: crate::provider::shared_http_client(),
        }
    }

    pub fn search() -> Self {
        Self::new(Op::Search)
    }

    pub fn lookup() -> Self {
        Self::new(Op::Lookup)
    }

    pub fn citations() -> Self {
        Self::new(Op::Citations)
    }

    pub fn references() -> Self {
        Self::new(Op::References)
    }

    pub fn related() -> Self {
        Self::new(Op::Related)
    }

    pub fn fulltext() -> Self {
        Self::new(Op::Fulltext)
    }
}

#[async_trait]
impl Tool for ScholarTool {
    fn name(&self) -> &str {
        self.op.name()
    }

    fn description(&self) -> &str {
        self.op.description()
    }

    fn parameters_schema(&self) -> Value {
        self.op.schema()
    }

    async fn execute(&self, input: Value, _ctx: ToolContext) -> Result<ToolOutput> {
        let input: ScholarInput = serde_json::from_value(input)?;
        let value = match self.op {
            Op::Search => run_search(&self.client, &input).await?,
            Op::Lookup => run_lookup(&self.client, &input).await?,
            Op::Citations => run_citations(&self.client, &input).await?,
            Op::References => run_references(&self.client, &input).await?,
            Op::Related => run_related(&self.client, &input).await?,
            Op::Fulltext => run_fulltext(&self.client, &input).await?,
        };
        Ok(ToolOutput::new(serde_json::to_string_pretty(&value)?))
    }
}

#[cfg(test)]
#[path = "scholar_tests.rs"]
mod tests;
