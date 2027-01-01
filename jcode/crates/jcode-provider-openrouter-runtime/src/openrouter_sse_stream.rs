use super::*;
use futures::Stream;
use jcode_provider_openrouter::stream::OpenRouterStream;
use std::pin::Pin;

fn local_endpoint_troubleshooting_hint(api_base: &str, model: &str) -> &'static str {
    let lower = api_base.to_ascii_lowercase();
    if lower.contains("localhost:11434") || lower.contains("127.0.0.1:11434") {
        return "Ollama hint: make sure `ollama serve` is running, the model is installed with `ollama pull <model>`, and run jcode with an installed model, for example `jcode --provider ollama --model llama3.2 run 'hello'`. If replies ignore earlier turns, Ollama is truncating the prompt to its serving context: restart it with a larger window, e.g. `OLLAMA_CONTEXT_LENGTH=65536 ollama serve`.";
    }

    if lower.contains("localhost:1234") || lower.contains("127.0.0.1:1234") {
        return "LM Studio hint: start the Local Server in LM Studio, load a chat model, and run jcode with the exact model id shown by LM Studio's /v1/models endpoint.";
    }

    if lower.contains("localhost") || lower.contains("127.0.0.1") || lower.contains("[::1]") {
        return "Local endpoint hint: make sure the server is running, the base URL includes /v1, the selected model is loaded, and the server supports streaming POST /chat/completions.";
    }

    let _ = model;
    "Hint: check network connectivity, DNS/TLS, that the base URL includes the API version (usually /v1), and that the model exists on the provider."
}

/// Hint for a request the server answered with an error status. The network
/// is working (a response came back), so connectivity advice would mislead:
/// point at the key, the account balance, or the model instead.
fn http_status_hint(status: u16, api_base: &str, model: &str) -> &'static str {
    let endpoint_hint = local_endpoint_troubleshooting_hint(api_base, model);
    let is_local = !endpoint_hint.starts_with("Hint: check network");
    match status {
        401 | 403 => {
            "Hint: the provider rejected the API key. Check that the key is valid and allowed to use this model, or switch to another provider with /model."
        }
        402 => {
            "Hint: this is a billing limit, not a network problem. The key's balance or token allowance is used up: raise the limit or top up in the provider's dashboard, use another key, or switch to another provider with /model."
        }
        // Local servers (Ollama, LM Studio) answer 404 for a model that is
        // not installed or loaded, which their own hint already explains.
        404 if !is_local => {
            "Hint: the endpoint or model was not found. Check that the base URL includes the API version (usually /v1) and that the model exists on the provider."
        }
        // The provider answered, so this is server-side overload or failure,
        // not connectivity (#1596). These are retried before surfacing.
        500..=599 if !is_local => {
            "Hint: the provider is overloaded or having a temporary server problem, not a network problem. jcode already retried; try again shortly or switch to another provider with /model."
        }
        _ => endpoint_hint,
    }
}

// ============================================================================
// SSE Stream Parser
// ============================================================================

#[expect(
    clippy::too_many_arguments,
    reason = "stream helpers thread transport, auth, request, event channel, and pin state explicitly"
)]
pub(super) async fn run_stream_with_retries(
    client: Client,
    api_base: String,
    auth: ProviderAuth,
    send_openrouter_headers: bool,
    conversation_id: String,
    mut request: Value,
    azure_responses: bool,
    tx: mpsc::Sender<Result<StreamEvent>>,
    provider_pin: Arc<Mutex<Option<ProviderPin>>>,
    model: String,
    responses_api: bool,
    applied_reasoning_exclusions: Vec<String>,
) {
    let mut last_error = None;
    let mut next_retry_delay = None;
    let config = jcode_base::config::config();
    let max_retries = config.provider.max_retries.max(1);
    let retry_backoff_cap =
        std::time::Duration::from_secs(config.provider.retry_backoff_cap_secs.max(1));

    let mut attempt = 0;
    let mut retried_without_reasoning_exclusions = false;
    let mut immediate_retry = false;
    while attempt < max_retries {
        if immediate_retry {
            immediate_retry = false;
        } else if attempt > 0 {
            let delay = jcode_provider_core::retry_after::retry_delay(
                attempt,
                RETRY_BASE_DELAY_MS,
                next_retry_delay.take(),
            )
            .min(retry_backoff_cap);
            tokio::time::sleep(delay).await;
            jcode_base::logging::info(&format!(
                "Retrying API request using {} (attempt {}/{})",
                auth.label(),
                attempt + 1,
                max_retries
            ));
        }

        jcode_base::logging::info(&format!(
            "API stream attempt {}/{} over HTTPS transport (model: {}, endpoint: {}, auth: {})",
            attempt + 1,
            max_retries,
            model,
            api_base,
            auth.label()
        ));

        // Track whether this attempt streams replay-visible output so a
        // mid-stream transport fault can roll the partial output back on the
        // consumer before the retry replays the response from the top.
        let (attempt_tx, attempt_guard) =
            jcode_provider_core::attempt_tracker::track_attempt_output(tx.clone());

        // Retries use a fresh unpooled client: the fault that broke attempt N
        // (e.g. TLS BadRecordMac from a corrupting middlebox) may also have
        // poisoned other idle pooled connections opened through the same path,
        // so reusing the shared pool can fail identically. A fresh client
        // guarantees a brand-new TCP+TLS connection.
        let attempt_client = if attempt == 0 {
            client.clone()
        } else {
            jcode_provider_core::fresh_transport_client()
        };

        match stream_response(
            attempt_client,
            api_base.clone(),
            auth.clone(),
            send_openrouter_headers,
            &conversation_id,
            &request,
            azure_responses,
            attempt_tx,
            Arc::clone(&provider_pin),
            model.clone(),
            responses_api,
        )
        .await
        {
            Ok(()) => {
                let _ = attempt_guard.finish().await;
                return;
            }
            Err(e) => {
                let saw_output = attempt_guard.finish().await;
                if !retried_without_reasoning_exclusions
                    && e.downcast_ref::<ProviderExclusionRefusal>().is_some()
                {
                    // Strip exactly the quarantine entries this request carried.
                    // Another session may have already cleared the shared
                    // registry after a concurrent refusal, so reading it here
                    // would come back empty and lose the fallback.
                    let excluded = applied_reasoning_exclusions.clone();
                    if super::reasoning_drop_routing::remove_reasoning_drop_exclusions(
                        &mut request,
                        &excluded,
                    ) {
                        jcode_provider_openrouter::reasoning_feedback::clear_reasoning_drops(
                            &api_base, &model,
                        );
                        retried_without_reasoning_exclusions = true;
                        immediate_retry = true;
                        jcode_base::logging::warn(&format!(
                            "Provider routing excluded [{}] for dropping reasoning, which left no eligible offer for model {}; retrying once without those exclusions",
                            excluded.join(", "),
                            model
                        ));
                        continue;
                    }
                }
                // Full anyhow chain ({:#}) so a `.context(...)`-wrapped transport
                // cause (e.g. TLS BadRecordMac) is visible to the classifier.
                if retryable_stream_failure(&e) && attempt + 1 < max_retries {
                    if saw_output {
                        // Partial output already reached the consumer; tell it
                        // to discard the partial attempt so the retried
                        // response replays cleanly instead of duplicating.
                        jcode_base::logging::warn(&format!(
                            "Transient API error after partial output; rolling back partial attempt and retrying: {}",
                            e
                        ));
                        let _ = tx
                            .send(Ok(StreamEvent::RetryRollback {
                                attempt: attempt + 2,
                                max: max_retries,
                            }))
                            .await;
                    } else {
                        jcode_base::logging::info(&format!(
                            "Transient API error, will retry: {}",
                            e
                        ));
                    }
                    next_retry_delay = jcode_provider_core::retry_after::retry_after_from_error(&e);
                    last_error = Some(e);
                    attempt += 1;
                    continue;
                }

                let _ = tx.send(Err(e)).await;
                return;
            }
        }
    }

    if let Some(e) = last_error {
        let _ = tx
            .send(Err(anyhow::anyhow!(
                "Failed after {} retries: {}",
                max_retries,
                e
            )))
            .await;
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "stream helpers thread transport, auth, request, event channel, and pin state explicitly"
)]
async fn stream_response(
    client: Client,
    api_base: String,
    auth: ProviderAuth,
    send_openrouter_headers: bool,
    conversation_id: &str,
    request: &Value,
    azure_responses: bool,
    tx: mpsc::Sender<Result<StreamEvent>>,
    provider_pin: Arc<Mutex<Option<ProviderPin>>>,
    model: String,
    responses_api: bool,
) -> Result<()> {
    use jcode_message_types::ConnectionPhase;
    let _ = tx
        .send(Ok(StreamEvent::ConnectionPhase {
            phase: ConnectionPhase::SendingRequest,
        }))
        .await;
    let connect_start = std::time::Instant::now();
    let stream_idle_timeout = jcode_base::provider::stream_idle_timeout();

    let route = if azure_responses || responses_api {
        "responses"
    } else {
        "chat/completions"
    };
    let request_kind = if azure_responses {
        "Azure OpenAI Responses"
    } else {
        "OpenAI-compatible chat"
    };
    let url = format!("{}/{}", api_base, route);
    let mut req = apply_kimi_coding_agent_headers(
        auth.apply(
            client
                .post(&url)
                .header("Content-Type", "application/json")
                .header("Accept-Encoding", "identity"),
        )
        .await?,
        &api_base,
        Some(&model),
    );

    if send_openrouter_headers {
        req = req
            .header("HTTP-Referer", "https://github.com/jcode")
            .header("X-Title", "jcode");
    }
    req = apply_opencode_session_header(req, &api_base, conversation_id);
    req = apply_grok_cli_turn_headers(req, &auth, &model, conversation_id);

    let response = jcode_provider_core::transport::send_with_initial_response_timeout(
        req.json(request),
        stream_idle_timeout,
    )
    .await
    .with_context(|| {
        let hint = if azure_responses {
            "Hint: check the Azure deployment and that the endpoint supports /openai/v1/responses."
        } else {
            local_endpoint_troubleshooting_hint(&api_base, &model)
        };
        format!(
            "Failed to send {request_kind} request\n  endpoint: {}\n  model: {}\n  auth: {}\n{}",
            url,
            model,
            auth.label(),
            hint
        )
    })?;

    let connect_ms = connect_start.elapsed().as_millis();
    jcode_base::logging::info(&format!(
        "HTTP connection established in {}ms (status={})",
        connect_ms,
        response.status()
    ));

    if !response.status().is_success() {
        let status = response.status();
        let retry_after = jcode_provider_core::retry_after::retry_after(response.headers());
        let body = jcode_base::util::http_error_body(response, "HTTP error").await;
        let hint = if azure_responses {
            match status.as_u16() {
                401 | 402 | 403 | 500..=599 => http_status_hint(status.as_u16(), &api_base, &model),
                429 => {
                    "Hint: Azure rate limited the request; jcode will retry before returning this error."
                }
                _ => {
                    "Hint: check the Azure deployment and that the endpoint supports /openai/v1/responses."
                }
            }
        } else {
            http_status_hint(status.as_u16(), &api_base, &model)
        };
        let error = jcode_provider_core::retry_after::error_with_retry_after(
            format!(
                "{request_kind} request failed\n  endpoint: {}\n  model: {}\n  auth: {}\n  status: {}\n  response: {}\n{}",
                url,
                model,
                auth.label(),
                status,
                body,
                hint
            ),
            retry_after,
        );
        if body_reports_blocked_provider_refusal(&body) {
            return Err(anyhow::Error::new(ProviderExclusionRefusal {
                source: error,
            }));
        }
        return Err(error);
    }

    let _ = tx
        .send(Ok(StreamEvent::ConnectionPhase {
            phase: ConnectionPhase::WaitingForResponse,
        }))
        .await;

    let mut stream: Pin<Box<dyn Stream<Item = Result<StreamEvent>> + Send>> = if azure_responses {
        Box::pin(jcode_provider_openai::stream::OpenAIResponsesStream::new(
            response.bytes_stream(),
        ))
    } else if responses_api {
        Box::pin(super::opencode_go_responses::ResponsesStream::new(
            response.bytes_stream(),
        ))
    } else {
        Box::pin(OpenRouterStream::new(
            response.bytes_stream(),
            model.clone(),
            provider_pin,
        ))
    };

    // Idle timeout between streamed chunks. Configurable so slow reasoning
    // models (e.g. DeepSeek) that think silently for minutes before emitting
    // tokens don't trip a premature timeout (issue #196). Resolved from
    // `[provider] stream_idle_timeout_secs` / `JCODE_STREAM_IDLE_TIMEOUT_SECS`,
    // defaulting to 180s. Shared with the native provider paths (issue #434).
    let idle_timeout_secs = stream_idle_timeout.as_secs();

    let mut saw_message_end = false;
    let mut saw_reasoning = false;
    let mut upstream_provider: Option<String> = None;
    loop {
        let event = match tokio::time::timeout(stream_idle_timeout, stream.next()).await {
            Ok(Some(Ok(event))) => event,
            Ok(Some(Err(e))) => anyhow::bail!(
                "OpenAI-compatible stream error\n  endpoint: {}\n  model: {}\n  auth: {}\n  error: {}",
                url,
                model,
                auth.label(),
                e
            ),
            Ok(None) => break, // stream ended normally
            Err(_) => {
                jcode_base::logging::warn(&format!(
                    "OpenRouter SSE stream timed out (no data for {}s)",
                    idle_timeout_secs
                ));
                anyhow::bail!(
                    "OpenAI-compatible stream timeout\n  endpoint: {}\n  model: {}\n  auth: {}\n  timeout: no data received for {} seconds\n{}",
                    url,
                    model,
                    auth.label(),
                    idle_timeout_secs,
                    local_endpoint_troubleshooting_hint(&api_base, &model)
                );
            }
        };
        match &event {
            StreamEvent::ThinkingDelta(text) if !text.trim().is_empty() => {
                saw_reasoning = true;
            }
            StreamEvent::UpstreamProvider { provider } => {
                upstream_provider = Some(provider.clone());
            }
            _ => {}
        }
        if azure_responses {
            if let StreamEvent::Error {
                message,
                retry_after_secs,
                ..
            } = &event
            {
                return Err(azure_response_failure(message, *retry_after_secs));
            }
            if matches!(event, StreamEvent::MessageEnd { .. }) {
                saw_message_end = true;
            }
        } else if let StreamEvent::Error {
            message, retryable, ..
        } = &event
        {
            if stream_event_error_is_retryable(*retryable, message) {
                return Err(anyhow::Error::new(TransientStreamEventError {
                    message: message.clone(),
                }));
            }
        }
        if tx.send(Ok(event)).await.is_err() {
            return Ok(());
        }
        if saw_message_end {
            break;
        }
    }

    if azure_responses && !saw_message_end {
        return Err(anyhow::Error::new(AzureResponseFailure {
            retryable: true,
            source: anyhow::anyhow!(
                "Azure OpenAI Responses stream ended before response.completed"
            ),
        }));
    }

    if !saw_reasoning
        && let Some(provider) = upstream_provider.as_deref()
        && jcode_provider_openrouter::reasoning_feedback::request_expects_reasoning(request)
        && jcode_provider_openrouter::reasoning_feedback::record_reasoning_drop(
            &api_base, &model, provider,
        )
    {
        jcode_base::logging::warn(&format!(
            "Upstream provider {} finished model {} without reasoning although reasoning was requested; excluding it from future requests for {}s after {} drops",
            provider,
            model,
            jcode_provider_openrouter::reasoning_feedback::REASONING_DROP_TTL_SECS,
            jcode_provider_openrouter::reasoning_feedback::REASONING_DROP_EXCLUSION_THRESHOLD
        ));
    }

    Ok(())
}

/// An Azure protocol failure is not necessarily a transient transport failure.
/// Keep its retry decision separate from the legacy string classifier, and
/// retain the shared retry-hint error as a source for deadline extraction.
#[derive(Debug)]
struct AzureResponseFailure {
    retryable: bool,
    source: anyhow::Error,
}

impl std::fmt::Display for AzureResponseFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Display::fmt(&self.source, formatter)
    }
}

impl std::error::Error for AzureResponseFailure {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(self.source.as_ref())
    }
}

/// A provider refusal caused by the request's provider exclusions themselves.
///
/// Architect returns `no_eligible_offer` with `provider_blocked` entries when
/// the exchange's candidate exclude list leaves no offer. The stream retry loop
/// treats this specially and retries once without our reasoning-drop
/// exclusions instead of failing the turn.
#[derive(Debug)]
struct ProviderExclusionRefusal {
    source: anyhow::Error,
}

impl std::fmt::Display for ProviderExclusionRefusal {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.source.fmt(formatter)
    }
}

impl std::error::Error for ProviderExclusionRefusal {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(self.source.as_ref())
    }
}

/// A retryable error reported inside an SSE stream that already returned HTTP
/// 200 (for example Architect's `empty_response`: the model stopped after its
/// reasoning with no text and no tool call). The provider retry loop rolls
/// back any partial output and retries with exponential backoff.
#[derive(Debug)]
struct TransientStreamEventError {
    message: String,
}

impl std::fmt::Display for TransientStreamEventError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for TransientStreamEventError {}

fn stream_event_error_is_retryable(retryable: Option<bool>, message: &str) -> bool {
    if let Some(retryable) = retryable {
        return retryable;
    }
    let lower = message.to_ascii_lowercase();
    lower.contains("stopped the answer after its reasoning")
        || lower.contains("no text and no tool call")
        || lower.contains("empty_response")
}

fn body_reports_blocked_provider_refusal(body: &str) -> bool {
    let lower = body.to_ascii_lowercase();
    if lower.contains("no allowed providers") || lower.contains("no endpoints found") {
        return true;
    }
    let Ok(value) = serde_json::from_str::<Value>(body) else {
        return false;
    };
    let error = value.get("error").unwrap_or(&value);
    if error.get("code").and_then(Value::as_str) != Some("no_eligible_offer") {
        return false;
    }
    let blocked_offer = error
        .get("eligibility")
        .and_then(|eligibility| eligibility.get("excluded"))
        .and_then(Value::as_array)
        .is_some_and(|excluded| {
            excluded.iter().any(|entry| {
                entry.get("reason").and_then(Value::as_str) == Some("provider_blocked")
            })
        });
    if blocked_offer {
        return true;
    }
    [value.get("fixes"), error.get("fixes")]
        .into_iter()
        .flatten()
        .filter_map(Value::as_array)
        .flatten()
        .any(|fix| {
            fix.get("reason").and_then(Value::as_str) == Some("provider_blocked")
                && fix.get("param").and_then(Value::as_str) == Some("exchange.excluded_providers")
        })
}

fn retryable_stream_failure(error: &anyhow::Error) -> bool {
    if let Some(failure) = error.downcast_ref::<AzureResponseFailure>() {
        return failure.retryable;
    }
    if error.downcast_ref::<TransientStreamEventError>().is_some() {
        return true;
    }
    // A provider-blocked refusal is a request-exclusion problem, not a
    // transient market condition. The retry loop already handles our own
    // reasoning-drop exclusions by retrying once without them; if that did not
    // apply, the user's own exclusions are permanent and retrying would spin.
    if error.downcast_ref::<ProviderExclusionRefusal>().is_some() {
        return false;
    }
    // Preserve the existing classifier and full transport context for every
    // non-Azure failure, including HTTP errors and reqwest body errors.
    is_retryable_error(&format!("{error:#}").to_lowercase())
}

fn azure_response_failure(message: &str, retry_after_secs: Option<u64>) -> anyhow::Error {
    let lower = message.to_ascii_lowercase();
    // The shared Responses parser preserves error type/code in the message.
    // Permanent failures must win even if their prose mentions a timeout or
    // overload, or the server supplies a retry hint.
    let permanent = [
        "invalid_request",
        "invalid_argument",
        "content_filter",
        "content_policy",
        "authentication",
        "permission_denied",
        "insufficient_quota",
        "billing",
        "unauthorized",
        "forbidden",
        "model_not_found",
        "deployment_not_found",
        "tool argument snapshot differs",
    ]
    .iter()
    .any(|marker| lower.contains(marker));
    let transient = [
        "rate_limit",
        "rate limit",
        "server_error",
        "internal_error",
        "internal server error",
        "service_unavailable",
        "overloaded",
    ]
    .iter()
    .any(|marker| lower.contains(marker))
        || jcode_provider_core::is_transient_transport_error(&lower);
    let retry_after = retry_after_secs.and_then(|seconds| {
        jcode_provider_core::retry_after::retry_after_body(
            &serde_json::json!({"retry_after_seconds": seconds}).to_string(),
        )
    });
    anyhow::Error::new(AzureResponseFailure {
        retryable: !permanent && (transient || retry_after.is_some()),
        source: jcode_provider_core::retry_after::error_with_retry_after(
            format!("Azure OpenAI Responses stream error: {message}"),
            retry_after,
        ),
    })
}

#[cfg(test)]
#[path = "azure_retry_tests.rs"]
mod azure_retry_tests;

/// Extract the HTTP status code reported in a formatted provider error string.
///
/// Error strings produced in this module embed the status as `status: <code>`
/// (e.g. `status: 402 Payment Required`). The input may be lowercased before
/// it reaches here, so matching is case-insensitive.
fn parsed_http_status(error_str: &str) -> Option<u16> {
    let lower = error_str.to_ascii_lowercase();
    let idx = lower.find("status:")?;
    let rest = lower[idx + "status:".len()..].trim_start();
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    if digits.len() == 3 {
        digits.parse().ok()
    } else {
        None
    }
}

/// Whether a (lowercased) 429 body says the account's allowance is used up,
/// as opposed to asking the client to slow down.
fn is_exhausted_quota_error(error_str: &str) -> bool {
    [
        "freeusagelimiterror",
        "free usage limit",
        "insufficient_quota",
        "insufficient quota",
        "exceeded your current quota",
        "billing",
    ]
    .iter()
    .any(|marker| error_str.contains(marker))
}

fn is_retryable_error(error_str: &str) -> bool {
    // Architect exchange answers `no_eligible_offer` with HTTP 400 when no
    // resting offer satisfies the routing request (e.g. all matching providers
    // are temporarily busy, rate-limited, or too slow). It is not a malformed
    // request: the provider market can recover, so retry with the normal
    // exponential backoff even though the status is 400.
    if error_str.contains("no_eligible_offer")
        || error_str.contains("no offer met the requirements")
    {
        return true;
    }
    // Explicit non-retryable HTTP statuses take precedence over the loose
    // substring heuristics below. These are deterministic client-side failures
    // (auth, billing, malformed request) where retrying is futile and just
    // burns time/credits. 429 (rate limit) is classified explicitly so it does
    // not depend on provider-specific body wording.
    match parsed_http_status(error_str) {
        Some(400 | 401 | 402 | 403 | 404 | 405 | 406 | 422) => return false,
        // 429 rate limit, and every 5xx: the server answered but is overloaded
        // or failing on its side. This includes non-standard codes such as the
        // 529 "overloaded" some OpenAI-compatible providers send (#1596).
        // A 429 that reports an exhausted allowance is not a rate limit: the
        // same request fails identically until the plan changes. Retrying it
        // left `jcode run` silent for minutes on a free-tier limit.
        Some(429) if is_exhausted_quota_error(error_str) => return false,
        Some(429 | 500..=599) => return true,
        _ => {}
    }

    jcode_provider_core::is_transient_transport_error(error_str)
        || error_str.contains("stream error")
        || error_str.contains("eof")
        || error_str.contains("5")
            && (error_str.contains("50")
                || error_str.contains("502")
                || error_str.contains("503")
                || error_str.contains("504")
                || error_str.contains("internal server error"))
        || error_str.contains("overloaded")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_endpoint_hint_mentions_ollama_actions() {
        let hint = local_endpoint_troubleshooting_hint("http://localhost:11434/v1", "llama3.2");
        assert!(hint.contains("ollama serve"));
        assert!(hint.contains("ollama pull"));
        assert!(hint.contains("--provider ollama"));
    }

    #[test]
    fn blocked_provider_refusal_detection_requires_provider_blocked_offer() {
        assert!(body_reports_blocked_provider_refusal(
            r#"{"error":{"code":"no_eligible_offer","eligibility":{"excluded":[{"provider":"alpha-sh","reason":"provider_blocked"}]}}}"#
        ));
        assert!(body_reports_blocked_provider_refusal(
            r#"{"error":{"code":"no_eligible_offer"},"fixes":[{"reason":"provider_blocked","param":"exchange.excluded_providers"}]}"#
        ));
        assert!(body_reports_blocked_provider_refusal(
            r#"{"error":{"message":"No allowed providers are available for the selected model."}}"#
        ));
        assert!(!body_reports_blocked_provider_refusal(
            r#"{"error":{"code":"no_eligible_offer","eligibility":{"excluded":[{"provider":"muken","reason":"service_too_slow"}]}}}"#
        ));
        assert!(!body_reports_blocked_provider_refusal(
            r#"{"error":{"code":"rate_limit_exceeded"}}"#
        ));
    }

    #[test]
    fn local_endpoint_hint_mentions_lm_studio_server() {
        let hint = local_endpoint_troubleshooting_hint("http://127.0.0.1:1234/v1", "local-model");
        assert!(hint.contains("LM Studio"));
        assert!(hint.contains("Local Server"));
        assert!(hint.contains("/v1/models"));
    }

    /// #1596: an OpenAI-compatible provider answering 529 "heavy usage" (or
    /// any other 5xx) must be retried, not fail the turn on the first try.
    #[test]
    fn every_5xx_status_including_529_is_retryable() {
        let body = r#"data: {"error":{"message":"We're experiencing heavy usage right now, please try again in a moment.","type":"server_error"}}"#;
        for status in [
            "500 internal server error",
            "502 bad gateway",
            "503 service unavailable",
            "520 <unknown status code>",
            "529 <unknown status code>",
        ] {
            let err = format!(
                "openai-compatible chat request failed\n  endpoint: https://compat.example.test/v1/chat/completions\n  model: glm-5.3\n  auth: compat_api_key\n  status: {status}\n  response: {body}"
            )
            .to_lowercase();
            assert!(is_retryable_error(&err), "{status} must be retried");
        }
    }

    #[test]
    fn server_error_hint_points_at_provider_not_network() {
        let hint = http_status_hint(529, "https://compat.example.test/v1", "glm-5.3");
        assert!(hint.contains("overloaded"), "{hint}");
        assert!(!hint.contains("check network"), "{hint}");
    }

    #[test]
    fn parsed_http_status_extracts_code() {
        assert_eq!(
            parsed_http_status("status: 402 payment required"),
            Some(402)
        );
        assert_eq!(parsed_http_status("  status:404 not found"), Some(404));
        assert_eq!(parsed_http_status("no status here"), None);
        // Embedded numbers elsewhere must not be misread as a status.
        assert_eq!(parsed_http_status("you requested 65536 tokens"), None);
    }

    #[test]
    fn payment_required_is_not_retryable() {
        let err = "openai-compatible chat request failed\n  endpoint: \
            https://openrouter.ai/api/v1/chat/completions\n  model: openai/gpt-5.4\n  \
            auth: openrouter_api_key\n  status: 402 payment required\n  response: \
            {\"error\":{\"message\":\"this request requires more credits, or fewer \
            max_tokens. you requested up to 65536 tokens, but can only afford 34424\"}}";
        assert!(!is_retryable_error(err));
    }

    /// Field report: OpenCode Zen free models answer 429 FreeUsageLimitError.
    /// That was retried 8 times with backoff, so `jcode run` printed nothing.
    #[test]
    fn exhausted_quota_429_fails_fast_but_rate_limit_429_retries() {
        let quota = "openai-compatible chat request failed\n  status: 429 Too Many Requests\n  response: {\"type\":\"error\",\"error\":{\"type\":\"FreeUsageLimitError\",\"message\":\"Free usage limit reached.\"}}"
            .to_lowercase();
        assert!(!is_retryable_error(&quota));
        let openai = "status: 429 too many requests\n  response: {\"error\":{\"code\":\"insufficient_quota\"}}";
        assert!(!is_retryable_error(openai));
        let rate = "status: 429 too many requests\n  response: {\"error\":{\"message\":\"rate limit exceeded, retry in 2s\"}}";
        assert!(is_retryable_error(rate));
    }

    #[test]
    fn client_errors_are_not_retryable() {
        for status in [400u16, 401, 402, 403, 404, 405, 406, 422] {
            let err = format!("chat request failed\n  status: {status} client error");
            assert!(
                !is_retryable_error(&err),
                "status {status} should not be retryable"
            );
        }
    }

    #[test]
    fn no_eligible_offer_is_retryable_despite_bad_request_status() {
        let error = r#"openai-compatible chat request failed
  endpoint: https://router.inference.ai.exchange/v1/chat/completions
  model: deepseek-v4.1-flash-1214
  auth: ARCHITECT_API_KEY
  status: 400 bad request
  response: {"error":{"message":"no offer met the requirements","code":"no_eligible_offer","retryable":false,"eligibility":{"excluded":[{"provider":"boundless","reason":"service_too_slow"}]}}}"#
            .to_lowercase();
        assert!(is_retryable_error(&error));
        assert!(is_retryable_error(
            "status: 400 bad request no offer met the requirements"
        ));
        let plain = "openai-compatible chat request failed\n  status: 400 bad request\n  response: invalid assistant message";
        assert!(!is_retryable_error(plain));
    }

    #[test]
    fn stream_event_error_retryability_uses_provider_flag_or_empty_response() {
        assert!(stream_event_error_is_retryable(Some(true), "anything"));
        assert!(!stream_event_error_is_retryable(
            Some(false),
            "empty_response"
        ));
        assert!(stream_event_error_is_retryable(
            None,
            "the provider stopped the answer after its reasoning, with no text and no tool call"
        ));
        assert!(stream_event_error_is_retryable(
            None,
            "upstream empty_response"
        ));
        assert!(!stream_event_error_is_retryable(None, "invalid request"));
    }

    #[test]
    fn server_errors_remain_retryable() {
        assert!(is_retryable_error(
            "chat request failed\n  status: 503 service unavailable"
        ));
        assert!(is_retryable_error(
            "chat request failed\n  status: 500 internal server error"
        ));
        // Provider overload messages should still be retried.
        assert!(is_retryable_error("overloaded"));
    }

    #[test]
    fn http_429_is_retryable_without_rate_limit_words_in_body() {
        assert!(is_retryable_error(
            "chat request failed\n  status: 429 unknown\n  response: {}"
        ));
    }

    /// A 402 means the server answered: the hint must name the billing limit,
    /// not send the user to check their network.
    #[test]
    fn status_hint_names_billing_for_402_not_network() {
        let hint = http_status_hint(402, "https://apiduck.servepics.com/v1", "glm-5.3");
        assert!(hint.contains("billing limit"), "{hint}");
        assert!(hint.contains("/model"), "{hint}");
        assert!(!hint.contains("network connectivity"), "{hint}");

        for status in [401u16, 403] {
            let hint = http_status_hint(status, "https://api.example.com/v1", "m");
            assert!(hint.contains("API key"), "{status}: {hint}");
            assert!(!hint.contains("network connectivity"), "{status}: {hint}");
        }
        assert!(http_status_hint(404, "https://api.example.com/v1", "m").contains("/v1"));
        // Local servers keep their own advice (e.g. `ollama pull` for a 404).
        assert!(
            http_status_hint(404, "http://localhost:11434/v1", "llama3.2").contains("ollama pull")
        );
        // Server errors keep the endpoint-specific advice.
        assert!(
            http_status_hint(503, "http://localhost:11434/v1", "llama3.2").contains("ollama serve")
        );
    }
}
