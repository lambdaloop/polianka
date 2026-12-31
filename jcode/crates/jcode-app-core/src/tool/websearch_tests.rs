#[test]
fn kagi_engine_order_is_explicit_and_deduplicated() {
    assert_eq!(
        local_engine_order(WebSearchEngine::Kagi, &[]),
        vec![WebSearchEngine::Kagi]
    );
    assert_eq!(
        local_engine_order(
            WebSearchEngine::Kagi,
            &[WebSearchEngine::Bing, WebSearchEngine::Kagi]
        ),
        vec![WebSearchEngine::Kagi, WebSearchEngine::Bing]
    );
    assert_eq!(
        local_engine_order(WebSearchEngine::Duckduckgo, &[WebSearchEngine::Bing]),
        vec![WebSearchEngine::Duckduckgo, WebSearchEngine::Bing]
    );
    let defaults = crate::config::WebSearchConfig::default();
    assert_eq!(
        local_engine_order(defaults.engine, &defaults.fallback_engines),
        vec![WebSearchEngine::Exa]
    );
    assert_eq!(
        local_engine_order(WebSearchEngine::Exa, &[WebSearchEngine::Deepseek]),
        vec![WebSearchEngine::Exa, WebSearchEngine::Deepseek]
    );
}

#[test]
fn domain_filters_build_site_terms_and_check_urls() {
    let f = Filters::new(
        None,
        &[
            "https://www.GitHub.com/".into(),
            "-reddit.com".into(),
            " ".into(),
            "-".into(),
        ],
    );
    assert_eq!(f.site_terms(), vec!["site:GitHub.com", "-site:reddit.com"]);
    let f = Filters::new(
        None,
        &["a.test".into(), "b.test".into(), "-x.a.test".into()],
    );
    assert_eq!(f.site_terms()[0], "(site:a.test OR site:b.test)");
    assert!(f.allows("https://a.test/p"));
    assert!(f.allows("https://www.b.test/p"));
    assert!(f.allows("https://sub.a.test/p"));
    assert!(!f.allows("https://x.a.test/p"));
    assert!(!f.allows("https://other.test/p"));
    assert!(
        !f.allows("https://nota.test/p"),
        "suffix must match a label boundary"
    );
    assert!(Filters::default().allows("https://anything.test"));
}

#[test]
fn batch_input_accepts_queries_and_filters() {
    let input: WebSearchInput = serde_json::from_value(json!({
        "queries": ["a", "b"], "recency": "week", "domains": ["x.test"]
    }))
    .unwrap();
    assert_eq!(input.queries, vec!["a", "b"]);
    assert_eq!(input.recency, Some(Recency::Week));
    assert!(
        serde_json::from_value::<WebSearchInput>(json!({"query": "a", "recency": "decade"}))
            .is_err()
    );
}

#[test]
fn results_format_for_single_and_batched_queries() {
    let results = vec![SearchResult {
        title: "T".into(),
        url: "https://a.test".into(),
        snippet: "S".into(),
    }];
    assert_eq!(
        format_results("q", &results, None, false),
        "Search results for: q\n\n1. **T**\n   https://a.test\n   S\n\n"
    );
    assert!(format_results("q", &results, None, true).starts_with("## q\n\n1. **T**"));
    assert!(format_results("q", &[], None, false).contains("No results found for: q"));
}

#[test]
fn websearch_schema_exposes_search_and_filter_controls() {
    let schema = WebSearchTool::new().parameters_schema();
    let properties = schema["properties"].as_object().unwrap();
    let mut keys: Vec<_> = properties.keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(
        keys,
        vec![
            "domains",
            "engine",
            "intent",
            "num_results",
            "queries",
            "query",
            "recency"
        ]
    );
    assert!(schema.get("required").is_none());
    let engine = &properties["engine"];
    assert_eq!(engine["type"], "string");
    let options: Vec<_> = engine["enum"]
        .as_array()
        .unwrap()
        .iter()
        .map(|value| value.as_str().unwrap())
        .collect();
    for expected in ["exa", "duckduckgo", "bing", "kagi", "searxng", "custom"] {
        assert!(options.contains(&expected), "{options:?}");
    }
    assert!(!options.contains(&"native"), "{options:?}");
}

#[test]
fn websearch_ignores_unknown_overrides_but_reads_engine() {
    let input: WebSearchInput = serde_json::from_value(json!({
        "query": "rust",
        "num_results": 3,
        "engine": "deepseek",
        "bing_market": "en-US"
    }))
    .unwrap();
    assert_eq!(input.query.as_deref(), Some("rust"));
    assert_eq!(input.num_results, Some(3));
    assert_eq!(input.engine.as_deref(), Some("deepseek"));
}

fn custom_config() -> CustomWebSearchConfig {
    CustomWebSearchConfig {
        endpoint: "https://example.test/search?keep=yes&q=old".into(),
        count_param: Some("count".into()),
        ..Default::default()
    }
}

#[tokio::test]
async fn custom_search_uses_each_sessions_proxy_client() {
    use base64::Engine;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    for user in ["search-session-a", "search-session-b"] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let expected = base64::engine::general_purpose::STANDARD.encode(format!("{user}:secret"));
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut received = Vec::new();
            loop {
                let mut bytes = [0; 4096];
                let count = stream.read(&mut bytes).await.unwrap();
                assert!(count > 0);
                received.extend_from_slice(&bytes[..count]);
                if received.windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            let request = String::from_utf8(received).unwrap();
            assert!(request.starts_with("GET http://search.example.test/search?"));
            assert!(request.contains("q=proxy+query"));
            assert!(
                request
                    .to_lowercase()
                    .contains(&format!("proxy-authorization: Basic {expected}").to_lowercase())
            );
            let body = r#"{"results":[{"title":"Session routed","url":"https://result.test","snippet":"ok"}]}"#;
            stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        crate::session_env::set_session_env(
            user,
            std::collections::HashMap::from([
                (
                    "HTTP_PROXY".into(),
                    format!("http://{user}:secret@{address}"),
                ),
                ("NO_PROXY".into(), String::new()),
            ]),
        )
        .unwrap();
        let client =
            super::super::session_http::client(user, super::super::session_http::Profile::Custom)
                .unwrap();
        let mut config = custom_config();
        config.endpoint = "http://search.example.test/search".into();
        let results = search_custom_with_client(&client, &config, "proxy query", 1)
            .await
            .unwrap();
        assert_eq!(results[0].title, "Session routed");
        server.await.unwrap();
        crate::session_env::remove_session_env(user);
    }
}

#[test]
fn custom_get_encodes_query_and_resolves_env_headers() {
    let mut config = custom_config();
    config.params.insert("format".into(), "json".into());
    config.headers.insert("authorization".into(), "old".into());
    config
        .header_env
        .insert("Authorization".into(), "SEARCH_TOKEN".into());
    let request = custom_request(&reqwest::Client::new(), &config, "rust & c++", 3, |name| {
        assert_eq!(name, "SEARCH_TOKEN");
        Some("Bearer secret".into())
    })
    .unwrap();
    assert_eq!(request.method(), reqwest::Method::GET);
    let pairs: std::collections::BTreeMap<_, _> = request.url().query_pairs().collect();
    assert_eq!(pairs["q"], "rust & c++");
    assert_eq!(pairs["count"], "3");
    assert_eq!(pairs["keep"], "yes");
    assert_eq!(
        request
            .url()
            .query_pairs()
            .filter(|(k, _)| k == "q")
            .count(),
        1
    );
    assert!(request.url().as_str().contains("%26"));
    assert_eq!(request.headers()["authorization"], "Bearer secret");
    assert!(request.headers()["authorization"].is_sensitive());
}

#[test]
fn custom_post_merges_body_and_optional_count() {
    let mut config = custom_config();
    config.method = CustomWebSearchMethod::Post;
    config.query_param = "search".into();
    config.count_param = None;
    config.body = json!({"search": "old", "options": {"safe": true}});
    let request = custom_request(&reqwest::Client::new(), &config, "new", 4, |_| None).unwrap();
    assert_eq!(request.method(), reqwest::Method::POST);
    let body: Value = serde_json::from_slice(request.body().unwrap().as_bytes().unwrap()).unwrap();
    assert_eq!(body, json!({"search": "new", "options": {"safe": true}}));
    config.count_param = Some("limit".into());
    config.params.insert("static".into(), "yes".into());
    let request = custom_request(&reqwest::Client::new(), &config, "new", 4, |_| None).unwrap();
    let body: Value = serde_json::from_slice(request.body().unwrap().as_bytes().unwrap()).unwrap();
    assert_eq!(body["limit"], json!(4));
    assert!(
        request
            .url()
            .query_pairs()
            .any(|(k, v)| k == "static" && v == "yes")
    );
}

#[test]
fn custom_maps_nested_and_escaped_pointers() {
    let mut config = custom_config();
    config.results_pointer = "/data/hits".into();
    config.url_pointer = "/link/href".into();
    config.title_pointer = "/a~1b/~0title".into();
    let body = json!({"data": {"hits": [
        {"link": {"href": ""}},
        {"link": {"href": "https://one.test"}, "a/b": {"~title": "One"}},
        {"link": {"href": "https://two.test"}, "snippet": "Two"}
    ]}});
    let results = parse_custom_results(&body, &config, 2).unwrap();
    assert_eq!(results.len(), 2);
    assert_eq!(results[0].title, "One");
    assert_eq!(results[1].title, "https://two.test");
    assert_eq!(results[1].snippet, "Two");
    assert_eq!(parse_custom_results(&body, &config, 0).unwrap().len(), 0);
    assert!(parse_custom_results(&json!({}), &config, 2).is_err());
    config.results_pointer.clear();
    config.url_pointer = "/url".into();
    let results = parse_custom_results(
        &json!([{ "url": 7 }, { "url": null }, { "url": " " }, { "url": "https://root.test" }]),
        &config,
        2,
    )
    .unwrap();
    assert_eq!(results.len(), 1);
    assert_eq!(results[0].url, "https://root.test");
}

#[test]
fn custom_validation_errors_do_not_expose_credentials() {
    let client = reqwest::Client::new();
    let mut config = custom_config();
    config.endpoint = "https://user:secret@example.test".into();
    let error = custom_request(&client, &config, "q", 1, |_| None)
        .unwrap_err()
        .to_string();
    assert!(error.contains("userinfo"));
    assert!(!error.contains("secret"));
    config = custom_config();
    config
        .headers
        .insert("authorization".into(), "secret\ninvalid".into());
    let error = custom_request(&client, &config, "q", 1, |_| None)
        .unwrap_err()
        .to_string();
    assert!(!error.contains("secret"));
    config.headers.clear();
    config
        .header_env
        .insert("authorization".into(), "SEARCH_TOKEN".into());
    assert!(custom_request(&client, &config, "q", 1, |_| None).is_err());
    config.header_env.clear();
    config.results_pointer = "/invalid~2escape".into();
    assert!(validate_custom(&config).is_err());
    config.results_pointer = "/results".into();
    config.body = json!([]);
    assert!(validate_custom(&config).is_err());
}

#[tokio::test]
async fn custom_local_http_and_redirect_safety() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    for redirect in [false, true] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut received = Vec::new();
            loop {
                let mut buffer = [0; 1024];
                let n = stream.read(&mut buffer).await.unwrap();
                assert!(n > 0);
                received.extend_from_slice(&buffer[..n]);
                if received.windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            let request = String::from_utf8(received).unwrap();
            assert!(
                request.starts_with("GET /search?token=secret&count=2&q=rust+%26+json HTTP/1.1")
            );
            assert!(
                request
                    .to_ascii_lowercase()
                    .contains("authorization: bearer secret")
            );
            let body =
                r#"{"results":[{"title":"Rust","url":"https://rust.test","snippet":"JSON"}]}"#;
            let response = if redirect {
                format!(
                    "HTTP/1.1 302 Found\r\nLocation: http://{address}/leak\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
            } else {
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
            };
            stream.write_all(response.as_bytes()).await.unwrap();
            if redirect {
                assert!(
                    tokio::time::timeout(std::time::Duration::from_millis(200), listener.accept())
                        .await
                        .is_err()
                );
            }
        });
        let mut config = custom_config();
        config.endpoint = format!("http://{address}/search?token=secret");
        config
            .headers
            .insert("Authorization".into(), "Bearer secret".into());
        let result = search_custom(&config, "rust & json", 2).await;
        if redirect {
            let error = result.unwrap_err().to_string();
            assert!(error.contains("302"));
            assert!(!error.contains("secret"));
        } else {
            let results = result.unwrap();
            assert_eq!(results[0].title, "Rust");
            assert_eq!(results[0].snippet, "JSON");
        }
        server.await.unwrap();
    }
}

#[tokio::test]
async fn custom_transport_and_json_errors_hide_url_secrets() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let mut config = custom_config();
    config.endpoint = format!("http://{address}/secret-path?token=credential-sentinel");
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut bytes = [0; 4096];
        assert!(stream.read(&mut bytes).await.unwrap() > 0);
        stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 19\r\nConnection: close\r\n\r\ncredential-sentinel").await.unwrap();
    });
    let error = format!(
        "{:#}",
        search_custom(&config, "private-query", 1)
            .await
            .unwrap_err()
    );
    assert!(!error.contains("credential-sentinel"));
    assert!(!error.contains("secret-path"));
    assert!(!error.contains("private-query"));
    server.await.unwrap();
    let error = format!(
        "{:#}",
        search_custom(&config, "private-query", 1)
            .await
            .unwrap_err()
    );
    assert!(!error.contains("credential-sentinel"));
    assert!(!error.contains("secret-path"));
    assert!(!error.contains("private-query"));
}

#[test]
fn native_engine_falls_back_to_local_engines() {
    use super::local_engine_order;
    assert_eq!(
        local_engine_order(WebSearchEngine::Native, &[WebSearchEngine::Searxng]),
        vec![WebSearchEngine::Searxng]
    );
    assert_eq!(
        local_engine_order(WebSearchEngine::Native, &[WebSearchEngine::Native]),
        vec![WebSearchEngine::Exa]
    );
    assert_eq!(
        local_engine_order(
            WebSearchEngine::Bing,
            &[WebSearchEngine::Duckduckgo, WebSearchEngine::Bing]
        ),
        vec![WebSearchEngine::Bing, WebSearchEngine::Duckduckgo]
    );
}

use super::*;
use crate::sidecar::HostedSearchAvailability::{Expired, Missing, Ready};

/// Credentials for a routing test, so each test states which hosted logins
/// exist and whether they are still usable.
fn creds(
    openai: HostedSearchAvailability,
    anthropic: HostedSearchAvailability,
    deepseek: HostedSearchAvailability,
) -> EngineCredentials {
    EngineCredentials {
        openai,
        anthropic,
        deepseek,
    }
}

#[test]
fn parses_bing_html_results() {
    let html = r#"
            <li class="b_algo">
              <h2><a href="https://example.com/rust">Rust &amp; Cargo</a></h2>
              <div class="b_caption"><p>A <strong>systems</strong> language.</p></div>
            </li>
            <li class="b_algo"><h2><a href="https://www.bing.com/aclk">ad</a></h2></li>
            <li class="b_algo">
              <h2><a href="https://example.org/jcode">Jcode</a></h2>
              <div class="b_caption"><p>Agentic coding.</p></div>
            </li>
        "#;

    let results = parse_bing_html_results(html, 10);
    assert_eq!(results.len(), 2);
    assert_eq!(results[0].title, "Rust & Cargo");
    assert_eq!(results[0].url, "https://example.com/rust");
    assert_eq!(results[0].snippet, "A systems language.");
    assert_eq!(results[1].title, "Jcode");
}

#[test]
fn parses_bing_api_results() {
    let response: BingApiResponse = serde_json::from_value(json!({
        "webPages": {
            "value": [
                {"name": "One", "url": "https://one.test", "snippet": "first"},
                {"name": "Two", "url": "https://two.test", "snippet": "second"}
            ]
        }
    }))
    .unwrap();

    let results = parse_bing_api_results(response, 1);
    assert_eq!(results.len(), 1);
    assert_eq!(results[0].title, "One");
    assert_eq!(results[0].url, "https://one.test");
}

#[test]
fn parses_ddg_html_results() {
    // Mirrors the markup html.duckduckgo.com returns for the POST form,
    // where titles and snippets contain inline <b> highlight tags.
    let html = r#"
            <div class="result results_links results_links_deep web-result">
              <a class="result__a" href="https://rust-lang.org/"><b>Rust</b> Language</a>
              <a class="result__snippet" href="https://rust-lang.org/">A <b>systems</b> programming language.</a>
            </div>
            <div class="result results_links results_links_deep web-result">
              <a class="result__a" href="https://en.wikipedia.org/wiki/Rust">Rust on Wikipedia</a>
              <a class="result__snippet" href="https://en.wikipedia.org/wiki/Rust">Encyclopedia <b>entry</b>.</a>
            </div>
        "#;

    let results = parse_ddg_results(html, 10);
    assert_eq!(results.len(), 2);
    assert_eq!(results[0].title, "Rust Language");
    assert_eq!(results[0].url, "https://rust-lang.org/");
    assert_eq!(results[0].snippet, "A systems programming language.");
    assert_eq!(results[1].url, "https://en.wikipedia.org/wiki/Rust");
    assert_eq!(results[1].snippet, "Encyclopedia entry.");
}

#[test]
fn websearch_engine_accepts_aliases() {
    assert_eq!(
        WebSearchEngine::parse("ddg"),
        Some(WebSearchEngine::Duckduckgo)
    );
    assert_eq!(WebSearchEngine::parse("bing"), Some(WebSearchEngine::Bing));
    assert_eq!(WebSearchEngine::parse("google"), None);
}

#[test]
fn detects_ddg_anomaly_challenge_page() {
    // Shape of the anti-bot challenge DDG serves (HTTP 200) instead of
    // results when a request is flagged (e.g. TLS fingerprint on Linux).
    let html = r#"<!DOCTYPE html><html><head>
            <script src="/dist/anomaly.js"></script></head>
            <body><div class="anomaly-modal__title">Unfortunately, bots use DuckDuckGo too.</div>
            </body></html>"#;
    assert_eq!(detect_anti_bot_page(html), Some("anomaly challenge"));
    // And it should parse to zero real results.
    assert!(parse_ddg_results(html, 10).is_empty());
}

#[test]
fn detects_generic_captcha_page() {
    let html = r#"<html><body><div class="g-recaptcha"></div>
            Please verify you are human.</body></html>"#;
    assert!(detect_anti_bot_page(html).is_some());
}

#[test]
fn real_results_are_not_flagged_as_anti_bot() {
    let html = r#"
            <div class="result results_links web-result">
              <a class="result__a" href="https://rust-lang.org/">Rust</a>
              <a class="result__snippet" href="https://rust-lang.org/">A language.</a>
            </div>
        "#;
    assert_eq!(detect_anti_bot_page(html), None);
    assert_eq!(parse_ddg_results(html, 10).len(), 1);
}

// Captured from a live DuckDuckGo request that was flagged on Linux (GH #270):
// the HTML endpoint returns HTTP 202 with an "anomaly" challenge page and no
// results. These fixtures pin the real-world shapes so the fix stays honest.
#[test]
fn real_captured_ddg_anomaly_fixture_is_detected() {
    let html = include_str!("testdata/ddg_anomaly.html");
    // The bug: this page parses to zero real results...
    assert!(
        parse_ddg_results(html, 10).is_empty(),
        "anomaly page should yield no results"
    );
    // ...but the fix now recognizes it as a challenge instead of a silent
    // "no results found".
    assert_eq!(detect_anti_bot_page(html), Some("anomaly challenge"));
}

#[test]
fn real_captured_ddg_results_fixture_parses() {
    let html = include_str!("testdata/ddg_results.html");
    assert_eq!(detect_anti_bot_page(html), None);
    assert!(
        !parse_ddg_results(html, 10).is_empty(),
        "real results page should yield results"
    );
}

#[test]
fn parses_searxng_json_results() {
    // Shape of a real SearXNG /search?format=json response (#270).
    let body = serde_json::json!({
        "query": "rust",
        "results": [
            {
                "url": "https://www.rust-lang.org/",
                "title": "Rust Programming Language",
                "content": "A language empowering everyone."
            },
            {
                "url": "https://doc.rust-lang.org/book/",
                "title": "The Rust Book",
                "content": "Learn Rust."
            },
            // Entry with empty url is dropped; missing content tolerated.
            { "url": "", "title": "junk" },
            { "url": "https://crates.io", "title": "" }
        ]
    });
    let parsed: SearxngResponse = serde_json::from_value(body).unwrap();
    let results = parse_searxng_results(parsed, 10);
    assert_eq!(results.len(), 3, "empty-url entry should be dropped");
    assert_eq!(results[0].url, "https://www.rust-lang.org/");
    assert_eq!(results[0].title, "Rust Programming Language");
    assert_eq!(results[0].snippet, "A language empowering everyone.");
    // Missing title falls back to the URL.
    assert_eq!(results[2].title, "https://crates.io");
    assert_eq!(results[2].snippet, "");
}

#[test]
fn searxng_results_respect_limit() {
    let body = serde_json::json!({
        "results": (0..10)
            .map(|i| serde_json::json!({"url": format!("https://x/{i}"), "title": "t"}))
            .collect::<Vec<_>>()
    });
    let parsed: SearxngResponse = serde_json::from_value(body).unwrap();
    assert_eq!(parse_searxng_results(parsed, 3).len(), 3);
}

#[test]
fn websearch_engine_parses_searxng_aliases() {
    assert_eq!(
        WebSearchEngine::parse("searxng"),
        Some(WebSearchEngine::Searxng)
    );
    assert_eq!(
        WebSearchEngine::parse("searx"),
        Some(WebSearchEngine::Searxng)
    );
    assert_eq!(WebSearchEngine::Searxng.as_str(), "searxng");
}

#[test]
fn fallback_note_is_printed_before_results() {
    let results = vec![SearchResult {
        title: "T".into(),
        url: "https://example.com".into(),
        snippet: "S".into(),
    }];
    let out = format_results(
        "q",
        &results,
        Some("Note: exa failed (HTTP 429); these results come from deepseek."),
        false,
    );
    assert!(out.starts_with(
        "Search results for: q\n\nNote: exa failed (HTTP 429); these results come from deepseek.\n\n1. **T**"
    ));
}

#[test]
fn default_routing_is_exa_then_openai_login_never_scraped_engines() {
    let defaults = crate::config::WebSearchConfig::default();
    let none = creds(Missing, Missing, Missing);
    let openai = creds(Ready, Missing, Missing);
    let all = creds(Ready, Ready, Ready);
    assert_eq!(routed_engines(&defaults, &none).engines(), vec![WebSearchEngine::Exa]);
    assert_eq!(
        routed_engines(&defaults, &openai).engines(),
        vec![WebSearchEngine::Exa, WebSearchEngine::Openai]
    );

    let mut never = defaults.clone();
    never.native_search = crate::config::NativeSearchMode::Never;
    assert_eq!(routed_engines(&never, &openai).engines(), vec![WebSearchEngine::Exa]);

    let mut explicit = defaults.clone();
    explicit.fallback_engines = vec![WebSearchEngine::Anthropic];
    assert_eq!(
        routed_engines(&explicit, &all).engines(),
        vec![WebSearchEngine::Exa, WebSearchEngine::Anthropic]
    );

    let mut other = defaults;
    other.engine = WebSearchEngine::Deepseek;
    assert_eq!(
        routed_engines(&other, &all).engines(),
        vec![WebSearchEngine::Deepseek]
    );
}

#[test]
fn hosted_engines_are_dropped_without_credentials() {
    let defaults = crate::config::WebSearchConfig::default();
    let none = creds(Missing, Missing, Missing);

    // An explicit hosted fallback is not routed, and the skip is reported.
    let mut fallback = defaults.clone();
    fallback.fallback_engines = vec![WebSearchEngine::Openai, WebSearchEngine::Deepseek];
    let route = routed_engines(&fallback, &none);
    assert_eq!(route.engines(), vec![WebSearchEngine::Exa]);
    let notes = route.skip_notes(&fallback, &none);
    assert_eq!(notes.len(), 2, "{notes:?}");
    // Skips keep configured order and follow the engine that ran.
    assert!(notes[0].starts_with("openai skipped (no credentials"), "{notes:?}");
    assert!(notes[1].starts_with("deepseek skipped (no credentials"), "{notes:?}");
    assert_eq!(
        route.steps,
        vec![
            RouteStep::Run(WebSearchEngine::Exa),
            RouteStep::Skipped(WebSearchEngine::Openai),
            RouteStep::Skipped(WebSearchEngine::Deepseek),
        ]
    );

    // A hosted primary engine with no credentials leaves nothing to run.
    let mut primary = defaults.clone();
    primary.engine = WebSearchEngine::Openai;
    let route = routed_engines(&primary, &none);
    assert!(route.engines().is_empty());
    assert_eq!(route.skip_notes(&primary, &none).len(), 1, "{:?}", route.steps);

    // Each hosted engine appears only with its own credential.
    let only_deepseek = creds(Missing, Missing, Ready);
    let route = routed_engines(&fallback, &only_deepseek);
    assert_eq!(route.engines(), vec![WebSearchEngine::Exa, WebSearchEngine::Deepseek]);
    let only_anthropic = creds(Missing, Ready, Missing);
    let mut anthropic = defaults.clone();
    anthropic.fallback_engines = vec![WebSearchEngine::Anthropic];
    assert_eq!(
        routed_engines(&anthropic, &only_anthropic).engines(),
        vec![WebSearchEngine::Exa, WebSearchEngine::Anthropic]
    );
    let mut openai = defaults;
    openai.engine = WebSearchEngine::Openai;
    assert_eq!(
        routed_engines(
            &openai,
            &creds(Ready, Missing, Missing)
        )
        .engines(),
        vec![WebSearchEngine::Openai]
    );
}

#[test]
fn fallback_advice_only_names_credentialed_hosted_engines() {
    let none = creds(Missing, Missing, Missing);
    let names = fallback_engine_names(&none);
    assert!(!names.contains(&"openai"), "{names:?}");
    assert!(!names.contains(&"anthropic"), "{names:?}");
    assert!(!names.contains(&"deepseek"), "{names:?}");
    assert!(names.contains(&"duckduckgo"), "{names:?}");

    let only_deepseek = creds(Missing, Missing, Ready);
    let names = fallback_engine_names(&only_deepseek);
    assert!(names.contains(&"deepseek"), "{names:?}");
    assert!(!names.contains(&"openai"), "{names:?}");
    assert!(!names.contains(&"anthropic"), "{names:?}");
}

#[test]
fn per_call_engine_runs_alone_and_is_credential_gated() {
    let defaults = crate::config::WebSearchConfig::default();
    let none = creds(Missing, Missing, Missing);
    let deepseek = creds(Missing, Missing, Ready);

    // Unset or blank means "use the configured route".
    assert_eq!(requested_engine(None, &defaults, &none).unwrap(), None);
    assert_eq!(requested_engine(Some("  "), &defaults, &none).unwrap(), None);

    // A credentialed engine the caller names runs alone, with no fallbacks.
    let engine = requested_engine(Some("DeepSeek"), &defaults, &deepseek).unwrap();
    assert_eq!(engine, Some(WebSearchEngine::Deepseek));
    assert_eq!(route_for_engine(engine.unwrap()).steps, vec![
        RouteStep::Run(WebSearchEngine::Deepseek)
    ]);
    assert_eq!(
        requested_engine(Some("exa"), &defaults, &none).unwrap(),
        Some(WebSearchEngine::Exa)
    );

    // Unknown names, provider-native search, and uncredentialed hosted
    // engines are errors that say what can run instead.
    let unknown = requested_engine(Some("gopher"), &defaults, &deepseek)
        .unwrap_err()
        .to_string();
    assert!(unknown.contains("unknown web search engine `gopher`"), "{unknown}");
    assert!(unknown.contains("deepseek"), "{unknown}");
    assert!(!unknown.contains("openai"), "{unknown}");
    let native = requested_engine(Some("native"), &defaults, &none)
        .unwrap_err()
        .to_string();
    assert!(native.contains("provider-native"), "{native}");
    let no_creds = requested_engine(Some("openai"), &defaults, &none)
        .unwrap_err()
        .to_string();
    assert!(no_creds.contains("openai search needs credentials"), "{no_creds}");
    assert!(no_creds.contains("jcode login --provider openai"), "{no_creds}");
    let no_key = requested_engine(Some("deepseek"), &defaults, &none)
        .unwrap_err()
        .to_string();
    assert!(no_key.contains("DEEPSEEK_API_KEY"), "{no_key}");
}

#[test]
fn engine_schema_offers_only_hosted_engines_with_credentials() {
    let none = creds(Missing, Missing, Missing);
    let names = selectable_engine_names(&none);
    assert_eq!(names[0], "exa");
    for hosted in ["openai", "anthropic", "deepseek"] {
        assert!(!names.contains(&hosted), "{names:?}");
    }
    assert!(names.contains(&"bing"), "{names:?}");

    let names = selectable_engine_names(&creds(Missing, Missing, Ready));
    assert!(names.contains(&"deepseek"), "{names:?}");
    let mut sorted = names.clone();
    sorted.sort_unstable();
    sorted.dedup();
    assert_eq!(sorted.len(), names.len(), "no duplicates: {names:?}");
}

#[test]
fn expired_hosted_logins_are_not_offered_as_credentials() {
    let defaults = crate::config::WebSearchConfig::default();
    // A stored login the provider already refused is not a credential: it would
    // only answer 401, so it must be skipped like a missing one.
    let expired_openai = creds(Expired, Missing, Missing);
    let mut fallback = defaults.clone();
    fallback.fallback_engines = vec![WebSearchEngine::Openai];
    let route = routed_engines(&fallback, &expired_openai);
    assert_eq!(route.engines(), vec![WebSearchEngine::Exa]);
    let notes = route.skip_notes(&fallback, &expired_openai);
    assert_eq!(notes.len(), 1, "{notes:?}");
    assert!(
        notes[0].starts_with("openai skipped (login expired: run `jcode login --provider openai`"),
        "{notes:?}"
    );
    // It is never appended as the automatic fallback either.
    assert_eq!(routed_engines(&defaults, &expired_openai).engines(), vec![
        WebSearchEngine::Exa
    ]);

    let names = selectable_engine_names(&expired_openai);
    assert!(!names.contains(&"openai"), "{names:?}");
    let names = fallback_engine_names(&expired_openai);
    assert!(!names.contains(&"openai"), "{names:?}");
    let error = requested_engine(Some("openai"), &defaults, &expired_openai)
        .unwrap_err()
        .to_string();
    assert!(error.contains("openai search login expired"), "{error}");
    assert!(error.contains("jcode login --provider openai"), "{error}");
}

#[test]
fn hosted_answer_without_url_prints_no_blank_url_line() {
    let results = [
        SearchResult {
            title: "OpenAI web search answer".into(),
            url: String::new(),
            snippet: "The answer.".into(),
        },
        SearchResult {
            title: "Src".into(),
            url: "https://a.example".into(),
            snippet: "s".into(),
        },
    ];
    let out = format_results("q", &results, None, false);
    assert!(
        out.contains("1. **OpenAI web search answer**\n   The answer.\n\n2. **Src**\n   https://a.example\n   s"),
        "{out}"
    );
}

#[test]
fn null_optional_parameters_are_treated_as_unset() {
    let input: WebSearchInput = serde_json::from_value(json!({
        "query": "q", "queries": null, "domains": null, "recency": null, "num_results": null
    }))
    .unwrap();
    assert_eq!(input.query.as_deref(), Some("q"));
    assert!(input.queries.is_empty() && input.domains.is_empty());
    assert!(input.recency.is_none() && input.num_results.is_none());
}
