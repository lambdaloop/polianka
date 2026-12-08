use super::{tests::*, *};

#[tokio::test]
async fn subscription_requires_live_capability_then_sends_bound_bearer() {
    let (base, worker) = mock_server(vec![
        (
            200,
            json!({"capabilities": {"memory_jev": true}}).to_string(),
            vec![],
        ),
        (200, response().to_string(), vec![]),
    ]);
    let client = mock_client(&base, JevProvider::Jcode);
    let value = client.evaluate(json!("state"), questions()).await.unwrap();
    assert_eq!(value, response());
    let requests = worker.join().unwrap();
    assert!(requests[0].starts_with("GET /v1/me "));
    assert!(requests[1].starts_with("POST /v1/decisions "));
    for request in requests {
        assert!(
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer test-route-secret\r\n")
        );
        assert!(!request.lines().next().unwrap().contains("secret"));
    }
}

#[tokio::test]
async fn missing_or_false_capability_never_posts_decisions() {
    for me in [
        json!({"tier": "flagship", "status": "active"}),
        json!({"capabilities": {"memory_jev": false}}),
        json!({"capabilities": {"memory_jev": "true"}}),
    ] {
        let (base, worker) = mock_server(vec![(200, me.to_string(), vec![])]);
        let client = mock_client(&base, JevProvider::Jcode);
        let error = client
            .evaluate(json!("state"), questions())
            .await
            .unwrap_err();
        assert!(error.to_string().contains("memory_jev"));
        assert_eq!(worker.join().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn transient_overload_is_retried_on_same_route_then_succeeds() {
    for status in [429, 502, 503, 504, 529] {
        let (base, worker) = mock_server(vec![
            (
                status,
                "{}".into(),
                vec![("Retry-After".into(), "1".into())],
            ),
            (status, "{}".into(), vec![]),
            (200, response().to_string(), vec![]),
        ]);
        let client = mock_client(&base, JevProvider::OpenRouter);
        let value = client.evaluate(json!("state"), questions()).await.unwrap();
        assert_eq!(value, response());
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 3);
        assert!(
            requests
                .iter()
                .all(|r| r.starts_with("POST /v1/decisions "))
        );
    }
}

#[tokio::test]
async fn gateway_plan_quota_is_not_retried_and_becomes_upgrade_prompt() {
    let quota = json!({"error": {
        "code": "quota_exceeded", "message": "server text", "purpose": "memory", "scope": "day",
        "limit": 2000, "tier": "plus", "upgrade_tier": "pro",
        "upgrade_url": "https://jcode.sh/pricing", "resets_at": "2026-09-27T00:00:00.000Z"
    }});
    let (base, worker) = mock_server(vec![
        (
            200,
            json!({"capabilities": {"memory_jev": true}}).to_string(),
            vec![],
        ),
        (
            429,
            quota.to_string(),
            vec![("Retry-After".into(), "80000".into())],
        ),
    ]);
    let client = mock_client(&base, JevProvider::Jcode);
    let error = client
        .evaluate(json!({"page": "p"}), questions())
        .await
        .unwrap_err();
    let notice = crate::subscription_notice::from_error(&error).expect("typed quota notice");
    assert_eq!(notice.feature, "memory");
    assert_eq!(notice.upgrade_tier.as_deref(), Some("pro"));
    assert!(error.to_string().contains("Upgrade to Pro"));
    assert!(error.to_string().contains("https://jcode.sh/pricing"));
    // One /me preflight and exactly one decision: plan quotas are never retried.
    assert_eq!(worker.join().unwrap().len(), 2);
}

#[tokio::test]
async fn gateway_quota_rejects_non_jcode_upgrade_links() {
    let quota = json!({"error": {"code": "quota_exceeded", "purpose": "memory", "tier": "plus",
        "upgrade_tier": "pro", "upgrade_url": "https://evil.example/pay"}});
    let (base, worker) = mock_server(vec![
        (
            200,
            json!({"capabilities": {"memory_jev": true}}).to_string(),
            vec![],
        ),
        (
            429,
            quota.to_string(),
            vec![("Retry-After".into(), "80000".into())],
        ),
    ]);
    let client = mock_client(&base, JevProvider::Jcode);
    let error = client.evaluate(json!("s"), questions()).await.unwrap_err();
    let notice = crate::subscription_notice::from_error(&error).unwrap();
    assert_eq!(notice.upgrade_url, None);
    assert!(!error.to_string().contains("evil.example"));
    worker.join().unwrap();
}

#[tokio::test]
async fn persistent_overload_fails_after_bounded_retries_without_echo() {
    for status in [429, 529] {
        let replies = (0..=TRANSIENT_RETRY_DELAYS.len())
            .map(|_| {
                (
                    status,
                    "private-provider-error test-route-secret".into(),
                    vec![],
                )
            })
            .collect();
        let (base, worker) = mock_server(replies);
        let client = mock_client(&base, JevProvider::OpenRouter);
        let detail = format!(
            "{:#}",
            client
                .evaluate(json!("private-state"), questions())
                .await
                .unwrap_err()
        );
        assert!(detail.contains(&status.to_string()));
        assert!(detail.contains("overloaded"));
        assert!(!detail.contains("test-route-secret"));
        assert!(!detail.contains("private-state"));
        assert_eq!(
            worker.join().unwrap().len(),
            TRANSIENT_RETRY_DELAYS.len() + 1
        );
    }
}

#[tokio::test]
async fn auth_billing_and_redirect_errors_are_redacted_and_never_retried() {
    for status in [401, 402, 403, 404, 500, 302, 307] {
        let headers = vec![("Location".into(), "http://127.0.0.1:1/never-follow".into())];
        let (base, worker) = mock_server(vec![(
            status,
            "private-provider-error test-route-secret".into(),
            headers,
        )]);
        let client = mock_client(&base, JevProvider::OpenRouter);
        let error = client
            .evaluate(json!("private-state"), questions())
            .await
            .unwrap_err();
        let detail = format!("{error:#}");
        assert!(detail.contains(&status.to_string()));
        assert!(!detail.contains("test-route-secret"));
        assert!(!detail.contains("private-provider-error"));
        assert!(!detail.contains("private-state"));
        assert_eq!(worker.join().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn oversized_and_invalid_json_responses_are_rejected_without_echo() {
    for body in [
        "x".repeat(MAX_RESPONSE_BYTES + 1),
        "private-response-invalid-json".into(),
    ] {
        let (base, worker) = mock_server(vec![(200, body, vec![])]);
        let client = mock_client(&base, JevProvider::TypeSafe);
        let error = client
            .evaluate(json!("state"), questions())
            .await
            .unwrap_err();
        assert!(!format!("{error:#}").contains("private-response"));
        worker.join().unwrap();
    }
}

#[tokio::test]
async fn streamed_body_limit_is_enforced_without_content_length() {
    let (base, worker) = mock_server(vec![(
        200,
        "x".repeat(MAX_RESPONSE_BYTES + 1),
        vec![("Transfer-Encoding".into(), "chunked".into())],
    )]);
    let client = mock_client(&base, JevProvider::Aimlapi);
    let error = client
        .evaluate(json!("state"), questions())
        .await
        .unwrap_err();
    assert!(error.to_string().contains("bounded response size"));
    worker.join().unwrap();
}

#[tokio::test]
async fn failed_preflight_does_not_send_decision_request() {
    for (status, body, headers) in [
        (401, "private-account-response".into(), vec![]),
        (200, "x".repeat(MAX_ME_BYTES + 1), vec![]),
        (
            307,
            "private-account-response".into(),
            vec![("Location".into(), "https://untrusted.example/me".into())],
        ),
    ] {
        let (base, worker) = mock_server(vec![(status, body, headers)]);
        let client = mock_client(&base, JevProvider::Jcode);
        let error = client
            .evaluate(json!("state"), questions())
            .await
            .unwrap_err();
        assert!(!format!("{error:#}").contains("private-account-response"));
        let requests = worker.join().unwrap();
        assert_eq!(requests.len(), 1);
        assert!(requests[0].starts_with("GET /v1/me "));
    }
}

#[test]
fn laya_local_and_private_endpoints_bypass_the_http_proxy() {
    assert!(should_bypass_proxy(
        JevProvider::Laya,
        "http://127.0.0.1:8080/v1/systemone"
    ));
    assert!(should_bypass_proxy(
        JevProvider::Laya,
        "http://100.87.178.69:8000/v1/systemone"
    ));
    assert!(!should_bypass_proxy(
        JevProvider::TypeSafe,
        "https://api.typesafe.ai/v1/systemone"
    ));
}
