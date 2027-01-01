//! `recall`: budgeted access to the original transcript, session search, and fold state.
//!
//! Everything in this module is pure: the caller passes a [`RecallView`] built
//! from in-memory manager state, and these functions never touch disk or load a
//! session. The public entry points are [`execute`] plus the per-action helpers
//! ([`read_action`], [`search_action`], [`status_action`]) so a `Tool` wrapper can
//! be added by the registration layer without duplicating logic.

use jcode_compaction_core::folding::{ContextFold, FoldCandidate, message_ref, parse_ref};
use jcode_message_types::{ContentBlock, Message, Role};
use serde_json::{Map, Value, json};

use crate::compaction::{CHARS_PER_TOKEN, ContextSnapshot, message_char_count};

/// Hard ceiling for one `read` response, in bytes.
pub const RECALL_OUTPUT_BYTES: usize = 50_000;
/// Default `read` budget, in tokens.
pub const READ_BUDGET_DEFAULT: usize = 4_000;
/// Maximum `read` budget, in tokens.
pub const READ_BUDGET_MAX: usize = 12_000;
/// Default `search` hits per page.
pub const SEARCH_LIMIT_DEFAULT: usize = 10;
/// Maximum `search` hits per page.
pub const SEARCH_LIMIT_MAX: usize = 50;
/// Characters of context around a search match in a hit snippet.
pub const SNIPPET_CHARS: usize = 300;
/// BM25 term-frequency saturation.
pub const BM25_K1: f64 = 1.2;
/// BM25 length-normalization strength.
pub const BM25_B: f64 = 0.75;
/// Hits scoring below this fraction of the top score are dropped.
pub const RELATIVE_FLOOR: f64 = 0.2;

/// Tool description for the model. First sentence is 11 tokens.
pub const DESCRIPTION: &str = "\
Recall original transcript messages, search the session, or inspect fold state. \
Actions: read (default when refs or turns are given) returns originals verbatim within a token budget; \
search (query) ranks content blocks; status (no args) returns the context meter, folds tree, pins, candidates and boundary. \
Refs: mNNNNN is 1-based, ranges are inclusive (m00040..m00092), f12 reads a fold's source messages, sess_<id>:mNNNNN is parsed only. \
[context-ref: mNNNNN] tags printed in the transcript jump straight to recall(read, refs=[\"m00040\"]). \
read: budget_tokens default 4000, max 12000; output ceiling 50000 bytes; paging via cursor/next_cursor; clipped blocks say content_incomplete and n_chars, and a fold summary is never substituted for an original. \
search: BM25-lite OR ranking over content blocks including tool args and reasoning; limit default 10, max 50; scope=current (past/all not wired yet, needs session_search), region=all|folded|active, role=user|assistant; regex is safe-checked and falls back to keywords. \
Prefer read when you know the ref; search first, then read the winning ref verbatim. \
Legacy conversation_search fields (query, turns{start,end} zero-based end-exclusive, stats=true, limit, role, context_before/after, include_tools, include_current, include_system, source, max_per_session) are accepted; unused or unknown fields are echoed under ignored. \
Inside ipython, recall(...) returns the same result as a Python dict/str, so you can read a large range and print only the lines you need.";

/// One parsed reference from a `refs` argument.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RefItem {
    /// Single 0-based transcript index (rendered as 1-based `mNNNNN`).
    Message(usize),
    /// Inclusive index range.
    Range(usize, usize),
    /// Fold id, rendered `f12`.
    Fold(u64),
    /// Inclusive fold id range, rendered `f12..f18`.
    FoldRange(u64, u64),
    /// Cross-session ref, parsed only; execution is a seam to the past scope.
    CrossSession { session: String, message: usize },
}

impl RefItem {
    pub fn is_cross_session(&self) -> bool {
        matches!(self, Self::CrossSession { .. })
    }

    /// Canonical rendering through the shared `message_ref` renderer.
    pub fn render(&self) -> String {
        match self {
            Self::Message(idx) => message_ref(*idx),
            Self::Range(start, end) => format!("{}..{}", message_ref(*start), message_ref(*end)),
            Self::Fold(id) => format!("f{id}"),
            Self::FoldRange(start, end) => format!("f{start}..f{end}"),
            Self::CrossSession { session, message } => {
                format!("sess_{session}:{}", message_ref(*message))
            }
        }
    }
}

/// Action selected by the input (explicitly or by inference).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecallAction {
    Status,
    Search,
    Read,
}

impl RecallAction {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Status => "status",
            Self::Search => "search",
            Self::Read => "read",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "status" | "stats" => Some(Self::Status),
            "search" => Some(Self::Search),
            "read" => Some(Self::Read),
            _ => None,
        }
    }
}

/// Tolerant, validated form of a raw `recall` input.
#[derive(Debug, Clone)]
pub struct ParsedRecallInput {
    pub action: RecallAction,
    pub action_explicit: bool,
    pub query: Option<String>,
    pub regex: bool,
    pub scope: String,
    pub region: String,
    pub role: Option<String>,
    pub refs: Vec<RefItem>,
    /// Legacy zero-based, end-exclusive window.
    pub turns: Option<(usize, usize)>,
    pub budget_tokens: usize,
    pub budget_tokens_explicit: bool,
    pub cursor: Option<String>,
    pub limit: usize,
    pub limit_explicit: bool,
    /// Legacy `conversation_search` switch; false skips tool blocks in search.
    pub include_tools: bool,
    /// Fields the chosen action did not consume, echoed so nothing is dropped.
    pub ignored: Map<String, Value>,
}

/// Boundary numbers reported by `status` and in ref-error hints.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RecallBoundary {
    pub keep_messages: usize,
    pub keep_tail_tokens: usize,
    pub compacted_count: usize,
    /// 0-based index of the first foldable message.
    pub first_foldable: usize,
}

/// Pure read-only view of the session state `recall` operates on.
#[derive(Debug, Clone)]
pub struct RecallView<'a> {
    pub messages: &'a [Message],
    pub folds: &'a [ContextFold],
    pub compacted_count: usize,
    pub pins: &'a [(usize, usize)],
    pub snapshot: Option<&'a ContextSnapshot>,
    pub boundary: RecallBoundary,
    pub candidates: &'a [FoldCandidate],
    /// Caller-supplied session turn count; 0 derives from user-role messages.
    pub turns: usize,
}

impl<'a> RecallView<'a> {
    pub fn new(messages: &'a [Message], folds: &'a [ContextFold]) -> Self {
        Self {
            messages,
            folds,
            compacted_count: 0,
            pins: &[],
            snapshot: None,
            boundary: RecallBoundary::default(),
            candidates: &[],
            turns: 0,
        }
    }

    pub fn compacted(mut self, compacted_count: usize) -> Self {
        self.compacted_count = compacted_count;
        self.boundary.compacted_count = compacted_count;
        self
    }

    pub fn with_pins(mut self, pins: &'a [(usize, usize)]) -> Self {
        self.pins = pins;
        self
    }

    pub fn with_snapshot(mut self, snapshot: &'a ContextSnapshot) -> Self {
        self.snapshot = Some(snapshot);
        self
    }

    pub fn with_boundary(mut self, boundary: RecallBoundary) -> Self {
        self.boundary = boundary;
        self
    }

    pub fn with_candidates(mut self, candidates: &'a [FoldCandidate]) -> Self {
        self.candidates = candidates;
        self
    }

    pub fn with_turns(mut self, turns: usize) -> Self {
        self.turns = turns;
        self
    }
}

/// Parse one ref token: `mNNNNN`, inclusive `mNNNNN..mNNNNN`, `f12`, `f12..f18`,
/// or `sess_<id>:mNNNNN` (parsed only).
pub fn parse_ref_token(token: &str) -> Result<RefItem, String> {
    let token = token.trim();
    if token.is_empty() {
        return Err("empty ref".to_string());
    }
    if let Some((left, right)) = token.split_once(':') {
        let Some(session) = left.strip_prefix("sess_") else {
            return Err(format!(
                "invalid ref \"{token}\": the only cross-session syntax is sess_<id>:mNNNNN"
            ));
        };
        if session.is_empty() {
            return Err(format!(
                "invalid ref \"{token}\": missing session id after sess_"
            ));
        }
        if right.contains("..") {
            return Err(format!(
                "invalid ref \"{token}\": cross-session ranges are not supported yet; pass one sess_<id>:mNNNNN ref"
            ));
        }
        let idx = parse_ref(right).map_err(|err| format!("invalid ref \"{token}\": {err}"))?;
        return Ok(RefItem::CrossSession {
            session: session.to_string(),
            message: idx,
        });
    }
    if let Some(rest) = token.strip_prefix('f') {
        if rest.chars().next().is_some_and(|c| c.is_ascii_digit()) {
            if let Some((a, b)) = rest.split_once("..") {
                let b = b.strip_prefix('=').unwrap_or(b);
                let a = a.strip_prefix('f').unwrap_or(a);
                let b = b.strip_prefix('f').unwrap_or(b);
                if a.is_empty() || b.is_empty() {
                    return Err(format!(
                        "invalid ref \"{token}\": expected f<N>..f<M>"
                    ));
                }
                let start = parse_fold_id(a, token)?;
                let end = parse_fold_id(b, token)?;
                if start > end {
                    return Err(format!(
                        "invalid ref \"{token}\": fold range is reversed (start must be <= end)"
                    ));
                }
                return Ok(RefItem::FoldRange(start, end));
            }
            return Ok(RefItem::Fold(parse_fold_id(rest, token)?));
        }
    }
    if let Some((a, b)) = token.split_once("..") {
        let b = b.strip_prefix('=').unwrap_or(b);
        if a.is_empty() || b.is_empty() {
            return Err(format!(
                "invalid ref \"{token}\": expected mNNNNN..mNNNNN"
            ));
        }
        if a.starts_with('f') || b.starts_with('f') || a.contains(':') || b.contains(':') {
            return Err(format!(
                "invalid ref \"{token}\": fold and cross-session ranges use one ref per string"
            ));
        }
        let start = parse_ref(a).map_err(|err| format!("invalid ref \"{token}\": {err}"))?;
        let end = parse_ref(b).map_err(|err| format!("invalid ref \"{token}\": {err}"))?;
        if start > end {
            return Err(format!(
                "invalid ref \"{token}\": range is reversed (mNNNNN ranges are inclusive and ascending)"
            ));
        }
        return Ok(RefItem::Range(start, end));
    }
    let idx = parse_ref(token).map_err(|err| {
        format!(
            "invalid ref \"{token}\": expected mNNNNN, mNNNNN..mNNNNN, f12, or sess_<id>:mNNNNN ({err})"
        )
    })?;
    Ok(RefItem::Message(idx))
}

fn parse_fold_id(s: &str, full: &str) -> Result<u64, String> {
    s.parse::<u64>()
        .map_err(|_| format!("invalid fold ref \"{full}\": expected f<number>"))
}

/// Parse a `refs` value: a single string (comma or whitespace separated) or an
/// array of strings. Missing/null/empty yields an empty list.
pub fn parse_refs(value: Option<&Value>) -> Result<Vec<RefItem>, String> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let mut out = Vec::new();
    match value {
        Value::Null => {}
        Value::String(s) => {
            for part in s.split(|c: char| c == ',' || c.is_whitespace()) {
                let part = part.trim();
                if part.is_empty() {
                    continue;
                }
                out.push(parse_ref_token(part)?);
            }
        }
        Value::Array(items) => {
            for item in items {
                match item {
                    Value::String(s) => {
                        for part in s.split(|c: char| c == ',' || c.is_whitespace()) {
                            let part = part.trim();
                            if part.is_empty() {
                                continue;
                            }
                            out.push(parse_ref_token(part)?);
                        }
                    }
                    Value::Null => {}
                    other => {
                        return Err(format!(
                            "refs entries must be strings like \"m00040\" or \"m00040..m00092\"; got {other}"
                        ));
                    }
                }
            }
        }
        other => {
            return Err(format!(
                "refs must be a string or an array of strings; got {other}"
            ));
        }
    }
    Ok(out)
}

fn infer_action(map: &Map<String, Value>) -> RecallAction {
    let stats = map
        .get("stats")
        .map(|v| match v {
            Value::Bool(b) => *b,
            Value::Null => false,
            _ => true,
        })
        .unwrap_or(false);
    if stats {
        return RecallAction::Status;
    }
    if let Some(q) = map.get("query") {
        let non_empty = !q.is_null() && !q.as_str().is_some_and(|s| s.trim().is_empty());
        if non_empty {
            return RecallAction::Search;
        }
    }
    let refs_present = match map.get("refs") {
        None | Some(Value::Null) => false,
        Some(Value::String(s)) => !s.trim().is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(_) => true,
    };
    let turns_present = map.get("turns").is_some_and(|v| !v.is_null());
    if refs_present || turns_present {
        RecallAction::Read
    } else {
        RecallAction::Status
    }
}

fn take_u64(map: &Map<String, Value>, key: &str) -> Result<Option<u64>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(n)) => n
            .as_u64()
            .map(Some)
            .ok_or_else(|| format!("`{key}` must be a non-negative integer; got {n}")),
        Some(Value::String(s)) => s
            .trim()
            .parse::<u64>()
            .map(Some)
            .map_err(|_| format!("`{key}` must be a non-negative integer; got \"{s}\"")),
        Some(other) => Err(format!(
            "`{key}` must be a non-negative integer; got {other}"
        )),
    }
}

fn take_bool(map: &Map<String, Value>, key: &str) -> Result<Option<bool>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(Value::String(s)) => match s.trim().to_ascii_lowercase().as_str() {
            "true" | "1" | "yes" => Ok(Some(true)),
            "false" | "0" | "no" => Ok(Some(false)),
            _ => Err(format!("`{key}` must be a boolean; got \"{s}\"")),
        },
        Some(other) => Err(format!("`{key}` must be a boolean; got {other}")),
    }
}

fn take_string(map: &Map<String, Value>, key: &str) -> Result<Option<String>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(other) => Err(format!("`{key}` must be a string; got {other}")),
    }
}

fn parse_turns(value: Option<&Value>) -> Result<Option<(usize, usize)>, String> {
    let Some(value) = value else {
        return Ok(None);
    };
    if value.is_null() {
        return Ok(None);
    }
    let Some(obj) = value.as_object() else {
        return Err(format!(
            "`turns` must be an object with start and end (legacy zero-based, end exclusive); got {value}"
        ));
    };
    let get = |key: &str| -> Result<usize, String> {
        match obj.get(key) {
            None | Some(Value::Null) => Err(format!(
                "`turns` requires both start and end (legacy zero-based, end exclusive)"
            )),
            Some(Value::Number(n)) => n
                .as_u64()
                .map(|v| v as usize)
                .ok_or_else(|| format!("`turns.{key}` must be a non-negative integer; got {n}")),
            Some(Value::String(s)) => s
                .trim()
                .parse::<usize>()
                .map_err(|_| format!("`turns.{key}` must be a non-negative integer; got \"{s}\"")),
            Some(other) => Err(format!(
                "`turns.{key}` must be a non-negative integer; got {other}"
            )),
        }
    };
    let start = get("start")?;
    let end = get("end")?;
    if end < start {
        return Err(format!(
            "`turns.end` ({end}) must be >= `turns.start` ({start}); turns are zero-based and end-exclusive"
        ));
    }
    Ok(Some((start, end)))
}

/// Parse and validate a raw `recall` input without touching any session state.
pub fn parse_input(input: &Value) -> Result<ParsedRecallInput, String> {
    let empty = Map::new();
    let map = match input {
        Value::Object(map) => map,
        Value::Null => &empty,
        other => return Err(format!("recall input must be a JSON object; got {other}")),
    };

    let explicit_raw = match map.get("action") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(other) => {
            return Err(format!(
                "`action` must be a string (status, search, or read); got {other}"
            ));
        }
    };
    let action_explicit = explicit_raw.is_some();
    let action = match explicit_raw.as_deref() {
        Some(raw) => RecallAction::parse(raw).ok_or_else(|| {
            format!("unknown action \"{raw}\"; expected status, search, or read")
        })?,
        None => infer_action(map),
    };

    // Which keys the selected action consumes; everything else is echoed.
    let mut consumed: Vec<&str> = vec!["action", "scope"];
    match action {
        RecallAction::Status => consumed.push("stats"),
        RecallAction::Search => consumed.extend([
            "query",
            "regex",
            "region",
            "role",
            "limit",
            "cursor",
            "include_tools",
        ]),
        RecallAction::Read => consumed.extend(["refs", "turns", "budget_tokens", "cursor"]),
    }

    let scope = take_string(map, "scope")?
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "current".to_string());
    if !matches!(scope.as_str(), "current" | "past" | "all") {
        return Err(format!(
            "`scope` must be current, past, or all; got \"{scope}\""
        ));
    }

    let mut parsed = ParsedRecallInput {
        action,
        action_explicit,
        query: None,
        regex: false,
        scope,
        region: "all".to_string(),
        role: None,
        refs: Vec::new(),
        turns: None,
        budget_tokens: READ_BUDGET_DEFAULT,
        budget_tokens_explicit: false,
        cursor: None,
        limit: SEARCH_LIMIT_DEFAULT,
        limit_explicit: false,
        include_tools: true,
        ignored: Map::new(),
    };

    match action {
        RecallAction::Status => {}
        RecallAction::Search => {
            parsed.query = take_string(map, "query")?;
            parsed.regex = take_bool(map, "regex")?.unwrap_or(false);
            parsed.region = take_string(map, "region")?
                .map(|s| s.trim().to_ascii_lowercase())
                .unwrap_or_else(|| "all".to_string());
            if !matches!(parsed.region.as_str(), "all" | "folded" | "active") {
                return Err(format!(
                    "`region` must be all, folded, or active; got \"{}\"",
                    parsed.region
                ));
            }
            parsed.role = take_string(map, "role")?
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty());
            if let Some(role) = &parsed.role {
                if !matches!(role.as_str(), "user" | "assistant") {
                    return Err(format!(
                        "`role` must be user or assistant; got \"{role}\""
                    ));
                }
            }
            if let Some(limit) = take_u64(map, "limit")? {
                parsed.limit_explicit = true;
                if limit == 0 {
                    return Err(format!(
                        "`limit` must be >= 1 (default {SEARCH_LIMIT_DEFAULT}, max {SEARCH_LIMIT_MAX})"
                    ));
                }
                parsed.limit = (limit as usize).min(SEARCH_LIMIT_MAX);
            }
            parsed.include_tools = take_bool(map, "include_tools")?.unwrap_or(true);
            parsed.cursor = take_string(map, "cursor")?;
        }
        RecallAction::Read => {
            parsed.refs = parse_refs(map.get("refs"))?;
            parsed.turns = parse_turns(map.get("turns"))?;
            if !parsed.refs.is_empty() && parsed.turns.is_some() {
                // refs win; keep legacy turns visible under ignored.
            } else if parsed.refs.is_empty() {
                if let Some((start, end)) = parsed.turns.take() {
                    if end > start {
                        parsed.refs = vec![RefItem::Range(start, end - 1)];
                    }
                    // Remember the legacy window so read can label it deprecated.
                    parsed.turns = Some((start, end));
                }
            }
            if let Some(budget) = take_u64(map, "budget_tokens")? {
                parsed.budget_tokens_explicit = true;
                if budget == 0 {
                    return Err(format!(
                        "`budget_tokens` must be > 0 (default {READ_BUDGET_DEFAULT}, max {READ_BUDGET_MAX})"
                    ));
                }
                parsed.budget_tokens = (budget as usize).min(READ_BUDGET_MAX);
            }
            parsed.cursor = take_string(map, "cursor")?;
        }
    }

    // Echo every field the chosen action did not consume.
    for (key, value) in map {
        if !consumed.contains(&key.as_str()) {
            parsed.ignored.insert(key.clone(), value.clone());
        } else if action == RecallAction::Read
            && key == "turns"
            && parsed.turns.is_none()
            && !map.get("refs").map(|v| v.is_null()).unwrap_or(true)
        {
            parsed.ignored.insert(key.clone(), value.clone());
        }
    }

    Ok(parsed)
}

// ---------------------------------------------------------------------------
// Shared formatting helpers
// ---------------------------------------------------------------------------

/// Human-friendly token budget label: 4000 -> `4k`, 12000 -> `12k`, 1500 -> `1.5k`.
fn fmt_budget(tokens: usize) -> String {
    if tokens % 1000 == 0 {
        format!("{}k", tokens / 1000)
    } else {
        format!("{:.1}k", tokens as f64 / 1000.0)
    }
}

fn role_str(role: &Role) -> &'static str {
    match role {
        Role::User => "user",
        Role::Assistant => "assistant",
    }
}

/// The one-line context meter printed at the top of every recall response.
pub fn context_header(view: &RecallView<'_>) -> String {
    let (observed, estimated, limit, folds, saved) = match view.snapshot {
        Some(snap) => (
            snap.observed_tokens
                .map(|v| v.to_string())
                .unwrap_or_else(|| "-".to_string()),
            snap.estimated_tokens.to_string(),
            snap.limit.to_string(),
            snap.active_folds.to_string(),
            snap.folded_chars_saved.to_string(),
        ),
        None => {
            let chars: usize = view.messages.iter().map(message_char_count).sum();
            let estimated = chars / CHARS_PER_TOKEN;
            let active = view.folds.iter().filter(|f| f.active).count();
            let saved: usize = view
                .folds
                .iter()
                .filter(|f| f.active)
                .map(|f| {
                    view.messages
                        .get(f.start..=f.end.min(view.messages.len().saturating_sub(1)))
                        .map(|slice| slice.iter().map(message_char_count).sum::<usize>())
                        .unwrap_or(0)
                        .saturating_sub(f.summary.len())
                })
                .sum();
            (
                "-".to_string(),
                estimated.to_string(),
                "-".to_string(),
                active.to_string(),
                saved.to_string(),
            )
        }
    };
    format!(
        "[context observed={observed} estimated={estimated} limit={limit} folds={folds} saved={saved}]"
    )
}

/// Kind label for a content block.
pub fn block_kind(block: &ContentBlock) -> &'static str {
    match block {
        ContentBlock::Text { .. } => "text",
        ContentBlock::Reasoning { .. }
        | ContentBlock::ReasoningTrace { .. }
        | ContentBlock::AnthropicThinking { .. }
        | ContentBlock::OpenAIReasoning { .. } => "reasoning",
        ContentBlock::ToolUse { .. } => "tool_use",
        ContentBlock::ToolResult { .. } => "tool_result",
        ContentBlock::Image { .. } => "image",
        ContentBlock::OpenAICompaction { .. } => "compaction",
        ContentBlock::ToolReference { .. } => "tool_reference",
        ContentBlock::ProviderNative { .. } => "provider_native",
    }
}

/// Plain-text rendering of one content block's payload.
pub fn block_text(block: &ContentBlock) -> String {
    match block {
        ContentBlock::Text { text, .. } => text.clone(),
        ContentBlock::Reasoning { text } | ContentBlock::ReasoningTrace { text } => text.clone(),
        ContentBlock::AnthropicThinking { thinking, .. } => thinking.clone(),
        ContentBlock::OpenAIReasoning { summary, .. } => {
            if summary.is_empty() {
                "[encrypted reasoning]".to_string()
            } else {
                summary.join("\n")
            }
        }
        ContentBlock::ToolUse { id, name, input, .. } => {
            format!("[tool_use {name} id={id}] {input}")
        }
        ContentBlock::ToolResult {
            tool_use_id,
            content,
            is_error,
        } => {
            let tag = if is_error.unwrap_or(false) {
                "tool_result error"
            } else {
                "tool_result"
            };
            format!("[{tag} id={tool_use_id}]\n{content}")
        }
        ContentBlock::Image { media_type, data } => {
            format!("[image {media_type} {} chars]", data.len())
        }
        ContentBlock::OpenAICompaction { encrypted_content } => {
            format!("[openai compaction {} chars]", encrypted_content.len())
        }
        ContentBlock::ToolReference {
            tool_use_id,
            tool_name,
        } => format!("[tool_reference {tool_name} id={tool_use_id}]"),
        ContentBlock::ProviderNative { provider, item } => {
            format!("[provider_native {provider}] {item}")
        }
    }
}

/// The active fold covering `idx`, falling back to any fold that covers it.
pub fn fold_covering(view: &RecallView<'_>, idx: usize) -> Option<u64> {
    view.folds
        .iter()
        .filter(|f| f.active && f.start <= idx && idx <= f.end)
        .max_by_key(|f| (f.start, f.id))
        .or_else(|| {
            view.folds
                .iter()
                .filter(|f| f.start <= idx && idx <= f.end)
                .max_by_key(|f| (f.start, f.id))
        })
        .map(|f| f.id)
}

fn ref_suffix(view: &RecallView<'_>, idx: usize) -> String {
    match fold_covering(view, idx) {
        Some(id) => format!("{} (inside fold f{id})", message_ref(idx)),
        None => message_ref(idx),
    }
}

/// Resolve a user-supplied cursor (`mNNNNN`) to a 0-based message index.
fn parse_cursor(cursor: &str) -> Result<usize, String> {
    parse_ref(cursor.trim())
        .map_err(|err| format!("invalid cursor \"{cursor}\": expected the next=mNNNNN ref ({err})"))
}

fn legal_bounds_note(view: &RecallView<'_>) -> String {
    let len = view.messages.len();
    let range = if len == 0 {
        "none".to_string()
    } else {
        format!("{}..{}", message_ref(0), message_ref(len - 1))
    };
    format!(
        "transcript has {} messages ({range}); boundary: compacted_count={}, keep_messages={}, keep_tail_tokens={}, first_foldable={}",
        len,
        view.boundary.compacted_count.max(view.compacted_count),
        view.boundary.keep_messages,
        view.boundary.keep_tail_tokens,
        if len == 0 {
            "-".to_string()
        } else {
            message_ref(view.boundary.first_foldable.min(len - 1))
        }
    )
}

fn nearest_refs(view: &RecallView<'_>, idx: usize) -> String {
    let len = view.messages.len();
    if len == 0 {
        return "none".to_string();
    }
    let clamped = idx.min(len - 1);
    let lo = clamped.saturating_sub(2);
    let hi = clamped.min(len - 1);
    (lo..=hi)
        .map(message_ref)
        .collect::<Vec<_>>()
        .join(", ")
}

/// Resolve `refs` into ordered, de-duplicated message indices plus a label.
fn resolve_refs(view: &RecallView<'_>, refs: &[RefItem]) -> Result<(Vec<usize>, String), String> {
    let len = view.messages.len();
    let mut indices: Vec<usize> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut labels: Vec<String> = Vec::new();
    let mut push = |idx: usize, indices: &mut Vec<usize>, seen: &mut std::collections::HashSet<usize>| {
        if seen.insert(idx) {
            indices.push(idx);
        }
    };
    for item in refs {
        match item {
            RefItem::Message(idx) => {
                if *idx >= len {
                    return Err(format!(
                        "ref {} does not exist: {}. Nearest legal refs: {}",
                        message_ref(*idx),
                        legal_bounds_note(view),
                        nearest_refs(view, *idx)
                    ));
                }
                labels.push(message_ref(*idx));
                push(*idx, &mut indices, &mut seen);
            }
            RefItem::Range(start, end) => {
                if *start >= len {
                    return Err(format!(
                        "ref {} does not exist: {}. Nearest legal refs: {}",
                        item.render(),
                        legal_bounds_note(view),
                        nearest_refs(view, *start)
                    ));
                }
                let hi = (*end).min(len - 1);
                labels.push(if hi == *end {
                    item.render()
                } else {
                    format!("{}..{}", message_ref(*start), message_ref(hi))
                });
                for idx in *start..=hi {
                    push(idx, &mut indices, &mut seen);
                }
            }
            RefItem::Fold(id) => {
                let fold = view.folds.iter().find(|f| f.id == *id).ok_or_else(|| {
                    let ids = view
                        .folds
                        .iter()
                        .map(|f| format!("f{}", f.id))
                        .collect::<Vec<_>>();
                    format!(
                        "fold f{id} does not exist; known folds: {}",
                        if ids.is_empty() {
                            "none".to_string()
                        } else {
                            ids.join(", ")
                        }
                    )
                })?;
                if fold.start >= len {
                    return Err(format!(
                        "fold f{id} starts past the end of the transcript: {}",
                        legal_bounds_note(view)
                    ));
                }
                let hi = fold.end.min(len - 1);
                labels.push(format!(
                    "f{id} -> {}..{}",
                    message_ref(fold.start),
                    message_ref(hi)
                ));
                for idx in fold.start..=hi {
                    push(idx, &mut indices, &mut seen);
                }
            }
            RefItem::FoldRange(start, end) => {
                let mut any = false;
                for id in *start..=*end {
                    if let Some(fold) = view.folds.iter().find(|f| f.id == id) {
                        any = true;
                        if fold.start < len {
                            let hi = fold.end.min(len - 1);
                            for idx in fold.start..=hi {
                                push(idx, &mut indices, &mut seen);
                            }
                        }
                    }
                }
                if !any {
                    return Err(format!(
                        "no folds exist in {}; known folds: {}",
                        item.render(),
                        if view.folds.is_empty() {
                            "none".to_string()
                        } else {
                            view.folds
                                .iter()
                                .map(|f| format!("f{}", f.id))
                                .collect::<Vec<_>>()
                                .join(", ")
                        }
                    ));
                }
                labels.push(item.render());
            }
            RefItem::CrossSession { session, message } => {
                return Err(format!(
                    "ref {} points at another session: cross-session reads are not wired into recall yet; use the session_search tool with source=\"{session}\" (include_current=false by default) for past sessions",
                    RefItem::CrossSession {
                        session: session.clone(),
                        message: *message
                    }
                    .render()
                ));
            }
        }
    }
    Ok((indices, labels.join(", ")))
}

struct ReadBlock {
    idx: usize,
    header: String,
    body: String,
}

fn build_read_blocks(view: &RecallView<'_>, indices: &[usize]) -> Vec<ReadBlock> {
    let mut blocks = Vec::new();
    for &idx in indices {
        let msg = &view.messages[idx];
        let head_ref = ref_suffix(view, idx);
        let role = role_str(&msg.role);
        for block in msg.content.iter() {
            let kind = block_kind(block);
            let body = block_text(block);
            blocks.push(ReadBlock {
                idx,
                header: format!("{head_ref} {role} {kind}"),
                body,
            });
        }
    }
    blocks
}

fn truncate_chars(s: &str, max_chars: usize) -> (String, bool) {
    if s.chars().count() <= max_chars {
        return (s.to_string(), false);
    }
    (s.chars().take(max_chars).collect(), true)
}

fn clip_at_bytes(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_string()
}

fn ignored_note(ignored: &Map<String, Value>) -> Option<String> {
    if ignored.is_empty() {
        return None;
    }
    let keys: Vec<String> = ignored
        .iter()
        .map(|(k, v)| format!("{k}={}", v.to_string()))
        .collect();
    let joined = keys.join(", ");
    let (short, _) = truncate_chars(&joined, 400);
    Some(format!("[ignored: {short}]"))
}

// ---------------------------------------------------------------------------
// read
// ---------------------------------------------------------------------------

/// Minimum characters worth emitting for a clipped block.
const READ_MIN_CLIP_CHARS: usize = 200;

/// Execute the `read` action: originals verbatim within a token budget.
pub fn read_action(parsed: &ParsedRecallInput, view: &RecallView<'_>) -> Result<String, String> {
    let len = view.messages.len();
    let context = context_header(view);
    if len == 0 {
        return Ok(format!(
            "{context}\n[read: transcript is empty; no messages to read]\n[end of range]"
        ));
    }
    let (indices, label) = resolve_refs(view, &parsed.refs)?;
    let blocks = build_read_blocks(view, &indices);
    let total_chars: usize = blocks
        .iter()
        .map(|b| b.header.chars().count() + b.body.chars().count() + 2)
        .sum();
    let budget_chars = parsed.budget_tokens.saturating_mul(CHARS_PER_TOKEN);
    let total_tokens = total_chars.div_ceil(CHARS_PER_TOKEN).max(1);
    let pages = total_tokens.div_ceil(parsed.budget_tokens).max(1);

    let mut start_block = 0usize;
    let mut notice: Option<String> = None;
    if let Some(cursor) = &parsed.cursor {
        let mut idx = parse_cursor(cursor)?;
        if idx >= len {
            notice = Some(format!(
                "cursor {} is past the end ({}); showing the last page instead",
                message_ref(idx),
                legal_bounds_note(view)
            ));
            idx = len - 1;
        }
        start_block = blocks.partition_point(|b| b.idx < idx);
        if start_block >= blocks.len() {
            start_block = blocks.len().saturating_sub(1);
        }
    }

    let chars_before: usize = blocks[..start_block]
        .iter()
        .map(|b| b.header.chars().count() + b.body.chars().count() + 2)
        .sum();
    let part = (chars_before / budget_chars.max(1) + 1).min(pages);

    let mut used = 0usize;
    let mut out_blocks: Vec<String> = Vec::new();
    let mut next_ref: Option<String> = None;
    let mut emitted_any = false;
    let mut i = start_block;
    while i < blocks.len() {
        let block = &blocks[i];
        let rendered = format!("{}\n{}", block.header, block.body);
        let cost = rendered.chars().count() + 2;
        if used + cost <= budget_chars {
            used += cost;
            out_blocks.push(rendered);
            emitted_any = true;
            i += 1;
            continue;
        }
        let remaining = budget_chars.saturating_sub(used);
        if remaining >= READ_MIN_CLIP_CHARS || !emitted_any {
            let header_cost = block.header.chars().count() + 1;
            let body_budget = remaining
                .saturating_sub(header_cost)
                .max(READ_MIN_CLIP_CHARS)
                .min(budget_chars.saturating_sub(header_cost).max(READ_MIN_CLIP_CHARS));
            let total_body_chars = block.body.chars().count();
            if total_body_chars > body_budget {
                let (clipped, _) = truncate_chars(&block.body, body_budget);
                let ref_str = message_ref(block.idx);
                out_blocks.push(format!(
                    "{}\n{clipped}\n[clipped at {} of {} chars; next_cursor={ref_str}; pass the cursor (optionally with a larger budget_tokens) to continue]",
                    block.header,
                    clipped.chars().count(),
                    total_body_chars
                ));
                next_ref = Some(ref_str);
                emitted_any = true;
                i += 1;
            }
        }
        if next_ref.is_none() && i < blocks.len() {
            next_ref = Some(message_ref(blocks[i].idx));
        }
        break;
    }
    let range_header = match &next_ref {
        Some(next) => format!(
            "[read {label} part {part}/{pages}; budget {} tokens; next={next}]",
            fmt_budget(parsed.budget_tokens)
        ),
        None => format!(
            "[read {label} part {part}/{pages}; budget {} tokens]",
            fmt_budget(parsed.budget_tokens)
        ),
    };

    let mut out = String::new();
    out.push_str(&context);
    out.push('\n');
    out.push_str(&range_header);
    out.push('\n');
    if let Some(n) = &notice {
        out.push_str(&format!("[{n}]\n"));
    }
    out.push_str(&out_blocks.join("\n\n"));
    if !out_blocks.is_empty() {
        out.push('\n');
    }
    if next_ref.is_none() {
        out.push_str("[end of range]\n");
    }
    if let Some(note) = ignored_note(&parsed.ignored) {
        out.push_str(&note);
        out.push('\n');
    }

    if out.len() > RECALL_OUTPUT_BYTES {
        let clipped = clip_at_bytes(&out, RECALL_OUTPUT_BYTES);
        return Ok(format!(
            "{clipped}\n[truncated to {RECALL_OUTPUT_BYTES} bytes; pass a smaller budget_tokens or use the cursor]"
        ));
    }
    Ok(out)
}

/// Dispatch a raw `recall` input against a view.
pub fn execute(input: &Value, view: &RecallView<'_>) -> Result<String, String> {
    let parsed = parse_input(input)?;
    match parsed.scope.as_str() {
        "current" => {}
        "past" | "all" => {
            return Err(format!(
                "scope={} is not implemented in recall yet: it delegates to the session_search backend (include_current=false for past, true for all); use the session_search tool instead",
                parsed.scope
            ));
        }
        other => return Err(format!("unknown scope \"{other}\"")),
    }
    match parsed.action {
        RecallAction::Read => read_action(&parsed, view),
        RecallAction::Search => search_action(&parsed, view),
        RecallAction::Status => status_action(&parsed, view),
    }
}

pub fn search_action(_parsed: &ParsedRecallInput, _view: &RecallView<'_>) -> Result<String, String> {
    Err("search is not implemented yet".to_string())
}

pub fn status_action(_parsed: &ParsedRecallInput, _view: &RecallView<'_>) -> Result<String, String> {
    Err("status is not implemented yet".to_string())
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn infers_action_from_present_fields() {
        assert_eq!(
            parse_input(&json!({})).unwrap().action,
            RecallAction::Status
        );
        assert_eq!(
            parse_input(&json!({"query": "error parsing"})).unwrap().action,
            RecallAction::Search
        );
        assert_eq!(
            parse_input(&json!({"refs": ["m00001"]})).unwrap().action,
            RecallAction::Read
        );
        assert_eq!(
            parse_input(&json!({"turns": {"start": 0, "end": 3}}))
                .unwrap()
                .action,
            RecallAction::Read
        );
        assert_eq!(
            parse_input(&json!({"stats": true})).unwrap().action,
            RecallAction::Status
        );
        // stats wins over a stray query
        assert_eq!(
            parse_input(&json!({"stats": true, "query": "x"}))
                .unwrap()
                .action,
            RecallAction::Status
        );
        // empty query falls through to status
        assert_eq!(
            parse_input(&json!({"query": "   "})).unwrap().action,
            RecallAction::Status
        );
    }

    #[test]
    fn explicit_action_runs_and_unused_fields_are_echoed() {
        let parsed = parse_input(&json!({
            "action": "read",
            "refs": ["m00001"],
            "query": "unused query",
            "stats": true,
            "mystery": 7
        }))
        .unwrap();
        assert_eq!(parsed.action, RecallAction::Read);
        assert!(parsed.action_explicit);
        assert!(parsed.query.is_none());
        assert_eq!(parsed.ignored.get("query"), Some(&json!("unused query")));
        assert_eq!(parsed.ignored.get("stats"), Some(&json!(true)));
        assert_eq!(parsed.ignored.get("mystery"), Some(&json!(7)));
        assert!(!parsed.ignored.contains_key("refs"));

        let parsed = parse_input(&json!({
            "action": "status",
            "refs": ["m00001"],
            "stats": true
        }))
        .unwrap();
        assert!(parsed.refs.is_empty());
        assert_eq!(parsed.ignored.get("refs"), Some(&json!(["m00001"])));
        assert!(!parsed.ignored.contains_key("stats"));
    }

    #[test]
    fn rejects_unknown_action_and_bad_types() {
        assert!(parse_input(&json!({"action": "dance"})).is_err());
        assert!(parse_input(&json!({"query": 12})).is_err());
        assert!(parse_input(&json!({"action": "search", "region": "nowhere"})).is_err());
        assert!(parse_input(&json!({"action": "search", "role": "system"})).is_err());
        assert!(parse_input(&json!({"action": "read", "refs": "m00001", "budget_tokens": 0})).is_err());
        assert!(parse_input(&json!({"scope": "elsewhere"})).is_err());
        assert!(parse_input(&json!("nope")).is_err());
    }

    #[test]
    fn reads_ref_grammar_inclusive_and_fold_and_cross_session() {
        assert_eq!(
            parse_ref_token("m00001").unwrap(),
            RefItem::Message(0)
        );
        assert_eq!(
            parse_ref_token("m00040").unwrap(),
            RefItem::Message(39)
        );
        assert_eq!(
            parse_ref_token("m00040..m00092").unwrap(),
            RefItem::Range(39, 91)
        );
        assert_eq!(parse_ref_token("f12").unwrap(), RefItem::Fold(12));
        assert_eq!(
            parse_ref_token("f5..f9").unwrap(),
            RefItem::FoldRange(5, 9)
        );
        assert_eq!(
            parse_ref_token("sess_abc123:m00007").unwrap(),
            RefItem::CrossSession {
                session: "abc123".to_string(),
                message: 6
            }
        );
        assert_eq!(
            parse_ref_token("m00040").unwrap().render(),
            "m00040"
        );
        assert_eq!(
            RefItem::Range(39, 91).render(),
            "m00040..m00092"
        );
        assert_eq!(RefItem::Fold(12).render(), "f12");
        assert_eq!(
            RefItem::CrossSession {
                session: "s".to_string(),
                message: 0
            }
            .render(),
            "sess_s:m00001"
        );
        let round = parse_ref_token(&RefItem::Range(0, 4).render()).unwrap();
        assert_eq!(round, RefItem::Range(0, 4));
    }

    #[test]
    fn rejects_bad_refs() {
        assert!(parse_ref_token("m00092..m00040").is_err());
        assert!(parse_ref_token("f9..f2").is_err());
        assert!(parse_ref_token("m00000").is_err());
        assert!(parse_ref_token("hello").is_err());
        assert!(parse_ref_token("sess_:m00001").is_err());
        assert!(parse_ref_token("other:m00001").is_err());
        assert!(parse_ref_token("meta:m00001").is_err());
    }

    #[test]
    fn parse_refs_accepts_strings_arrays_and_separators() {
        let refs = parse_refs(Some(&json!("m00001, m00003..m00004 f12"))).unwrap();
        assert_eq!(
            refs,
            vec![
                RefItem::Message(0),
                RefItem::Range(2, 3),
                RefItem::Fold(12)
            ]
        );
        let refs = parse_refs(Some(&json!(["m00002", "m00005..m00006"]))).unwrap();
        assert_eq!(refs, vec![RefItem::Message(1), RefItem::Range(4, 5)]);
        assert!(parse_refs(None).unwrap().is_empty());
        assert!(parse_refs(Some(&json!([]))).unwrap().is_empty());
        assert!(parse_refs(Some(&json!([5]))).is_err());
        assert!(parse_refs(Some(&json!(7))).is_err());
    }

    #[test]
    fn legacy_turns_are_zero_based_exclusive_and_budgets_clamp() {
        let parsed = parse_input(&json!({
            "turns": {"start": 2, "end": 5},
            "budget_tokens": 60000,
            "limit": 500,
            "context_before": 2,
            "include_current": true
        }))
        .unwrap();
        assert_eq!(parsed.action, RecallAction::Read);
        assert_eq!(parsed.turns, Some((2, 5)));
        assert_eq!(parsed.refs, vec![RefItem::Range(2, 4)]);
        assert_eq!(parsed.budget_tokens, READ_BUDGET_MAX);
        assert!(parsed.budget_tokens_explicit);
        // limit is a search field, so unused for read and echoed
        assert_eq!(parsed.ignored.get("limit"), Some(&json!(500)));
        assert_eq!(parsed.ignored.get("context_before"), Some(&json!(2)));
        assert_eq!(parsed.ignored.get("include_current"), Some(&json!(true)));

        let search = parse_input(&json!({
            "query": "x",
            "limit": 500
        }))
        .unwrap();
        assert_eq!(search.limit, SEARCH_LIMIT_MAX);
        assert!(search.limit_explicit);

        let defaults = parse_input(&json!({"action": "read", "refs": ["m00001"]})).unwrap();
        assert_eq!(defaults.budget_tokens, READ_BUDGET_DEFAULT);
        assert!(!defaults.budget_tokens_explicit);

        assert!(parse_input(&json!({"turns": {"start": 4, "end": 1}})).is_err());
        assert!(parse_input(&json!({"turns": {"start": 4}})).is_err());
        assert!(parse_input(&json!({"turns": 4})).is_err());
    }

    #[test]
    fn description_first_sentence_within_limit() {
        let first = DESCRIPTION.split('.').next().unwrap();
        let words = first.split_whitespace().count();
        assert!(words <= 20, "first sentence has {words} tokens: {first}");
        assert!(DESCRIPTION.len() <= 4096);
    }

    // -- read ---------------------------------------------------------------

    fn fold(id: u64, start: usize, end: usize) -> ContextFold {
        ContextFold {
            id,
            start,
            end,
            summary: format!("summary of {start}..{end}"),
            active: true,
            auto: false,
            kind: Default::default(),
            superseded_by: None,
        }
    }

    fn transcript(n: usize, text_len: usize) -> Vec<Message> {
        (0..n)
            .map(|i| {
                let body = format!("message {i} ").repeat(text_len / 10 + 1);
                Message::user(&body[..body.len().min(text_len)])
            })
            .collect()
    }

    #[test]
    fn read_pages_with_cursor_until_end() {
        let msgs = transcript(6, 200);
        let view = RecallView::new(&msgs, &[]);
        let first = execute(
            &json!({"refs": ["m00001..m00006"], "budget_tokens": 150}),
            &view,
        )
        .unwrap();
        assert!(first.contains("[context "), "{first}");
        assert!(first.contains("[read m00001..m00006 part 1/"), "{first}");
        assert!(first.contains("next=m0000"), "{first}");
        assert!(!first.contains("[ignored"), "consumed fields should not be echoed: {first}");
        let next = first
            .lines()
            .find_map(|l| l.split("next=").nth(1))
            .map(|s| s.trim_end_matches(']').to_string())
            .expect("next cursor");

        let mut seen = first.clone();
        let mut cursor = next;
        let mut pages = 1;
        loop {
            let page = execute(
                &json!({"action": "read", "refs": ["m00001..m00006"], "budget_tokens": 150, "cursor": cursor}),
                &view,
            )
            .unwrap();
            pages += 1;
            seen.push_str(&page);
            if page.contains("[end of range]") {
                break;
            }
            cursor = page
                .lines()
                .find_map(|l| l.split("next=").nth(1))
                .map(|s| s.trim_end_matches(']').to_string())
                .expect("next cursor on continuation");
            assert!(pages < 20, "paging did not terminate");
        }
        assert!(pages >= 2, "expected multiple pages");
        for i in 0..6 {
            let r = message_ref(i);
            assert_eq!(seen.matches(&format!("{r} user")).count(), 1, "ref {r} should appear once: {seen}");
        }
        // cursor stability: replaying the same cursor yields the same page
        let a = execute(
            &json!({"action": "read", "refs": ["m00001..m00006"], "budget_tokens": 150, "cursor": "m00003"}),
            &view,
        )
        .unwrap();
        let b = execute(
            &json!({"action": "read", "refs": ["m00001..m00006"], "budget_tokens": 150, "cursor": "m00003"}),
            &view,
        )
        .unwrap();
        assert_eq!(a, b);
    }

    #[test]
    fn read_clips_oversized_block_with_next_cursor() {
        let big = "x".repeat(5_000);
        let msgs = vec![Message::user(&big)];
        let view = RecallView::new(&msgs, &[]);
        let out = execute(
            &json!({"refs": ["m00001"], "budget_tokens": 100}),
            &view,
        )
        .unwrap();
        assert!(out.contains("[clipped at "), "{out}");
        assert!(out.contains("next_cursor=m00001"), "{out}");
        assert!(out.contains("next=m00001"), "{out}");
        assert!(out.contains("of 5000 chars"), "{out}");
        assert!(out.len() < 2_000, "clipped output stays near budget: {}", out.len());
    }

    #[test]
    fn read_fold_marker_and_fold_ref() {
        let msgs = transcript(4, 60);
        let folds = vec![fold(12, 1, 2)];
        let view = RecallView::new(&msgs, &folds);
        let single = execute(&json!({"refs": ["m00002"]}), &view).unwrap();
        assert!(single.contains("m00002 (inside fold f12) user text"), "{single}");
        let outside = execute(&json!({"refs": ["m00001"]}), &view).unwrap();
        assert!(!outside.contains("inside fold"), "{outside}");
        let folded = execute(&json!({"refs": ["f12"]}), &view).unwrap();
        assert!(folded.contains("[read f12 -> m00002..m00003 part 1/1"), "{folded}");
        assert!(folded.contains("m00002 (inside fold f12)"), "{folded}");
        assert!(folded.contains("m00003 (inside fold f12)"), "{folded}");
        assert!(folded.contains("[end of range]"), "{folded}");
        let missing = execute(&json!({"refs": ["f99"]}), &view).unwrap_err();
        assert!(missing.contains("fold f99 does not exist"), "{missing}");
        assert!(missing.contains("f12"), "{missing}");
    }

    #[test]
    fn read_out_of_range_lists_nearest_refs_and_boundary() {
        let msgs = transcript(4, 40);
        let view = RecallView::new(&msgs, &[]).with_boundary(RecallBoundary {
            keep_messages: 2,
            keep_tail_tokens: 1000,
            compacted_count: 1,
            first_foldable: 1,
        });
        let err = execute(&json!({"refs": ["m00099"]}), &view).unwrap_err();
        assert!(err.contains("does not exist"), "{err}");
        assert!(err.contains("Nearest legal refs: m00002, m00003, m00004"), "{err}");
        assert!(err.contains("compacted_count=1"), "{err}");
        assert!(err.contains("keep_messages=2"), "{err}");
        assert!(err.contains("first_foldable=m00002"), "{err}");
    }

    #[test]
    fn read_cross_session_and_past_scope_are_seams() {
        let msgs = transcript(3, 40);
        let view = RecallView::new(&msgs, &[]);
        let err = execute(&json!({"refs": ["sess_abc:m00001"]}), &view).unwrap_err();
        assert!(err.contains("session_search"), "{err}");
        assert!(err.contains("sess_abc:m00001"), "{err}");
        let err = execute(&json!({"query": "hello", "scope": "past"}), &view).unwrap_err();
        assert!(err.contains("session_search"), "{err}");
        assert!(err.contains("scope=past"), "{err}");
    }

    #[test]
    fn read_legacy_turns_window_and_byte_ceiling() {
        let msgs = transcript(8, 100);
        let view = RecallView::new(&msgs, &[]);
        let out = execute(&json!({"turns": {"start": 2, "end": 5}}), &view).unwrap();
        assert!(out.contains("m00003"), "{out}");
        assert!(out.contains("m00005"), "{out}");
        assert!(!out.contains("m00002 user"), "{out}");
        assert!(!out.contains("m00006 user"), "{out}");

        let many = transcript(400, 400);
        let view = RecallView::new(&many, &[]);
        let out = execute(
            &json!({"refs": ["m00001..m00400"], "budget_tokens": 12000}),
            &view,
        )
        .unwrap();
        assert!(
            out.len() <= RECALL_OUTPUT_BYTES + 200,
            "output {} bytes exceeds ceiling",
            out.len()
        );
        assert!(out.contains("next=") || out.contains("[truncated"), "{out}");
    }
}
