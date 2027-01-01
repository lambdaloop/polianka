use jcode_message_types::provider_native::PROVIDER_NATIVE_OPENROUTER_REASONING;
use jcode_message_types::{
    ContentBlock, Message, Role, TOOL_OUTPUT_MISSING_TEXT, sanitize_tool_id,
};
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};

/// Normalize a tool `parameters` JSON schema for whichever upstream OpenRouter
/// routes the model to.
///
/// OpenRouter forwards to Anthropic, Vertex, Bedrock, LM Studio and others, so
/// it must satisfy the strictest of them: object schemas need a `properties` key
/// (LM Studio, #446) and top-level combiners are rejected by the
/// Anthropic-family backends (#495).
///
/// The subset, the recursion, and the structural rewrites live in
/// `jcode-schema-dialect` so every provider shares one implementation and one
/// set of regression tests. Delegating here also strips constructs the previous
/// hand-written version forwarded (`propertyNames`, `uniqueItems`), which the
/// same upstreams reject when they reach them.
pub fn sanitize_tool_parameters_schema(schema: &Value) -> Value {
    jcode_schema_dialect::normalize(schema, &jcode_schema_dialect::registry::OPENROUTER)
}

fn orphan_tool_output_to_user_message(
    tool_use_id: &str,
    output: &str,
    missing_output: &str,
) -> Option<Value> {
    let output = output.trim();
    if output.is_empty() || output == missing_output {
        return None;
    }

    Some(serde_json::json!({
        "role": "user",
        "content": format!(
            "[Recovered orphaned tool output: {}]\n{}",
            sanitize_tool_id(tool_use_id),
            output
        )
    }))
}

/// Whether a stored reasoning detail declares which upstream field/model
/// produced it. The Architect/OpenRouter exchange only replays reasoning in a
/// field the upstream actually used, and responses carry that provenance in
/// `source`. When source is present we can prefer the structured field instead
/// of duplicating the text into assistant `content`.
fn reasoning_detail_has_source(detail: &Value) -> bool {
    let Some(source) = detail.get("source").and_then(Value::as_object) else {
        return false;
    };
    let field = source
        .get("field")
        .and_then(Value::as_str)
        .is_some_and(|value| !value.trim().is_empty());
    let model = source
        .get("model")
        .and_then(Value::as_str)
        .is_some_and(|value| !value.trim().is_empty());
    field && model
}

/// Opaque reasoning that cannot be represented as readable text, such as
/// encrypted reasoning blocks. These never duplicate an inline reasoning
/// fallback, so they are kept even when readable reasoning is inlined.
fn reasoning_detail_is_opaque(detail: &Value) -> bool {
    let Some(object) = detail.as_object() else {
        return false;
    };
    if object
        .get("type")
        .and_then(Value::as_str)
        .is_some_and(|kind| kind.contains("encrypted"))
    {
        return true;
    }
    let has_readable_text = object
        .get("text")
        .and_then(Value::as_str)
        .is_some_and(|text| !text.trim().is_empty())
        || object
            .get("summary")
            .and_then(Value::as_str)
            .is_some_and(|text| !text.trim().is_empty());
    !has_readable_text && (object.get("data").is_some() || object.get("signature").is_some())
}

/// Legacy wrappers from earlier inline-reasoning fallbacks. They are no longer
/// emitted: assistant `content` containing them made models imitate the
/// wrapper and move their own reasoning into visible text. Keep parsing both
/// so historical sessions are cleaned on replay.
const LEGACY_THINK_OPEN: &str = "<think>";
const LEGACY_THINK_CLOSE: &str = "</think>";
const LEGACY_INTERNAL_REASONING_OPEN: &str = "[internal reasoning]";
const LEGACY_INTERNAL_REASONING_CLOSE: &str = "[/internal reasoning]";

fn push_reasoning_block(reasoning: &mut String, block: &str) {
    let block = block.trim();
    if block.is_empty() {
        return;
    }
    if !reasoning.is_empty() {
        reasoning.push('\n');
    }
    reasoning.push_str(block);
}

/// Remove leading `<think>...</think>` or `[internal reasoning]...[/internal
/// reasoning]` blocks from assistant text and return the remaining text plus
/// the extracted reasoning. Handles unclosed blocks and stray closing tags from
/// older sessions polluted by previous inline-reasoning fallbacks.
fn split_leading_inline_reasoning_blocks(text: &str) -> (String, String) {
    let mut rest = text.trim_start();
    let mut reasoning = String::new();
    const WRAPPERS: [(&str, &str); 2] = [
        (LEGACY_THINK_OPEN, LEGACY_THINK_CLOSE),
        (
            LEGACY_INTERNAL_REASONING_OPEN,
            LEGACY_INTERNAL_REASONING_CLOSE,
        ),
    ];
    loop {
        let mut advanced = false;
        for (open, close) in WRAPPERS {
            if let Some(after_open) = rest.strip_prefix(open) {
                if let Some(end) = after_open.find(close) {
                    push_reasoning_block(&mut reasoning, &after_open[..end]);
                    rest = after_open[end + close.len()..].trim_start();
                } else {
                    push_reasoning_block(&mut reasoning, after_open);
                    rest = "";
                }
                advanced = true;
                break;
            }
            if let Some(after_close) = rest.strip_prefix(close) {
                rest = after_close.trim_start();
                advanced = true;
                break;
            }
        }
        if !advanced {
            break;
        }
    }
    (rest.trim().to_string(), reasoning)
}

fn normalize_reasoning_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Merge reasoning recovered from an inline reasoning block into the existing
/// readable reasoning without duplicating the same text.
fn merge_inline_reasoning(reasoning: &mut String, inline: &str) {
    let inline = inline.trim();
    if inline.is_empty() {
        return;
    }
    let existing_norm = normalize_reasoning_whitespace(reasoning);
    let inline_norm = normalize_reasoning_whitespace(inline);
    if inline_norm.is_empty() {
        return;
    }
    if existing_norm.is_empty() {
        *reasoning = inline.to_string();
        return;
    }
    if existing_norm == inline_norm || existing_norm.contains(&inline_norm) {
        return;
    }
    if inline_norm.contains(&existing_norm) {
        *reasoning = inline.to_string();
        return;
    }
    reasoning.push('\n');
    reasoning.push_str(inline);
}

/// Options controlling OpenAI-compatible chat request serialization.
#[derive(Debug, Clone, Copy, Default)]
pub struct ChatMessageOptions {
    /// Emit stored readable reasoning as `reasoning_content`.
    pub replay_reasoning: bool,
    /// Add placeholder `reasoning_content` for tool-call turns that have none
    /// stored (needed by some upstream providers such as Kimi).
    pub synthesize_reasoning_content: bool,
    /// Replay stored structured `reasoning_details` verbatim (carrying upstream
    /// `source`, `signature`, or encrypted blocks for OpenRouter / Architect).
    pub replay_reasoning_details: bool,
    /// Replay readable reasoning that has no structured `reasoning_details`
    /// source through a system continuity message instead of assistant
    /// `content`. Architect upstreams disagree on which reasoning fields they
    /// preserve: some strip unsourced structured fields, while inlining
    /// reasoning in assistant `content` teaches models to imitate the wrapper.
    /// A system message reaches every upstream without polluting assistant
    /// output. Providers known to accept unsourced structured fields can leave
    /// this disabled and replay them structurally instead.
    pub unsourced_reasoning_system_fallback: bool,
    pub allow_image_input: bool,
}

/// Build OpenAI-compatible chat `messages` for OpenRouter/direct compatible providers.
///
/// This stays in the OpenRouter leaf crate so provider-specific message normalization,
/// tool-call repair, and reasoning-content compatibility do not type-check inside
/// `jcode-base` on every provider edit.
///
/// `replay_reasoning` emits stored readable reasoning as `reasoning_content`.
/// `synthesize_reasoning_content` additionally adds placeholder content for
/// tool-call turns that have none stored (needed by some upstream providers).
pub fn build_chat_messages(
    messages: &[Message],
    system: &str,
    replay_reasoning: bool,
    synthesize_reasoning_content: bool,
    allow_image_input: bool,
) -> Vec<Value> {
    build_chat_messages_with_options(
        messages,
        system,
        ChatMessageOptions {
            replay_reasoning,
            synthesize_reasoning_content,
            replay_reasoning_details: false,
            unsourced_reasoning_system_fallback: false,
            allow_image_input,
        },
    )
}

pub fn build_chat_messages_with_options(
    messages: &[Message],
    system: &str,
    options: ChatMessageOptions,
) -> Vec<Value> {
    let replay_reasoning = options.replay_reasoning;
    let synthesize_reasoning_content = options.synthesize_reasoning_content;
    let replay_reasoning_details = options.replay_reasoning_details;
    let unsourced_reasoning_system_fallback = options.unsourced_reasoning_system_fallback;
    let allow_image_input = options.allow_image_input;
    // Build messages in OpenAI format
    let mut api_messages = Vec::new();

    // Add system message if provided
    if !system.is_empty() {
        api_messages.push(serde_json::json!({
            "role": "system",
            "content": system
        }));
    }

    let content_from_parts = |parts: Vec<Value>| -> Option<Value> {
        if parts.is_empty() {
            return None;
        }
        if parts.len() == 1 {
            let part = &parts[0];
            let has_cache = part.get("cache_control").is_some();
            if !has_cache && let Some(text) = part.get("text").and_then(|v| v.as_str()) {
                return Some(serde_json::json!(text));
            }
        }
        Some(Value::Array(parts))
    };

    let mut tool_result_last_pos: HashMap<String, usize> = HashMap::new();
    for (idx, msg) in messages.iter().enumerate() {
        if let Role::User = msg.role {
            for block in &msg.content {
                if let ContentBlock::ToolResult { tool_use_id, .. } = block {
                    tool_result_last_pos.insert(tool_use_id.clone(), idx);
                }
            }
        }
    }

    let missing_output = format!("[Error] {}", TOOL_OUTPUT_MISSING_TEXT);
    let mut injected_missing = 0usize;
    let mut delayed_results = 0usize;
    let mut skipped_results = 0usize;
    let mut tool_calls_seen: HashSet<String> = HashSet::new();
    let mut pending_tool_results: HashMap<String, String> = HashMap::new();
    let mut used_tool_results: HashSet<String> = HashSet::new();

    // Convert messages
    for (idx, msg) in messages.iter().enumerate() {
        match msg.role {
            Role::User => {
                let mut pending_user_parts: Vec<Value> = Vec::new();
                for block in &msg.content {
                    match block {
                        ContentBlock::Text {
                            text,
                            cache_control,
                        } => {
                            let mut part = serde_json::json!({
                                "type": "text",
                                "text": text
                            });
                            if let Some(cache_control) = cache_control {
                                part["cache_control"] =
                                    serde_json::to_value(cache_control).unwrap_or(Value::Null);
                            }
                            pending_user_parts.push(part);
                        }
                        ContentBlock::Image { media_type, data } => {
                            if allow_image_input {
                                pending_user_parts.push(serde_json::json!({
                                    "type": "image_url",
                                    "image_url": {
                                        "url": format!("data:{};base64,{}", media_type, data)
                                    }
                                }));
                            } else {
                                pending_user_parts.push(serde_json::json!({
                                    "type": "text",
                                    "text": format!(
                                        "[Image omitted: this provider/model does not support image input; media_type={}]",
                                        media_type
                                    )
                                }));
                            }
                        }
                        ContentBlock::ToolResult {
                            tool_use_id,
                            content,
                            is_error,
                        } => {
                            if let Some(content) =
                                content_from_parts(std::mem::take(&mut pending_user_parts))
                            {
                                api_messages.push(serde_json::json!({
                                    "role": "user",
                                    "content": content
                                }));
                            }

                            if used_tool_results.contains(tool_use_id) {
                                skipped_results += 1;
                                continue;
                            }
                            let output = if is_error == &Some(true) {
                                format!("[Error] {}", content)
                            } else {
                                content.clone()
                            };
                            if tool_calls_seen.contains(tool_use_id) {
                                api_messages.push(serde_json::json!({
                                    "role": "tool",
                                    "tool_call_id": sanitize_tool_id(tool_use_id),
                                    "content": output
                                }));
                                used_tool_results.insert(tool_use_id.clone());
                            } else if pending_tool_results.contains_key(tool_use_id) {
                                skipped_results += 1;
                            } else {
                                pending_tool_results.insert(tool_use_id.clone(), output);
                                delayed_results += 1;
                            }
                        }
                        _ => {}
                    }
                }

                if let Some(content) = content_from_parts(std::mem::take(&mut pending_user_parts)) {
                    api_messages.push(serde_json::json!({
                        "role": "user",
                        "content": content
                    }));
                }
            }
            Role::Assistant => {
                let mut text_content = String::new();
                let mut reasoning_content = msg.readable_reasoning_text();
                let mut reasoning_details: Vec<Value> = Vec::new();
                let mut tool_calls = Vec::new();
                let mut post_tool_outputs: Vec<(String, String)> = Vec::new();
                let mut missing_tool_outputs: Vec<String> = Vec::new();

                for block in &msg.content {
                    match block {
                        ContentBlock::Text { text, .. } => {
                            text_content.push_str(text);
                        }
                        ContentBlock::ProviderNative { provider, item }
                            if provider == PROVIDER_NATIVE_OPENROUTER_REASONING =>
                        {
                            if let Some(details) = item.get("details").and_then(Value::as_array) {
                                for detail in details {
                                    if detail.is_object() {
                                        reasoning_details.push(detail.clone());
                                    }
                                }
                            }
                        }
                        ContentBlock::ToolUse {
                            id,
                            name,
                            input,
                            thought_signature,
                        } => {
                            let args = if input.is_object() {
                                serde_json::to_string(input).unwrap_or_default()
                            } else {
                                "{}".to_string()
                            };
                            let mut tool_call = serde_json::json!({
                                "id": sanitize_tool_id(id),
                                "type": "function",
                                "function": {
                                    "name": name,
                                    "arguments": args
                                }
                            });
                            if let Some(signature) = thought_signature {
                                tool_call["extra_content"] = serde_json::json!({
                                    "google": { "thought_signature": signature }
                                });
                            }
                            tool_calls.push(tool_call);
                            tool_calls_seen.insert(id.clone());
                            if let Some(output) = pending_tool_results.remove(id) {
                                post_tool_outputs.push((id.clone(), output));
                                used_tool_results.insert(id.clone());
                            } else {
                                let has_future_output = tool_result_last_pos
                                    .get(id)
                                    .map(|pos| *pos > idx)
                                    .unwrap_or(false);
                                if !has_future_output {
                                    missing_tool_outputs.push(id.clone());
                                    used_tool_results.insert(id.clone());
                                }
                            }
                        }
                        _ => {}
                    }
                }

                // Older sessions may contain assistant text with literal
                // `<think>` or `[internal reasoning]` blocks from previous
                // inline fallbacks. Move those blocks into reasoning and keep
                // them out of assistant content so the model no longer sees
                // or imitates them, and so upstream thinking parsers cannot
                // turn a reasoning-only turn into an empty answer.
                let (cleaned_text, inline_reasoning) =
                    split_leading_inline_reasoning_blocks(&text_content);
                text_content = cleaned_text;
                merge_inline_reasoning(&mut reasoning_content, &inline_reasoning);

                let mut assistant_msg = serde_json::json!({
                    "role": "assistant",
                });

                let has_reasoning_content = !reasoning_content.is_empty();
                let has_reasoning_details = !reasoning_details.is_empty();
                let has_sourced_reasoning_details = replay_reasoning_details
                    && has_reasoning_details
                    && reasoning_details.iter().any(reasoning_detail_has_source);
                // Prefer structured replay when the upstream told us where its
                // reasoning came from. Unsourced details are replayed
                // structurally only when the caller has confirmed the provider
                // accepts them; otherwise some Architect upstreams strip them
                // and only assistant `content` (or a system message) reaches
                // the model.
                let prefer_structured_reasoning = replay_reasoning && has_sourced_reasoning_details;
                // When structured replay is unavailable, replay the readable
                // reasoning in a system continuity message after the assistant
                // turn (and its tool outputs). Do not repeat the same text in
                // `reasoning_content` or readable `reasoning_details`: that
                // duplicates the prompt cost. Opaque/encrypted details are
                // still kept because they carry no readable duplicate.
                let readable_reasoning_in_system_message = replay_reasoning
                    && unsourced_reasoning_system_fallback
                    && !reasoning_content.trim().is_empty()
                    && !prefer_structured_reasoning;
                let system_reasoning_message = if readable_reasoning_in_system_message {
                    Some(serde_json::json!({
                        "role": "system",
                        "content": format!(
                            "Your reasoning from an earlier turn, for continuity:\n{}",
                            reasoning_content
                        )
                    }))
                } else {
                    None
                };
                let effective_text_content = text_content;

                if !effective_text_content.is_empty() {
                    assistant_msg["content"] = serde_json::json!(effective_text_content);
                }

                if !tool_calls.is_empty() {
                    assistant_msg["tool_calls"] = serde_json::json!(tool_calls);
                }

                if has_reasoning_content
                    && replay_reasoning
                    && !readable_reasoning_in_system_message
                {
                    assistant_msg["reasoning_content"] = serde_json::json!(reasoning_content);
                } else if synthesize_reasoning_content && !tool_calls.is_empty() {
                    assistant_msg["reasoning_content"] = serde_json::json!(" ");
                }

                if replay_reasoning && replay_reasoning_details && has_reasoning_details {
                    let details_to_replay: Vec<Value> = if readable_reasoning_in_system_message {
                        reasoning_details
                            .iter()
                            .filter(|detail| reasoning_detail_is_opaque(detail))
                            .cloned()
                            .collect()
                    } else {
                        reasoning_details.clone()
                    };
                    if !details_to_replay.is_empty() {
                        assistant_msg["reasoning_details"] = serde_json::json!(details_to_replay);
                    }
                }

                let has_text_content = !effective_text_content.is_empty();
                let has_tool_calls = !tool_calls.is_empty();

                // OpenAI-compatible providers require every assistant
                // message to carry `content` or `tool_calls`. An
                // interrupted turn can persist only a reasoning block; if
                // the provider does not accept a standalone
                // `reasoning_content` field (so it was not set above), this
                // would serialize to a bare `{"role":"assistant"}` and make
                // providers like DeepSeek reject the entire request with
                // 400 "Invalid assistant message: content or tool_calls
                // must be set", permanently wedging the session (issue
                // #321). Guarantee validity: when there is no text/tool
                // payload, only keep the turn if a provider-accepted
                // `reasoning_content` or `reasoning_details` field is
                // present, and in that case add an explicit empty `content`
                // so strict validators still accept it. Otherwise drop the
                // empty interrupted-thinking artifact entirely (no tool
                // outputs are possible without tool calls).
                let keep_assistant_message = if has_text_content || has_tool_calls {
                    true
                } else if assistant_msg.get("reasoning_content").is_some()
                    || assistant_msg.get("reasoning_details").is_some()
                {
                    assistant_msg["content"] = serde_json::json!("");
                    true
                } else {
                    false
                };

                if keep_assistant_message {
                    api_messages.push(assistant_msg);

                    for (tool_call_id, output) in post_tool_outputs {
                        api_messages.push(serde_json::json!({
                            "role": "tool",
                            "tool_call_id": sanitize_tool_id(&tool_call_id),
                            "content": output
                        }));
                    }

                    if !missing_tool_outputs.is_empty() {
                        injected_missing += missing_tool_outputs.len();
                        for missing_id in missing_tool_outputs {
                            api_messages.push(serde_json::json!({
                                "role": "tool",
                                "tool_call_id": sanitize_tool_id(&missing_id),
                                "content": missing_output
                            }));
                        }
                    }

                    if let Some(reasoning_message) = system_reasoning_message {
                        api_messages.push(reasoning_message);
                    }
                }
            }
        }
    }

    if delayed_results > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Delayed {} tool output(s) to preserve call ordering",
            delayed_results
        ));
    }

    let mut rewritten_pending_orphans = 0usize;
    if !pending_tool_results.is_empty() {
        let mut pending_entries: Vec<(String, String)> = std::mem::take(&mut pending_tool_results)
            .into_iter()
            .collect();
        pending_entries.sort_by(|a, b| a.0.cmp(&b.0));
        for (tool_use_id, output) in pending_entries {
            if let Some(message) =
                orphan_tool_output_to_user_message(&tool_use_id, &output, &missing_output)
            {
                api_messages.push(message);
                rewritten_pending_orphans += 1;
            } else {
                skipped_results += 1;
            }
        }
    }

    if injected_missing > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Injected {} synthetic tool output(s) to prevent API error",
            injected_missing
        ));
    }
    if rewritten_pending_orphans > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Rewrote {} pending orphaned tool output(s) as user messages",
            rewritten_pending_orphans
        ));
    }
    if skipped_results > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Filtered {} orphaned tool result(s) to prevent API error",
            skipped_results
        ));
    }

    // Safety pass: ensure tool-call messages include a placeholder
    // reasoning_content where the endpoint requires the field, and that every
    // tool call has a matching tool output after it.
    let mut outputs_after: HashSet<String> = HashSet::new();
    let mut missing_by_index: Vec<Vec<String>> = vec![Vec::new(); api_messages.len()];

    for (idx, msg) in api_messages.iter().enumerate().rev() {
        let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
        if role == "tool" {
            if let Some(id) = msg.get("tool_call_id").and_then(|v| v.as_str()) {
                outputs_after.insert(id.to_string());
            }
            continue;
        }

        if role == "assistant"
            && let Some(tool_calls) = msg.get("tool_calls").and_then(|v| v.as_array())
        {
            for call in tool_calls {
                if let Some(id) = call.get("id").and_then(|v| v.as_str())
                    && !outputs_after.contains(id)
                {
                    outputs_after.insert(id.to_string());
                    missing_by_index[idx].push(id.to_string());
                }
            }
        }
    }

    let mut normalized = Vec::with_capacity(api_messages.len());
    let mut extra_outputs = 0usize;
    let mut missing_reasoning = 0usize;

    for (idx, mut msg) in api_messages.into_iter().enumerate() {
        let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
        if role == "assistant"
            && synthesize_reasoning_content
            && msg.get("tool_calls").and_then(|v| v.as_array()).is_some()
        {
            let needs_reasoning = match msg.get("reasoning_content") {
                Some(value) => value.as_str().map(|s| s.trim().is_empty()).unwrap_or(true),
                None => true,
            };
            if needs_reasoning {
                msg["reasoning_content"] = serde_json::json!(" ");
                missing_reasoning += 1;
            }
        }

        normalized.push(msg);

        if let Some(missing) = missing_by_index.get(idx) {
            for id in missing {
                extra_outputs += 1;
                normalized.push(serde_json::json!({
                    "role": "tool",
                    "tool_call_id": id,
                    "content": missing_output
                }));
            }
        }
    }

    api_messages = normalized;

    if missing_reasoning > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Filled reasoning_content on {} tool-call message(s)",
            missing_reasoning
        ));
    }
    if extra_outputs > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Safety-injected {} missing tool output(s) at request build",
            extra_outputs
        ));
    }

    // Final safety pass: ensure every tool_call_id has at least one tool response after it.
    let mut tool_output_positions: HashMap<String, usize> = HashMap::new();
    for (idx, msg) in api_messages.iter().enumerate() {
        if msg.get("role").and_then(|v| v.as_str()) == Some("tool")
            && let Some(id) = msg.get("tool_call_id").and_then(|v| v.as_str())
        {
            tool_output_positions.entry(id.to_string()).or_insert(idx);
        }
    }

    let mut missing_after: HashSet<String> = HashSet::new();
    for (idx, msg) in api_messages.iter().enumerate() {
        if msg.get("role").and_then(|v| v.as_str()) != Some("assistant") {
            continue;
        }
        if let Some(tool_calls) = msg.get("tool_calls").and_then(|v| v.as_array()) {
            for call in tool_calls {
                if let Some(id) = call.get("id").and_then(|v| v.as_str()) {
                    let has_after = tool_output_positions
                        .get(id)
                        .map(|pos| *pos > idx)
                        .unwrap_or(false);
                    if !has_after {
                        missing_after.insert(id.to_string());
                    }
                }
            }
        }
    }

    if !missing_after.is_empty() {
        for id in missing_after.iter() {
            api_messages.push(serde_json::json!({
                "role": "tool",
                "tool_call_id": id,
                "content": missing_output
            }));
        }
        jcode_logging::info(&format!(
            "[openrouter] Appended {} tool output(s) to satisfy call ordering",
            missing_after.len()
        ));
    }

    // Final pass: ensure tool outputs immediately follow assistant tool calls.
    let mut tool_output_map: HashMap<String, VecDeque<Value>> = HashMap::new();
    let mut missing_tool_outputs: HashMap<String, Value> = HashMap::new();
    for msg in &api_messages {
        if msg.get("role").and_then(|v| v.as_str()) == Some("tool")
            && let Some(id) = msg.get("tool_call_id").and_then(|v| v.as_str())
        {
            let is_missing = msg
                .get("content")
                .and_then(|v| v.as_str())
                .map(|v| v == missing_output)
                .unwrap_or(false);
            if is_missing {
                missing_tool_outputs
                    .entry(id.to_string())
                    .or_insert_with(|| msg.clone());
            } else {
                tool_output_map
                    .entry(id.to_string())
                    .or_default()
                    .push_back(msg.clone());
            }
        }
    }

    let mut reordered: Vec<Value> = Vec::with_capacity(api_messages.len());
    let mut injected_ordered = 0usize;
    let mut dropped_orphans = 0usize;

    for msg in api_messages.into_iter() {
        let role = msg.get("role").and_then(|v| v.as_str()).unwrap_or("");
        if role == "assistant" {
            let tool_calls = msg.get("tool_calls").and_then(|v| v.as_array()).cloned();
            if let Some(tool_calls) = tool_calls {
                if tool_calls.is_empty() {
                    reordered.push(msg);
                    continue;
                }
                reordered.push(msg);
                for call in tool_calls {
                    if let Some(id) = call.get("id").and_then(|v| v.as_str()) {
                        if let Some(tool_msg) = tool_output_map
                            .get_mut(id)
                            .and_then(VecDeque::pop_front)
                            .or_else(|| missing_tool_outputs.get(id).cloned())
                        {
                            reordered.push(tool_msg);
                        } else {
                            injected_ordered += 1;
                            reordered.push(serde_json::json!({
                                "role": "tool",
                                "tool_call_id": id,
                                "content": missing_output
                            }));
                        }
                    }
                }
                continue;
            }
        }

        if role == "tool" {
            dropped_orphans += 1;
            continue;
        }

        reordered.push(msg);
    }

    api_messages = reordered;

    if injected_ordered > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Inserted {} tool output(s) to enforce call ordering",
            injected_ordered
        ));
    }
    if dropped_orphans > 0 {
        jcode_logging::info(&format!(
            "[openrouter] Dropped {} orphaned tool output(s) during re-ordering",
            dropped_orphans
        ));
    }

    api_messages
}

#[cfg(test)]
mod request_tests {
    use super::{
        ChatMessageOptions, build_chat_messages, build_chat_messages_with_options,
        split_leading_inline_reasoning_blocks,
    };
    use jcode_message_types::provider_native::PROVIDER_NATIVE_OPENROUTER_REASONING;
    use jcode_message_types::{ContentBlock, Message, Role};
    use serde_json::json;

    fn tool_call(id: &str, output: &str) -> [Message; 2] {
        [
            Message {
                role: Role::Assistant,
                content: vec![ContentBlock::ToolUse {
                    id: id.to_string(),
                    name: "read".to_string(),
                    input: json!({"path": output}),
                    thought_signature: None,
                }]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result(id, output, false),
        ]
    }

    #[test]
    fn repeated_tool_call_ids_get_their_own_outputs_in_order() {
        let messages = tool_call("read:0", "first output")
            .into_iter()
            .chain(tool_call("read_0", "second output"))
            .collect::<Vec<_>>();

        let api_messages = build_chat_messages(&messages, "", false, false, false);
        let outputs = api_messages
            .iter()
            .filter(|message| message["role"] == "tool")
            .map(|message| message["content"].as_str().unwrap())
            .collect::<Vec<_>>();

        assert_eq!(outputs, ["first output", "second output"]);
    }

    #[test]
    fn orphaned_tool_output_is_recovered_as_a_user_message() {
        let messages = vec![Message::tool_result("call_orphan", "orphan result", false)];

        let api_messages = build_chat_messages(&messages, "", false, false, false);

        assert_eq!(
            api_messages,
            vec![json!({
                "role": "user",
                "content": "[Recovered orphaned tool output: call_orphan]\norphan result"
            })]
        );
    }

    #[test]
    fn multi_turn_replay_preserves_vertex_tool_call_thought_signatures() {
        let signed_turn = |id: &str, signature: &str| Message {
            role: Role::Assistant,
            content: vec![ContentBlock::ToolUse {
                id: id.to_string(),
                name: "read".to_string(),
                input: json!({"path": format!("{id}.txt")}),
                thought_signature: Some(signature.to_string()),
            }]
            .into(),
            timestamp: None,
            tool_duration_ms: None,
        };
        let messages = vec![
            Message::user("first"),
            signed_turn("call_1", "signature-one"),
            Message::tool_result("call_1", "first result", false),
            Message::user("second"),
            signed_turn("call_2", "signature-two"),
            Message::tool_result("call_2", "second result", false),
        ];

        let api_messages = build_chat_messages(&messages, "", false, false, false);
        let assistant_calls = api_messages
            .iter()
            .filter(|message| message["role"] == "assistant")
            .map(|message| &message["tool_calls"][0])
            .collect::<Vec<_>>();

        assert_eq!(assistant_calls.len(), 2);
        assert_eq!(
            assistant_calls[0]["extra_content"]["google"]["thought_signature"],
            "signature-one"
        );
        assert_eq!(
            assistant_calls[1]["extra_content"]["google"]["thought_signature"],
            "signature-two"
        );
    }

    #[test]
    fn readable_reasoning_blocks_replay_as_reasoning_content() {
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![
                    ContentBlock::AnthropicThinking {
                        thinking: "signed thought".to_string(),
                        signature: "sig".to_string(),
                    },
                    ContentBlock::Reasoning {
                        text: "readable thought".to_string(),
                    },
                    ContentBlock::OpenAIReasoning {
                        id: "rs_1".to_string(),
                        summary: vec!["summary thought".to_string()],
                        encrypted_content: Some("enc".to_string()),
                        status: None,
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "read".to_string(),
                        input: json!({"path": "a.txt"}),
                        thought_signature: None,
                    },
                ]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result("call_1", "file body", false),
        ];

        let api_messages = build_chat_messages(&messages, "", true, false, false);
        let assistant = api_messages
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn should be replayed");

        assert_eq!(
            assistant["reasoning_content"],
            "signed thought\nreadable thought\nsummary thought"
        );
    }

    #[test]
    fn reasoning_only_assistant_turn_is_kept_when_replay_is_enabled() {
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![ContentBlock::ReasoningTrace {
                    text: "interrupted thought".to_string(),
                }]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::user("second"),
        ];

        let replayed = build_chat_messages(&messages, "", true, false, false);
        let assistant = replayed
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("reasoning-only assistant turn should stay in history");
        assert_eq!(assistant["reasoning_content"], "interrupted thought");
        assert_eq!(assistant["content"], "");

        let stripped = build_chat_messages(&messages, "", false, false, false);
        assert!(
            !stripped
                .iter()
                .any(|message| message["role"] == "assistant")
        );
    }

    #[test]
    fn placeholder_reasoning_is_only_synthesized_explicitly() {
        let messages = tool_call("call_1", "result");
        let replayed = build_chat_messages(&messages, "", true, false, false);
        let assistant = replayed
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert!(assistant.get("reasoning_content").is_none());

        let synthesized = build_chat_messages(&messages, "", false, true, false);
        let assistant = synthesized
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert_eq!(assistant["reasoning_content"], " ");
    }

    #[test]
    fn sourced_reasoning_details_replay_structurally_without_fallback() {
        let details = vec![
            json!({
                "index": 0,
                "type": "reasoning.text",
                "text": "prior thought",
                "source": {"field": "reasoning", "model": "deepseek-v4.1-flash-base"}
            }),
            json!({
                "index": 1,
                "type": "reasoning.encrypted",
                "data": "opaque",
                "format": "openai-responses-v1"
            }),
        ];
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![
                    ContentBlock::ProviderNative {
                        provider: PROVIDER_NATIVE_OPENROUTER_REASONING.to_string(),
                        item: json!({"type": "reasoning_details", "details": details}),
                    },
                    ContentBlock::Reasoning {
                        text: "prior thought".to_string(),
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "read".to_string(),
                        input: json!({"path": "a.txt"}),
                        thought_signature: None,
                    },
                ]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result("call_1", "file body", false),
        ];

        let api_messages = build_chat_messages_with_options(
            &messages,
            "",
            ChatMessageOptions {
                replay_reasoning: true,
                synthesize_reasoning_content: false,
                replay_reasoning_details: true,
                unsourced_reasoning_system_fallback: true,
                allow_image_input: false,
            },
        );
        let assistant = api_messages
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");

        assert!(
            assistant.get("content").is_none(),
            "sourced details should not be duplicated into an inline reasoning block: {assistant}"
        );
        assert_eq!(
            assistant["reasoning_details"],
            json!(details),
            "sourced reasoning_details (including encrypted blocks) must replay structurally: {assistant}"
        );
        assert_eq!(
            assistant["reasoning_content"], "prior thought",
            "readable reasoning should still be sent in reasoning_content alongside sourced details: {assistant}"
        );
    }

    #[test]
    fn unsourced_reasoning_falls_back_to_system_continuity_message() {
        let details = json!([{
            "index": 0,
            "type": "reasoning.text",
            "text": "unsourced prior thought"
        }]);
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![
                    ContentBlock::ProviderNative {
                        provider: PROVIDER_NATIVE_OPENROUTER_REASONING.to_string(),
                        item: json!({"type": "reasoning_details", "details": details}),
                    },
                    ContentBlock::Reasoning {
                        text: "unsourced prior thought".to_string(),
                    },
                    ContentBlock::Text {
                        text: "checking files".to_string(),
                        cache_control: None,
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "read".to_string(),
                        input: json!({"path": "a.txt"}),
                        thought_signature: None,
                    },
                ]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result("call_1", "file body", false),
        ];

        let options = ChatMessageOptions {
            replay_reasoning: true,
            synthesize_reasoning_content: false,
            replay_reasoning_details: true,
            unsourced_reasoning_system_fallback: true,
            allow_image_input: false,
        };
        let api_messages = build_chat_messages_with_options(&messages, "", options);
        let assistant = api_messages
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert_eq!(assistant["content"], "checking files");
        assert!(
            assistant.get("reasoning_details").is_none(),
            "reasoning moved to a system message must not also be replayed as reasoning_details: {assistant}"
        );
        assert!(
            assistant.get("reasoning_content").is_none(),
            "reasoning moved to a system message must not also be replayed as reasoning_content: {assistant}"
        );
        let system_reasoning = api_messages
            .iter()
            .find(|message| message["role"] == "system")
            .expect("system continuity message");
        assert_eq!(
            system_reasoning["content"],
            "Your reasoning from an earlier turn, for continuity:\nunsourced prior thought"
        );
        let assistant_pos = api_messages
            .iter()
            .position(|message| message["role"] == "assistant")
            .expect("assistant position");
        let tool_pos = api_messages
            .iter()
            .position(|message| message["role"] == "tool")
            .expect("tool position");
        let system_pos = api_messages
            .iter()
            .position(|message| message == system_reasoning)
            .expect("system position");
        assert!(
            assistant_pos < tool_pos && tool_pos < system_pos,
            "continuity message must follow the tool output: {api_messages:?}"
        );

        // Without the fallback flag, structured replay is used and content is untouched.
        let without_fallback = build_chat_messages_with_options(
            &messages,
            "",
            ChatMessageOptions {
                unsourced_reasoning_system_fallback: false,
                ..options
            },
        );
        let assistant = without_fallback
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert_eq!(assistant["content"], "checking files");
        assert_eq!(assistant["reasoning_content"], "unsourced prior thought");
        assert_eq!(assistant["reasoning_details"], details);
        assert!(
            without_fallback
                .iter()
                .all(|message| message["role"] != "system"),
            "no continuity message when the caller chooses structured replay: {without_fallback:?}"
        );
    }

    #[test]
    fn encrypted_only_reasoning_details_still_replay_with_system_fallback() {
        let details = json!([{
            "index": 0,
            "type": "reasoning.encrypted",
            "data": "opaque",
            "format": "openai-responses-v1"
        }]);
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![
                    ContentBlock::ProviderNative {
                        provider: PROVIDER_NATIVE_OPENROUTER_REASONING.to_string(),
                        item: json!({"type": "reasoning_details", "details": details}),
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "read".to_string(),
                        input: json!({"path": "a.txt"}),
                        thought_signature: None,
                    },
                ]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result("call_1", "file body", false),
        ];
        let api_messages = build_chat_messages_with_options(
            &messages,
            "",
            ChatMessageOptions {
                replay_reasoning: true,
                synthesize_reasoning_content: false,
                replay_reasoning_details: true,
                unsourced_reasoning_system_fallback: true,
                allow_image_input: false,
            },
        );
        let assistant = api_messages
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert_eq!(assistant["reasoning_details"], details);
        assert!(assistant.get("content").is_none());
    }

    #[test]
    fn unsourced_reasoning_fallback_preserves_encrypted_reasoning_details() {
        let encrypted = json!({
            "index": 1,
            "type": "reasoning.encrypted",
            "data": "opaque",
            "format": "openai-responses-v1"
        });
        let details = json!([
            {
                "index": 0,
                "type": "reasoning.text",
                "text": "unsourced prior thought"
            },
            encrypted.clone()
        ]);
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![
                    ContentBlock::ProviderNative {
                        provider: PROVIDER_NATIVE_OPENROUTER_REASONING.to_string(),
                        item: json!({"type": "reasoning_details", "details": details}),
                    },
                    ContentBlock::Reasoning {
                        text: "unsourced prior thought".to_string(),
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "read".to_string(),
                        input: json!({"path": "a.txt"}),
                        thought_signature: None,
                    },
                ]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result("call_1", "file body", false),
        ];
        let api_messages = build_chat_messages_with_options(
            &messages,
            "",
            ChatMessageOptions {
                replay_reasoning: true,
                synthesize_reasoning_content: false,
                replay_reasoning_details: true,
                unsourced_reasoning_system_fallback: true,
                allow_image_input: false,
            },
        );
        let assistant = api_messages
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert!(
            assistant.get("content").is_none(),
            "reasoning must not be inlined into assistant content: {assistant}"
        );
        assert!(
            assistant.get("reasoning_content").is_none(),
            "system fallback must not duplicate reasoning_content: {assistant}"
        );
        assert_eq!(
            assistant["reasoning_details"],
            json!([encrypted]),
            "encrypted details must survive the system fallback because they carry no readable duplicate: {assistant}"
        );
        let system_reasoning = api_messages
            .iter()
            .find(|message| message["role"] == "system")
            .expect("system continuity message");
        assert_eq!(
            system_reasoning["content"],
            "Your reasoning from an earlier turn, for continuity:\nunsourced prior thought"
        );
    }

    #[test]
    fn legacy_think_blocks_in_assistant_text_are_moved_to_reasoning() {
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![
                    ContentBlock::Text {
                        text: "<think>\nold leaked thought\n</think>\nchecking files".to_string(),
                        cache_control: None,
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "read".to_string(),
                        input: json!({"path": "a.txt"}),
                        thought_signature: None,
                    },
                ]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result("call_1", "file body", false),
        ];

        let api_messages = build_chat_messages_with_options(
            &messages,
            "",
            ChatMessageOptions {
                replay_reasoning: true,
                synthesize_reasoning_content: false,
                replay_reasoning_details: true,
                unsourced_reasoning_system_fallback: true,
                allow_image_input: false,
            },
        );
        let assistant = api_messages
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert_eq!(assistant["content"], "checking files");
        assert!(
            !assistant["content"]
                .as_str()
                .unwrap_or_default()
                .contains("<think>"),
            "stored think tags must not be replayed in assistant content: {assistant}"
        );
        assert!(assistant.get("reasoning_content").is_none());
        let system_reasoning = api_messages
            .iter()
            .find(|message| message["role"] == "system")
            .expect("system continuity message");
        assert_eq!(
            system_reasoning["content"],
            "Your reasoning from an earlier turn, for continuity:\nold leaked thought"
        );

        // Without the system fallback, the extracted reasoning uses the
        // structured field and the text is left clean.
        let without_fallback = build_chat_messages_with_options(
            &messages,
            "",
            ChatMessageOptions {
                replay_reasoning: true,
                synthesize_reasoning_content: false,
                replay_reasoning_details: true,
                unsourced_reasoning_system_fallback: false,
                allow_image_input: false,
            },
        );
        let assistant = without_fallback
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert_eq!(assistant["content"], "checking files");
        assert_eq!(assistant["reasoning_content"], "old leaked thought");
    }

    #[test]
    fn inline_think_reasoning_dedupes_against_stored_reasoning_block() {
        let messages = vec![
            Message::user("first"),
            Message {
                role: Role::Assistant,
                content: vec![
                    ContentBlock::Reasoning {
                        text: "old leaked thought\nLet me search.".to_string(),
                    },
                    ContentBlock::Text {
                        text: "[internal reasoning]\nold leaked thought\n[/internal reasoning]"
                            .to_string(),
                        cache_control: None,
                    },
                    ContentBlock::ToolUse {
                        id: "call_1".to_string(),
                        name: "read".to_string(),
                        input: json!({"path": "a.txt"}),
                        thought_signature: None,
                    },
                ]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            },
            Message::tool_result("call_1", "file body", false),
        ];
        let api_messages = build_chat_messages_with_options(
            &messages,
            "",
            ChatMessageOptions {
                replay_reasoning: true,
                synthesize_reasoning_content: false,
                replay_reasoning_details: true,
                unsourced_reasoning_system_fallback: true,
                allow_image_input: false,
            },
        );
        let assistant = api_messages
            .iter()
            .find(|message| message["role"] == "assistant")
            .expect("assistant turn");
        assert!(
            assistant.get("content").is_none(),
            "legacy wrapper text must be removed from assistant content: {assistant}"
        );
        let system_reasoning = api_messages
            .iter()
            .find(|message| message["role"] == "system")
            .expect("system continuity message");
        let content = system_reasoning["content"].as_str().expect("content");
        assert_eq!(
            content,
            "Your reasoning from an earlier turn, for continuity:\nold leaked thought\nLet me search."
        );
        assert_eq!(
            content.matches("old leaked thought").count(),
            1,
            "duplicate inline and stored reasoning must be merged: {system_reasoning}"
        );
    }

    #[test]
    fn split_leading_inline_reasoning_blocks_handles_unclosed_and_stray_closing_tags() {
        assert_eq!(
            split_leading_inline_reasoning_blocks("<think>\nunfinished thought"),
            (String::new(), "unfinished thought".to_string())
        );
        assert_eq!(
            split_leading_inline_reasoning_blocks("</think>\n</think>\nremaining"),
            ("remaining".to_string(), String::new())
        );
        assert_eq!(
            split_leading_inline_reasoning_blocks(
                "[internal reasoning]\nlegacy thought\n[/internal reasoning]\nremaining"
            ),
            ("remaining".to_string(), "legacy thought".to_string())
        );
        assert_eq!(
            split_leading_inline_reasoning_blocks("[/internal reasoning]\nremaining"),
            ("remaining".to_string(), String::new())
        );
        assert_eq!(
            split_leading_inline_reasoning_blocks("[internal reasoning]\nunfinished"),
            (String::new(), "unfinished".to_string())
        );
        assert_eq!(
            split_leading_inline_reasoning_blocks(
                "<think>one</think>\n[internal reasoning]two[/internal reasoning]\nremaining"
            ),
            ("remaining".to_string(), "one\ntwo".to_string())
        );
    }
}

#[cfg(test)]
mod sanitize_schema_tests {
    use super::sanitize_tool_parameters_schema;
    use serde_json::json;

    #[test]
    fn top_level_any_of_is_flattened_for_anthropic_family_upstreams() {
        // The swarm-tool shape from issue #495: top-level anyOf action
        // branches make Anthropic/Vertex/Bedrock upstreams reject the whole
        // request with HTTP 400, bricking fresh OpenRouter logins.
        let schema = json!({
            "type": "object",
            "properties": {
                "action": {"type": "string"},
            },
            "required": ["action"],
            "anyOf": [
                {
                    "type": "object",
                    "required": ["action", "label"],
                    "properties": {
                        "action": {"type": "string", "enum": ["spawn"]},
                        "label": {"type": "string"}
                    }
                },
                {
                    "type": "object",
                    "required": ["action"],
                    "properties": {
                        "action": {"type": "string", "enum": ["list"]}
                    }
                }
            ]
        });

        let sanitized = sanitize_tool_parameters_schema(&schema);

        for keyword in ["oneOf", "anyOf", "allOf"] {
            assert!(
                sanitized.get(keyword).is_none(),
                "top-level {keyword} must be flattened away: {sanitized}"
            );
        }
        // Branch-only properties merge in as optional fields.
        assert!(sanitized["properties"]["label"].is_object());
        // Pre-existing top-level shape is preserved.
        assert_eq!(sanitized["type"], "object");
        assert_eq!(sanitized["required"], json!(["action"]));
        // anyOf branch `required` must NOT be promoted (branches are
        // alternatives, not conjunctions).
        assert!(
            !sanitized["required"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v == "label"),
            "anyOf branch required must not become unconditional: {sanitized}"
        );
    }

    #[test]
    fn top_level_all_of_promotes_required_fields() {
        let schema = json!({
            "type": "object",
            "properties": {"a": {"type": "string"}},
            "allOf": [
                {
                    "type": "object",
                    "required": ["b"],
                    "properties": {"b": {"type": "string"}}
                }
            ]
        });

        let sanitized = sanitize_tool_parameters_schema(&schema);

        assert!(sanitized.get("allOf").is_none());
        assert!(sanitized["properties"]["b"].is_object());
        assert!(
            sanitized["required"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v == "b"),
            "allOf required applies unconditionally and must be promoted: {sanitized}"
        );
    }

    #[test]
    fn bare_object_schema_gains_empty_properties() {
        // The no-argument MCP tool shape from issue #446.
        let sanitized = sanitize_tool_parameters_schema(&json!({"type": "object"}));
        assert_eq!(sanitized, json!({"type": "object", "properties": {}}));
    }

    #[test]
    fn empty_and_non_object_schemas_become_empty_object_schema() {
        let expected = json!({"type": "object", "properties": {}});
        assert_eq!(sanitize_tool_parameters_schema(&json!({})), expected);
        assert_eq!(sanitize_tool_parameters_schema(&json!(null)), expected);
    }

    #[test]
    fn existing_properties_and_unrelated_fields_are_preserved() {
        let schema = json!({
            "type": "object",
            "properties": {"path": {"type": "string", "description": "a path"}},
            "required": ["path"],
            "additionalProperties": false
        });
        assert_eq!(sanitize_tool_parameters_schema(&schema), schema);
    }

    #[test]
    fn nested_object_schemas_are_sanitized_recursively() {
        let schema = json!({
            "type": "object",
            "properties": {
                "config": {"type": "object"},
                "items": {"type": "array", "items": {"type": "object"}},
                "choice": {"anyOf": [{"type": "object"}, {"type": "string"}]}
            }
        });
        let sanitized = sanitize_tool_parameters_schema(&schema);
        assert_eq!(
            sanitized["properties"]["config"],
            json!({"type": "object", "properties": {}})
        );
        assert_eq!(
            sanitized["properties"]["items"]["items"],
            json!({"type": "object", "properties": {}})
        );
        assert_eq!(
            sanitized["properties"]["choice"]["anyOf"][0],
            json!({"type": "object", "properties": {}})
        );
        assert_eq!(
            sanitized["properties"]["choice"]["anyOf"][1],
            json!({"type": "string"})
        );
    }

    #[test]
    fn type_arrays_including_object_are_sanitized() {
        let sanitized = sanitize_tool_parameters_schema(&json!({"type": ["object", "null"]}));
        assert_eq!(sanitized["properties"], json!({}));
    }
}
