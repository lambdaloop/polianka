//! Deterministic error classification shared by daemon, TUI, and CLI auto-poke
//! and model-endpoint retry paths.

/// Whether `error` is a deterministic failure that retrying the identical
/// auto-poke request cannot fix (auth/permissions, billing/usage limits,
/// invalid request shape, missed model, etc.).
///
/// Transient failures (network errors, timeouts, 429 rate-limits without a
/// permanent rejection marker, 5xx) must return `false`.
pub fn is_non_retryable_auto_poke_error(error: &str) -> bool {
    // Include locally cached refresh rejections, which have neither an HTTP
    // status nor the original provider error code. Do not classify generic
    // refresh failures here: network and 5xx failures must remain retryable.
    if crate::auth::refresh_state::error_is_permanent_rejection(error) {
        return true;
    }
    let lower = error.to_ascii_lowercase();

    // These failures are deterministic for the current request/session shape. Retrying the same
    // auto-poke cannot help and can create an infinite spam loop.
    let deterministic_markers = [
        "400 bad request",
        "invalid_request_error",
        "string_above_max_length",
        "string_too_long",
        "maximum length",
        "request too large",
        "payload too large",
        "body too large",
        "input too large",
        "context length exceeded",
        "context_length_exceeded",
        "maximum context length",
        "token limit exceeded",
        "invalid model",
        "model_not_found",
        "model_not_supported",
        "unsupportedmodel",
        "unsupported model",
        "does not support the coding plan",
        "coding plan feature",
        "unsupported parameter",
        "unsupported_value",
        "invalid parameter",
        "invalid schema",
        "invalid tool",
        "invalid image",
        "image too large",
        "unsupported image",
        "unsupported file",
        "file too large",
        "content_policy_violation",
        "safety_violation",
        "permission_denied",
        "unauthorized",
        "401 unauthorized",
        "403 forbidden",
        "authentication_error",
        "invalid api key",
        "invalid_api_key",
        "invalid x-api-key",
        "insufficient_quota",
        "402 payment required",
        "payment required",
        "requires more credits",
        "add more credits",
        "more credits",
        "billing",
        "credit balance",
        "out of credits",
        // Plan/usage-window exhaustion (e.g. OpenAI OAuth
        // `usage_limit_reached`). These reset hours-to-days later, so
        // re-poking the same request just burns refused API calls in a loop.
        "usage_limit_reached",
        "usage limit has been reached",
        "usage limit reached",
        "quota exceeded",
        "quota_exceeded",
    ];

    deterministic_markers
        .iter()
        .any(|marker| lower.contains(marker))
}

/// Whether `error` is a deterministic model/endpoint-capability failure that
/// can never succeed by resending the identical request: the configured model
/// is not valid for the configured endpoint (e.g. Volcengine Ark's coding-plan
/// endpoint returning `404 UnsupportedModel` for a model that lacks the coding
/// plan feature, or a plain model-not-found). Unlike the broader
/// [`is_non_retryable_auto_poke_error`] set (which also covers billing, payload
/// size, auth, etc.), this is narrow enough to fail fast regardless of
/// auto-poke during reconnect/recovery continuation.
pub fn is_fatal_model_endpoint_error(error: &str) -> bool {
    let lower = error.to_ascii_lowercase();

    let model_endpoint_markers = [
        "unsupportedmodel",
        "unsupported model",
        "does not support the coding plan",
        "coding plan feature",
        "model_not_found",
        "model_not_supported",
        "invalid model",
        "the model does not exist",
        "model does not exist",
    ];

    model_endpoint_markers
        .iter()
        .any(|marker| lower.contains(marker))
}
