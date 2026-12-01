use super::super::{Filters, Recency};
use super::*;

const ADVANCED: &str = include_str!("testdata/web/exa_mcp_advanced.sse");
const BASIC: &str = include_str!("testdata/web/exa_mcp_basic.sse");

async fn serve(responses: Vec<(u16, String)>) -> (String, tokio::task::JoinHandle<Vec<String>>) {
    crate::tool::test_http::serve(
        responses
            .into_iter()
            .map(|(s, b)| (s, "text/event-stream", b))
            .collect(),
    )
    .await
}

fn filters(domains: &[&str], recency: Option<Recency>) -> Filters {
    Filters::new(
        recency,
        &domains.iter().map(|d| d.to_string()).collect::<Vec<_>>(),
    )
}

#[tokio::test]
async fn keyless_search_parses_recorded_advanced_reply() {
    let (base, server) = serve(vec![(200, ADVANCED.to_string())]).await;
    let client = reqwest::Client::new();
    let f = filters(&["docs.rs"], None);
    let results = search_at(
        &client,
        "unused",
        &format!("{base}/mcp"),
        None,
        "tokio spawn",
        3,
        &f,
    )
    .await
    .unwrap();
    assert!(!results.is_empty() && results.len() <= 3);
    assert!(
        results
            .iter()
            .all(|r| r.url.starts_with("https://docs.rs/"))
    );
    assert!(results[0].title.contains("spawn"), "{:?}", results[0]);
    assert!(results[0].snippet.len() > 40);
    let requests = server.await.unwrap();
    assert!(requests[0].contains("POST /mcp?tools=web_search_advanced_exa"));
    assert!(
        requests[0].contains("\"includeDomains\":[\"docs.rs\"]"),
        "{}",
        requests[0]
    );
    assert!(requests[0].contains("\"enableHighlights\":true"));
}

#[tokio::test]
async fn keyless_search_falls_back_to_basic_tool_with_site_terms() {
    let (base, server) = serve(vec![(500, "nope".into()), (200, BASIC.to_string())]).await;
    let client = reqwest::Client::new();
    let f = filters(&["tokio.rs", "-reddit.com"], None);
    let results = search_at(
        &client,
        "unused",
        &format!("{base}/mcp"),
        None,
        "tokio tutorial",
        5,
        &f,
    )
    .await
    .unwrap();
    assert!(
        results
            .iter()
            .any(|r| r.url == "https://tokio.rs/tokio/tutorial"),
        "{results:?}"
    );
    let requests = server.await.unwrap();
    assert!(requests[1].contains("web_search_exa"));
    assert!(requests[1].contains("site:tokio.rs"), "{}", requests[1]);
    assert!(requests[1].contains("-site:reddit.com"));
}

#[tokio::test]
async fn keyed_search_posts_to_api_with_key_and_recency() {
    let body = r#"{"results":[{"url":"https://a.test/x","title":"A","publishedDate":"2026-05-01T00:00:00.000Z","author":"Ann","highlights":["first","second"],"text":"full"},{"url":"","title":"skipped"}]}"#;
    let (base, server) = serve(vec![(200, body.into())]).await;
    let client = reqwest::Client::new();
    let f = filters(&[], Some(Recency::Week));
    let results = search_at(
        &client,
        &format!("{base}/search"),
        "unused",
        Some("sekret".into()),
        "q",
        5,
        &f,
    )
    .await
    .unwrap();
    assert_eq!(results.len(), 1);
    assert_eq!(results[0].snippet, "[2026-05-01, Ann] first ... second");
    let requests = server.await.unwrap();
    assert!(requests[0].starts_with("POST /search"));
    assert!(
        requests[0]
            .to_ascii_lowercase()
            .contains("x-api-key: sekret")
    );
    assert!(requests[0].contains("startPublishedDate"));
    assert!(requests[0].contains("\"highlights\""));
}

#[tokio::test]
async fn api_error_status_is_reported_without_the_key() {
    let (base, _server) = serve(vec![(401, "bad key".into())]).await;
    let client = reqwest::Client::new();
    let err = search_at(
        &client,
        &format!("{base}/search"),
        "unused",
        Some("sekret".into()),
        "q",
        5,
        &Filters::default(),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(
        err.contains("401") && err.contains("bad key") && !err.contains("sekret"),
        "{err}"
    );
}

#[tokio::test]
async fn keyless_rate_limit_flag_in_a_200_reply_is_an_error_naming_the_key() {
    let reply = "data: {\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"slow down\"}],\"_meta\":{\"ai.exa/rateLimited\":true}},\"jsonrpc\":\"2.0\",\"id\":1}\n";
    let (base, _server) = serve(vec![(200, reply.into())]).await;
    let client = reqwest::Client::new();
    let err = search_at(
        &client,
        "unused",
        &format!("{base}/mcp"),
        None,
        "q",
        5,
        &Filters::default(),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(
        err.contains("rate limit") && err.contains("EXA_API_KEY"),
        "{err}"
    );
}

#[test]
fn search_args_map_filters_to_exa_fields() {
    let now = chrono::DateTime::parse_from_rfc3339("2026-06-10T12:00:00Z")
        .unwrap()
        .to_utc();
    let args = search_args(
        "q",
        50,
        &filters(&["github.com", "-reddit.com"], Some(Recency::Month)),
        now,
    );
    assert_eq!(args["numResults"], 20);
    assert_eq!(args["includeDomains"], serde_json::json!(["github.com"]));
    assert_eq!(args["excludeDomains"], serde_json::json!(["reddit.com"]));
    assert_eq!(args["startPublishedDate"], "2026-05-11T12:00:00.000Z");
}

#[test]
fn garbage_reply_is_an_error_not_an_empty_result() {
    assert!(parse("<html>captcha</html>", 5).is_err());
    assert!(parse("{\"results\":[]}", 5).unwrap().is_empty());
}
