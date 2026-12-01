//! Todo confidence and score history tracking.

use super::*;

/// Fold each incoming todo's confidence into its tool-maintained history.
///
/// The model reports `confidence` while working and `completion_confidence` at
/// completion. Each todo-tool write contributes at most one observation so a
/// single completion update cannot manufacture an apparent intermediate step.
/// The append-only trail lets downstream consumers distinguish an
/// evidence-driven rise (75 -> 85 -> 95 -> 100) from a bulk end-of-task stamp
/// (75 -> 100). Model-supplied `confidence_history` is ignored: the tool owns
/// this field.
pub(super) fn merge_confidence_history(previous: &[TodoItem], incoming: &mut [TodoItem]) {
    let prior: HashMap<&str, &TodoItem> = previous
        .iter()
        .map(|todo| (todo.id.as_str(), todo))
        .collect();
    for todo in incoming.iter_mut() {
        let previous_todo = prior.get(todo.id.as_str()).copied();
        let mut history = previous_todo
            .map(|prev| prev.confidence_history.clone())
            .unwrap_or_default();
        if history.is_empty()
            && let Some(value) = previous_todo.and_then(|prev| {
                if prev.status == "completed" {
                    prev.completion_confidence.or(prev.confidence)
                } else {
                    prev.confidence
                }
            })
        {
            history.push(value);
        }
        let observation = if todo.status == "completed" {
            todo.completion_confidence.or(todo.confidence)
        } else {
            todo.confidence
        };
        if let Some(value) = observation
            && history.last() != Some(&value)
        {
            history.push(value);
        }
        todo.confidence_history = history;
        // `assigned_to` links a todo to the swarm worker running it. It is set
        // by swarm dispatch, not the model (the schema does not expose it), so
        // a model rewrite of the list must not silently unassign the worker.
        if todo.assigned_to.is_none() {
            todo.assigned_to = previous_todo.and_then(|prev| prev.assigned_to.clone());
        }
        // Only a new start claims local ownership. Merely rewriting an old
        // unassigned in-progress item does not establish who is working on it.
        if todo.assigned_to.is_none()
            && todo.status == "in_progress"
            && previous_todo.is_none_or(|prev| prev.status != "in_progress")
        {
            todo.assigned_to = Some("@self".to_string());
        }
    }
}

/// Normalize a goal's group label: trimmed, with empty/whitespace collapsed
/// to `None` (the implicit goal of an ungrouped list).
pub(super) fn goal_group_key(group: Option<&str>) -> Option<String> {
    group
        .map(str::trim)
        .filter(|group| !group.is_empty())
        .map(str::to_string)
}

/// Append `value` to `history` when it is a new observation.
///
/// One todo-tool write contributes at most one entry per score, so a single
/// bulk update cannot manufacture an apparent gradual climb.
pub(super) fn record_score_observation<T: Copy + PartialEq>(
    history: &mut Vec<T>,
    value: Option<T>,
) {
    if let Some(value) = value
        && history.last() != Some(&value)
    {
        history.push(value);
    }
}
