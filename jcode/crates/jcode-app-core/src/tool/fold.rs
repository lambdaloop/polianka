//! The `fold` tool: one mutating context tool.
//!
//! One call does one operation: fold message ranges, consolidate folds, unfold,
//! or pin/unpin. Legacy `compress`, `decompress` and `context_status` calls
//! resolve to this tool through `jcode_tool_types::resolve_tool_name`; the
//! legacy argument shapes are accepted and unknown fields are echoed back under
//! `ignored` instead of being silently dropped.

use super::recall::{context_header, parse_refs, RecallView, RefItem};
use super::{Tool, ToolContext, ToolOutput, WeakRegistry};
use crate::compaction::CompactionManager;
use anyhow::Result;
use async_trait::async_trait;
use jcode_compaction_core::fold_summary;
use jcode_compaction_core::folding::{format_tokens, message_ref, FoldKind as CoreFoldKind};
use serde_json::{json, Map, Value};
use std::sync::Arc;
use tokio::sync::RwLock;

pub const DESCRIPTION: &str = "Fold consumed conversation ranges into compact summaries, consolidate old folds, unfold, or pin messages so they are never folded. Use fold(range refs) after a subtask or once you have mined a tool output; fold(folds=[\"f12..f18\"]) consolidates old folds; fold(unfold=[\"f12\"]) restores originals; fold(pin=[\"m00001\"]) protects the task brief. Refs are mNNNNN (1-based transcript anchors, inclusive ranges m00040..m00092) or fN fold ids; originals stay verbatim in the transcript and readable with recall. One operation per call; pass dry_run=true to preview without mutating. kind defaults to \"model\" when you pass a summary, otherwise \"extractive\" builds a deterministic fact sheet with no model call. For kind=\"model\" write the summary yourself: keep paths with line numbers, signatures, exact errors, decisions with reasons, open TODOs and the user's goal; it replaces those messages in context, so write contents, never a stub or pointer.";

const LEGACY_KEYS: &[&str] = &[
    "intent",
    "ranges",
    "start",
    "end",
    "summary",
    "kind",
    "focus",
    "folds",
    "unfold",
    "fold_id",
    "pin",
    "unpin",
    "dry_run",
];

#[derive(Debug, Clone)]
struct RangeSpec {
    start: String,
    end: String,
    summary: Option<String>,
    kind: Option<CoreFoldKind>,
}

#[derive(Debug, Default)]
struct FoldRequest {
    ranges: Vec<RangeSpec>,
    kind: Option<CoreFoldKind>,
    focus: Option<String>,
    summary: Option<String>,
    consolidate: Vec<RefItem>,
    unfold: Vec<RefItem>,
    fold_id: Option<u64>,
    pin: Vec<RefItem>,
    unpin: Vec<RefItem>,
    dry_run: bool,
    ignored: Map<String, Value>,
}

pub struct FoldTool {
    registry: WeakRegistry,
}

impl FoldTool {
    pub fn new(registry: WeakRegistry) -> Self {
        Self { registry }
    }

    fn manager(&self, session_id: &str) -> Option<Arc<RwLock<CompactionManager>>> {
        crate::compaction::live_session::resolve(session_id)
            .or_else(|| self.registry.upgrade().map(|registry| registry.compaction()))
    }
}

fn parse_core_kind(value: &str) -> std::result::Result<CoreFoldKind, String> {
    match fold_summary::FoldKind::parse(value) {
        Some(fold_summary::FoldKind::Model) => Ok(CoreFoldKind::Model),
        Some(fold_summary::FoldKind::Extractive) => Ok(CoreFoldKind::Extractive),
        None => Err(format!(
            "Expected fold kind \"model\" or \"extractive\", got {value:?}"
        )),
    }
}

/// Refs arrive as mNNNNN strings, legacy integers (1-based, same numbering as
/// mNNNNN), or a range string like "m00040..m00092".
fn ref_string(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => {
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        }
        Value::Number(number) => number
            .as_u64()
            .filter(|ordinal| *ordinal >= 1)
            .map(|ordinal| message_ref(ordinal as usize - 1)),
        _ => None,
    }
}

fn parse_kind_value(value: &Value) -> std::result::Result<CoreFoldKind, String> {
    value
        .as_str()
        .ok_or_else(|| "kind must be \"model\" or \"extractive\"".to_string())
        .and_then(parse_core_kind)
}

fn parse_range_entry(value: &Value) -> std::result::Result<RangeSpec, String> {
    if let Some(text) = value.as_str() {
        let item = super::recall::parse_ref_token(text)?;
        return match item {
            RefItem::Range(start, end) => Ok(RangeSpec {
                start: message_ref(start),
                end: message_ref(end),
                summary: None,
                kind: None,
            }),
            other => Err(format!(
                "ranges entries must be {{start, end, summary}} or a range like m00040..m00092, got {}",
                other.render()
            )),
        };
    }
    let object = value
        .as_object()
        .ok_or_else(|| "ranges entries must be objects with start and end".to_string())?;
    let start = object
        .get("start")
        .and_then(ref_string)
        .ok_or_else(|| "range is missing start (mNNNNN)".to_string())?;
    let end = object
        .get("end")
        .and_then(ref_string)
        .ok_or_else(|| "range is missing end (mNNNNN)".to_string())?;
    let summary = match object.get("summary") {
        Some(Value::String(text)) => Some(text.clone()),
        Some(Value::Null) | None => None,
        Some(_) => return Err("range summary must be a string".to_string()),
    };
    let kind = match object.get("kind") {
        Some(Value::Null) | None => None,
        Some(value) => Some(parse_kind_value(value)?),
    };
    Ok(RangeSpec {
        start,
        end,
        summary,
        kind,
    })
}

fn parse_ranges(value: &Value) -> std::result::Result<Vec<RangeSpec>, String> {
    match value {
        Value::Null => Ok(Vec::new()),
        Value::Array(items) => items.iter().map(parse_range_entry).collect(),
        Value::Object(_) => Ok(vec![parse_range_entry(value)?]),
        _ => Err("ranges must be an array of {start, end, summary} objects".to_string()),
    }
}

fn ignored_entry(note: &str, original: &Value) -> Value {
    json!({"ignored": note, "value": original})
}

fn parse_request(input: &Value) -> std::result::Result<FoldRequest, String> {
    let object = input
        .as_object()
        .ok_or_else(|| "fold expects a JSON object".to_string())?;
    let mut request = FoldRequest::default();

    if let Some(value) = object.get("ranges") {
        request.ranges = parse_ranges(value)?;
    }
    if let Some(value) = object.get("kind") {
        if !value.is_null() {
            request.kind = Some(parse_kind_value(value)?);
        }
    }
    if let Some(value) = object.get("focus") {
        if let Some(text) = value.as_str().map(str::trim).filter(|s| !s.is_empty()) {
            request.focus = Some(text.to_string());
        }
    }
    if let Some(value) = object.get("folds") {
        request.consolidate = parse_refs(Some(value))?;
    }
    if let Some(value) = object.get("unfold") {
        request.unfold = parse_refs(Some(value))?;
    }
    if let Some(value) = object.get("fold_id") {
        if !value.is_null() {
            let id = value
                .as_u64()
                .or_else(|| value.as_str().and_then(|s| s.trim().parse::<u64>().ok()))
                .ok_or_else(|| "fold_id must be a fold number like 12".to_string())?;
            request.fold_id = Some(id);
        }
    }
    if let Some(value) = object.get("pin") {
        request.pin = parse_refs(Some(value))?;
    }
    if let Some(value) = object.get("unpin") {
        request.unpin = parse_refs(Some(value))?;
    }
    if let Some(value) = object.get("dry_run") {
        request.dry_run = value.as_bool().unwrap_or(false);
    }

    // Top-level summary: part of the legacy triple, or the summary for a
    // supersede call.
    let top_summary = match object.get("summary") {
        Some(Value::String(text)) => Some(text.clone()),
        Some(Value::Null) | None => None,
        Some(_) => return Err("summary must be a string".to_string()),
    };
    let has_triple = object.get("start").is_some() || object.get("end").is_some();
    if has_triple {
        let start = object.get("start").and_then(ref_string);
        let end = object.get("end").and_then(ref_string);
        match (start, end) {
            (Some(start), Some(end)) => {
                if request.ranges.is_empty() {
                    request.ranges.push(RangeSpec {
                        start,
                        end,
                        summary: top_summary.clone(),
                        kind: None,
                    });
                } else {
                    request.ignored.insert(
                        "start/end/summary".to_string(),
                        json!({"ignored": "ranges were also given; the top-level start/end/summary triple was ignored", "summary_chars": top_summary.as_ref().map(|s| s.chars().count())}),
                    );
                }
            }
            _ => {
                return Err(
                    "Give start, end and summary together, or use ranges: [{start, end, summary}]."
                        .to_string(),
                );
            }
        }
    } else if request.ranges.is_empty() {
        request.summary = top_summary;
    } else if top_summary.is_some() {
        request.ignored.insert(
            "summary".to_string(),
            json!({"ignored": "ranges were also given; the top-level summary was ignored"}),
        );
    }

    for (key, value) in object {
        if LEGACY_KEYS.contains(&key.as_str()) {
            continue;
        }
        let hint = match key.as_str() {
            "limit" | "budget_tokens" | "cursor" => "recall owns paging and budgets",
            "query" | "refs" | "turns" | "stats" | "action" | "region" | "role" => {
                "that is a recall field; fold only folds, consolidates, unfolds or pins"
            }
            "context_before" | "context_after" | "include_tools" | "include_current"
            | "include_system" | "max_per_session" | "source" => "not a fold field",
            _ => "unknown field",
        };
        request
            .ignored
            .insert(key.clone(), ignored_entry(hint, value));
    }

    Ok(request)
}

fn fold_ref(id: u64) -> String {
    format!("f{id}")
}

fn boundary_hint(manager: &CompactionManager) -> String {
    let (keep, _first_foldable, len) = manager.fold_boundary();
    let candidates = manager.current_candidates(5);
    if candidates.is_empty() {
        return format!(
            "no foldable run of at least 2k tokens yet ({} messages, last {keep} kept verbatim)",
            len
        );
    }
    let rendered: Vec<String> = candidates
        .iter()
        .map(|candidate| {
            format!(
                "{}..{} ({} msgs, {})",
                message_ref(candidate.start),
                message_ref(candidate.end),
                candidate.msgs(),
                format_tokens(candidate.tokens)
            )
        })
        .collect();
    format!("candidates: {}", rendered.join(", "))
}

fn rewrite_error(manager: &CompactionManager, end: &str, error: String) -> String {
    if error.contains("Keep the latest two messages verbatim") {
        let (keep, _first_foldable, len) = manager.fold_boundary();
        let latest = len
            .checked_sub(keep + 1)
            .map(message_ref)
            .unwrap_or_else(|| "none".to_string());
        return format!(
            "range ends at {end}; the latest foldable message is {latest} (the last {keep} messages are kept verbatim). {}",
            boundary_hint(manager)
        );
    }
    if let Some(rest) = error.strip_prefix("already folded as fold ") {
        if let Some(id) = rest
            .split_whitespace()
            .next()
            .and_then(|token| token.parse::<u64>().ok())
        {
            return format!(
                "this range contains fold f{id}; pass folds: [\"f{id}\"] to supersede it or widen the range to include it."
            );
        }
    }
    if error.starts_with("Include the whole active fold or decompress it first") {
        return format!(
            "{error} Pass folds: [\"fN\"] to supersede a fold, or widen the range to contain the whole fold."
        );
    }
    error
}

fn fold_record(
    manager: &CompactionManager,
    id: u64,
    chars_in: usize,
    replaces_messages: usize,
) -> Value {
    let fold = manager.folds().iter().find(|fold| fold.id == id);
    let (summary_chars, kind, start, end, auto, superseded) = match fold {
        Some(fold) => (
            fold.summary.chars().count(),
            fold.kind.as_str(),
            message_ref(fold.start),
            message_ref(fold.end),
            fold.auto,
            fold.superseded_by,
        ),
        None => (0, "model", "?".to_string(), "?".to_string(), false, None),
    };
    let new_chars = summary_chars + 128;
    let tokens_saved = chars_in.saturating_sub(new_chars) / 4;
    let mut record = json!({
        "fold_id": id,
        "ref": fold_ref(id),
        "range": format!("{start}..{end}"),
        "replaces_messages": replaces_messages,
        "chars_in": chars_in,
        "summary_chars": summary_chars,
        "summary_tokens": summary_chars / 4,
        "tokens_saved": tokens_saved,
        "kind": kind,
        "auto": auto,
    });
    if let Some(parent) = superseded {
        record["superseded_by"] = json!(parent);
    }
    record
}

fn refs_to_indices(
    manager: &CompactionManager,
    refs: &[RefItem],
    allow_folds: bool,
) -> std::result::Result<Vec<(usize, usize)>, String> {
    let mut spans = Vec::new();
    for item in refs {
        match item {
            RefItem::Message(index) => spans.push((*index, *index)),
            RefItem::Range(start, end) => spans.push((*start, *end)),
            RefItem::Fold(id) => {
                if !allow_folds {
                    return Err(format!(
                        "{} is a fold; pass folds: [\"f{id}\"] to consolidate it",
                        item.render()
                    ));
                }
                let fold = manager
                    .folds()
                    .iter()
                    .find(|fold| fold.id == *id)
                    .ok_or_else(|| format!("No fold with id {id}"))?;
                spans.push((fold.start, fold.end));
            }
            RefItem::FoldRange(from, to) => {
                if !allow_folds {
                    return Err(format!(
                        "{} is a fold range; pass folds: [\"f{from}..f{to}\"] to consolidate it",
                        item.render()
                    ));
                }
                let start = manager
                    .folds()
                    .iter()
                    .find(|fold| fold.id == *from)
                    .ok_or_else(|| format!("No fold with id {from}"))?;
                let end = manager
                    .folds()
                    .iter()
                    .find(|fold| fold.id == *to)
                    .ok_or_else(|| format!("No fold with id {to}"))?;
                spans.push((start.start.min(end.start), end.end.max(start.end)));
            }
            RefItem::CrossSession { .. } => {
                return Err(format!(
                    "{} is in another session; fold only edits this session's transcript",
                    item.render()
                ));
            }
        }
    }
    Ok(spans)
}

fn resolve_kind(
    forced: Option<CoreFoldKind>,
    summary: Option<&str>,
) -> (CoreFoldKind, Option<String>) {
    if let Some(kind) = forced {
        return (kind, None);
    }
    match summary {
        Some(text) if !text.trim().is_empty() => (CoreFoldKind::Model, None),
        _ => (
            CoreFoldKind::Extractive,
            Some(
                "no summary supplied; used a deterministic extractive fold (kind=\"model\" requires summary)"
                    .to_string(),
            ),
        ),
    }
}

#[async_trait]
impl Tool for FoldTool {
    fn name(&self) -> &str {
        "fold"
    }

    fn background_policy(&self) -> jcode_tool_core::BackgroundPolicy {
        jcode_tool_core::BackgroundPolicy::Never
    }

    fn description(&self) -> &str {
        DESCRIPTION
    }

    fn model_visible(&self) -> bool {
        self.registry
            .upgrade()
            .is_some_and(|registry| registry.compaction().try_read().is_ok())
    }

    fn parameters_schema(&self) -> Value {
        json!({
            "type": "object",
            "properties": {
                "intent": { "type": "string" },
                "ranges": {
                    "type": "array",
                    "description": "Message ranges to fold in one commit. Ranges may not overlap.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "start": {"type": "string", "description": "Inclusive start anchor (mNNNNN)."},
                            "end": {"type": "string", "description": "Inclusive end anchor (mNNNNN)."},
                            "summary": {"type": "string", "description": "Replacement summary for kind=model; omit for a deterministic extractive fold."},
                            "kind": {"type": "string", "enum": ["model", "extractive"], "description": "Fold kind for this range."}
                        },
                        "required": ["start", "end"]
                    }
                },
                "start": {"type": "string", "description": "Legacy single-range inclusive start anchor (mNNNNN)."},
                "end": {"type": "string", "description": "Legacy single-range inclusive end anchor (mNNNNN)."},
                "summary": {"type": "string", "description": "Legacy single-range summary. Replaces the messages in context: write contents, never a stub."},
                "kind": {"type": "string", "enum": ["model", "extractive"], "description": "Default fold kind. model needs a summary; extractive is deterministic and free."},
                "focus": {"type": "string", "description": "What the summary must preserve (recorded as a note; kind stays model when a summary is supplied)."},
                "folds": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Fold ids/ranges to consolidate without unfolding, e.g. [\"f12\"]. Originals stay readable with recall."
                },
                "unfold": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Fold ids to restore to the transcript, e.g. [\"f12\"]."
                },
                "fold_id": {"type": "integer", "minimum": 0, "description": "Legacy single fold id to unfold."},
                "pin": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Message refs or ranges to protect from folding, e.g. [\"m00001\"]."
                },
                "unpin": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Pinned refs or ranges to release."
                },
                "dry_run": {"type": "boolean", "description": "Preview the operation and its numbers without mutating."}
            },
            "required": ["intent"]
        })
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let mut request = parse_request(&input).map_err(anyhow::Error::msg)?;
        let manager = self
            .manager(&ctx.session_id)
            .ok_or_else(|| anyhow::anyhow!("This tool is no longer attached to a live session"))?;

        let mut guard = manager.write().await;
        let mut folded: Vec<Value> = Vec::new();
        let mut unfolded: Vec<Value> = Vec::new();
        let mut pinned: Vec<Value> = Vec::new();
        let mut plan: Vec<Value> = Vec::new();
        let mut errors: Vec<String> = Vec::new();
        let mut notes: Vec<String> = Vec::new();
        let mut mutated = false;

        let has_fold = !request.ranges.is_empty();
        let has_supersede = !request.consolidate.is_empty();
        let has_unfold = !request.unfold.is_empty() || request.fold_id.is_some();
        let has_pin = !request.pin.is_empty() || !request.unpin.is_empty();
        let op_count = [has_fold, has_supersede, has_unfold, has_pin]
            .into_iter()
            .filter(|flag| *flag)
            .count();
        if op_count == 0 {
            return Err(anyhow::anyhow!(
                "Nothing to do: pass ranges (or start/end/summary), folds to consolidate, unfold, or pin/unpin. {}",
                boundary_hint(&guard)
            ));
        }

        let mut extra_ops = Vec::new();
        if op_count > 1 {
            // One operation per call. Precedence: consolidate, unfold, pin, fold.
            for (present, name) in [
                (has_fold, "ranges"),
                (has_supersede, "folds"),
                (has_unfold, "unfold"),
                (has_pin, "pin/unpin"),
            ] {
                if present {
                    extra_ops.push(name);
                }
            }
        }

        let note_extra = |chosen: &str, request: &mut FoldRequest, notes: &mut Vec<String>| {
            if extra_ops.len() <= 1 {
                return;
            }
            let others: Vec<&str> = extra_ops
                .iter()
                .copied()
                .filter(|name| *name != chosen)
                .collect();
            if others.is_empty() {
                return;
            }
            let note = format!(
                "one operation per call: this call did {chosen}; ignored {}",
                others.join(", ")
            );
            for other in others {
                request
                    .ignored
                    .insert(other.to_string(), json!({"ignored": note}));
            }
            notes.push(note);
        };

        if has_supersede {
            note_extra("folds", &mut request, &mut notes);
            let spans = match refs_to_indices(&guard, &request.consolidate, true) {
                Ok(spans) => spans,
                Err(error) => {
                    return Err(anyhow::anyhow!("{error}. {}", boundary_hint(&guard)));
                }
            };
            if spans.is_empty() {
                return Err(anyhow::anyhow!("folds needs at least one fold id like \"f12\""));
            }
            let start = spans.iter().map(|(start, _)| *start).min().unwrap_or(0);
            let end = spans.iter().map(|(_, end)| *end).max().unwrap_or(0);
            let start_ref = message_ref(start);
            let end_ref = message_ref(end);
            let (kind, kind_note) = resolve_kind(request.kind, request.summary.as_deref());
            if let Some(note) = kind_note {
                notes.push(note);
            }
            match guard.fold_preview(&start_ref, &end_ref) {
                Ok((replaces_messages, chars_in)) => {
                    if request.dry_run {
                        plan.push(json!({
                            "operation": "supersede",
                            "range": format!("{start_ref}..{end_ref}"),
                            "replaces_messages": replaces_messages,
                            "chars_in": chars_in,
                            "kind": kind.as_str(),
                        }));
                    } else {
                        let summary = request.summary.clone().unwrap_or_default();
                        match guard.supersede_folds(&start_ref, &end_ref, kind, summary) {
                            Ok(id) => {
                                mutated = true;
                                let superseded: Vec<String> = guard
                                    .folds()
                                    .iter()
                                    .filter(|fold| fold.superseded_by == Some(id))
                                    .map(|fold| fold_ref(fold.id))
                                    .collect();
                                let mut record =
                                    fold_record(&guard, id, chars_in, replaces_messages);
                                record["superseded"] = json!(superseded);
                                folded.push(record);
                            }
                            Err(error) => errors.push(format!(
                                "{start_ref}..{end_ref}: {}",
                                rewrite_error(&guard, &end_ref, error)
                            )),
                        }
                    }
                }
                Err(error) => errors.push(format!("{start_ref}..{end_ref}: {error}")),
            }
        } else if has_unfold {
            note_extra("unfold", &mut request, &mut notes);
            let mut ids: Vec<u64> = request
                .unfold
                .iter()
                .filter_map(|item| match item {
                    RefItem::Fold(id) => Some(*id),
                    _ => None,
                })
                .collect();
            if let Some(id) = request.fold_id {
                ids.push(id);
            }
            if ids.is_empty() {
                return Err(anyhow::anyhow!(
                    "unfold needs fold ids like [\"f12\"] (or legacy fold_id)"
                ));
            }
            for id in ids {
                let restored = guard.fold_message_count(id).unwrap_or(0);
                if request.dry_run {
                    plan.push(json!({"operation": "unfold", "ref": fold_ref(id), "restores_messages": restored}));
                    continue;
                }
                match guard.decompress_context(id) {
                    Ok(()) => {
                        mutated = true;
                        unfolded.push(json!({
                            "fold_id": id,
                            "ref": fold_ref(id),
                            "restored_messages": restored,
                        }));
                    }
                    Err(error) => errors.push(format!("{}: {error}", fold_ref(id))),
                }
            }
        } else if has_pin {
            note_extra("pin/unpin", &mut request, &mut notes);
            for (refs, unpin) in [(&request.pin, false), (&request.unpin, true)] {
                if refs.is_empty() {
                    continue;
                }
                let spans = match refs_to_indices(&guard, refs, false) {
                    Ok(spans) => spans,
                    Err(error) => {
                        errors.push(error);
                        continue;
                    }
                };
                for (start, end) in spans {
                    let start_ref = message_ref(start);
                    let end_ref = message_ref(end);
                    if request.dry_run {
                        plan.push(json!({
                            "operation": if unpin { "unpin" } else { "pin" },
                            "range": format!("{start_ref}..{end_ref}"),
                        }));
                        continue;
                    }
                    if unpin {
                        match guard.unpin_refs(&start_ref, &end_ref) {
                            Ok(changed) => {
                                if changed {
                                    mutated = true;
                                }
                                pinned.push(json!({"range": format!("{start_ref}..{end_ref}"), "pinned": false}));
                            }
                            Err(error) => errors.push(format!("{start_ref}..{end_ref}: {error}")),
                        }
                    } else {
                        match guard.pin_refs(&start_ref, &end_ref) {
                            Ok(()) => {
                                mutated = true;
                                pinned.push(json!({"range": format!("{start_ref}..{end_ref}"), "pinned": true}));
                            }
                            Err(error) => errors.push(format!("{start_ref}..{end_ref}: {error}")),
                        }
                    }
                }
            }
        } else {
            note_extra("ranges", &mut request, &mut notes);
            if let Some(focus) = &request.focus {
                notes.push(format!("focus noted (fold summaries are written by you): {focus}"));
            }
            for range in &request.ranges {
                let (kind, kind_note) = resolve_kind(range.kind.or(request.kind), range.summary.as_deref());
                if let Some(note) = kind_note {
                    if !notes.contains(&note) {
                        notes.push(note);
                    }
                }
                let preview = match guard.fold_preview(&range.start, &range.end) {
                    Ok(preview) => preview,
                    Err(error) => {
                        errors.push(format!(
                            "{}-{}: {}",
                            range.start,
                            range.end,
                            rewrite_error(&guard, &range.end, error)
                        ));
                        continue;
                    }
                };
                let (replaces_messages, chars_in) = preview;
                if request.dry_run {
                    plan.push(json!({
                        "operation": "fold",
                        "range": format!("{}..{}", range.start, range.end),
                        "replaces_messages": replaces_messages,
                        "chars_in": chars_in,
                        "kind": kind.as_str(),
                        "summary_chars": range.summary.as_ref().map(|s| s.chars().count()),
                    }));
                    continue;
                }
                let summary = range.summary.clone().unwrap_or_default();
                if kind == CoreFoldKind::Model && summary.trim().is_empty() {
                    errors.push(format!(
                        "{}-{}: kind=\"model\" needs summary: pass a self-contained summary, or kind=\"extractive\" to let the harness extract one.",
                        range.start, range.end
                    ));
                    continue;
                }
                if kind == CoreFoldKind::Model {
                    if let Err(problem) = fold_summary::validate_summary(&summary, chars_in) {
                        errors.push(format!("{}-{}: {problem}", range.start, range.end));
                        continue;
                    }
                }
                match guard.compress_context_with(
                    &range.start,
                    &range.end,
                    kind,
                    summary,
                    false,
                ) {
                    Ok(id) => {
                        mutated = true;
                        folded.push(fold_record(&guard, id, chars_in, replaces_messages));
                    }
                    Err(error) => errors.push(format!(
                        "{}-{}: {}",
                        range.start,
                        range.end,
                        rewrite_error(&guard, &range.end, error)
                    )),
                }
            }
        }

        if mutated {
            crate::compaction::live_session::mark_dirty(&ctx.session_id);
        }

        if folded.is_empty()
            && unfolded.is_empty()
            && pinned.is_empty()
            && plan.is_empty()
            && !errors.is_empty()
        {
            let hint = boundary_hint(&guard);
            let joined = errors.join("; ");
            return Err(anyhow::anyhow!(
                "{joined} (observed {hint})"
            ));
        }

        let snapshot = guard.context_snapshot();
        let view = RecallView::new(guard.history(), guard.folds())
            .compacted(guard.compacted_count())
            .with_pins(guard.pins())
            .with_snapshot(&snapshot);
        let context = context_header(&view);

        let mut out = json!({"context": context});
        if !folded.is_empty() {
            out["folded"] = json!(folded);
        }
        if !unfolded.is_empty() {
            out["unfolded"] = json!(unfolded);
        }
        if !pinned.is_empty() {
            out["pinned"] = json!(pinned);
        }
        if !plan.is_empty() {
            out["plan"] = json!(plan);
            out["dry_run"] = json!(true);
        }
        if !notes.is_empty() {
            out["notes"] = json!(notes);
        }
        if !errors.is_empty() {
            out["errors"] = json!(errors);
        }
        if !request.ignored.is_empty() {
            out["ignored"] = Value::Object(request.ignored);
        }
        drop(guard);
        Ok(ToolOutput::new(out.to_string()))
    }
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::tool::{Registry, ToolExecutionMode};
    use jcode_message_types::{ContentBlock, Message, Role};

    fn history(count: usize, tokens: usize) -> Vec<Message> {
        (0..count)
            .map(|i| Message {
                role: if i % 2 == 0 { Role::User } else { Role::Assistant },
                content: vec![ContentBlock::Text {
                    text: format!(
                        "{i:04}{}",
                        "x".repeat((tokens - 1) * crate::compaction::CHARS_PER_TOKEN)
                    ),
                    cache_control: None,
                }]
                .into(),
                timestamp: None,
                tool_duration_ms: None,
            })
            .collect()
    }

    fn ctx(session: &str) -> ToolContext {
        ToolContext {
            session_id: session.into(),
            message_id: "test".into(),
            tool_call_id: "test".into(),
            working_dir: None,
            stdin_request_tx: None,
            graceful_shutdown_signal: None,
            execution_mode: ToolExecutionMode::Direct,
            execution_control: Default::default(),
        }
    }

    /// A fold tool attached to a registry whose manager holds `messages`.
    /// The registry stays alive for the test so `upgrade()` resolves it.
    async fn tool_with(
        messages: &[Message],
    ) -> (FoldTool, Registry, Arc<RwLock<CompactionManager>>) {
        let registry = Registry::empty();
        let manager = registry.compaction();
        {
            let mut guard = manager.write().await;
            guard.set_mode(crate::config::CompactionMode::ModelDriven);
            guard.set_fold_keep_recent(2);
            guard.set_fold_keep_candidate_recent(2);
            guard.set_fold_keep_tail_tokens(0);
            guard.prepare_context_folds(messages);
        }
        let tool = FoldTool::new(registry.downgrade());
        (tool, registry, manager)
    }

    fn output_json(output: &ToolOutput) -> Value {
        serde_json::from_str(&output.output).expect("fold output is JSON")
    }

    #[tokio::test]
    async fn empty_request_is_rejected_with_the_boundary_hint() {
        let messages = history(20, 2_000);
        let (tool, _registry, _manager) = tool_with(&messages).await;
        let error = tool
            .execute(json!({"intent": "tidy"}), ctx("fold-empty"))
            .await
            .expect_err("an empty fold request must fail");
        let text = error.to_string();
        assert!(text.contains("Nothing to do"), "{text}");
        assert!(text.contains("candidates:"), "the hint names candidates: {text}");
    }

    #[tokio::test]
    async fn unknown_fields_are_echoed_in_ignored_instead_of_dropped() {
        let messages = history(20, 2_000);
        let (tool, _registry, _manager) = tool_with(&messages).await;
        let output = tool
            .execute(
                json!({
                    "intent": "tidy",
                    "ranges": ["m00001..m00008"],
                    "query": "recall-only",
                    "mystery": 7
                }),
                ctx("fold-ignored"),
            )
            .await
            .expect("fold succeeds");
        let data = output_json(&output);
        assert_eq!(data["ignored"]["query"]["ignored"], "that is a recall field; fold only folds, consolidates, unfolds or pins");
        assert_eq!(data["ignored"]["mystery"]["ignored"], "unknown field");
        assert_eq!(data["folded"][0]["range"], "m00001..m00008");
    }

    #[tokio::test]
    async fn model_kind_without_summary_reports_the_error_and_folds_nothing() {
        let messages = history(20, 2_000);
        let (tool, _registry, manager) = tool_with(&messages).await;
        let error = tool
            .execute(
                json!({
                    "intent": "tidy",
                    "ranges": [{"start": "m00001", "end": "m00008", "kind": "model"}]
                }),
                ctx("fold-model-error"),
            )
            .await
            .expect_err("model kind without summary must fail");
        let text = error.to_string();
        assert!(text.contains("kind=\"model\" needs summary"), "{text}");
        assert!(manager.read().await.folds().is_empty());
    }

    #[tokio::test]
    async fn invalid_range_reports_the_latest_foldable_message() {
        let messages = history(20, 2_000);
        let (tool, _registry, manager) = tool_with(&messages).await;
        let error = tool
            .execute(
                json!({"intent": "tidy", "ranges": ["m00001..m00019"]}),
                ctx("fold-range-error"),
            )
            .await
            .expect_err("folding into the protected tail must fail");
        let text = error.to_string();
        assert!(text.contains("latest foldable message is m00018"), "{text}");
        assert!(manager.read().await.folds().is_empty());
    }

    #[tokio::test]
    async fn extractive_fold_is_recorded_and_dry_run_previews_without_mutating() {
        let messages = history(20, 2_000);
        let (tool, _registry, manager) = tool_with(&messages).await;
        let preview = tool
            .execute(
                json!({"intent": "tidy", "ranges": ["m00001..m00008"], "dry_run": true}),
                ctx("fold-ok"),
            )
            .await
            .expect("dry run succeeds");
        let preview = output_json(&preview);
        assert_eq!(preview["dry_run"], true);
        assert_eq!(preview["plan"][0]["operation"], "fold");
        assert!(preview.get("folded").is_none());
        assert!(manager.read().await.folds().is_empty());

        let output = tool
            .execute(
                json!({"intent": "tidy", "ranges": ["m00001..m00008"]}),
                ctx("fold-ok"),
            )
            .await
            .expect("extractive fold succeeds");
        let data = output_json(&output);
        assert_eq!(data["folded"][0]["ref"], "f1");
        assert_eq!(data["folded"][0]["kind"], "extractive");
        assert_eq!(data["folded"][0]["range"], "m00001..m00008");
        let guard = manager.read().await;
        assert_eq!(guard.folds().len(), 1);
        assert!(guard.folds()[0].active);
    }

    #[tokio::test]
    async fn pin_and_unpin_round_trip_through_the_manager() {
        let messages = history(20, 2_000);
        let (tool, _registry, manager) = tool_with(&messages).await;
        let output = tool
            .execute(
                json!({"intent": "protect the brief", "pin": ["m00001..m00004"]}),
                ctx("fold-pin"),
            )
            .await
            .expect("pin succeeds");
        let data = output_json(&output);
        assert_eq!(data["pinned"][0]["range"], "m00001..m00004");
        assert_eq!(data["pinned"][0]["pinned"], true);
        assert_eq!(manager.read().await.pins(), &[(0, 3)]);

        let output = tool
            .execute(
                json!({"intent": "release", "unpin": ["m00001..m00004"]}),
                ctx("fold-pin"),
            )
            .await
            .expect("unpin succeeds");
        let data = output_json(&output);
        assert_eq!(data["pinned"][0]["pinned"], false);
        assert!(manager.read().await.pins().is_empty());
    }

    #[tokio::test]
    async fn unfold_restores_a_folded_range() {
        let messages = history(20, 2_000);
        let (tool, _registry, manager) = tool_with(&messages).await;
        tool.execute(
            json!({"intent": "tidy", "ranges": ["m00001..m00008"]}),
            ctx("fold-unfold"),
        )
        .await
        .expect("fold succeeds");

        let output = tool
            .execute(
                json!({"intent": "bring it back", "unfold": ["f1"]}),
                ctx("fold-unfold"),
            )
            .await
            .expect("unfold succeeds");
        let data = output_json(&output);
        assert_eq!(data["unfolded"][0]["fold_id"], 1);
        assert_eq!(data["unfolded"][0]["restored_messages"], 8);
        let guard = manager.read().await;
        let fold = guard.folds().iter().find(|fold| fold.id == 1).unwrap();
        assert!(!fold.active);
        assert!(fold.decompressed_at.is_some());
    }

    #[tokio::test]
    async fn unfold_of_an_unknown_fold_is_an_error() {
        let messages = history(20, 2_000);
        let (tool, _registry, _manager) = tool_with(&messages).await;
        let error = tool
            .execute(
                json!({"intent": "bring it back", "unfold": ["f99"]}),
                ctx("fold-unfold-missing"),
            )
            .await
            .expect_err("unfolding a missing fold must fail");
        assert!(error.to_string().contains("No fold with id 99"), "{error}");
    }
}
