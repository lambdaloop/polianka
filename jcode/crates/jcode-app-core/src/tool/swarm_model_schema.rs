use super::*;

pub(super) fn apply_swarm_model_policy(
    schema: &mut Value,
    agents: &crate::config::AgentsConfig,
    spawn_efforts: &[String],
) {
    let Some(properties) = schema["properties"].as_object_mut() else {
        crate::logging::error(
            "Cannot apply swarm model policy: schema properties are not an object",
        );
        return;
    };
    let model_selectable = agents.swarm_model_selection && !agents.swarm_model_allowlist.is_empty();
    if !model_selectable {
        properties.remove("model");
    } else {
        properties.insert(
            "model".to_string(),
            json!({
                "type": "string",
                "enum": agents.swarm_model_allowlist,
                "description": "Exact user-allowlisted route; omit for configured default."
            }),
        );
    }
    properties.insert(
        "effort".to_string(),
        swarm_effort_schema(agents, model_selectable, spawn_efforts),
    );
}

/// Spawn `effort` property. The accepted efforts are only known when workers
/// run the coordinator's model (no `agents.swarm_model` pin, no model choice);
/// otherwise the server validates the string against the chosen worker model.
fn swarm_effort_schema(
    agents: &crate::config::AgentsConfig,
    model_selectable: bool,
    spawn_efforts: &[String],
) -> Value {
    let worker_model_pinned = agents
        .swarm_model
        .as_deref()
        .is_some_and(|model| !model.trim().is_empty());
    if !spawn_efforts.is_empty() && !model_selectable && !worker_model_pinned {
        json!({
            "type": "string",
            "enum": spawn_efforts,
            "description": "Worker reasoning effort; omit for agents.swarm_effort or the model default."
        })
    } else {
        json!({
            "type": "string",
            "description": "Worker reasoning effort the worker model accepts; omit for agents.swarm_effort or the model default."
        })
    }
}
