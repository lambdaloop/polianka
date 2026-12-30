//! Live smoke test: the real `websearch` then `webfetch` tools against the
//! network. Ignored by default; run with
//! `cargo test -p jcode-app-core --lib web_live -- --ignored --nocapture`.
use super::{Tool, ToolContext, ToolExecutionMode};
use serde_json::json;

fn ctx() -> ToolContext {
    ToolContext {
        session_id: "web-live-test".into(),
        message_id: "t".into(),
        tool_call_id: "t".into(),
        working_dir: None,
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    }
}

#[tokio::test]
#[ignore = "needs network"]
async fn web_live_search_then_fetch_the_top_result() {
    let search = super::websearch::WebSearchTool::new()
        .execute(
            json!({"query": "tokio async runtime tutorial", "num_results": 3, "domains": ["tokio.rs"]}),
            ctx(),
        )
        .await
        .expect("search");
    println!("{}", search.output);
    let url = search
        .output
        .lines()
        .find_map(|l| l.trim().strip_prefix("https://"))
        .map(|u| format!("https://{u}"))
        .expect("a result url");
    assert!(url.contains("tokio.rs"), "domain filter ignored: {url}");

    let fetched = super::webfetch::WebFetchTool::new()
        .execute(json!({"url": url, "max_chars": 3000}), ctx())
        .await
        .expect("fetch");
    println!("{}", &fetched.output[..fetched.output.len().min(1500)]);
    assert!(fetched.output.starts_with("# "));
    assert!(fetched.output.to_lowercase().contains("tokio"));
    assert!(fetched.output.len() > 500);
}
