//! `recall`: budgeted access to the original transcript, session search, and fold state.
//!
//! Everything in this module is pure: the caller passes a [`RecallView`] built
//! from in-memory manager state, and these functions never touch disk or load a
//! session. The public entry points are [`execute`] plus the per-action helpers
//! ([`read_action`], [`search_action`], [`status_action`]) so a `Tool` wrapper can
//! be added by the registration layer without duplicating logic.

use jcode_compaction_core::folding::{ContextFold, FoldCandidate, message_ref, parse_ref};
use jcode_message_types::Message;
use serde_json::{Map, Value, json};

use crate::compaction::ContextSnapshot;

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
}
