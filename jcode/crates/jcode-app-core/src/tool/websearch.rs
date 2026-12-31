use super::{Tool, ToolContext, ToolOutput};
use crate::config::{CustomWebSearchConfig, CustomWebSearchMethod, WebSearchEngine};
use crate::sidecar::HostedSearchAvailability;
use anyhow::Result;
use async_trait::async_trait;
use serde::Deserialize;
use serde_json::{Value, json};

#[path = "websearch_deepseek.rs"]
mod deepseek;
#[path = "websearch_exa.rs"]
mod exa;
#[path = "websearch_hosted.rs"]
mod hosted;
#[path = "websearch_kagi.rs"]
mod kagi;

/// Web search using configured local HTTP backends.
pub struct WebSearchTool {
    client: reqwest::Client,
}

impl WebSearchTool {
    pub fn new() -> Self {
        Self {
            client: crate::provider::shared_http_client(),
        }
    }
}

#[derive(Deserialize)]
struct WebSearchInput {
    #[serde(default)]
    query: Option<String>,
    #[serde(default, deserialize_with = "null_as_default")]
    queries: Vec<String>,
    #[serde(default)]
    num_results: Option<usize>,
    #[serde(default)]
    recency: Option<Recency>,
    #[serde(default, deserialize_with = "null_as_default")]
    domains: Vec<String>,
    #[serde(default)]
    engine: Option<String>,
}

/// Models often send `null` for optional parameters they do not use.
fn null_as_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Default + Deserialize<'de>,
{
    Ok(Option::<T>::deserialize(deserializer)?.unwrap_or_default())
}

/// Only results published within this window.
#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
enum Recency {
    Day,
    Week,
    Month,
    Year,
}

impl Recency {
    fn days(self) -> i64 {
        match self {
            Self::Day => 1,
            Self::Week => 7,
            Self::Month => 30,
            Self::Year => 365,
        }
    }
}

/// Result filters. Engines that cannot apply one natively get `site:` terms
/// in the query, and every result is checked against the domains afterwards.
#[derive(Debug, Clone, Default)]
struct Filters {
    recency: Option<Recency>,
    /// Bare domains include, a leading `-` excludes.
    domains: Vec<String>,
}

impl Filters {
    fn new(recency: Option<Recency>, domains: &[String]) -> Self {
        let domains = domains
            .iter()
            .map(|d| {
                let d = d.trim();
                let (neg, rest) = d.strip_prefix('-').map_or((false, d), |r| (true, r));
                let host = rest
                    .trim_start_matches("https://")
                    .trim_start_matches("http://")
                    .trim_start_matches("www.")
                    .trim_end_matches('/');
                format!("{}{host}", if neg { "-" } else { "" })
            })
            .filter(|d| !d.trim_start_matches('-').is_empty())
            .collect();
        Self { recency, domains }
    }

    fn split_domains(&self) -> (Vec<&str>, Vec<&str>) {
        let include = self
            .domains
            .iter()
            .filter(|d| !d.starts_with('-'))
            .map(String::as_str);
        let exclude = self.domains.iter().filter_map(|d| d.strip_prefix('-'));
        (include.collect(), exclude.collect())
    }

    /// `site:a OR site:b -site:c` terms for engines without native filters.
    fn site_terms(&self) -> Vec<String> {
        let (include, exclude) = self.split_domains();
        let mut terms = Vec::new();
        match include.as_slice() {
            [] => {}
            [one] => terms.push(format!("site:{one}")),
            many => terms.push(format!(
                "({})",
                many.iter()
                    .map(|d| format!("site:{d}"))
                    .collect::<Vec<_>>()
                    .join(" OR ")
            )),
        }
        terms.extend(exclude.iter().map(|d| format!("-site:{d}")));
        terms
    }

    fn allows(&self, url: &str) -> bool {
        let Some(host) = reqwest::Url::parse(url).ok().and_then(|u| {
            u.host_str()
                .map(|h| h.trim_start_matches("www.").to_ascii_lowercase())
        }) else {
            return true;
        };
        let matches = |d: &str| host == d || host.ends_with(&format!(".{d}"));
        let (include, exclude) = self.split_domains();
        (include.is_empty() || include.iter().any(|d| matches(d)))
            && !exclude.iter().any(|d| matches(d))
    }
}

#[derive(Debug)]
struct SearchResult {
    title: String,
    url: String,
    snippet: String,
}

#[derive(Clone, Copy)]
struct BingSearchOptions<'a> {
    market: &'a str,
    configured_api_key: Option<&'a str>,
    api_key_env: &'a str,
}

struct BackendClients<'a> {
    custom: &'a reqwest::Client,
    kagi: &'a reqwest::Client,
}

/// Batches run this many queries at once.
const MAX_QUERIES: usize = 6;

#[async_trait]
impl Tool for WebSearchTool {
    fn name(&self) -> &str {
        "websearch"
    }

    fn concurrency_safety(&self) -> jcode_tool_core::ConcurrencySafety {
        jcode_tool_core::ConcurrencySafety::Parallel
    }

    fn description(&self) -> &str {
        jcode_message_types::provider_native::LOCAL_WEBSEARCH_DESCRIPTION
    }

    fn parameters_schema(&self) -> Value {
        let credentials = EngineCredentials::detect(&crate::config::config().websearch);
        json!({
            "type": "object",
            "properties": {
                "intent": super::intent_schema_property(),
                "query": {
                    "type": "string",
                    "description": "Search query."
                },
                "queries": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Several queries run in parallel (max 6), instead of query."
                },
                "num_results": {
                    "type": "integer",
                    "description": "Results per query (default 8, max 20)."
                },
                "recency": {
                    "type": "string",
                    "enum": ["day", "week", "month", "year"],
                    "description": "Only results published within this window."
                },
                "domains": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Limit to these domains; prefix with - to exclude (e.g. [\"github.com\", \"-reddit.com\"])."
                },
                "engine": {
                    "type": "string",
                    "enum": selectable_engine_names(&credentials),
                    "description": "Run this search on one engine instead of the configured default. Provider-hosted engines (openai, anthropic, deepseek) are listed only when this machine has their login or API key."
                }
            }
        })
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        use super::session_http::{self, Profile};
        let params: WebSearchInput = serde_json::from_value(input)?;
        let mut queries: Vec<String> = params
            .query
            .into_iter()
            .chain(params.queries)
            .map(|q| q.trim().to_string())
            .filter(|q| !q.is_empty())
            .collect();
        queries.dedup();
        if queries.is_empty() {
            return Err(anyhow::anyhow!("websearch needs a query or queries"));
        }
        queries.truncate(MAX_QUERIES);
        let num_results = params.num_results.unwrap_or(8).clamp(1, 20);
        let filters = Filters::new(params.recency, &params.domains);

        let config = crate::config::config();
        let credentials = EngineCredentials::detect(&config.websearch);
        let requested =
            requested_engine(params.engine.as_deref(), &config.websearch, &credentials)?;
        let route = match requested {
            Some(engine) => route_for_engine(engine),
            None => routed_engines(&config.websearch, &credentials),
        };
        let engines = route.engines();
        if engines.is_empty() {
            return Err(anyhow::anyhow!(
                "no web search engine can run: {}",
                route.skip_notes(&config.websearch, &credentials).join("; ")
            ));
        }
        let steps = route.steps.clone();
        let fallback_names = fallback_engine_names(&credentials).join(", ");
        // A per-call engine choice is deliberate: do not point at config fallbacks.
        let fallback_advice = (requested.is_none()).then(|| {
            if route.skip_notes(&config.websearch, &credentials).is_empty() {
                format!(
                    "no fallback engine is configured: add one to [websearch] fallback_engines ({fallback_names})"
                )
            } else {
                format!(
                    "no other configured engine can run: add one to [websearch] fallback_engines ({fallback_names})"
                )
            }
        });

        let mut profiles = vec![Profile::Shared];
        if engines.contains(&WebSearchEngine::Custom) {
            profiles.push(Profile::Custom);
        }
        if engines.contains(&WebSearchEngine::Kagi) {
            profiles.push(Profile::Kagi);
        }
        let clients = session_http::clients(&ctx.session_id, &profiles)?;
        let tool = Self {
            client: clients[0].clone(),
        };
        let custom_client = &clients[profiles
            .iter()
            .position(|p| *p == Profile::Custom)
            .unwrap_or(0)];
        let kagi_client = &clients[profiles
            .iter()
            .position(|p| *p == Profile::Kagi)
            .unwrap_or(0)];
        let market = &config.websearch.bing_market;
        let run = |query: &str| {
            let query = query.to_string();
            let steps = steps.clone();
            let engines_len = steps
                .iter()
                .filter(|step| matches!(step, RouteStep::Run(_)))
                .count();
            let filters = filters.clone();
            let fallback_advice = fallback_advice.clone();
            let tool = &tool;
            async move {
                let mut last_error = None;
                // Why earlier engines did not answer, so a fallback is never silent.
                let mut skipped: Vec<String> = Vec::new();
                let mut attempted = 0;
                for step in steps {
                    let engine = match step {
                        RouteStep::Skipped(_) => {
                            if let Some(note) =
                                EngineRoute::skip_note(step, &config.websearch, &credentials)
                            {
                                skipped.push(note);
                            }
                            continue;
                        }
                        RouteStep::Run(engine) => engine,
                    };
                    let allow_bing_api = attempted == 0;
                    attempted += 1;
                    match tool
                        .search_with_engine(
                            BackendClients {
                                custom: custom_client,
                                kagi: kagi_client,
                            },
                            engine,
                            &query,
                            num_results,
                            &filters,
                            BingSearchOptions {
                                market,
                                configured_api_key: config.websearch.bing_api_key.as_deref(),
                                api_key_env: &config.websearch.bing_api_key_env,
                            },
                            allow_bing_api,
                        )
                        .await
                    {
                        Ok(found) => {
                            let found: Vec<_> = found
                                .into_iter()
                                .filter(|r| filters.allows(&r.url))
                                .collect();
                            if !found.is_empty() {
                                let note = (!skipped.is_empty()).then(|| {
                                    format!(
                                        "Note: {}; these results come from {}.",
                                        skipped.join("; "),
                                        engine.as_str()
                                    )
                                });
                                return Ok((found, note));
                            }
                            skipped.push(format!("{} returned no results", engine.as_str()));
                        }
                        Err(err) => {
                            skipped.push(format!(
                                "{} failed ({})",
                                engine.as_str(),
                                one_line(&err)
                            ));
                            last_error = Some(err);
                        }
                    }
                }
                match last_error {
                    Some(err) if engines_len == 1 => match fallback_advice.clone() {
                        Some(advice) => Err(err.context(format!(
                            "{}; {}",
                            skipped.join("; "),
                            advice
                        ))),
                        None => Err(err),
                    },
                    Some(err) => Err(err),
                    None => Ok((Vec::new(), None)),
                }
            }
        };
        let outcomes = futures::future::join_all(queries.iter().map(|q| run(q))).await;

        if queries.len() == 1 {
            return match outcomes.into_iter().next().expect("one query") {
                Ok((results, note)) => Ok(ToolOutput::new(format_results(
                    &queries[0],
                    &results,
                    note.as_deref(),
                    false,
                ))),
                Err(err) => Err(err),
            };
        }
        if outcomes.iter().all(Result::is_err) {
            return Err(outcomes
                .into_iter()
                .find_map(Result::err)
                .expect("all failed"));
        }
        let mut output = String::new();
        for (query, outcome) in queries.iter().zip(outcomes) {
            match outcome {
                Ok((results, note)) => {
                    output.push_str(&format_results(query, &results, note.as_deref(), true))
                }
                Err(err) => output.push_str(&format!("## {query}\n\nSearch failed: {err}\n\n")),
            }
        }
        Ok(ToolOutput::new(output))
    }
}

fn one_line(err: &anyhow::Error) -> String {
    let text = err
        .to_string()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    match text.char_indices().nth(160) {
        Some((end, _)) => format!("{}...", &text[..end]),
        None => text,
    }
}

fn format_results(
    query: &str,
    results: &[SearchResult],
    note: Option<&str>,
    batch: bool,
) -> String {
    let mut output = if batch {
        format!("## {query}\n\n")
    } else {
        format!("Search results for: {query}\n\n")
    };
    if let Some(note) = note {
        output.push_str(note);
        output.push_str("\n\n");
    }
    if results.is_empty() {
        output.push_str(&format!("No results found for: {query}\n\n"));
        return output;
    }
    for (i, result) in results.iter().enumerate() {
        output.push_str(&format!("{}. **{}**\n", i + 1, result.title));
        // A hosted-search answer has no URL of its own.
        if !result.url.is_empty() {
            output.push_str(&format!("   {}\n", result.url));
        }
        if !result.snippet.is_empty() {
            output.push_str(&format!("   {}\n", result.snippet));
        }
        output.push('\n');
    }
    output
}

impl WebSearchTool {
    async fn search_with_engine(
        &self,
        clients: BackendClients<'_>,
        engine: WebSearchEngine,
        query: &str,
        num_results: usize,
        filters: &Filters,
        bing: BingSearchOptions<'_>,
        allow_bing_api: bool,
    ) -> Result<Vec<SearchResult>> {
        // Engines without native domain filters take `site:` terms in the query.
        let with_sites = std::iter::once(query.to_string())
            .chain(filters.site_terms())
            .collect::<Vec<_>>()
            .join(" ");
        let query = if matches!(
            engine,
            WebSearchEngine::Exa
                | WebSearchEngine::Deepseek
                | WebSearchEngine::Custom
                | WebSearchEngine::Kagi
                | WebSearchEngine::Openai
                | WebSearchEngine::Anthropic
        ) {
            query
        } else {
            with_sites.as_str()
        };
        match engine {
            WebSearchEngine::Exa => {
                let key_env = &crate::config::config().websearch.exa_api_key_env;
                exa::search(&self.client, query, num_results, filters, key_env).await
            }
            WebSearchEngine::Deepseek => {
                let key_env = &crate::config::config().websearch.deepseek_api_key_env;
                deepseek::search(&self.client, query, num_results, filters, key_env).await
            }
            WebSearchEngine::Openai => {
                hosted::search(
                    &self.client,
                    hosted::Provider::Openai,
                    query,
                    num_results,
                    filters,
                )
                .await
            }
            WebSearchEngine::Anthropic => {
                hosted::search(
                    &self.client,
                    hosted::Provider::Anthropic,
                    query,
                    num_results,
                    filters,
                )
                .await
            }
            WebSearchEngine::Duckduckgo => {
                self.search_duckduckgo(query, num_results, filters).await
            }
            WebSearchEngine::Bing => {
                self.search_bing(query, num_results, bing, allow_bing_api)
                    .await
            }
            WebSearchEngine::Searxng => self.search_searxng(query, num_results, filters).await,
            WebSearchEngine::Kagi => {
                let config = crate::config::config();
                kagi::search(
                    clients.kagi,
                    query,
                    num_results,
                    &config.websearch.kagi_api_key_env,
                )
                .await
            }
            WebSearchEngine::Custom => {
                let config = crate::config::config();
                let custom = config.websearch.custom.as_ref().ok_or_else(|| {
                    anyhow::anyhow!("Custom search requires [websearch.custom] configuration")
                })?;
                search_custom_with_client(clients.custom, custom, query, num_results).await
            }
            // Provider-native search never reaches the local tool: engine order
            // filters it out. Kept for exhaustiveness.
            WebSearchEngine::Native => Ok(Vec::new()),
        }
    }

    async fn search_duckduckgo(
        &self,
        query: &str,
        num_results: usize,
        filters: &Filters,
    ) -> Result<Vec<SearchResult>> {
        let date = match filters.recency {
            Some(Recency::Day) => "d",
            Some(Recency::Week) => "w",
            Some(Recency::Month) => "m",
            Some(Recency::Year) => "y",
            None => "",
        };
        // DuckDuckGo's HTML endpoint now serves an anti-bot "anomaly" challenge
        // (HTTP 202, no results) for plain GET requests. Submitting the query as
        // a POST form, the same way the real HTML page does, still returns the
        // standard results markup with a 200.
        let response = self
            .client
            .post("https://html.duckduckgo.com/html/")
            .header(
                reqwest::header::USER_AGENT,
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            )
            .header(reqwest::header::ACCEPT, "text/html,application/xhtml+xml")
            .header(
                reqwest::header::CONTENT_TYPE,
                "application/x-www-form-urlencoded",
            )
            .form(&[("q", query), ("kl", "us-en"), ("df", date)])
            .send()
            .await
            .map_err(super::session_http::transport_error)?;

        if !response.status().is_success() {
            return Err(anyhow::anyhow!(
                "Search failed with status: {}",
                response.status()
            ));
        }

        let body = response
            .text()
            .await
            .map_err(super::session_http::transport_error)?;
        let results = parse_ddg_results(&body, num_results);
        if results.is_empty()
            && let Some(reason) = detect_anti_bot_page(&body)
        {
            return Err(anyhow::anyhow!(
                "DuckDuckGo served an anti-bot challenge page ({reason}) instead of \
                 results. This is commonly caused by TLS fingerprinting or IP \
                 reputation on Linux. Falling back to another engine if configured."
            ));
        }

        Ok(results)
    }

    async fn search_bing(
        &self,
        query: &str,
        num_results: usize,
        options: BingSearchOptions<'_>,
        allow_api: bool,
    ) -> Result<Vec<SearchResult>> {
        if allow_api {
            if let Some(api_key) = options
                .configured_api_key
                .filter(|key| !key.trim().is_empty())
            {
                return self
                    .search_bing_api(query, num_results, options.market, api_key)
                    .await;
            }
            if let Ok(api_key) = std::env::var(options.api_key_env)
                && !api_key.trim().is_empty()
            {
                return self
                    .search_bing_api(query, num_results, options.market, &api_key)
                    .await;
            }
        }

        self.search_bing_html(query, num_results, options.market)
            .await
    }

    async fn search_bing_api(
        &self,
        query: &str,
        num_results: usize,
        market: &str,
        api_key: &str,
    ) -> Result<Vec<SearchResult>> {
        let response = self
            .client
            .get("https://api.bing.microsoft.com/v7.0/search")
            .query(&[
                ("q", query),
                ("count", &num_results.to_string()),
                ("mkt", market),
            ])
            .header("Ocp-Apim-Subscription-Key", api_key)
            .send()
            .await
            .map_err(super::session_http::transport_error)?;

        if !response.status().is_success() {
            return Err(anyhow::anyhow!(
                "Bing API search failed with status: {}",
                response.status()
            ));
        }

        Ok(parse_bing_api_results(
            response
                .json()
                .await
                .map_err(super::session_http::transport_error)?,
            num_results,
        ))
    }

    async fn search_bing_html(
        &self,
        query: &str,
        num_results: usize,
        market: &str,
    ) -> Result<Vec<SearchResult>> {
        let url = format!(
            "https://www.bing.com/search?q={}&mkt={}",
            urlencoding::encode(query),
            urlencoding::encode(market)
        );

        let response = self
            .client
            .get(&url)
            .header(
                reqwest::header::USER_AGENT,
                "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36",
            )
            .send()
            .await
            .map_err(super::session_http::transport_error)?;

        if !response.status().is_success() {
            return Err(anyhow::anyhow!(
                "Bing search failed with status: {}",
                response.status()
            ));
        }

        let body = response
            .text()
            .await
            .map_err(super::session_http::transport_error)?;
        let results = parse_bing_html_results(&body, num_results);
        if results.is_empty()
            && let Some(reason) = detect_anti_bot_page(&body)
        {
            return Err(anyhow::anyhow!(
                "Bing served an anti-bot challenge page ({reason}) instead of results."
            ));
        }

        Ok(results)
    }

    /// Query a user-configured SearXNG instance via its JSON API. SearXNG is a
    /// self-hostable metasearch engine; because the request goes to an instance
    /// the user controls (or a public one they trust), it sidesteps the TLS
    /// fingerprinting / IP-reputation blocks that DuckDuckGo and Bing apply to
    /// scraped requests on some hosts (see issue #270).
    async fn search_searxng(
        &self,
        query: &str,
        num_results: usize,
        filters: &Filters,
    ) -> Result<Vec<SearchResult>> {
        let config = crate::config::config();
        let base = config
            .websearch
            .searxng_url
            .as_deref()
            .filter(|u| !u.trim().is_empty())
            .map(|u| u.to_string())
            .or_else(|| {
                match std::env::var(&config.websearch.searxng_url_env) {
                    Ok(url) => Some(url).filter(|u| !u.trim().is_empty()),
                    Err(std::env::VarError::NotPresent) => None,
                    Err(std::env::VarError::NotUnicode(_)) => {
                        // Report the configuration problem, not its potentially secret bytes.
                        crate::logging::warn(
                            "SearXNG URL environment variable is not valid Unicode",
                        );
                        None
                    }
                }
            })
            .ok_or_else(|| {
                anyhow::anyhow!(
                    "SearXNG engine selected but no instance URL configured. Set \
                     `websearch.searxng_url` in your config or the {} environment \
                     variable to a SearXNG base URL (e.g. https://searx.example.org).",
                    config.websearch.searxng_url_env
                )
            })?;

        let time_range: Vec<(&str, &str)> = filters
            .recency
            .map(|r| match r {
                Recency::Day => "day",
                Recency::Week => "week",
                Recency::Month => "month",
                Recency::Year => "year",
            })
            .map(|r| ("time_range", r))
            .into_iter()
            .collect();
        let endpoint = format!("{}/search", base.trim_end_matches('/'));
        let response = self
            .client
            .get(&endpoint)
            .query(&[("q", query), ("format", "json")])
            .query(&time_range)
            .header(
                reqwest::header::USER_AGENT,
                "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36",
            )
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(super::session_http::transport_error)?;

        if !response.status().is_success() {
            return Err(anyhow::anyhow!(
                "SearXNG search failed with status {} (endpoint: {endpoint}). \
                 Ensure the instance has the JSON format enabled in its settings.",
                response.status()
            ));
        }

        let parsed: SearxngResponse = response.json().await.map_err(|_| {
            anyhow::anyhow!(
                "SearXNG returned a non-JSON response. The instance may have \
                 the JSON format disabled; enable `formats: [html, json]` in its settings."
            )
        })?;

        Ok(parse_searxng_results(parsed, num_results))
    }
}

fn validate_custom(config: &CustomWebSearchConfig) -> Result<reqwest::Url> {
    let url = reqwest::Url::parse(&config.endpoint)
        .map_err(|_| anyhow::anyhow!("Custom search endpoint must be an absolute HTTP(S) URL"))?;
    anyhow::ensure!(
        matches!(url.scheme(), "http" | "https") && url.host_str().is_some(),
        "Custom search endpoint must be an absolute HTTP(S) URL"
    );
    anyhow::ensure!(
        url.username().is_empty() && url.password().is_none(),
        "Custom search endpoint must not contain userinfo; use headers or header_env"
    );
    anyhow::ensure!(
        url.fragment().is_none(),
        "Custom search endpoint must not contain a fragment"
    );
    anyhow::ensure!(
        !config.query_param.trim().is_empty(),
        "Custom search query_param must not be empty"
    );
    if let Some(count) = &config.count_param {
        anyhow::ensure!(
            !count.trim().is_empty() && count != &config.query_param,
            "Custom search count_param must be nonempty and different from query_param"
        );
    }
    anyhow::ensure!(
        config.body.is_object(),
        "Custom search body must be a JSON object"
    );
    for (name, pointer) in [
        ("results_pointer", &config.results_pointer),
        ("title_pointer", &config.title_pointer),
        ("url_pointer", &config.url_pointer),
        ("snippet_pointer", &config.snippet_pointer),
    ] {
        let mut chars = pointer.chars();
        let mut valid = pointer.is_empty() || pointer.starts_with('/');
        while let Some(c) = chars.next() {
            if c == '~' && !matches!(chars.next(), Some('0' | '1')) {
                valid = false;
            }
        }
        anyhow::ensure!(valid, "Custom search {name} must be a valid JSON pointer");
    }
    Ok(url)
}

fn custom_request(
    client: &reqwest::Client,
    config: &CustomWebSearchConfig,
    query: &str,
    count: usize,
    env: impl Fn(&str) -> Option<String>,
) -> Result<reqwest::Request> {
    use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
    let mut url = validate_custom(config)?;
    let mut params = config.params.clone();
    let mut body = config.body.clone();
    match config.method {
        CustomWebSearchMethod::Get => {
            params.insert(config.query_param.clone(), query.into());
            if let Some(name) = &config.count_param {
                params.insert(name.clone(), count.to_string());
            }
        }
        CustomWebSearchMethod::Post => {
            body[&config.query_param] = json!(query);
            if let Some(name) = &config.count_param {
                body[name] = json!(count);
            }
        }
    }
    // Configured parameters replace endpoint query keys, rather than producing
    // ambiguous duplicate keys. Preserve other endpoint parameters.
    let existing: Vec<(String, String)> = url
        .query_pairs()
        .filter(|(k, _)| !params.contains_key(k.as_ref()))
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    url.set_query(None);
    if !existing.is_empty() || !params.is_empty() {
        url.query_pairs_mut()
            .extend_pairs(existing)
            .extend_pairs(params);
    }
    let mut headers = HeaderMap::new();
    for (name, value) in &config.headers {
        let name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| {
            anyhow::anyhow!("Custom search headers contains an invalid header name")
        })?;
        let mut value = HeaderValue::from_str(value).map_err(|_| {
            anyhow::anyhow!("Custom search headers contains an invalid header value")
        })?;
        value.set_sensitive(true);
        headers.insert(name, value);
    }
    for (name, variable) in &config.header_env {
        let name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| {
            anyhow::anyhow!("Custom search header_env contains an invalid header name")
        })?;
        anyhow::ensure!(
            !variable.is_empty() && !variable.contains(['=', '\0']),
            "Custom search header_env contains an invalid environment variable name"
        );
        let value = env(variable)
            .filter(|v| !v.trim().is_empty())
            .ok_or_else(|| {
                anyhow::anyhow!("Custom search header_env variable {variable} is missing or empty")
            })?;
        let mut value = HeaderValue::from_str(&value).map_err(|_| {
            anyhow::anyhow!("Custom search header_env contains an invalid header value")
        })?;
        value.set_sensitive(true);
        headers.insert(name, value);
    }
    let builder = match config.method {
        CustomWebSearchMethod::Get => client.get(url),
        CustomWebSearchMethod::Post => client.post(url).json(&body),
    };
    builder
        .headers(headers)
        .build()
        .map_err(|e| anyhow::anyhow!("Custom search request failed: {}", e.without_url()))
}

#[cfg(test)]
async fn search_custom(
    config: &CustomWebSearchConfig,
    query: &str,
    count: usize,
) -> Result<Vec<SearchResult>> {
    let client = super::session_http::client("", super::session_http::Profile::Custom)?;
    search_custom_with_client(&client, config, query, count).await
}

async fn search_custom_with_client(
    client: &reqwest::Client,
    config: &CustomWebSearchConfig,
    query: &str,
    count: usize,
) -> Result<Vec<SearchResult>> {
    // The selected profile preserves the no-redirect policy and 30s timeout.
    let request = custom_request(client, config, query, count, |name| {
        match std::env::var(name) {
            Ok(value) => Some(value),
            Err(error) => {
                // The request builder returns the missing-credential error to the
                // caller. Record why resolution failed without exposing credentials.
                let reason = match error {
                    std::env::VarError::NotPresent => "not set",
                    std::env::VarError::NotUnicode(_) => "not valid Unicode",
                };
                crate::logging::warn(&format!(
                    "Custom search credential variable {name} is {reason}"
                ));
                None
            }
        }
    })?;
    let response = client
        .execute(request)
        .await
        .map_err(super::session_http::transport_error)?;
    anyhow::ensure!(
        response.status().is_success(),
        "Custom search failed with HTTP status {}",
        response.status()
    );
    let body: Value = response.json().await.map_err(|e| {
        anyhow::anyhow!(
            "Custom search response is not valid JSON: {}",
            e.without_url()
        )
    })?;
    parse_custom_results(&body, config, count)
}

fn parse_custom_results(
    body: &Value,
    config: &CustomWebSearchConfig,
    count: usize,
) -> Result<Vec<SearchResult>> {
    let items = body
        .pointer(&config.results_pointer)
        .and_then(Value::as_array)
        .ok_or_else(|| {
            anyhow::anyhow!("Custom search results_pointer must resolve to a JSON array")
        })?;
    Ok(items
        .iter()
        .filter_map(|item| {
            let url = item.pointer(&config.url_pointer)?.as_str()?.trim();
            if url.is_empty() {
                return None;
            }
            let title = item
                .pointer(&config.title_pointer)
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(url);
            let snippet = item
                .pointer(&config.snippet_pointer)
                .and_then(Value::as_str)
                .unwrap_or_default();
            Some(SearchResult {
                title: title.into(),
                url: url.into(),
                snippet: snippet.into(),
            })
        })
        .take(count)
        .collect())
}

/// Map a parsed SearXNG JSON response to `SearchResult`s, dropping entries with
/// empty URLs and capping to `num_results`.
fn parse_searxng_results(response: SearxngResponse, num_results: usize) -> Vec<SearchResult> {
    response
        .results
        .into_iter()
        .filter(|r| !r.url.trim().is_empty())
        .take(num_results)
        .map(|r| SearchResult {
            title: if r.title.trim().is_empty() {
                r.url.clone()
            } else {
                r.title
            },
            url: r.url,
            snippet: r.content.unwrap_or_default(),
        })
        .collect()
}

mod search_regex {
    use regex::Regex;
    use std::sync::OnceLock;

    fn compile_regex(pattern: &str, label: &str) -> Option<Regex> {
        match Regex::new(pattern) {
            Ok(regex) => Some(regex),
            Err(err) => {
                crate::logging::warn(&format!(
                    "websearch: failed to compile static regex {label}: {}",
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

    static_regex!(
        result_link,
        r#"(?s)<a[^>]*class="result__a"[^>]*href="([^"]*)"[^>]*>(.*?)</a>"#
    );
    static_regex!(
        result_snippet,
        r#"(?s)<a[^>]*class="result__snippet"[^>]*>(.*?)</a>"#
    );
    static_regex!(tag, r"<[^>]+>");
    static_regex!(
        bing_result_block,
        r#"(?s)<li[^>]*class="[^"]*\bb_algo\b[^"]*"[^>]*>(.*?)</li>"#
    );
    static_regex!(
        bing_link,
        r#"(?s)<h2[^>]*>\s*<a[^>]*href="([^"]+)"[^>]*>(.*?)</a>\s*</h2>"#
    );
    static_regex!(
        bing_caption,
        r#"(?s)<div[^>]*class="[^"]*\bb_caption\b[^"]*"[^>]*>.*?<p[^>]*>(.*?)</p>"#
    );
}

#[derive(Deserialize)]
struct SearxngResponse {
    #[serde(default)]
    results: Vec<SearxngResult>,
}

#[derive(Deserialize)]
struct SearxngResult {
    #[serde(default)]
    title: String,
    #[serde(default)]
    url: String,
    #[serde(default)]
    content: Option<String>,
}

#[derive(Deserialize)]
struct BingApiResponse {
    #[serde(rename = "webPages")]
    web_pages: Option<BingWebPages>,
}

#[derive(Deserialize)]
struct BingWebPages {
    value: Vec<BingWebPage>,
}

#[derive(Deserialize)]
struct BingWebPage {
    name: String,
    url: String,
    #[serde(default)]
    snippet: String,
}

fn parse_bing_api_results(response: BingApiResponse, max_results: usize) -> Vec<SearchResult> {
    response
        .web_pages
        .map(|pages| {
            pages
                .value
                .into_iter()
                .take(max_results)
                .map(|page| SearchResult {
                    title: page.name,
                    url: page.url,
                    snippet: page.snippet,
                })
                .collect()
        })
        .unwrap_or_default()
}

fn parse_bing_html_results(html: &str, max_results: usize) -> Vec<SearchResult> {
    let mut results = Vec::new();
    let (Some(block_re), Some(link_re), Some(caption_re), Some(tag_re)) = (
        search_regex::bing_result_block(),
        search_regex::bing_link(),
        search_regex::bing_caption(),
        search_regex::tag(),
    ) else {
        return results;
    };

    for block in block_re.captures_iter(html) {
        if results.len() >= max_results {
            break;
        }
        let Some(link) = link_re.captures(&block[1]) else {
            continue;
        };
        let url = html_decode(&link[1]);
        if !url.starts_with("http") || url.contains("bing.com") {
            continue;
        }
        let title = html_decode(&tag_re.replace_all(&link[2], ""));
        let snippet = caption_re
            .captures(&block[1])
            .map(|cap| html_decode(&tag_re.replace_all(&cap[1], "")))
            .unwrap_or_default();
        results.push(SearchResult {
            title,
            url,
            snippet,
        });
    }

    results
}

fn parse_ddg_results(html: &str, max_results: usize) -> Vec<SearchResult> {
    let mut results = Vec::new();

    let (Some(result_link), Some(result_snippet), Some(tag)) = (
        search_regex::result_link(),
        search_regex::result_snippet(),
        search_regex::tag(),
    ) else {
        return results;
    };

    let links: Vec<_> = result_link.captures_iter(html).collect();
    let snippets: Vec<_> = result_snippet.captures_iter(html).collect();

    for (i, link_cap) in links.iter().enumerate() {
        if results.len() >= max_results {
            break;
        }

        let url = decode_ddg_url(&link_cap[1]);
        let title = html_decode(&tag.replace_all(&link_cap[2], ""));

        if !url.starts_with("http") || url.contains("duckduckgo.com") {
            continue;
        }

        let snippet = if i < snippets.len() {
            let raw = &snippets[i][1];
            html_decode(&tag.replace_all(raw, ""))
        } else {
            String::new()
        };

        results.push(SearchResult {
            title,
            url,
            snippet,
        });
    }

    results
}

/// Detect whether an HTML body is an anti-bot/captcha challenge rather than a
/// real results page. DuckDuckGo (and similar) serve these with HTTP 200, so a
/// successful status plus zero parsed results is ambiguous without this check.
///
/// Returns a short human-readable reason when a challenge page is detected.
fn detect_anti_bot_page(html: &str) -> Option<&'static str> {
    let lowered = html.to_ascii_lowercase();
    const MARKERS: &[(&str, &str)] = &[
        ("anomaly-modal", "anomaly challenge"),
        ("anomaly.js", "anomaly challenge"),
        ("dpn=1", "anomaly challenge"),
        ("captcha", "captcha"),
        ("g-recaptcha", "recaptcha"),
        ("are you a robot", "bot check"),
        ("unusual traffic", "bot check"),
        ("verify you are human", "human verification"),
        ("challenge-platform", "cloudflare challenge"),
        ("cf-challenge", "cloudflare challenge"),
    ];
    for (needle, reason) in MARKERS {
        if lowered.contains(needle) {
            return Some(reason);
        }
    }
    None
}

fn decode_ddg_url(url: &str) -> String {
    // DDG wraps URLs like //duckduckgo.com/l/?uddg=ACTUAL_URL&...
    if let Some(uddg_start) = url.find("uddg=") {
        let start = uddg_start + 5;
        let end = url[start..]
            .find('&')
            .map(|i| start + i)
            .unwrap_or(url.len());
        let encoded = &url[start..end];
        urlencoding::decode(encoded)
            .map(|s| s.to_string())
            .unwrap_or_else(|_| encoded.to_string())
    } else {
        url.to_string()
    }
}

fn html_decode(s: &str) -> String {
    s.replace("&nbsp;", " ")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&#x27;", "'")
        .replace("&apos;", "'")
        .trim()
        .to_string()
}

/// Engines the local tool tries, in order. `native` is provider-side and never
/// runs locally: when it is preferred (e.g. the active provider has no server
/// search), the local fallbacks run, defaulting to Exa alone. Other engines
/// only run when configured.
fn local_engine_order(
    preferred: WebSearchEngine,
    fallbacks: &[WebSearchEngine],
) -> Vec<WebSearchEngine> {
    let mut engines: Vec<WebSearchEngine> = std::iter::once(preferred)
        .chain(fallbacks.iter().copied())
        .filter(|engine| engine.is_local())
        .collect();
    if engines.is_empty() {
        engines = vec![WebSearchEngine::Exa];
    }
    let mut seen = std::collections::HashSet::new();
    engines.retain(|engine| seen.insert(*engine));
    engines
}

/// Credentials that let a provider-hosted engine run. A hosted engine without a
/// usable login or key is not offered as a route: it is dropped and reported.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct EngineCredentials {
    openai: HostedSearchAvailability,
    anthropic: HostedSearchAvailability,
    deepseek: HostedSearchAvailability,
}

impl EngineCredentials {
    /// Look up the logins and keys the provider-hosted engines need. A login the
    /// provider already refused counts as missing, not as available.
    fn detect(config: &crate::config::WebSearchConfig) -> Self {
        Self {
            openai: crate::sidecar::openai_search_availability(),
            anthropic: crate::sidecar::anthropic_search_availability(),
            deepseek: if deepseek::api_key(&config.deepseek_api_key_env).is_some() {
                HostedSearchAvailability::Ready
            } else {
                HostedSearchAvailability::Missing
            },
        }
    }

    /// Whether a credential for this engine is stored but unusable.
    fn availability(&self, engine: WebSearchEngine) -> HostedSearchAvailability {
        match engine {
            WebSearchEngine::Openai => self.openai,
            WebSearchEngine::Anthropic => self.anthropic,
            WebSearchEngine::Deepseek => self.deepseek,
            _ => HostedSearchAvailability::Ready,
        }
    }

    /// Provider-hosted engines need usable credentials; other engines never do.
    fn allows(&self, engine: WebSearchEngine) -> bool {
        self.availability(engine).is_ready()
    }
}

/// Why a hosted engine cannot run, worded for notes and errors.
fn credential_state_label(availability: HostedSearchAvailability) -> &'static str {
    match availability {
        HostedSearchAvailability::Expired => "login expired",
        HostedSearchAvailability::Missing => "no credentials",
        HostedSearchAvailability::Ready => "credentials ready",
    }
}

/// What the user must do before a hosted engine can run.
fn credential_hint(engine: WebSearchEngine, config: &crate::config::WebSearchConfig) -> String {
    match engine {
        WebSearchEngine::Openai => "run `jcode login --provider openai`".to_string(),
        WebSearchEngine::Anthropic => {
            "run `jcode login --provider claude` or set an Anthropic API key".to_string()
        }
        WebSearchEngine::Deepseek => format!(
            "set {} or put it in ~/.config/jcode/deepseek.env",
            config.deepseek_api_key_env
        ),
        _ => String::new(),
    }
}

/// One step of a request's engine plan.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RouteStep {
    Run(WebSearchEngine),
    /// Configured, but this machine has no credentials for it.
    Skipped(WebSearchEngine),
}

/// Ordered engine plan for a request. Steps stay in configured order so a
/// skipped engine is only reported when it would have been tried.
struct EngineRoute {
    steps: Vec<RouteStep>,
}

impl EngineRoute {
    /// Engines that can actually run, in order.
    fn engines(&self) -> Vec<WebSearchEngine> {
        self.steps
            .iter()
            .filter_map(|step| match step {
                RouteStep::Run(engine) => Some(*engine),
                RouteStep::Skipped(_) => None,
            })
            .collect()
    }

    /// Why a step was dropped, worded for the result note.
    fn skip_note(
        step: RouteStep,
        config: &crate::config::WebSearchConfig,
        credentials: &EngineCredentials,
    ) -> Option<String> {
        match step {
            RouteStep::Run(_) => None,
            RouteStep::Skipped(engine) => Some(format!(
                "{} skipped ({}: {})",
                engine.as_str(),
                credential_state_label(credentials.availability(engine)),
                credential_hint(engine, config)
            )),
        }
    }

    /// Every dropped engine, for the error when nothing can run.
    fn skip_notes(
        &self,
        config: &crate::config::WebSearchConfig,
        credentials: &EngineCredentials,
    ) -> Vec<String> {
        self.steps
            .iter()
            .filter_map(|step| Self::skip_note(*step, config, credentials))
            .collect()
    }
}

/// Engine order for a request. Like pi-web-access, the default is Exa with
/// the user's OpenAI login (ChatGPT or API key) as the fallback, so a failing
/// Exa never lands on a scraped engine. Any explicit `fallback_engines`, a
/// non-default `engine`, or `native_search = "never"` turns that off.
/// Provider-hosted engines without their login or key are skipped in place
/// instead of failing every query.
fn routed_engines(
    config: &crate::config::WebSearchConfig,
    credentials: &EngineCredentials,
) -> EngineRoute {
    let mut steps: Vec<RouteStep> = local_engine_order(config.engine, &config.fallback_engines)
        .into_iter()
        .map(|engine| {
            if credentials.allows(engine) {
                RouteStep::Run(engine)
            } else {
                RouteStep::Skipped(engine)
            }
        })
        .collect();
    if credentials.openai.is_ready()
        && steps == [RouteStep::Run(WebSearchEngine::Exa)]
        && config.fallback_engines.is_empty()
        && config.native_mode() != crate::config::NativeSearchMode::Never
    {
        steps.push(RouteStep::Run(WebSearchEngine::Openai));
    }
    EngineRoute { steps }
}

/// Engine the caller asked for with the per-call `engine` parameter. Unknown
/// names and engines this machine cannot run are errors, so a deliberate
/// choice never silently becomes another engine.
fn requested_engine(
    requested: Option<&str>,
    config: &crate::config::WebSearchConfig,
    credentials: &EngineCredentials,
) -> Result<Option<WebSearchEngine>> {
    let Some(raw) = requested.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    let selectable = selectable_engine_names(credentials).join(", ");
    let Some(engine) = WebSearchEngine::parse(raw) else {
        anyhow::bail!("unknown web search engine `{raw}`: use one of {selectable}");
    };
    if !engine.is_local() {
        anyhow::bail!(
            "`{}` is provider-native search, not an engine the websearch tool runs: use one of {selectable}",
            engine.as_str()
        );
    }
    if !credentials.allows(engine) {
        anyhow::bail!(
            "{} search {}: {}",
            engine.as_str(),
            match credentials.availability(engine) {
                HostedSearchAvailability::Expired => "login expired",
                _ => "needs credentials",
            },
            credential_hint(engine, config)
        );
    }
    Ok(Some(engine))
}

/// Route for a per-call engine choice: that engine alone, no configured
/// fallbacks, because the caller chose it on purpose.
fn route_for_engine(engine: WebSearchEngine) -> EngineRoute {
    EngineRoute {
        steps: vec![RouteStep::Run(engine)],
    }
}

/// Engine names the `engine` parameter may offer. Hosted engines appear only
/// when this machine has the credentials to run them.
fn selectable_engine_names(credentials: &EngineCredentials) -> Vec<&'static str> {
    let mut names = vec![WebSearchEngine::Exa.as_str()];
    names.extend(fallback_engine_names(credentials));
    names
}

/// Engines the "no fallback engine is configured" error may suggest. Hosted
/// engines only appear when this machine has a usable credential for them.
fn fallback_engine_names(credentials: &EngineCredentials) -> Vec<&'static str> {
    let mut names = Vec::new();
    if credentials.openai.is_ready() {
        names.push(WebSearchEngine::Openai.as_str());
    }
    if credentials.anthropic.is_ready() {
        names.push(WebSearchEngine::Anthropic.as_str());
    }
    if credentials.deepseek.is_ready() {
        names.push(WebSearchEngine::Deepseek.as_str());
    }
    names.extend([
        WebSearchEngine::Duckduckgo.as_str(),
        WebSearchEngine::Bing.as_str(),
        WebSearchEngine::Kagi.as_str(),
        WebSearchEngine::Searxng.as_str(),
        WebSearchEngine::Custom.as_str(),
    ]);
    names
}

#[cfg(test)]
#[path = "websearch_tests.rs"]
mod tests;
