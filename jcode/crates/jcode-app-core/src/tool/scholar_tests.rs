use super::*;
use crate::tool::ToolExecutionMode;
use serde_json::json;

fn test_ctx() -> ToolContext {
    ToolContext {
        session_id: "scholar-test".into(),
        message_id: "t".into(),
        tool_call_id: "t".into(),
        working_dir: None,
        stdin_request_tx: None,
        graceful_shutdown_signal: None,
        execution_mode: ToolExecutionMode::Direct,
        execution_control: Default::default(),
    }
}

#[test]
fn normalize_id_accepts_doi_forms_and_work_ids() {
    assert_eq!(
        normalize_id("10.1038/nature11558").unwrap(),
        "doi:10.1038/nature11558"
    );
    assert_eq!(
        normalize_id("https://doi.org/10.1038/nature11558").unwrap(),
        "doi:10.1038/nature11558"
    );
    assert_eq!(
        normalize_id("doi:10.1038/nature11558").unwrap(),
        "doi:10.1038/nature11558"
    );
    assert_eq!(
        normalize_id("  DOI:10.1126/science.1225829 ").unwrap(),
        "doi:10.1126/science.1225829"
    );
    assert_eq!(normalize_id("w2741809807").unwrap(), "W2741809807");
    assert_eq!(
        normalize_id("https://openalex.org/W2741809807").unwrap(),
        "W2741809807"
    );
}

#[test]
fn normalize_id_rejects_empty_and_unknown_ids() {
    assert_eq!(normalize_id("  ").unwrap_err().to_string(), "id is empty");
    assert_eq!(
        normalize_id("CRISPR").unwrap_err().to_string(),
        "not a DOI or OpenAlex work id: CRISPR"
    );
    assert_eq!(work_key(None).unwrap_err().to_string(), "id is required");
}

#[test]
fn api_key_prefers_env_then_config_and_ignores_blank_values() {
    assert_eq!(
        pick_api_key(Some(" env-key "), Some("cfg-key")).as_deref(),
        Some("env-key")
    );
    assert_eq!(
        pick_api_key(Some("  "), Some("cfg-key")).as_deref(),
        Some("cfg-key")
    );
    assert_eq!(
        pick_api_key(None, Some("cfg-key")).as_deref(),
        Some("cfg-key")
    );
    assert_eq!(pick_api_key(None, Some("")), None);
    assert_eq!(pick_api_key(None, None), None);
}

#[test]
fn scrub_hides_the_key_in_error_text() {
    assert_eq!(
        scrub("bad key sk-1 in url sk-1", Some("sk-1")),
        "bad key *** in url ***"
    );
    assert_eq!(scrub("plain", None), "plain");
}

#[test]
fn retry_delay_uses_retry_after_then_capped_backoff() {
    assert_eq!(retry_delay(Some(3.0), 0), Duration::from_secs(3));
    assert_eq!(retry_delay(None, 0), Duration::from_secs(2));
    assert_eq!(retry_delay(None, 1), Duration::from_secs(4));
    assert_eq!(retry_delay(None, 2), Duration::from_secs(8));
    assert_eq!(retry_delay(Some(500.0), 0), Duration::from_secs(20));
    assert_eq!(retry_delay(Some(-1.0), 0), Duration::from_secs(0));
}

#[test]
fn encode_key_keeps_colon_and_slash_readable() {
    assert_eq!(
        encode_key("doi:10.1038/nature11558"),
        "doi:10.1038/nature11558"
    );
    assert_eq!(encode_key("W2741809807"), "W2741809807");
}

#[test]
fn short_id_and_plain_doi_strip_url_prefixes() {
    assert_eq!(
        short_id(Some("https://openalex.org/W2741809807")).as_deref(),
        Some("W2741809807")
    );
    assert_eq!(
        short_id(Some("https://openalex.org/W1/")).as_deref(),
        Some("W1")
    );
    assert_eq!(short_id(None), None);
    assert_eq!(
        plain_doi(Some("https://doi.org/10.1/x")).as_deref(),
        Some("10.1/x")
    );
    assert_eq!(plain_doi(Some("")), None);
}

#[test]
fn abstract_text_rebuilds_word_order_from_positions() {
    let inverted = json!({"and": [2], "CRISPR": [0], "Cas9": [1, 4], "works": [3]});
    assert_eq!(
        abstract_text(&inverted).as_deref(),
        Some("CRISPR Cas9 and works Cas9")
    );
    assert_eq!(abstract_text(&json!({})), None);
    assert_eq!(abstract_text(&Value::Null), None);
}

#[test]
fn simplify_keeps_compact_fields_and_full_adds_abstract() {
    let work = json!({
        "id": "https://openalex.org/W2741809807",
        "doi": "https://doi.org/10.1038/nature11558",
        "display_name": "A title",
        "publication_year": 2012,
        "cited_by_count": 20204,
        "authorships": [
            {"author": {"display_name": "A. One"}},
            {"author": {"display_name": ""}},
            {"author": {"display_name": "B. Two"}}
        ],
        "open_access": {"is_oa": true, "oa_status": "green", "oa_url": "https://x"},
        "type": "article",
        "abstract_inverted_index": {"Hi": [0], "there": [1]},
        "referenced_works_count": 31
    });
    let brief = simplify(&work, false);
    assert_eq!(brief["openalex_id"], "W2741809807");
    assert_eq!(brief["doi"], "10.1038/nature11558");
    assert_eq!(brief["authors"], json!(["A. One", "B. Two"]));
    assert_eq!(brief["oa_status"], "green");
    assert!(brief.get("abstract").is_none());
    let full = simplify(&work, true);
    assert_eq!(full["abstract"], "Hi there");
    assert_eq!(full["referenced_works_count"], 31);
}

#[test]
fn schemas_name_required_fields_limits_and_intent() {
    let search = ScholarTool::search();
    assert_eq!(search.name(), "scholar_search");
    assert!(search.description().contains("10 OpenAlex credits"));
    let schema = search.parameters_schema();
    assert_eq!(schema["required"], json!(["query"]));
    assert_eq!(schema["properties"]["limit"]["maximum"], 25);
    assert!(schema["properties"].get("intent").is_some());

    let refs = ScholarTool::references().parameters_schema();
    assert_eq!(refs["required"], json!(["id"]));
    assert_eq!(refs["properties"]["limit"]["maximum"], 100);

    let names: Vec<String> = vec![
        ScholarTool::lookup(),
        ScholarTool::citations(),
        ScholarTool::references(),
        ScholarTool::related(),
        ScholarTool::fulltext(),
    ]
    .iter()
    .map(|tool| tool.name().to_string())
    .collect();
    assert_eq!(
        names,
        [
            "scholar_lookup",
            "scholar_citations",
            "scholar_references",
            "scholar_related",
            "scholar_fulltext",
        ]
    );
}

#[tokio::test]
async fn missing_inputs_fail_before_any_request() {
    let err = ScholarTool::search()
        .execute(json!({"query": "   "}), test_ctx())
        .await
        .unwrap_err();
    assert_eq!(err.to_string(), "query is required");
    let err = ScholarTool::lookup()
        .execute(json!({}), test_ctx())
        .await
        .unwrap_err();
    assert_eq!(err.to_string(), "id is required");
}

/// Real OpenAlex calls: a small search, then a lookup and a reference list
/// for the top hit. Run with
/// `cargo test -p jcode-app-core --lib scholar_live -- --ignored --nocapture`.
#[tokio::test]
#[ignore = "needs network and OpenAlex access"]
async fn scholar_live_search_then_lookup_and_references() {
    let search = ScholarTool::search()
        .execute(
            json!({"query": "CRISPR Cas9 structure", "limit": 2}),
            test_ctx(),
        )
        .await
        .expect("search");
    println!("{}", search.output);
    let parsed: Value = serde_json::from_str(&search.output).expect("search json");
    assert!(parsed["total"].as_u64().unwrap_or(0) > 0);
    let doi = parsed["results"][0]["doi"]
        .as_str()
        .expect("top result has a DOI");

    let lookup = ScholarTool::lookup()
        .execute(json!({"id": doi}), test_ctx())
        .await
        .expect("lookup");
    println!("{}", lookup.output);
    let record: Value = serde_json::from_str(&lookup.output).expect("lookup json");
    assert!(record["title"].as_str().is_some_and(|t| !t.is_empty()));

    let refs = ScholarTool::references()
        .execute(json!({"id": doi, "limit": 2}), test_ctx())
        .await
        .expect("references");
    println!("{}", refs.output);
    let refs: Value = serde_json::from_str(&refs.output).expect("references json");
    assert!(refs["results"].as_array().is_some_and(|r| r.len() <= 2));
}
