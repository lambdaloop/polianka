use super::*;

fn request(query: &str) -> HostedSearchRequest<'_> {
    HostedSearchRequest {
        query,
        ..HostedSearchRequest::default()
    }
}

#[test]
fn openai_body_attaches_hosted_tool_and_sources_include() {
    let mut req = request("rust 1.90 release date");
    req.allowed_domains = vec![" docs.rs ".into(), String::new()];
    let body = openai_search_body(&req, "gpt-5.4", true);
    assert_eq!(body["model"], "gpt-5.4");
    assert_eq!(body["stream"], true);
    assert_eq!(body["store"], false);
    assert_eq!(
        body["tools"],
        json!([{"type": "web_search", "filters": {"allowed_domains": ["docs.rs"]}}])
    );
    assert_eq!(body["include"], json!(["web_search_call.action.sources"]));
    assert_eq!(
        body["input"][0]["content"][0]["text"],
        "rust 1.90 release date"
    );
    let plain = openai_search_body(&request("q"), "gpt-5.4", false);
    assert_eq!(plain["tools"], json!([{"type": "web_search"}]));
    assert_eq!(plain["stream"], false);
}

#[test]
fn openai_output_yields_answer_cited_sources_first_and_queries() {
    let output = vec![
        json!({"type": "reasoning", "summary": []}),
        json!({"type": "web_search_call", "status": "completed",
        "action": {"type": "search", "query": "tokio release",
            "sources": [
                {"type": "url", "url": "https://other.example/a"},
                {"type": "url", "url": "https://tokio.rs/blog"}
            ]}}),
        json!({"type": "message", "role": "assistant", "content": [{
            "type": "output_text",
            "text": "Tokio 1.40 shipped in 2026 ([tokio.rs](https://tokio.rs/blog?utm_source=openai)).",
            "annotations": [{"type": "url_citation", "title": "Tokio blog",
                "url": "https://tokio.rs/blog?utm_source=openai",
                "start_index": 27, "end_index": 84}]
        }]}),
    ];
    let answer = parse_openai_search_output(&output).unwrap();
    assert_eq!(answer.queries, vec!["tokio release"]);
    assert_eq!(answer.text, "Tokio 1.40 shipped in 2026.");
    assert_eq!(answer.sources.len(), 2);
    assert_eq!(answer.sources[0].url, "https://tokio.rs/blog");
    assert_eq!(answer.sources[0].title, "Tokio blog");
    assert_eq!(answer.sources[0].snippet, "Tokio 1.40 shipped in 2026");
    assert_eq!(answer.sources[1].url, "https://other.example/a");
}

#[test]
fn openai_answer_without_a_search_call_is_an_error() {
    let output = vec![json!({"type": "message", "content": [
        {"type": "output_text", "text": "from memory", "annotations": []}]})];
    let err = parse_openai_search_output(&output).unwrap_err().to_string();
    assert!(err.contains("without running a web search"), "{err}");
}

#[test]
fn anthropic_tool_version_domains_and_caps() {
    let mut req = request("q");
    req.max_uses = Some(3);
    req.allowed_domains = vec!["docs.rs".into()];
    req.blocked_domains = vec!["example.com".into()];
    let tool = anthropic_search_tool(&req);
    assert_eq!(tool["type"], "web_search_20250305");
    assert_eq!(tool["max_uses"], 3);
    assert_eq!(tool["allowed_domains"], json!(["docs.rs"]));
    assert!(tool.get("blocked_domains").is_none());
    assert!(tool.get("allowed_callers").is_none());

    req.anthropic_tool_version = Some("web_search_20260209");
    req.allowed_domains.clear();
    let tool = anthropic_search_tool(&req);
    assert_eq!(tool["blocked_domains"], json!(["example.com"]));
    assert_eq!(tool["allowed_callers"], json!(["direct"]));
}

#[test]
fn anthropic_body_has_billing_block_only_for_oauth() {
    let oauth = anthropic_search_body(&request("q"), "claude-haiku-4-5-20251001", true);
    assert_eq!(oauth["system"][0]["text"], CLAUDE_OAUTH_BILLING_BLOCK);
    assert_eq!(oauth["system"].as_array().unwrap().len(), 2);
    let key = anthropic_search_body(&request("q"), "claude-haiku-4-5-20251001", false);
    assert_eq!(key["system"].as_array().unwrap().len(), 1);
    assert_eq!(key["messages"][0]["content"], "q");
    assert_eq!(key["tools"][0]["name"], "web_search");
}

#[test]
fn anthropic_content_yields_answer_sources_and_cited_text() {
    let response = json!({"content": [
        {"type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search",
            "input": {"query": "axum 0.8 release"}},
        {"type": "web_search_tool_result", "tool_use_id": "srvtoolu_1", "content": [
            {"type": "web_search_result", "url": "https://a.example/1", "title": "A"},
            {"type": "web_search_result", "url": "https://tokio.rs/blog", "title": "Tokio"}]},
        {"type": "text", "text": "Axum 0.8 is out.", "citations": [
            {"type": "web_search_result_location", "url": "https://tokio.rs/blog",
                "title": "Tokio", "cited_text": "Announcing\n axum 0.8"}]}
    ]});
    let answer = parse_anthropic_search_content(&response).unwrap();
    assert_eq!(answer.queries, vec!["axum 0.8 release"]);
    assert_eq!(answer.text, "Axum 0.8 is out.");
    assert_eq!(answer.sources[0].url, "https://tokio.rs/blog");
    assert_eq!(answer.sources[0].snippet, "Announcing axum 0.8");
    assert_eq!(answer.sources[1].url, "https://a.example/1");
}

#[test]
fn anthropic_search_error_and_missing_search_are_errors() {
    let failed = json!({"content": [
        {"type": "server_tool_use", "name": "web_search", "input": {"query": "q"}},
        {"type": "web_search_tool_result", "content":
            {"type": "web_search_tool_result_error", "error_code": "max_uses_exceeded"}},
        {"type": "text", "text": "I could not search."}]});
    let err = parse_anthropic_search_content(&failed)
        .unwrap_err()
        .to_string();
    assert!(err.contains("max_uses_exceeded"), "{err}");

    let none = json!({"content": [{"type": "text", "text": "from memory"}]});
    let err = parse_anthropic_search_content(&none)
        .unwrap_err()
        .to_string();
    assert!(err.contains("without running a web search"), "{err}");
}

#[test]
fn openai_body_reasoning_comes_from_family_default_not_low() {
    let body = openai_search_body(&request("q"), "gpt-5.6-sol", false);
    let expected = crate::config::config()
        .provider
        .effort_defaults
        .for_model("gpt-5.6-sol");
    assert_eq!(body["reasoning"], json!({"effort": expected}));
}

#[test]
fn hosted_search_availability_requires_a_usable_credential() {
    use crate::auth::refresh_state::CredState::{
        Absent, Present, Rejected, Stale, Verified,
    };
    use HostedSearchAvailability::{Expired, Ready};

    // A live access token authenticates on its own, with or without a refresh token.
    assert_eq!(classify_hosted_credential(true, false, false, Absent), Ready);
    assert_eq!(classify_hosted_credential(true, false, true, Rejected), Ready);
    // An expired access token is refreshed inline before the search runs, so it
    // stays usable while its refresh token was never refused.
    assert_eq!(classify_hosted_credential(true, true, true, Absent), Ready);
    assert_eq!(classify_hosted_credential(true, true, true, Present), Ready);
    assert_eq!(classify_hosted_credential(true, true, true, Verified), Ready);
    // A refresh the provider already refused would only produce a 401.
    assert_eq!(classify_hosted_credential(true, true, true, Stale), Expired);
    assert_eq!(classify_hosted_credential(true, true, true, Rejected), Expired);
    // A static token has no expiry we can check, so only a refusal disqualifies it.
    assert_eq!(classify_hosted_credential(true, true, false, Absent), Ready);
    assert_eq!(classify_hosted_credential(true, true, false, Rejected), Expired);
    // Nothing left to authenticate with.
    assert_eq!(classify_hosted_credential(false, true, false, Absent), Expired);
    // A fresh access token is trusted even while an old refresh attempt failed.
    assert_eq!(classify_hosted_credential(true, false, true, Stale), Ready);
}
