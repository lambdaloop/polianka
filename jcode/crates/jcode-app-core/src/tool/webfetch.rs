use super::{Tool, ToolContext, ToolOutput};
use anyhow::{Result, anyhow};
use async_trait::async_trait;
use futures::StreamExt;
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

const MAX_SIZE: usize = 5 * 1024 * 1024; // 5MB
/// Characters of a page handed back per call unless `max_chars` says otherwise.
/// Full pages routinely exceed 150 KB (~40k tokens); the rest is a cheap
/// `offset` call away because the converted page is cached.
const DEFAULT_PAGE_CHARS: usize = 30_000;
const MAX_PAGE_CHARS: usize = 100_000;
/// Most URLs one call may fetch; they run in parallel.
const MAX_URLS: usize = 5;
/// Links whose target exceeds this length are rendered as their anchor text
/// only. Long URLs are typically encoded payloads (pre-filled editors, tracking
/// parameters, data URIs) whose cost far exceeds their navigational value.
const MAX_URL_CHARS: usize = 300;
const DEFAULT_TIMEOUT: u64 = 30;
const MAX_TIMEOUT: u64 = 120;
/// A page whose readable text is shorter than this is treated as an empty
/// shell (client-side rendering, cookie wall) and retried through the reader.
const THIN_PAGE_CHARS: usize = 200;
/// Converted pages stay cached for paging and repeat reads.
const CACHE_TTL: Duration = Duration::from_secs(30 * 60);
const CACHE_MAX_ENTRIES: usize = 32;
const CACHE_MAX_BYTES: usize = 32 * 1024 * 1024;
const BROWSER_UA: &str = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 \
     (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36";
const READER_URL: &str = "https://r.jina.ai/";

pub struct WebFetchTool;

impl WebFetchTool {
    pub fn new() -> Self {
        Self
    }
}

#[derive(Deserialize)]
struct WebFetchInput {
    #[serde(default)]
    url: Option<String>,
    #[serde(default)]
    urls: Vec<String>,
    #[serde(default)]
    format: Option<String>,
    #[serde(default)]
    offset: Option<usize>,
    #[serde(default)]
    max_chars: Option<usize>,
    #[serde(default)]
    timeout: Option<u64>,
}

/// One converted page, ready to slice.
#[derive(Clone, Debug)]
struct Page {
    url: String,
    title: String,
    /// Author, date and similar one-line facts.
    meta: String,
    content: String,
    /// `http`, or the fallback reader's host.
    via: &'static str,
}

struct CacheEntry {
    key: (String, String),
    at: Instant,
    page: Page,
}

static CACHE: LazyLock<Mutex<Vec<CacheEntry>>> = LazyLock::new(|| Mutex::new(Vec::new()));

fn cache_get(key: &(String, String)) -> Option<Page> {
    let mut cache = CACHE.lock().ok()?;
    cache.retain(|e| e.at.elapsed() < CACHE_TTL);
    cache.iter().find(|e| &e.key == key).map(|e| e.page.clone())
}

fn cache_put(key: (String, String), page: &Page) {
    let Ok(mut cache) = CACHE.lock() else { return };
    cache.retain(|e| e.at.elapsed() < CACHE_TTL && e.key != key);
    cache.push(CacheEntry {
        key,
        at: Instant::now(),
        page: page.clone(),
    });
    let mut bytes: usize = cache.iter().map(|e| e.page.content.len()).sum();
    while cache.len() > CACHE_MAX_ENTRIES || bytes > CACHE_MAX_BYTES {
        let removed = cache.remove(0);
        bytes -= removed.page.content.len();
    }
}

#[async_trait]
impl Tool for WebFetchTool {
    fn name(&self) -> &str {
        "webfetch"
    }

    fn concurrency_safety(&self) -> jcode_tool_core::ConcurrencySafety {
        jcode_tool_core::ConcurrencySafety::Parallel
    }

    fn description(&self) -> &str {
        "Fetch a URL."
    }

    fn parameters_schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "intent": super::intent_schema_property(),
                "url": {
                    "type": "string",
                    "description": "URL."
                },
                "urls": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Several URLs fetched in parallel (max 5), instead of url."
                },
                "format": {
                    "type": "string",
                    "enum": ["markdown", "text", "html"],
                    "description": "markdown (default) is the main article as markdown; text is plain text; html is the raw body."
                },
                "offset": {
                    "type": "integer",
                    "description": "Start at this character, to read on after a truncated page."
                },
                "max_chars": {
                    "type": "integer",
                    "description": "Characters to return per call (default 30000, max 100000)."
                },
                "timeout": {
                    "type": "integer",
                    "description": "Timeout in seconds."
                }
            }
        })
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let client =
            super::session_http::client(&ctx.session_id, super::session_http::Profile::Shared)?;
        let params: WebFetchInput = serde_json::from_value(input)?;
        let mut urls: Vec<String> = params
            .url
            .into_iter()
            .chain(params.urls)
            .map(|u| u.trim().to_string())
            .filter(|u| !u.is_empty())
            .collect();
        urls.dedup();
        if urls.is_empty() {
            return Err(anyhow!("webfetch needs a url or urls"));
        }
        if urls.len() > MAX_URLS {
            return Err(anyhow!("webfetch takes at most {MAX_URLS} urls per call"));
        }
        let format = match params.format.as_deref().unwrap_or("markdown") {
            f @ ("markdown" | "text" | "html") => f.to_string(),
            other => {
                return Err(anyhow!(
                    "format must be markdown, text or html (got {other})"
                ));
            }
        };
        let timeout = Duration::from_secs(
            params
                .timeout
                .unwrap_or(DEFAULT_TIMEOUT)
                .clamp(1, MAX_TIMEOUT),
        );
        let budget = params
            .max_chars
            .unwrap_or(DEFAULT_PAGE_CHARS)
            .clamp(200, MAX_PAGE_CHARS);
        let offset = params.offset.unwrap_or(0);
        let reader = crate::config::config()
            .websearch
            .fetch_reader_fallback
            .then_some(READER_URL);

        let outcomes = futures::future::join_all(
            urls.iter()
                .map(|url| fetch(&client, url, &format, timeout, reader)),
        )
        .await;

        if urls.len() == 1 {
            let page = outcomes.into_iter().next().expect("one url")?;
            return Ok(ToolOutput::new(render(&page, offset, budget, false)));
        }
        if outcomes.iter().all(Result::is_err) {
            return Err(outcomes
                .into_iter()
                .find_map(Result::err)
                .expect("all failed"));
        }
        let each = (budget / urls.len()).max(200);
        let mut output = String::new();
        for (url, outcome) in urls.iter().zip(outcomes) {
            match outcome {
                Ok(page) => output.push_str(&render(&page, offset, each, true)),
                Err(err) => output.push_str(&format!("## {url}\n\nFetch failed: {err}\n\n")),
            }
        }
        Ok(ToolOutput::new(output))
    }
}

/// Format one page: a header with the title and what was left out, then the
/// requested slice of the content.
fn render(page: &Page, offset: usize, budget: usize, batch: bool) -> String {
    let total = page.content.chars().count();
    let start = offset.min(total);
    let (slice, end) = slice_chars(&page.content, start, budget);
    let mut out = String::new();
    let title = if page.title.is_empty() {
        page.url.as_str()
    } else {
        page.title.as_str()
    };
    out.push_str(&format!("{} {title}\n", if batch { "##" } else { "#" }));
    out.push_str(&format!("Source: {} ({total} chars", page.url));
    if page.via != "http" {
        out.push_str(&format!(", via {}", page.via));
    }
    out.push(')');
    if !page.meta.is_empty() {
        out.push_str(&format!("\n{}", page.meta));
    }
    if start > 0 || end < total {
        out.push_str(&format!("\nShowing chars {start}-{end} of {total}."));
        if end < total {
            out.push_str(&format!(" Continue with offset={end}."));
        }
    }
    out.push_str("\n\n");
    out.push_str(slice);
    out.push_str("\n\n");
    out
}

/// `budget` characters from `start`, cut at a line end when one is near.
fn slice_chars(text: &str, start: usize, budget: usize) -> (&str, usize) {
    let byte_start = text
        .char_indices()
        .nth(start)
        .map_or(text.len(), |(b, _)| b);
    let rest = &text[byte_start..];
    let Some((byte_end, _)) = rest.char_indices().nth(budget) else {
        return (rest, start + rest.chars().count());
    };
    let window = &rest[..byte_end];
    let cut = match window.rfind('\n') {
        Some(nl) if nl > byte_end / 2 => nl,
        _ => byte_end,
    };
    (&rest[..cut], start + rest[..cut].chars().count())
}

/// GitHub's blob pages are a viewer shell; the raw file is the content.
fn canonical_url(url: &str) -> String {
    if let Ok(parsed) = reqwest::Url::parse(url)
        && parsed.host_str() == Some("github.com")
        && let Some(mut parts) = parsed.path_segments()
        && let (Some(owner), Some(repo), Some("blob"), Some(rev)) =
            (parts.next(), parts.next(), parts.next(), parts.next())
    {
        let path: Vec<&str> = parts.collect();
        if !path.is_empty() {
            return format!(
                "https://raw.githubusercontent.com/{owner}/{repo}/{rev}/{}",
                path.join("/")
            );
        }
    }
    url.to_string()
}

/// Describe a transport failure without the URL or proxy details reqwest embeds.
fn describe_error(err: &reqwest::Error) -> String {
    if err.is_timeout() {
        "request timed out".into()
    } else if err.is_redirect() {
        "too many redirects".into()
    } else if err.is_connect() {
        "could not connect (DNS, refused or TLS failure)".into()
    } else if err.is_decode() {
        "response body could not be decoded".into()
    } else {
        "request failed".into()
    }
}

async fn fetch(
    client: &reqwest::Client,
    url: &str,
    format: &str,
    timeout: Duration,
    reader: Option<&str>,
) -> Result<Page> {
    if !url.starts_with("http://") && !url.starts_with("https://") {
        return Err(anyhow!("URL must start with http:// or https://"));
    }
    let target = canonical_url(url);
    let key = (target.clone(), format.to_string());
    if let Some(page) = cache_get(&key) {
        return Ok(page);
    }
    let page = match fetch_direct(client, &target, format, timeout).await {
        Ok(page) => page,
        Err(err) => {
            let mut failure = err.message.clone();
            let mut recovered = None;
            if err.retry_via_reader
                // Tests serve from loopback, so only they may send it to the (local) reader stand-in.
                && (cfg!(test) || !is_private_host(&target))
                && let Some(base) = reader
            {
                match fetch_reader(client, base, &target, timeout).await {
                    Ok(page) => recovered = Some(page),
                    Err(reader_err) => {
                        failure = format!("{failure} (reader fallback also failed: {reader_err})")
                    }
                }
            }
            // A short page may simply be short; better than nothing when the reader cannot help.
            match recovered.or(err.partial) {
                Some(page) => page,
                None => return Err(anyhow!(failure)),
            }
        }
    };
    cache_put(key, &page);
    Ok(page)
}

struct FetchError {
    message: String,
    /// Blocked or empty pages that a server-side reader may still get.
    retry_via_reader: bool,
    /// What was read, when the page was merely thin rather than failed.
    partial: Option<Page>,
}

impl FetchError {
    fn fatal(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            retry_via_reader: false,
            partial: None,
        }
    }
    fn retryable(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            retry_via_reader: true,
            partial: None,
        }
    }
}

async fn fetch_direct(
    client: &reqwest::Client,
    url: &str,
    format: &str,
    timeout: Duration,
) -> std::result::Result<Page, FetchError> {
    let response = client
        .get(url)
        .header(reqwest::header::USER_AGENT, BROWSER_UA)
        // Sites that serve markdown to agents (Cloudflare "Markdown for Agents") get asked first.
        .header(
            reqwest::header::ACCEPT,
            "text/markdown, text/html;q=0.9, application/xhtml+xml;q=0.8, text/plain;q=0.7, */*;q=0.5",
        )
        .header(reqwest::header::ACCEPT_LANGUAGE, "en-US,en;q=0.9")
        .timeout(timeout)
        .send()
        .await
        .map_err(|e| FetchError::fatal(describe_error(&e)))?;

    let status = response.status();
    if !status.is_success() {
        let message = format!("HTTP error: {status}");
        // Bot walls and overloaded origins; a 404 or 410 is a real answer.
        return Err(
            if matches!(status.as_u16(), 401 | 403 | 406 | 429 | 451) || status.is_server_error() {
                FetchError::retryable(message)
            } else {
                FetchError::fatal(message)
            },
        );
    }
    if let Some(len) = response.content_length()
        && len as usize > MAX_SIZE
    {
        return Err(FetchError::fatal(format!(
            "Response too large: {len} bytes (max {MAX_SIZE} bytes)"
        )));
    }
    let content_type = response
        .headers()
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_ascii_lowercase();
    let final_url = response.url().to_string();

    let mut body_bytes = Vec::new();
    let mut truncated = false;
    let mut stream = response.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| FetchError::fatal(describe_error(&e)))?;
        let remaining = MAX_SIZE.saturating_sub(body_bytes.len());
        if chunk.len() > remaining {
            body_bytes.extend_from_slice(&chunk[..remaining]);
            truncated = true;
            break;
        }
        body_bytes.extend_from_slice(&chunk);
    }

    let is_html =
        content_type.contains("html") || content_type.is_empty() && looks_like_html(&body_bytes);
    // Servers do omit Content-Type: treat an unlabeled body as text when it
    // sniffs as text (no NUL bytes, valid UTF-8), so JSON and plain bodies work.
    let is_text = is_html
        || content_type.is_empty() && looks_like_text(&body_bytes)
        || content_type.starts_with("text/")
        || ["json", "xml", "javascript", "yaml", "toml", "csv"]
            .iter()
            .any(|t| content_type.contains(t));
    if !is_text {
        let kind = content_type.split(';').next().unwrap_or("").trim();
        let hint = if kind.contains("pdf") {
            "download it from ipython (requests, or `%%bash` curl -o file.pdf URL) and read it with the read tool"
        } else {
            "download it from ipython if the file itself is needed"
        };
        return Err(FetchError::fatal(format!(
            "Unsupported content type {kind:?} ({} bytes); {hint}",
            body_bytes.len()
        )));
    }

    let body = String::from_utf8_lossy(&body_bytes).into_owned();
    let mut page = Page {
        url: final_url,
        title: String::new(),
        meta: String::new(),
        content: String::new(),
        via: "http",
    };
    if is_html && format != "html" {
        let doc = if format == "text" {
            html_to_text_doc(&body, &page.url)
        } else {
            html_to_readable(&body, &page.url)
        };
        page.title = doc.title;
        page.meta = doc.meta;
        page.content = doc.content;
        if page.content.chars().count() < THIN_PAGE_CHARS {
            let mut err = FetchError::retryable(
                "page has no readable text without JavaScript or is behind a bot wall",
            );
            err.partial = Some(page).filter(|p| !p.content.trim().is_empty());
            return Err(err);
        }
    } else {
        page.content = body;
    }
    if truncated {
        page.content
            .push_str(&format!("\n\n(page cut at {MAX_SIZE} bytes)"));
    }
    Ok(page)
}

/// Local and private-network pages cannot be read by a hosted reader, and
/// their URLs should not be sent to one.
fn is_private_host(url: &str) -> bool {
    let Some(host) = reqwest::Url::parse(url)
        .ok()
        .and_then(|u| u.host_str().map(str::to_ascii_lowercase))
    else {
        return true;
    };
    let host = host.trim_matches(|c| c == '[' || c == ']');
    if host == "localhost"
        || host.ends_with(".localhost")
        || host.ends_with(".local")
        || host.ends_with(".internal")
        || !host.contains('.') && host.parse::<std::net::IpAddr>().is_err()
    {
        return true;
    }
    match host.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(ip)) => {
            ip.is_loopback() || ip.is_private() || ip.is_link_local() || ip.is_unspecified()
        }
        Ok(std::net::IpAddr::V6(ip)) => {
            ip.is_loopback()
                || ip.is_unspecified()
                || (ip.segments()[0] & 0xfe00) == 0xfc00
                || (ip.segments()[0] & 0xffc0) == 0xfe80
        }
        Err(_) => false,
    }
}

/// Sniff an unlabeled body: text when the first 1 KiB has no NUL byte and is
/// valid UTF-8 (a multibyte character cut at the window edge is tolerated).
fn looks_like_text(bytes: &[u8]) -> bool {
    let head = &bytes[..bytes.len().min(1024)];
    if head.contains(&0) || head.starts_with(b"%PDF-") {
        return false;
    }
    match std::str::from_utf8(head) {
        Ok(_) => true,
        Err(e) => e.error_len().is_none() && head.len() - e.valid_up_to() < 4,
    }
}

fn looks_like_html(bytes: &[u8]) -> bool {
    let head = String::from_utf8_lossy(&bytes[..bytes.len().min(512)]).to_ascii_lowercase();
    head.contains("<html") || head.contains("<!doctype html")
}

/// Jina Reader fetches and renders the page on its side and returns markdown.
/// It sees the URL, so `websearch.fetch_reader_fallback = false` turns it off.
async fn fetch_reader(
    client: &reqwest::Client,
    base: &str,
    url: &str,
    timeout: Duration,
) -> Result<Page> {
    let response = client
        .get(format!("{base}{url}"))
        .header(reqwest::header::ACCEPT, "text/plain")
        .timeout(timeout.max(Duration::from_secs(45)))
        .send()
        .await
        .map_err(|e| anyhow!(describe_error(&e)))?;
    let status = response.status();
    if !status.is_success() {
        return Err(anyhow!("reader HTTP error: {status}"));
    }
    let body = response
        .text()
        .await
        .map_err(|e| anyhow!(describe_error(&e)))?;
    parse_reader_body(url, &body).ok_or_else(|| anyhow!("reader returned no readable text"))
}

/// Reader replies read `Title: ..\nURL Source: ..\n..\nMarkdown Content:\n<body>`.
fn parse_reader_body(url: &str, body: &str) -> Option<Page> {
    let (head, content) = body.split_once("Markdown Content:")?;
    let content = content.trim();
    if content.chars().count() < THIN_PAGE_CHARS / 2 {
        return None;
    }
    let field = |name: &str| {
        head.lines()
            .find_map(|l| l.strip_prefix(name))
            .map(|v| v.trim().to_string())
    };
    Some(Page {
        url: url.to_string(),
        title: field("Title:").unwrap_or_default(),
        meta: field("Published Time:")
            .map(|p| format!("Published: {p}"))
            .unwrap_or_default(),
        content: content.to_string(),
        via: "r.jina.ai",
    })
}

struct Doc {
    title: String,
    meta: String,
    content: String,
}

/// Main article as markdown. Readability picks the article body (dropping nav,
/// ads, comments); a page it cannot find an article in is converted whole.
fn html_to_readable(html: &str, url: &str) -> Doc {
    let article = dom_smoothie::Readability::new(html, Some(url), None)
        .and_then(|mut r| r.parse())
        .ok()
        .filter(|a| a.text_content.trim().chars().count() >= THIN_PAGE_CHARS);
    if let Some(article) = article
        && let Ok(md) = markdown_converter().convert(&*article.content)
        && md.trim().chars().count() >= THIN_PAGE_CHARS
    {
        let mut meta = Vec::new();
        if let Some(by) = article
            .byline
            .as_deref()
            .map(str::trim)
            .filter(|b| !b.is_empty())
        {
            meta.push(format!("By {by}"));
        }
        if let Some(date) = article.published_time.as_deref().filter(|d| !d.is_empty()) {
            meta.push(format!("Published: {date}"));
        }
        return Doc {
            title: article.title.trim().to_string(),
            meta: meta.join(" | "),
            content: tidy_markdown(&md),
        };
    }
    // No article (docs index, listing, app shell): whole page, same converter.
    let content = markdown_converter()
        .convert(html)
        .map(|md| tidy_markdown(&md))
        .unwrap_or_else(|_| html_to_markdown(html));
    Doc {
        title: html_title(html),
        meta: String::new(),
        content,
    }
}

fn html_to_text_doc(html: &str, _url: &str) -> Doc {
    Doc {
        title: html_title(html),
        meta: String::new(),
        content: html_to_text(html),
    }
}

fn markdown_converter() -> htmd::HtmlToMarkdown {
    htmd::HtmlToMarkdown::builder()
        .skip_tags(vec![
            "script", "style", "noscript", "svg", "iframe", "template", "head", "nav", "footer",
            "form",
        ])
        .build()
}

/// Long link targets and runs of blank lines cost context and carry nothing.
fn tidy_markdown(md: &str) -> String {
    let mut out = String::with_capacity(md.len());
    let mut blank = 0;
    for line in md.lines() {
        let line = line.trim_end();
        if line.is_empty() {
            blank += 1;
            if blank > 1 {
                continue;
            }
        } else {
            blank = 0;
        }
        out.push_str(&shorten_links(line));
        out.push('\n');
    }
    out.trim().to_string()
}

fn shorten_links(line: &str) -> String {
    static LINK: LazyLock<Option<regex::Regex>> =
        LazyLock::new(|| regex::Regex::new(r"\[([^\]]*)\]\(([^)\s]*)[^)]*\)").ok());
    let Some(re) = LINK.as_ref() else {
        return line.to_string();
    };
    re.replace_all(line, |c: &regex::Captures| render_link(&c[2], &c[1]))
        .into_owned()
}

fn html_title(html: &str) -> String {
    static TITLE: LazyLock<Option<regex::Regex>> =
        LazyLock::new(|| regex::Regex::new(r"(?is)<title[^>]*>(.*?)</title>").ok());
    TITLE
        .as_ref()
        .and_then(|re| re.captures(html))
        .map(|c| c[1].split_whitespace().collect::<Vec<_>>().join(" "))
        .unwrap_or_default()
}

mod html_regex {
    use regex::Regex;
    use std::sync::OnceLock;

    fn compile_regex(pattern: &str, label: &str) -> Option<Regex> {
        match Regex::new(pattern) {
            Ok(regex) => Some(regex),
            Err(err) => {
                crate::logging::warn(&format!(
                    "webfetch: failed to compile static regex {label}: {}",
                    err
                ));
                None
            }
        }
    }

    macro_rules! static_regex {
        ($name:ident, $pat:expr_2021) => {
            pub fn $name() -> Option<&'static Regex> {
                static RE: OnceLock<Option<Regex>> = OnceLock::new();
                RE.get_or_init(|| compile_regex($pat, stringify!($name)))
                    .as_ref()
            }
        };
    }

    static_regex!(script, r"(?is)<script[^>]*>.*?</script>");
    static_regex!(style, r"(?is)<style[^>]*>.*?</style>");
    // Match attribute values (which may themselves contain `>`) before falling
    // back to bare `>`-terminated content, so tags carrying JSON payloads such as
    // Parsoid's `data-mw` do not leak their contents into the output.
    static_regex!(
        tag,
        r#"(?s)</?[A-Za-z!/][^\s/>]*(?:\s+[^\s=/>]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]*))?)*\s*/?>"#
    );
    static_regex!(whitespace, r"\n\s*\n\s*\n");
    // Runs of empty markdown list items left behind after tag stripping.
    static_regex!(empty_bullets, r"(?m)^[ \t]*-[ \t]*$\n?");

    /// HTML elements whose content is non-prose by specification: navigation,
    /// complementary/tangential content, interactive controls, and embedded
    /// non-text resources. This is deliberately limited to elements whose *spec
    /// definition* excludes primary content, so it generalizes across sites
    /// rather than encoding any single site's markup.
    ///
    /// Notably excludes `<header>`, which commonly wraps the article `<h1>`,
    /// byline, and publication date, and `<footer>`, which can carry
    /// article-level attribution when nested inside `<article>`.
    const CHROME_TAGS: [&str; 10] = [
        "nav", "aside", "form", "noscript", "svg", "iframe", "template", "select", "dialog",
        "canvas",
    ];

    static CHROME: OnceLock<Vec<Regex>> = OnceLock::new();

    pub fn chrome() -> &'static [Regex] {
        CHROME.get_or_init(|| {
            CHROME_TAGS
                .iter()
                .filter_map(|tag| {
                    compile_regex(&format!(r"(?is)<{tag}\b[^>]*>.*?</{tag}\s*>"), "chrome")
                })
                .collect()
        })
    }
    static_regex!(link, r#"(?i)<a[^>]*href=["']([^"']+)["'][^>]*>([^<]*)</a>"#);
    static_regex!(strong, r"(?i)<(?:strong|b)>([^<]*)</(?:strong|b)>");
    static_regex!(em, r"(?i)<(?:em|i)>([^<]*)</(?:em|i)>");
    static_regex!(code, r"(?i)<code>([^<]*)</code>");
    static_regex!(pre_code, r"(?is)<pre[^>]*><code[^>]*>(.+?)</code></pre>");
    static_regex!(li, r"(?i)<li[^>]*>");
    // HTML comments frequently contain build metadata, conditional markup, and
    // commented-out blocks, none of which are rendered content.
    static_regex!(comment, r"(?s)<!--.*?-->");

    static H_OPEN: OnceLock<Option<[Regex; 6]>> = OnceLock::new();
    static H_CLOSE: OnceLock<Option<[Regex; 6]>> = OnceLock::new();

    pub fn h_open() -> Option<&'static [Regex; 6]> {
        H_OPEN
            .get_or_init(|| {
                let mut compiled = Vec::with_capacity(6);
                for i in 0..6 {
                    let pattern = format!(r"(?i)<h{}[^>]*>", i + 1);
                    compiled.push(compile_regex(&pattern, "heading open")?);
                }
                compiled.try_into().ok()
            })
            .as_ref()
    }

    pub fn h_close() -> Option<&'static [Regex; 6]> {
        H_CLOSE
            .get_or_init(|| {
                let mut compiled = Vec::with_capacity(6);
                for i in 0..6 {
                    let pattern = format!(r"(?i)</h{}>", i + 1);
                    compiled.push(compile_regex(&pattern, "heading close")?);
                }
                compiled.try_into().ok()
            })
            .as_ref()
    }
}

fn html_to_text(html: &str) -> String {
    let mut text = html.to_string();

    let (Some(script), Some(style), Some(tag), Some(whitespace)) = (
        html_regex::script(),
        html_regex::style(),
        html_regex::tag(),
        html_regex::whitespace(),
    ) else {
        return html.trim().to_string();
    };

    text = script.replace_all(&text, "").to_string();
    text = style.replace_all(&text, "").to_string();
    if let Some(comment) = html_regex::comment() {
        text = comment.replace_all(&text, "").to_string();
    }
    for re in html_regex::chrome() {
        text = re.replace_all(&text, "").to_string();
    }

    text = text.replace("<br>", "\n");
    text = text.replace("<br/>", "\n");
    text = text.replace("<br />", "\n");
    text = text.replace("</p>", "\n\n");
    text = text.replace("</div>", "\n");
    text = text.replace("</li>", "\n");
    text = text.replace("</tr>", "\n");

    text = tag.replace_all(&text, "").to_string();

    text = text.replace("&nbsp;", " ");
    text = text.replace("&lt;", "<");
    text = text.replace("&gt;", ">");
    text = text.replace("&amp;", "&");
    text = text.replace("&quot;", "\"");
    text = text.replace("&#39;", "'");

    text = whitespace.replace_all(&text, "\n\n").to_string();

    text.trim().to_string()
}

/// Render one anchor as markdown, dropping targets that cost more context than
/// they convey.
///
/// Three general cases, none specific to any site:
/// - Empty anchor text means the link is a bare icon or control. Emitting
///   `[](url)` conveys nothing, so the whole link is dropped.
/// - Overlong targets are encoded payloads rather than addresses; the anchor
///   text is kept and the target dropped.
/// - Pure in-page fragments (`#foo`) are navigation aids with no destination
///   content, so the text is kept and the target dropped.
fn render_link(href: &str, text: &str) -> String {
    let text = text.trim();
    if text.is_empty() {
        return String::new();
    }
    let href = href.trim();
    if href.is_empty() || href.starts_with('#') || href.chars().count() > MAX_URL_CHARS {
        return text.to_string();
    }
    format!("[{text}]({href})")
}

fn html_to_markdown(html: &str) -> String {
    let mut md = html.to_string();

    let (
        Some(script),
        Some(style),
        Some(link),
        Some(strong),
        Some(em),
        Some(code),
        Some(pre_code),
        Some(li),
        Some(tag),
        Some(whitespace),
    ) = (
        html_regex::script(),
        html_regex::style(),
        html_regex::link(),
        html_regex::strong(),
        html_regex::em(),
        html_regex::code(),
        html_regex::pre_code(),
        html_regex::li(),
        html_regex::tag(),
        html_regex::whitespace(),
    )
    else {
        return html.trim().to_string();
    };

    md = script.replace_all(&md, "").to_string();
    md = style.replace_all(&md, "").to_string();
    if let Some(comment) = html_regex::comment() {
        md = comment.replace_all(&md, "").to_string();
    }
    for re in html_regex::chrome() {
        md = re.replace_all(&md, "").to_string();
    }

    if let (Some(h_open), Some(h_close)) = (html_regex::h_open(), html_regex::h_close()) {
        for i in 0..6 {
            let prefix = "#".repeat(i + 1);
            md = h_open[i]
                .replace_all(&md, &format!("\n{} ", prefix))
                .to_string();
            md = h_close[i].replace_all(&md, "\n").to_string();
        }
    }

    md = link
        .replace_all(&md, |caps: &regex::Captures<'_>| {
            render_link(
                caps.get(1).map_or("", |m| m.as_str()),
                caps.get(2).map_or("", |m| m.as_str()),
            )
        })
        .to_string();
    md = strong.replace_all(&md, "**$1**").to_string();
    md = em.replace_all(&md, "*$1*").to_string();
    md = code.replace_all(&md, "`$1`").to_string();
    md = pre_code.replace_all(&md, "\n```\n$1\n```\n").to_string();
    md = li.replace_all(&md, "\n- ").to_string();

    md = md.replace("<br>", "\n");
    md = md.replace("<br/>", "\n");
    md = md.replace("<br />", "\n");
    md = md.replace("</p>", "\n\n");

    md = tag.replace_all(&md, "").to_string();

    md = md.replace("&nbsp;", " ");
    md = md.replace("&lt;", "<");
    md = md.replace("&gt;", ">");
    md = md.replace("&amp;", "&");
    md = md.replace("&quot;", "\"");
    md = md.replace("&#39;", "'");

    if let Some(empty_bullets) = html_regex::empty_bullets() {
        md = empty_bullets.replace_all(&md, "").to_string();
    }
    md = whitespace.replace_all(&md, "\n\n").to_string();

    md.trim().to_string()
}

#[cfg(test)]
#[path = "webfetch_web_tests.rs"]
mod web_tests;

#[cfg(test)]
#[path = "webfetch_corpus_tests.rs"]
mod corpus_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unlabeled_bodies_sniff_as_text_unless_binary() {
        assert!(looks_like_text(b"original"));
        assert!(looks_like_text(br#"{"ok": true}"#));
        assert!(looks_like_text("h\u{e9}llo w\u{f6}rld".as_bytes()));
        // A multibyte character cut at the 1 KiB window edge is still text.
        let mut cut = vec![b'a'; 1023];
        cut.extend_from_slice("\u{e9}".as_bytes());
        assert!(looks_like_text(&cut));
        assert!(!looks_like_text(b"%PDF-1.7 text"));
        assert!(!looks_like_text(b"\x89PNG\r\n\x1a\n\x00\x00"));
        assert!(!looks_like_text(&[0xff, 0xfe, 0xfd, 0xfc, 0xfb]));
    }

    #[test]
    fn strips_non_prose_elements() {
        let html = "<nav><a href='/x'>Menu</a></nav><p>Body text</p>\
                    <aside>Related</aside><form><select><option>Pick</option></select></form>";
        let md = html_to_markdown(html);
        assert!(md.contains("Body text"));
        assert!(!md.contains("Menu"), "nav should be dropped: {md}");
        assert!(!md.contains("Related"), "aside should be dropped: {md}");
        assert!(
            !md.contains("Pick"),
            "form controls should be dropped: {md}"
        );
    }

    #[test]
    fn keeps_article_header_and_footer_content() {
        // <header> usually holds the title/byline and <footer> can hold
        // article attribution, so neither is treated as chrome.
        let html = "<article><header><h1>Real Title</h1><p>By Author</p></header>\
                    <p>Body</p><footer>Published 2026</footer></article>";
        let md = html_to_markdown(html);
        for needle in ["Real Title", "By Author", "Body", "Published 2026"] {
            assert!(md.contains(needle), "{needle} missing from {md}");
        }
    }

    #[test]
    fn drops_empty_links_and_overlong_targets() {
        assert_eq!(render_link("https://example.com", ""), "");
        assert_eq!(render_link("#section", "Jump"), "Jump");
        let long = format!("https://example.com/?code={}", "a".repeat(MAX_URL_CHARS));
        assert_eq!(render_link(&long, "Run"), "Run");
        assert_eq!(
            render_link("https://example.com", "Home"),
            "[Home](https://example.com)"
        );
    }

    #[test]
    fn strips_html_comments() {
        let md = html_to_markdown("<p>Keep</p><!-- build:12345 drop me -->");
        assert!(md.contains("Keep"));
        assert!(!md.contains("drop me"), "comment retained: {md}");
    }

    #[test]
    fn does_not_leak_attributes_containing_angle_brackets() {
        // Parsoid-style tags embed JSON in attributes; a naive `<[^>]+>` regex
        // stops at the first `>` inside the value and dumps the rest as text.
        let html = r#"<span data-mw='{"wt":"[[a]] > [[b]]"}'>Visible</span>"#;
        let text = html_to_text(html);
        assert_eq!(text, "Visible");
    }
}
