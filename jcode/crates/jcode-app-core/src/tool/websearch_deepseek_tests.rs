use super::super::{Filters, Recency};
use super::*;

const REPLY: &str = r#"{"results":[
 {"title":"Tokio  tutorial","url":"https://tokio.rs/tokio/tutorial","summary":"Learn\nTokio step by step.","snippet":"short"},
 {"title":"dup","url":"https://tokio.rs/tokio/tutorial","snippet":"dup"},
 {"title":"bad","url":"ftp://x.test/a","snippet":"skip"},
 {"title":"Docs","url":"https://docs.rs/tokio","snippet":"API docs"}]}"#;

async fn serve(responses: Vec<(u16, String)>) -> (String, tokio::task::JoinHandle<Vec<String>>) {
    crate::tool::test_http::serve(
        responses
            .into_iter()
            .map(|(s, b)| (s, "application/json", b))
            .collect(),
    )
    .await
}

#[tokio::test]
async fn search_posts_key_and_filter_operators_and_parses_results() {
    let (base, server) = serve(vec![(200, REPLY.into())]).await;
    let filters = Filters::new(
        Some(Recency::Week),
        &[
            "tokio.rs".to_string(),
            "docs.rs".to_string(),
            "-reddit.com".to_string(),
        ],
    );
    let results = search_at(
        &reqwest::Client::new(),
        &format!("{base}/v1/tools/search"),
        "sekret",
        "tokio",
        3,
        &filters,
    )
    .await
    .unwrap();
    assert_eq!(results.len(), 2, "{results:?}");
    assert_eq!(results[0].title, "Tokio tutorial");
    assert_eq!(results[0].snippet, "Learn Tokio step by step.");
    assert_eq!(results[1].snippet, "API docs");
    let request = server.await.unwrap().remove(0);
    assert!(request.starts_with("POST /v1/tools/search"));
    assert!(
        request
            .to_ascii_lowercase()
            .contains("authorization: bearer sekret")
    );
    assert!(
        request.contains("site:tokio.rs OR site:docs.rs -site:reddit.com after:"),
        "{request}"
    );
    assert!(request.contains("\"count\":3"));
}

#[tokio::test]
async fn error_status_is_reported_without_the_key() {
    let (base, _server) = serve(vec![(
        401,
        r#"{"error":{"message":"bad key sekret"}}"#.into(),
    )])
    .await;
    let err = search_at(
        &reqwest::Client::new(),
        &format!("{base}/s"),
        "sekret",
        "q",
        3,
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

#[test]
fn over_long_filtered_query_is_rejected_and_bad_replies_are_errors() {
    let long = "x".repeat(130);
    assert!(build_query(&long, &Filters::default(), chrono::Utc::now()).is_err());
    assert!(parse("not json", 3).is_err());
    assert!(parse(r#"{"nope":1}"#, 3).is_err());
    assert!(parse(r#"{"results":[{"url":"ftp://x"}]}"#, 3).is_err());
    assert!(parse(r#"{"results":[]}"#, 3).unwrap().is_empty());
}
