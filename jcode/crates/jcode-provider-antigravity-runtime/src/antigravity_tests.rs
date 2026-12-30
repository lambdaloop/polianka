use super::*;
use chrono::Utc;
use jcode_provider_antigravity::{
    FetchAvailableModelsResponse, parse_fetch_available_models_response,
};
use jcode_provider_core::Provider;
use std::path::PathBuf;
use tokio_stream::StreamExt;

#[test]
fn malformed_credentials_report_catalog_failure_without_losing_models() {
    let _guard = jcode_base::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = std::env::var_os("JCODE_HOME");
    jcode_base::env::set_var("JCODE_HOME", home.path());
    // An existing malformed credential file must fail before any network or
    // fallback to credentials from a locally installed third-party client.
    std::fs::write(
        jcode_base::auth::antigravity::tokens_path().unwrap(),
        "not-json",
    )
    .unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let result = runtime.block_on(async {
        let provider = context_test_provider("gemini-3-flash", Some(128_000));
        let before = provider.available_models_display();
        let result = provider.refresh_model_catalog().await;
        assert_eq!(provider.available_models_display(), before);
        result
    });
    match previous {
        Some(value) => jcode_base::env::set_var("JCODE_HOME", value),
        None => jcode_base::env::remove_var("JCODE_HOME"),
    }
    assert!(result.is_err());
}

fn context_test_provider(model: &str, limit: Option<u64>) -> AntigravityProvider {
    let provider = AntigravityProvider::new();
    provider.set_model(model).unwrap();
    *provider.backend_default_model.write().unwrap() = Some("gemini-3-flash".into());
    *provider.fetched_catalog.write().unwrap() = vec![CatalogModel {
        id: "gemini-3-flash".into(),
        display_name: None,
        reset_time: None,
        tag_title: None,
        model_provider: None,
        max_tokens: limit,
        max_output_tokens: Some(8_192),
        recommended: true,
        available: true,
        remaining_fraction_milli: None,
    }];
    provider
}

#[test]
fn context_window_uses_route_catalog_instead_of_family_maximum() {
    let provider = context_test_provider("gemini-3-flash", Some(128_000));
    assert_eq!(provider.context_window(), 128_000);
    assert!(provider.supports_compaction());
    assert!(provider.uses_jcode_compaction());
}

#[test]
fn context_window_resolves_default_alias_before_lookup() {
    let provider = context_test_provider("default", Some(128_000));
    assert_eq!(provider.context_window(), 128_000);
    provider.set_model("antigravity:default").unwrap();
    assert_eq!(provider.context_window(), 128_000);
}

#[test]
fn context_window_missing_or_zero_catalog_limit_uses_resolved_family() {
    for limit in [None, Some(0)] {
        let provider = context_test_provider("default", limit);
        assert_eq!(provider.context_window(), 1_000_000);
    }
}

#[test]
fn context_window_prefers_remapped_model_catalog_limit() {
    let provider = context_test_provider("gemini-3.1-pro-high", Some(128_000));
    let mut source = provider.fetched_catalog()[0].clone();
    source.id = "gemini-3.1-pro-high".into();
    let mut target = source.clone();
    target.id = "gemini-pro-agent".into();
    target.max_tokens = Some(256_000);
    *provider.fetched_catalog.write().unwrap() = vec![source.clone(), target];
    assert_eq!(provider.context_window(), 256_000);
    *provider.fetched_catalog.write().unwrap() = vec![source];
    assert_eq!(provider.context_window(), 128_000);
    provider.set_model("unknown-test-model").unwrap();
    assert_eq!(provider.context_window(), 200_000);
}

#[test]
fn antigravity_usage_counts_cached_prompt_once_and_includes_tool_prompts() {
    let usage: jcode_provider_gemini::GeminiUsageMetadata =
        serde_json::from_value(serde_json::json!({
            "promptTokenCount": 110_000,
            "cachedContentTokenCount": 90_000,
            "toolUsePromptTokenCount": 2_000,
            "candidatesTokenCount": 500,
            "thoughtsTokenCount": 1_000
        }))
        .unwrap();
    let observed = jcode_base::compaction::effective_context_tokens_from_usage(
        "antigravity",
        usage.input_token_count().unwrap(),
        usage.cached_content_token_count,
        None,
    );
    assert_eq!(observed, 112_000);
    assert_eq!(usage.output_token_count(), Some(1_500));
    let provider = context_test_provider("gemini-3-flash", Some(128_000));
    assert!(observed as f64 / provider.context_window() as f64 > 0.8);
}

#[test]
fn parse_fetch_available_models_response_discovers_metadata_and_priority_order() {
    let response: FetchAvailableModelsResponse = serde_json::from_value(serde_json::json!({
        "defaultAgentModelId": "gemini-3.1-pro-high",
        "commandModelIds": ["gemini-3-flash"],
        "models": {
            "claude-opus-4-6-thinking": {
                "displayName": "Claude Opus 4.6 (Thinking)",
                "quotaInfo": { "remainingFraction": 1, "resetTime": "2026-04-24T20:53:26Z" },
                "recommended": true,
                "modelProvider": "MODEL_PROVIDER_ANTHROPIC"
            },
            "gemini-3.1-pro-high": {
                "displayName": "Gemini 3.1 Pro (High)",
                "quotaInfo": { "remainingFraction": 0.25 }
            },
            "gemini-3-flash": {
                "displayName": "Gemini 3 Flash",
                "quotaInfo": { "remainingFraction": 0, "resetTime": "2026-04-24T21:53:26Z" }
            },
            "gpt-oss-120b-medium": {}
        }
    }))
    .expect("parse response");

    let parsed = parse_fetch_available_models_response(&response);
    assert_eq!(
        parsed.default_model_id.as_deref(),
        Some("gemini-3.1-pro-high")
    );
    let parsed = parsed.models;
    assert_eq!(parsed[0].id, "claude-opus-4-6-thinking");
    assert_eq!(parsed[1].id, "gemini-3.1-pro-high");
    assert_eq!(parsed[2].id, "gpt-oss-120b-medium");
    assert_eq!(
        parsed[0].display_name.as_deref(),
        Some("Claude Opus 4.6 (Thinking)")
    );
    assert_eq!(parsed[1].remaining_fraction_milli, Some(250));
    let flash = parsed
        .iter()
        .find(|model| model.id == "gemini-3-flash")
        .expect("gemini flash model");
    assert!(!flash.available);
    assert_eq!(flash.remaining_fraction_milli, Some(0));
}

#[test]
fn client_metadata_uses_backend_accepted_platform() {
    assert_eq!(metadata_platform(), "PLATFORM_UNSPECIFIED");
    assert!(client_metadata_header().contains("\"platform\":\"PLATFORM_UNSPECIFIED\""));
}

#[test]
fn available_models_display_includes_dynamic_cache_and_current_override() {
    let provider = AntigravityProvider::new();
    *provider.fetched_catalog.write().expect("catalog lock") = vec![
        CatalogModel {
            id: "claude-opus-4-6-thinking".to_string(),
            display_name: None,
            reset_time: None,
            tag_title: None,
            model_provider: None,
            max_tokens: None,
            max_output_tokens: None,
            recommended: true,
            available: true,
            remaining_fraction_milli: Some(1000),
        },
        CatalogModel {
            id: "gemini-3-pro-high".to_string(),
            display_name: None,
            reset_time: None,
            tag_title: None,
            model_provider: None,
            max_tokens: None,
            max_output_tokens: None,
            recommended: false,
            available: true,
            remaining_fraction_milli: Some(1000),
        },
    ];
    provider
        .set_model("custom-antigravity-model")
        .expect("set custom model");

    let models = provider.available_models_display();

    assert!(models.contains(&"claude-opus-4-6-thinking".to_string()));
    assert!(models.contains(&"gemini-3-pro-high".to_string()));
    assert!(models.contains(&"custom-antigravity-model".to_string()));
}

#[test]
fn available_models_display_seeds_from_persisted_catalog() {
    let _guard = jcode_base::storage::lock_test_env();
    let temp = tempfile::TempDir::new().expect("temp dir");
    let previous = std::env::var_os("JCODE_HOME");
    jcode_base::env::set_var("JCODE_HOME", temp.path());

    let path = jcode_base::provider::antigravity::persisted_catalog_path().expect("catalog path");
    jcode_base::storage::write_json(
        &path,
        &PersistedCatalog {
            models: vec![CatalogModel {
                id: "claude-opus-4-6-thinking".to_string(),
                display_name: Some("Claude Opus 4.6 (Thinking)".to_string()),
                reset_time: None,
                tag_title: None,
                model_provider: None,
                max_tokens: None,
                max_output_tokens: None,
                recommended: true,
                available: true,
                remaining_fraction_milli: Some(1000),
            }],
            fetched_at_rfc3339: Utc::now().to_rfc3339(),
            default_model_id: Some("gemini-3-flash".to_string()),
            endpoint: None,
        },
    )
    .expect("write persisted catalog");

    let provider = AntigravityProvider::new();
    assert!(
        provider
            .available_models_display()
            .contains(&"claude-opus-4-6-thinking".to_string())
    );
    assert_eq!(
        provider.backend_default_model().as_deref(),
        Some("gemini-3-flash")
    );

    if let Some(previous) = previous {
        jcode_base::env::set_var("JCODE_HOME", previous);
    } else {
        jcode_base::env::remove_var("JCODE_HOME");
    }
}

#[test]
fn catalog_detail_mentions_quota_and_reset() {
    let detail = catalog_model_detail(&CatalogModel {
        id: "claude-opus-4-6-thinking".to_string(),
        display_name: Some("Claude Opus 4.6 (Thinking)".to_string()),
        reset_time: Some("2026-04-24T20:53:26Z".to_string()),
        tag_title: Some("New".to_string()),
        model_provider: Some("MODEL_PROVIDER_ANTHROPIC".to_string()),
        max_tokens: Some(250_000),
        max_output_tokens: Some(64_000),
        recommended: true,
        available: true,
        remaining_fraction_milli: Some(1000),
    });

    assert!(detail.contains("recommended"));
    assert!(detail.contains("quota 100.0%"));
    assert!(detail.contains("resets 2026-04-24T20:53:26Z"));
}

#[test]
fn catalog_stale_handles_invalid_timestamp() {
    assert!(catalog_is_stale("not-a-time"));
}

#[test]
fn resolve_model_for_request_maps_default_alias_to_real_model() {
    let provider = AntigravityProvider::new();

    // With no backend default and no catalog, the alias resolves to the
    // hardcoded fallback rather than the literal "default" (which 404s).
    *provider
        .backend_default_model
        .write()
        .expect("default lock") = None;
    *provider.fetched_catalog.write().expect("catalog lock") = Vec::new();
    assert_eq!(
        provider.resolve_model_for_request("default"),
        DEFAULT_FALLBACK_MODEL
    );
    assert_eq!(
        provider.resolve_model_for_request("  "),
        DEFAULT_FALLBACK_MODEL
    );

    // A backend-advertised default takes precedence over the fallback.
    *provider
        .backend_default_model
        .write()
        .expect("default lock") = Some("gemini-3.5-flash-low".to_string());
    assert_eq!(
        provider.resolve_model_for_request("default"),
        "gemini-3.5-flash-low"
    );

    // Explicit model ids are always passed through untouched.
    assert_eq!(
        provider.resolve_model_for_request("claude-sonnet-4-6"),
        "claude-sonnet-4-6"
    );

    // ...except the catalog-advertised-but-unserviceable `gemini-3.1-pro-high`,
    // which is remapped to the equivalent working "Gemini 3.1 Pro (High)" id.
    assert_eq!(
        provider.resolve_model_for_request("gemini-3.1-pro-high"),
        "gemini-pro-agent"
    );
    // Its sibling `-low` works as-is and must not be remapped.
    assert_eq!(
        provider.resolve_model_for_request("gemini-3.1-pro-low"),
        "gemini-3.1-pro-low"
    );
}

#[test]
fn remap_unsupported_model_only_touches_broken_pro_high() {
    assert_eq!(
        remap_unsupported_model("gemini-3.1-pro-high"),
        "gemini-pro-agent"
    );
    for model in [
        "gemini-3.1-pro-low",
        "gemini-pro-agent",
        "gemini-3-flash",
        "claude-sonnet-4-6",
        "gpt-oss-120b-medium",
        "default",
    ] {
        assert_eq!(remap_unsupported_model(model), model);
    }
}

#[test]
fn resolve_model_for_request_default_prefers_gemini_catalog_model() {
    let provider = AntigravityProvider::new();
    *provider
        .backend_default_model
        .write()
        .expect("default lock") = None;
    *provider.fetched_catalog.write().expect("catalog lock") = vec![
        CatalogModel {
            id: "claude-opus-4-6-thinking".to_string(),
            display_name: None,
            reset_time: None,
            tag_title: None,
            model_provider: None,
            max_tokens: None,
            max_output_tokens: None,
            recommended: true,
            available: true,
            remaining_fraction_milli: Some(1000),
        },
        CatalogModel {
            id: "gemini-3-flash".to_string(),
            display_name: None,
            reset_time: None,
            tag_title: None,
            model_provider: None,
            max_tokens: None,
            max_output_tokens: None,
            recommended: false,
            available: true,
            remaining_fraction_milli: Some(1000),
        },
    ];

    // Even though Claude is listed first (and recommended), the default alias
    // resolves to the Gemini model, which works reliably with tool use on the
    // Cloud Code backend. Claude on this backend rejects jcode's tool schemas.
    assert_eq!(
        provider.resolve_model_for_request("default"),
        "gemini-3-flash"
    );
}

#[test]
fn resolve_model_for_request_default_falls_back_to_any_catalog_model_without_gemini() {
    let provider = AntigravityProvider::new();
    *provider
        .backend_default_model
        .write()
        .expect("default lock") = None;
    *provider.fetched_catalog.write().expect("catalog lock") = vec![CatalogModel {
        id: "claude-opus-4-6-thinking".to_string(),
        display_name: None,
        reset_time: None,
        tag_title: None,
        model_provider: None,
        max_tokens: None,
        max_output_tokens: None,
        recommended: true,
        available: true,
        remaining_fraction_milli: Some(1000),
    }];

    // With no Gemini model available, fall back to the first available catalog
    // model rather than the hardcoded default.
    assert_eq!(
        provider.resolve_model_for_request("default"),
        "claude-opus-4-6-thinking"
    );
}

#[tokio::test]
async fn complete_uses_native_https_transport_not_cli_subprocess() {
    let provider = AntigravityProvider::new();
    let mut stream = provider
        .complete(&[], &[], "say hello", None)
        .await
        .expect("create stream");

    let first_event = stream
        .next()
        .await
        .expect("first event")
        .expect("connection event");

    match first_event {
        StreamEvent::ConnectionType { connection } => {
            assert_eq!(connection, "https");
            assert_ne!(connection, "cli subprocess");
        }
        other => panic!("expected connection type, got {other:?}"),
    }
}

#[test]
fn model_is_claude_detects_anthropic_models_only() {
    assert!(model_is_claude("claude-sonnet-4-6"));
    assert!(model_is_claude("claude-opus-4-6-thinking"));
    assert!(model_is_claude("CLAUDE-SONNET"));
    assert!(!model_is_claude("gemini-3-flash"));
    assert!(!model_is_claude("gpt-oss-120b-medium"));
    assert!(!model_is_claude("default"));
}

#[test]
fn flatten_schema_combiners_collapses_anyof_to_first_branch() {
    // Mirrors the real `bg` tool's `status_filter` schema that the Antigravity
    // Claude backend rejects.
    let schema = serde_json::json!({
        "anyOf": [
            { "type": "string" },
            { "items": { "type": "string" }, "type": "array" }
        ],
        "description": "Status filter string or array."
    });

    let flattened = flatten_schema_combiners(&schema);

    assert!(flattened.get("anyOf").is_none(), "anyOf must be removed");
    assert_eq!(flattened["type"], serde_json::json!("string"));
    // Sibling metadata is preserved onto the chosen branch.
    assert_eq!(
        flattened["description"],
        serde_json::json!("Status filter string or array.")
    );
}

#[test]
fn flatten_schema_combiners_recurses_into_nested_properties() {
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status_filter": {
                "oneOf": [
                    { "type": "string" },
                    { "type": "array" }
                ]
            },
            "name": { "type": "string" }
        }
    });

    let flattened = flatten_schema_combiners(&schema);

    assert_eq!(
        flattened["properties"]["status_filter"]["type"],
        serde_json::json!("string")
    );
    assert!(
        flattened["properties"]["status_filter"]
            .get("oneOf")
            .is_none()
    );
    // Untouched branches are preserved verbatim.
    assert_eq!(
        flattened["properties"]["name"]["type"],
        serde_json::json!("string")
    );
}

#[test]
fn flatten_schema_combiners_collapses_allof_inside_array_items() {
    let schema = serde_json::json!({
        "type": "array",
        "items": {
            "allOf": [
                { "type": "object", "properties": { "tool": { "type": "string" } } }
            ]
        }
    });

    let flattened = flatten_schema_combiners(&schema);

    assert!(flattened["items"].get("allOf").is_none());
    assert_eq!(flattened["items"]["type"], serde_json::json!("object"));
}

#[test]
fn flatten_schema_combiners_leaves_combiner_free_schema_unchanged() {
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "task_ids": { "type": "array", "items": { "type": "string" } },
            "intent": { "type": "string" }
        },
        "required": ["intent"]
    });

    assert_eq!(flatten_schema_combiners(&schema), schema);
}

#[test]
fn model_is_gemini_detects_gemini_models_only() {
    assert!(model_is_gemini("gemini-3-flash"));
    assert!(model_is_gemini("gemini-2.5-pro"));
    assert!(model_is_gemini("GEMINI-3-FLASH"));
    assert!(!model_is_gemini("claude-sonnet-4-6"));
    assert!(!model_is_gemini("gpt-oss-120b-medium"));
    assert!(!model_is_gemini("default"));
}

#[test]
fn strip_numeric_schema_bounds_drops_array_and_string_and_object_bounds() {
    // Mirrors the real `batch` tool schema that the gpt-oss backend rejects
    // because it re-encodes the integer bound as the string "10".
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "tool_calls": {
                "type": "array",
                "items": { "type": "object" },
                "minItems": 1,
                "maxItems": 10
            },
            "name": { "type": "string", "minLength": 1, "maxLength": 64 }
        },
        "minProperties": 1,
        "maxProperties": 5
    });

    let stripped = strip_numeric_schema_bounds(&schema);

    let tool_calls = &stripped["properties"]["tool_calls"];
    assert!(tool_calls.get("minItems").is_none());
    assert!(tool_calls.get("maxItems").is_none());
    // Structural keys are preserved.
    assert_eq!(tool_calls["type"], serde_json::json!("array"));
    assert_eq!(tool_calls["items"]["type"], serde_json::json!("object"));

    let name = &stripped["properties"]["name"];
    assert!(name.get("minLength").is_none());
    assert!(name.get("maxLength").is_none());
    assert_eq!(name["type"], serde_json::json!("string"));

    assert!(stripped.get("minProperties").is_none());
    assert!(stripped.get("maxProperties").is_none());
}

#[test]
fn antigravity_gemini_uses_the_same_dialect_as_the_native_gemini_provider() {
    // Antigravity's Gemini route reaches the same `generateContent` validator
    // as the native Gemini provider, so it must apply the identical dialect.
    // Historically it applied a laxer one and inherited every Gemini schema
    // outage a release late (#754), which is what the shared dialect prevents.
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status_filter": {
                "anyOf": [
                    { "type": "string" },
                    { "items": { "type": "string" }, "type": "array" }
                ]
            },
            "tool_calls": { "type": "array", "minItems": 1, "maxItems": 10 },
            "data": {
                "type": "object",
                "propertyNames": { "type": "string" },
                "additionalProperties": { "type": "string" }
            }
        }
    });

    let out = antigravity_compatible_schema(&schema, "gemini-3-flash");

    // Byte-identical to what the native Gemini provider would send.
    assert_eq!(
        out,
        jcode_provider_gemini::gemini_compatible_schema(&schema),
        "the two Gemini routes must not drift apart"
    );

    // Both keywords Gemini rejects are gone, at depth.
    assert!(out["properties"]["data"].get("propertyNames").is_none());
    assert!(
        out["properties"]["data"]
            .get("additionalProperties")
            .is_none()
    );

    // Everything load-bearing survives: combiner branches, types, bounds.
    assert_eq!(
        out["properties"]["status_filter"],
        schema["properties"]["status_filter"]
    );
    assert_eq!(
        out["properties"]["tool_calls"],
        schema["properties"]["tool_calls"]
    );
    assert_eq!(out["properties"]["data"]["type"], "object");
}

#[test]
fn antigravity_compatible_schema_flattens_combiners_for_claude_but_keeps_bounds() {
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status_filter": {
                "anyOf": [
                    { "type": "string" },
                    { "items": { "type": "string" }, "type": "array" }
                ]
            },
            "tool_calls": { "type": "array", "minItems": 1, "maxItems": 10 }
        }
    });

    let out = antigravity_compatible_schema(&schema, "claude-sonnet-4-6");

    // Combiner collapsed (Anthropic strictness)...
    assert!(out["properties"]["status_filter"].get("anyOf").is_none());
    assert_eq!(
        out["properties"]["status_filter"]["type"],
        serde_json::json!("string")
    );
    // ...but numeric bounds are retained for Claude (it accepts them).
    assert_eq!(
        out["properties"]["tool_calls"]["maxItems"],
        serde_json::json!(10)
    );
}

#[test]
fn antigravity_compatible_schema_strips_bounds_and_combiners_for_gpt_oss() {
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status_filter": {
                "anyOf": [
                    { "type": "string" },
                    { "items": { "type": "string" }, "type": "array" }
                ]
            },
            "tool_calls": { "type": "array", "minItems": 1, "maxItems": 10 }
        }
    });

    let out = antigravity_compatible_schema(&schema, "gpt-oss-120b-medium");

    // Combiner collapsed AND numeric bounds dropped (OpenAI-compatible bridge).
    assert!(out["properties"]["status_filter"].get("anyOf").is_none());
    assert_eq!(
        out["properties"]["status_filter"]["type"],
        serde_json::json!("string")
    );
    assert!(out["properties"]["tool_calls"].get("minItems").is_none());
    assert!(out["properties"]["tool_calls"].get("maxItems").is_none());
    assert_eq!(
        out["properties"]["tool_calls"]["type"],
        serde_json::json!("array")
    );
}

#[test]
fn is_retryable_empty_turn_detects_malformed_function_call() {
    // Empty content + MALFORMED_FUNCTION_CALL is the transient Gemini-3 failure we
    // retry transparently.
    let response: CodeAssistGenerateResponse = serde_json::from_value(serde_json::json!({
        "response": {
            "candidates": [{
                "content": {},
                "finishReason": "MALFORMED_FUNCTION_CALL",
                "finishMessage": "Malformed function call: print(default_api.read(...))"
            }]
        }
    }))
    .expect("decode malformed response");
    assert!(is_retryable_empty_turn(&response));

    // Reasoning parts are not an answer: a malformed turn that only produced
    // thinking is still an empty turn worth retrying.
    let thought_only: CodeAssistGenerateResponse = serde_json::from_value(serde_json::json!({
        "response": {
            "candidates": [{
                "content": {"parts": [{"text": "weighing options", "thought": true}]},
                "finishReason": "MALFORMED_FUNCTION_CALL"
            }]
        }
    }))
    .expect("decode thought-only response");
    assert!(is_retryable_empty_turn(&thought_only));
}

#[test]
fn is_retryable_empty_turn_ignores_normal_and_productive_turns() {
    // A normal STOP turn with text is never retried.
    let with_text: CodeAssistGenerateResponse = serde_json::from_value(serde_json::json!({
        "response": {
            "candidates": [{
                "content": {"parts": [{"text": "hello"}]},
                "finishReason": "STOP"
            }]
        }
    }))
    .expect("decode text response");
    assert!(!is_retryable_empty_turn(&with_text));

    // A turn with a function call is productive even with no text.
    let with_call: CodeAssistGenerateResponse = serde_json::from_value(serde_json::json!({
        "response": {
            "candidates": [{
                "content": {"parts": [{"functionCall": {"name": "read", "args": {}}}]},
                "finishReason": "STOP"
            }]
        }
    }))
    .expect("decode function call response");
    assert!(!is_retryable_empty_turn(&with_call));

    // An empty STOP turn (legitimately empty answer) is not retried in a loop.
    let empty_stop: CodeAssistGenerateResponse = serde_json::from_value(serde_json::json!({
        "response": {
            "candidates": [{ "content": {}, "finishReason": "STOP" }]
        }
    }))
    .expect("decode empty stop response");
    assert!(!is_retryable_empty_turn(&empty_stop));
}

#[test]
fn pseudo_tool_call_turn_only_matches_the_recovery_marker_as_a_call() {
    let response = |text: &str| {
        serde_json::from_value::<CodeAssistGenerateResponse>(serde_json::json!({
            "response": {
                "candidates": [{
                    "content": {"parts": [{"text": text}]},
                    "finishReason": "STOP"
                }]
            }
        }))
        .expect("decode response")
    };

    assert!(jcode_provider_antigravity::is_pseudo_tool_call_turn(
        &response("  [previous tool call] todo({\"todos\":[]})")
    ));
    assert!(!jcode_provider_antigravity::is_pseudo_tool_call_turn(
        &response("I saw [previous tool call] todo({}) in the transcript")
    ));
    assert!(!jcode_provider_antigravity::is_pseudo_tool_call_turn(
        &response("[previous tool call] was only a history marker")
    ));
    assert!(!jcode_provider_antigravity::is_pseudo_tool_call_turn(
        &response("ordinary answer")
    ));
}

/// End-to-end guard for the turn-2 HTTP 404: `--provider antigravity` gives the
/// agent this runtime directly, and session restore calls `set_model` with the
/// routing spec `antigravity:<model>`. The id we store is the id we put on the
/// wire, so it must be the bare model name.
#[test]
fn set_model_stores_bare_id_for_prefixed_session_restore_spec() {
    let provider = AntigravityProvider::new();

    provider
        .set_model("antigravity:gemini-3-flash")
        .expect("prefixed session-restore spec must be accepted");
    assert_eq!(
        provider.model(),
        "gemini-3-flash",
        "the wire model id must never carry the antigravity: routing prefix"
    );

    provider
        .set_model("gemini-3-flash")
        .expect("bare id must still be accepted");
    assert_eq!(provider.model(), "gemini-3-flash");

    assert!(
        provider.set_model("antigravity:").is_err(),
        "a prefix with no model must be rejected, not stored as an empty model"
    );
    assert!(provider.set_model("   ").is_err());
}

/// The headless `jcode run --provider antigravity -m <model>` path records the
/// folded route-free provider key `openai` on the session (Antigravity runs on
/// the OpenAI-format runtime), so resuming that session with an explicit model
/// hands this runtime the spec `openai:<model>`. Storing it verbatim made the
/// backend answer HTTP 404 "Requested entity was not found."
#[test]
fn set_model_strips_foreign_session_routing_prefix() {
    let provider = AntigravityProvider::new();

    provider
        .set_model("openai:gemini-4-neon-high")
        .expect("a folded session route prefix must be accepted");
    assert_eq!(provider.model(), "gemini-4-neon-high");

    provider
        .set_model("antigravity:openai:gemini-4-neon-high")
        .expect("stacked routing prefixes must still resolve to a bare id");
    assert_eq!(provider.model(), "gemini-4-neon-high");

    assert!(
        provider.set_model("openai:").is_err(),
        "a routing prefix with no model must be rejected"
    );
}

// ---- agy acp route ----------------------------------------------------------

/// Stand-in for `agy acp --stdio`. Its behaviour follows the file name:
/// `agy_fail_new` refuses session/new the way an unauthenticated agy does.
const FAKE_AGY: &str = r##"#!/usr/bin/env python3
import json
import os
import sys

NAME = os.path.basename(sys.argv[0])
FAIL_NEW = "fail_new" in NAME
NEON = ["gemini-4-neon-high", "gemini-4-neon-xhigh", "gemini-4-neon-medium", "gemini-4-neon-low"]
STATE = {"model": "gemini-4-neon", "level": "high"}


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def config_options():
    return [
        {"id": "model", "name": "Model", "category": "model", "type": "select",
         "currentValue": STATE["model"],
         "options": [{"value": "gemini-4-neon", "name": "Gemini Neon"},
                     {"value": "gemini-9-test", "name": "Test model"}]},
        {"id": "thought_level", "name": "Thinking Level", "category": "thought_level",
         "type": "select", "currentValue": STATE["level"],
         "options": [{"value": v, "name": v} for v in ["low", "medium", "high", "xhigh"]]},
    ]


def session_result():
    return {"sessionId": "fake-session", "configOptions": config_options(),
            "models": {"currentModelId": "gemini-4-neon-high",
                       "availableModels": [{"modelId": m, "name": m} for m in NEON]}}


def update(kind, **fields):
    body = {"sessionUpdate": kind}
    body.update(fields)
    send({"jsonrpc": "2.0", "method": "session/update",
          "params": {"sessionId": "fake-session", "update": body}})


def error(rid, code, message):
    send({"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}})


while True:
    raw = sys.stdin.readline()
    if not raw:
        break
    msg = json.loads(raw)
    method = msg.get("method")
    if method is None:
        continue
    rid = msg.get("id")
    params = msg.get("params", {})
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": 1,
            "agentInfo": {"name": "Antigravity ACP Server", "version": "fake"},
            "agentCapabilities": {}}})
    elif method == "session/new":
        if FAIL_NEW:
            error(rid, -32000, "Authentication required")
        else:
            send({"jsonrpc": "2.0", "id": rid, "result": session_result()})
    elif method == "session/set_config_option":
        config_id, value = params.get("configId"), params.get("value")
        if config_id == "model" and value in NEON:
            STATE["model"] = "gemini-4-neon"
            STATE["level"] = value.rsplit("-", 1)[1]
        elif config_id == "model" and value == "gemini-9-test":
            STATE["model"] = value
        elif config_id == "model":
            error(rid, -32602, "Unknown model ID: " + str(value))
            continue
        elif config_id == "thought_level":
            STATE["level"] = value
        send({"jsonrpc": "2.0", "id": rid, "result": {"configOptions": config_options()}})
    elif method == "session/prompt":
        update("agent_message_chunk", messageId="step-1",
               content={"type": "text", "text": "PONG model=%s level=%s" % (STATE["model"], STATE["level"])})
        update("tool_call", toolCallId="t1", title="Read file", status="pending")
        send({"jsonrpc": "2.0", "id": 900, "method": "session/request_permission",
              "params": {"sessionId": "fake-session", "toolCall": {"toolCallId": "t1"}, "options": []}})
        sys.stdin.readline()
        update("tool_call_update", toolCallId="t1", status="completed")
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "stopReason": "end_turn",
            "usage": {"inputTokens": 120, "outputTokens": 8, "cachedReadTokens": 0}}})
    else:
        error(rid, -32601, "Method not found: " + method)
"##;

fn fake_agy(name: &str) -> (tempfile::TempDir, PathBuf) {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(name);
    std::fs::write(&path, FAKE_AGY).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    (dir, path)
}

fn with_temp_home<T>(test: impl FnOnce() -> T) -> T {
    let _guard = jcode_base::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous = std::env::var_os("JCODE_HOME");
    jcode_base::env::set_var("JCODE_HOME", home.path());
    let result = test();
    match previous {
        Some(value) => jcode_base::env::set_var("JCODE_HOME", value),
        None => jcode_base::env::remove_var("JCODE_HOME"),
    }
    result
}

fn block_on<F: std::future::Future>(future: F) -> F::Output {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(future)
}

fn acp_provider(binary: PathBuf, model: &str) -> AntigravityProvider {
    let mut provider = context_test_provider(model, None);
    provider.agy_binary = Some(binary);
    provider
}

async fn turn_events(provider: &AntigravityProvider) -> Vec<anyhow::Result<StreamEvent>> {
    let messages = vec![Message::user("hello")];
    let mut stream = provider
        .complete(&messages, &[], "Be terse.", None)
        .await
        .unwrap();
    let mut events = Vec::new();
    while let Some(event) = stream.next().await {
        events.push(event);
    }
    events
}

fn ok_events(events: Vec<anyhow::Result<StreamEvent>>) -> Vec<StreamEvent> {
    events.into_iter().map(|event| event.unwrap()).collect()
}

fn reply_text(events: &[StreamEvent]) -> String {
    events
        .iter()
        .filter_map(|event| match event {
            StreamEvent::TextDelta(text) => Some(text.as_str()),
            _ => None,
        })
        .collect()
}

#[test]
fn acp_turn_streams_text_usage_and_end_turn() {
    with_temp_home(|| {
        let (_dir, binary) = fake_agy("agy_ok");
        let provider = acp_provider(binary, "default");
        let events = ok_events(block_on(turn_events(&provider)));
        assert_eq!(reply_text(&events), "PONG model=gemini-4-neon level=high");
        assert!(events.iter().any(|event| matches!(
            event,
            StreamEvent::TokenUsage {
                input_tokens: Some(120),
                output_tokens: Some(8),
                ..
            }
        )));
        assert!(events.iter().any(|event| matches!(
            event,
            StreamEvent::MessageEnd { stop_reason: Some(reason) } if reason.as_str() == "end_turn"
        )));
    });
}

#[test]
fn acp_turn_selects_neon_low_as_model_and_thought_level() {
    with_temp_home(|| {
        let (_dir, binary) = fake_agy("agy_ok");
        let provider = acp_provider(binary, "gemini-4-neon-low");
        let events = ok_events(block_on(turn_events(&provider)));
        assert_eq!(reply_text(&events), "PONG model=gemini-4-neon level=low");
    });
}

/// The `agy` ACP transport is opt-in. An installed `agy` (or `JCODE_AGY_BIN`)
/// must not silently take over, otherwise a `gemini-4-neon-*` turn could run
/// through agy's own conversation and credentials instead of jcode's
/// authenticated native route, which is the only one that caches input.
#[test]
fn agy_acp_transport_is_opt_in() {
    with_temp_home(|| {
        let (_dir, binary) = fake_agy("agy_ok");
        let previous_bin = std::env::var_os("JCODE_AGY_BIN");
        let previous_opt_in = std::env::var_os(AGY_ACP_ENV);
        jcode_base::env::set_var("JCODE_AGY_BIN", &binary);

        for opt_in in [None, Some(""), Some("0"), Some("false"), Some(" off ")] {
            match opt_in {
                Some(value) => jcode_base::env::set_var(AGY_ACP_ENV, value),
                None => jcode_base::env::remove_var(AGY_ACP_ENV),
            }
            let provider = AntigravityProvider::new();
            assert!(provider.uses_native_route(), "opt_in={opt_in:?}");
            assert!(provider.agy_binary.is_none(), "opt_in={opt_in:?}");
        }

        jcode_base::env::set_var(AGY_ACP_ENV, "1");
        let opted_in = AntigravityProvider::new();
        assert!(!opted_in.uses_native_route());
        assert_eq!(opted_in.agy_binary.as_deref(), Some(binary.as_path()));

        match previous_bin {
            Some(value) => jcode_base::env::set_var("JCODE_AGY_BIN", value),
            None => jcode_base::env::remove_var("JCODE_AGY_BIN"),
        }
        match previous_opt_in {
            Some(value) => jcode_base::env::set_var(AGY_ACP_ENV, value),
            None => jcode_base::env::remove_var(AGY_ACP_ENV),
        }
    });
}

#[test]
fn acp_turn_reports_a_model_agy_does_not_offer_as_an_error() {
    with_temp_home(|| {
        let (_dir, binary) = fake_agy("agy_ok");
        let provider = acp_provider(binary, "gemini-not-offered");
        let events = block_on(turn_events(&provider));
        let errors: Vec<String> = events
            .iter()
            .filter_map(|event| event.as_ref().err())
            .map(|err| format!("{err:#}"))
            .collect();
        assert!(
            errors.iter().any(|err| err.contains("Unknown model ID")),
            "{errors:?}"
        );
        assert!(
            !events
                .iter()
                .any(|event| matches!(event, Ok(StreamEvent::MessageEnd { .. })))
        );
    });
}

#[test]
fn acp_catalog_discovers_neon_and_made_up_models_from_agy() {
    with_temp_home(|| {
        let (_dir, binary) = fake_agy("agy_ok");
        let provider = acp_provider(binary, "default");
        block_on(provider.refresh_model_catalog()).unwrap();
        let ids: Vec<String> = provider
            .fetched_catalog
            .read()
            .unwrap()
            .iter()
            .map(|model| model.id.clone())
            .collect();
        assert!(ids.contains(&"gemini-4-neon-high".to_string()), "{ids:?}");
        assert!(ids.contains(&"gemini-9-test".to_string()), "{ids:?}");
        assert_eq!(
            provider.backend_default_model.read().unwrap().as_deref(),
            Some("gemini-4-neon-high")
        );
    });
}

#[test]
fn acp_failed_catalog_refresh_keeps_last_good_models() {
    with_temp_home(|| {
        let (_dir, binary) = fake_agy("agy_fail_new");
        let provider = acp_provider(binary, "default");
        *provider.fetched_catalog.write().unwrap() =
            vec![transport::catalog_model("gemini-4-neon-low", None)];
        assert!(block_on(provider.refresh_model_catalog()).is_err());
        let ids: Vec<String> = provider
            .fetched_catalog
            .read()
            .unwrap()
            .iter()
            .map(|model| model.id.clone())
            .collect();
        assert_eq!(ids, vec!["gemini-4-neon-low".to_string()]);
    });
}

#[test]
fn acp_tool_call_is_shown_as_status_and_not_run_again() {
    with_temp_home(|| {
        let (_dir, binary) = fake_agy("agy_ok");
        let provider = acp_provider(binary, "default");
        let events = ok_events(block_on(turn_events(&provider)));
        assert!(events.iter().any(|event| matches!(
            event,
            StreamEvent::StatusDetail { detail } if detail.as_str() == "Antigravity: Read file (completed)"
        )));
        assert!(
            !events
                .iter()
                .any(|event| matches!(event, StreamEvent::ToolUseStart { .. }))
        );
    });
}

#[test]
fn agy_binary_prefers_the_override_then_searches_path() {
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    std::fs::write(&agy, "").unwrap();
    let path_var = format!("/nonexistent-agy-dir:{}", dir.path().display());
    assert_eq!(
        transport::agy_binary_from(Some("/opt/agy-custom"), Some(&path_var)),
        Some(PathBuf::from("/opt/agy-custom"))
    );
    assert_eq!(
        transport::agy_binary_from(Some("  "), Some(&path_var)),
        Some(agy.clone())
    );
    assert_eq!(transport::agy_binary_from(None, Some(&path_var)), Some(agy));
    assert_eq!(
        transport::agy_binary_from(None, Some("/nonexistent-agy-dir")),
        None
    );
    assert_eq!(transport::agy_binary_from(None, None), None);
}

#[test]
fn acp_transcript_puts_system_then_each_turn_in_order() {
    let text = transport::transcript_prompt(
        "Be terse.",
        &[Message::user("first question"), Message::user("  second  ")],
    );
    assert_eq!(text, "Be terse.\n\nUser: first question\n\nUser: second");
}

#[test]
fn static_fallback_lists_the_gemini_neon_ids_agy_offers() {
    for id in [
        "gemini-4-neon-low",
        "gemini-4-neon-medium",
        "gemini-4-neon-high",
        "gemini-4-neon-xhigh",
    ] {
        assert!(
            jcode_provider_antigravity::AVAILABLE_MODELS.contains(&id),
            "the static fallback must list {id} even when no catalog can be fetched"
        );
    }
}

/// Serve one HTTP request with a fixed SSE body and return the endpoint URL.
fn serve_sse_once(body: &'static str) -> String {
    serve_sse_once_capturing(body).0
}

/// Like [`serve_sse_once`], but also hands back the request body the client
/// sent, so a test can assert what the provider actually asked the backend for.
fn serve_sse_once_capturing(body: &'static str) -> (String, std::sync::mpsc::Receiver<String>) {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let (request_tx, request_rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let _ = stream.set_read_timeout(Some(std::time::Duration::from_millis(200)));
            let mut buffer = [0u8; 4096];
            let mut seen = Vec::new();
            // Drain the request headers and (partial) body so the client never
            // sees a reset while it is still writing.
            while let Ok(read) = stream.read(&mut buffer) {
                if read == 0 {
                    break;
                }
                seen.extend_from_slice(&buffer[..read]);
            }
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.flush();
            let _ = request_tx.send(String::from_utf8_lossy(&seen).into_owned());
        }
    });
    (format!("http://{addr}"), request_rx)
}

fn seed_consumer_token() {
    let tokens = jcode_base::auth::antigravity::AntigravityTokens {
        access_token: "test-access-token".to_string(),
        refresh_token: "test-refresh-token".to_string(),
        expires_at: Utc::now().timestamp_millis() + 3_600_000,
        email: None,
        project_id: Some(jcode_provider_antigravity::CONSUMER_PROJECT_ID.to_string()),
        auth_method: Some(jcode_base::auth::antigravity::CONSUMER_AUTH_METHOD.to_string()),
        client_id: Some(
            "111111111111-fakeconsumerclientidfortests123456.apps.googleusercontent.com"
                .to_string(),
        ),
        client_secret: None,
    };
    jcode_base::auth::antigravity::save_tokens(&tokens).unwrap();
}

const SSE_TEXT_BODY: &str = concat!(
    "data: {\"response\":{\"modelVersion\":\"gemini-4-neon\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Hello\"}]}}],\"usageMetadata\":{\"promptTokenCount\":100,\"candidatesTokenCount\":1,\"cachedContentTokenCount\":60}}}\n\n",
    "data: {\"response\":{\"modelVersion\":\"gemini-4-neon\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\" world\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":100,\"candidatesTokenCount\":2,\"cachedContentTokenCount\":60}}}\n\n",
    "data: {\"response\":{}}\n\n",
);

#[test]
fn native_route_streams_sse_text_and_usage() {
    let _guard = jcode_base::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous_home = std::env::var_os("JCODE_HOME");
    let previous_endpoint = std::env::var_os(jcode_provider_antigravity::ENDPOINT_ENV);
    jcode_base::env::set_var("JCODE_HOME", home.path());
    jcode_base::env::set_var(
        jcode_provider_antigravity::ENDPOINT_ENV,
        serve_sse_once(SSE_TEXT_BODY),
    );
    seed_consumer_token();
    let events = block_on(async {
        let provider = context_test_provider("gemini-4-neon-high", None);
        ok_events(turn_events(&provider).await)
    });
    match previous_home {
        Some(value) => jcode_base::env::set_var("JCODE_HOME", value),
        None => jcode_base::env::remove_var("JCODE_HOME"),
    }
    match previous_endpoint {
        Some(value) => jcode_base::env::set_var(jcode_provider_antigravity::ENDPOINT_ENV, value),
        None => jcode_base::env::remove_var(jcode_provider_antigravity::ENDPOINT_ENV),
    }

    // Text must reach the consumer as it arrives, one delta per streamed chunk.
    assert_eq!(reply_text(&events), "Hello world");
    assert!(events.iter().any(|event| matches!(
        event,
        StreamEvent::ConnectionPhase {
            phase: ConnectionPhase::Streaming
        }
    )));
    assert!(events.iter().any(|event| matches!(
        event,
        StreamEvent::ResolvedModel { model } if model == "gemini-4-neon"
    )));
    let usages: Vec<_> = events
        .iter()
        .filter_map(|event| match event {
            StreamEvent::TokenUsage {
                input_tokens,
                output_tokens,
                cache_read_input_tokens,
                ..
            } => Some((*input_tokens, *output_tokens, *cache_read_input_tokens)),
            _ => None,
        })
        .collect();
    assert_eq!(usages.first(), Some(&(Some(100), Some(1), Some(60))));
    assert_eq!(usages.last(), Some(&(Some(100), Some(2), Some(60))));
    assert!(matches!(
        events.last(),
        Some(StreamEvent::MessageEnd { stop_reason }) if stop_reason.as_deref() == Some("STOP")
    ));
}

const SSE_THINKING_BODY: &str = concat!(
    "data: {\"response\":{\"modelVersion\":\"gemini-4-neon\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Weighing the options\",\"thought\":true}]}}],\"usageMetadata\":{\"promptTokenCount\":100,\"candidatesTokenCount\":3}}}\n\n",
    "data: {\"response\":{\"modelVersion\":\"gemini-4-neon\",\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"Answer\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":100,\"candidatesTokenCount\":5}}}\n\n",
);

/// Reasoning parts must reach the consumer as thinking, never as answer text,
/// and the turn must ask the backend for them: with thoughts requested the
/// model streams its reasoning from the first produced token instead of
/// staying silent until the answer is finished.
#[test]
fn native_route_streams_reasoning_as_thinking_not_text() {
    let _guard = jcode_base::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous_home = std::env::var_os("JCODE_HOME");
    let previous_endpoint = std::env::var_os(jcode_provider_antigravity::ENDPOINT_ENV);
    jcode_base::env::set_var("JCODE_HOME", home.path());
    let (endpoint, request_rx) = serve_sse_once_capturing(SSE_THINKING_BODY);
    jcode_base::env::set_var(jcode_provider_antigravity::ENDPOINT_ENV, endpoint);
    seed_consumer_token();
    let events = block_on(async {
        let provider = context_test_provider("gemini-4-neon-high", None);
        ok_events(turn_events(&provider).await)
    });
    match previous_home {
        Some(value) => jcode_base::env::set_var("JCODE_HOME", value),
        None => jcode_base::env::remove_var("JCODE_HOME"),
    }
    match previous_endpoint {
        Some(value) => jcode_base::env::set_var(jcode_provider_antigravity::ENDPOINT_ENV, value),
        None => jcode_base::env::remove_var(jcode_provider_antigravity::ENDPOINT_ENV),
    }

    let thinking: String = events
        .iter()
        .filter_map(|event| match event {
            StreamEvent::ThinkingDelta(text) => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(thinking, "Weighing the options");
    assert_eq!(
        reply_text(&events),
        "Answer",
        "reasoning must not be spliced into the reply text"
    );

    let request = request_rx
        .recv_timeout(std::time::Duration::from_secs(5))
        .expect("the mock server should have seen the request");
    assert!(
        request.contains("\"includeThoughts\":true"),
        "the request must ask for reasoning parts, got: {request}"
    );
}

const SSE_TOOL_BODY: &str = concat!(
    "data: {\"response\":{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"name\":\"read_file\",\"args\":{\"path\":\"a.txt\"},\"id\":\"call-1\"},\"thoughtSignature\":\"sig-1\"}]}}]}}\n\n",
    "data: {\"response\":{\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[]},\"finishReason\":\"STOP\"}]}}\n\n",
);

#[test]
fn native_route_streams_tool_calls_with_their_signature() {
    let _guard = jcode_base::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous_home = std::env::var_os("JCODE_HOME");
    let previous_endpoint = std::env::var_os(jcode_provider_antigravity::ENDPOINT_ENV);
    jcode_base::env::set_var("JCODE_HOME", home.path());
    jcode_base::env::set_var(
        jcode_provider_antigravity::ENDPOINT_ENV,
        serve_sse_once(SSE_TOOL_BODY),
    );
    seed_consumer_token();
    let provider = context_test_provider("gemini-4-neon-high", None);
    let events = block_on(async {
        let messages = vec![Message::user("read a.txt")];
        let tools = vec![ToolDefinition::new(
            "read_file",
            "Read a file",
            json!({
                "type": "object",
                "properties": {"path": {"type": "string"}},
                "required": ["path"]
            }),
        )];
        let mut stream = provider
            .complete(&messages, &tools, "Be terse.", None)
            .await
            .unwrap();
        let mut events = Vec::new();
        while let Some(event) = stream.next().await {
            events.push(event.unwrap());
        }
        events
    });
    match previous_home {
        Some(value) => jcode_base::env::set_var("JCODE_HOME", value),
        None => jcode_base::env::remove_var("JCODE_HOME"),
    }
    match previous_endpoint {
        Some(value) => jcode_base::env::set_var(jcode_provider_antigravity::ENDPOINT_ENV, value),
        None => jcode_base::env::remove_var(jcode_provider_antigravity::ENDPOINT_ENV),
    }

    assert!(events.iter().any(|event| matches!(
        event,
        StreamEvent::ToolUseStart { name, .. } if name == "read_file"
    )));
    assert!(events.iter().any(|event| matches!(
        event,
        StreamEvent::ToolInputDelta(args) if args == "{\"path\":\"a.txt\"}"
    )));
    assert!(
        events
            .iter()
            .any(|event| matches!(event, StreamEvent::ToolUseEnd))
    );
    assert!(events.iter().any(|event| matches!(
        event,
        StreamEvent::ToolUseSignature(signature) if signature == "sig-1"
    )));
    assert!(matches!(
        events.last(),
        Some(StreamEvent::MessageEnd { stop_reason }) if stop_reason.as_deref() == Some("STOP")
    ));
}

#[test]
fn supports_image_input_matches_resolved_model_family() {
    for model in [
        "gemini-3-flash",
        "gemini-4-neon-high",
        "claude-sonnet-4-6",
        "claude-opus-4-6-thinking",
        "default",
    ] {
        let provider = context_test_provider(model, None);
        assert!(
            provider.supports_image_input(),
            "{model} is served by a vision-capable Gemini/Claude upstream"
        );
    }

    // The gpt-oss models are served through an OpenAI-compatible bridge that
    // does not accept Gemini inline image parts, so images must stay clamped.
    for model in ["gpt-oss-120b-medium", "gpt-3"] {
        let provider = context_test_provider(model, None);
        assert!(
            !provider.supports_image_input(),
            "{model} routes through the non-vision bridge"
        );
    }
}

#[test]
fn supports_image_input_is_false_on_the_agy_acp_transport() {
    // The ACP transcript flattens image blocks to "[image omitted]", so
    // advertising image support would silently drop user attachments.
    let (_dir, binary) = fake_agy("agy_ok");
    let provider = acp_provider(binary, "gemini-4-neon-high");
    assert!(!provider.supports_image_input());
}

#[test]
fn native_route_sends_image_attachments_as_inline_data() {
    let _guard = jcode_base::storage::lock_test_env();
    let home = tempfile::tempdir().unwrap();
    let previous_home = std::env::var_os("JCODE_HOME");
    let previous_endpoint = std::env::var_os(jcode_provider_antigravity::ENDPOINT_ENV);
    jcode_base::env::set_var("JCODE_HOME", home.path());
    let (endpoint, request_rx) = serve_sse_once_capturing(SSE_TEXT_BODY);
    jcode_base::env::set_var(jcode_provider_antigravity::ENDPOINT_ENV, endpoint);
    seed_consumer_token();
    let events = block_on(async {
        let provider = context_test_provider("gemini-4-neon-high", None);
        let messages = vec![Message::user_with_images(
            "what is in this screenshot?",
            vec![("image/png".to_string(), "iVBORw0KGgo=".to_string())],
        )];
        let mut stream = provider
            .complete(&messages, &[], "Be terse.", None)
            .await
            .unwrap();
        let mut events = Vec::new();
        while let Some(event) = stream.next().await {
            events.push(event.unwrap());
        }
        events
    });
    match previous_home {
        Some(value) => jcode_base::env::set_var("JCODE_HOME", value),
        None => jcode_base::env::remove_var("JCODE_HOME"),
    }
    match previous_endpoint {
        Some(value) => jcode_base::env::set_var(jcode_provider_antigravity::ENDPOINT_ENV, value),
        None => jcode_base::env::remove_var(jcode_provider_antigravity::ENDPOINT_ENV),
    }

    assert_eq!(reply_text(&events), "Hello world");
    let request = request_rx
        .recv_timeout(std::time::Duration::from_secs(5))
        .expect("the mock server should have seen the request");
    assert!(
        request.contains("\"inlineData\""),
        "the image must reach the backend as an inlineData part, got: {request}"
    );
    assert!(
        request.contains("\"mimeType\":\"image/png\""),
        "the image media type must survive, got: {request}"
    );
    assert!(
        request.contains("iVBORw0KGgo="),
        "the image bytes must survive, got: {request}"
    );
    assert!(
        !request.contains("[image omitted]") && !request.contains("[Image]"),
        "the image must not be replaced by a text marker, got: {request}"
    );
}
