use super::*;

/// Resolve a spawned swarm worker's effort: the request wins, then
/// `agents.swarm_effort`, then the coordinator's own effort when the worker runs
/// the coordinator's model, then the family default for the worker's model
/// (`[provider.effort_defaults]`). `worker_model` falls back to the configured
/// default model when the spawn names none.
pub(in crate::server) fn resolve_swarm_spawn_effort(
    requested_effort: Option<&str>,
    configured_swarm_effort: Option<&str>,
    worker_model: Option<&str>,
    coordinator_model: Option<&str>,
    inherited_effort: Option<&str>,
) -> Option<String> {
    let clean = |effort: Option<&str>| {
        effort
            .map(str::trim)
            .filter(|effort| !effort.is_empty())
            .map(str::to_string)
    };
    let runs_coordinator_model = worker_model
        .zip(coordinator_model)
        .is_some_and(|(worker, coordinator)| worker == coordinator);
    clean(requested_effort)
        .or_else(|| clean(configured_swarm_effort))
        .or_else(|| {
            if runs_coordinator_model {
                clean(inherited_effort)
            } else {
                None
            }
        })
        .or_else(|| {
            let config = crate::config::config();
            let model = worker_model
                .or(config.provider.default_model.as_deref())
                .unwrap_or_default();
            Some(config.provider.effort_defaults.for_model(model))
        })
}

/// Spawn mode for one swarm spawn. An explicit per-call mode wins, except
/// `auto`: a model passing `auto` expresses no preference, so the user's
/// configured `agents.swarm_spawn_mode` (inline by default) decides. Without
/// this, `auto` tried a visible window first and, from terminals jcode cannot
/// target (VS Code, Cursor), opened a separate terminal app instead of the
/// inline gallery the user configured. Configuring `auto` still works.
pub(in crate::server) fn resolve_swarm_spawn_mode(
    requested: Option<SwarmSpawnMode>,
    configured: SwarmSpawnMode,
) -> SwarmSpawnMode {
    match requested {
        Some(SwarmSpawnMode::Auto) | None => configured,
        Some(mode) => mode,
    }
}

pub(in crate::server) fn is_inherit_sentinel(model: &str) -> bool {
    let trimmed = model.trim();
    trimmed.eq_ignore_ascii_case("inherit") || trimmed.eq_ignore_ascii_case("coordinator")
}

/// Selection that inherits the coordinator's model, provider key, and route.
pub(super) fn inherit_coordinator_selection(
    coordinator: &CoordinatorSpawnIdentity,
) -> SwarmSpawnSelection {
    SwarmSpawnSelection {
        model: coordinator.model.clone(),
        provider_key: coordinator
            .provider_key
            .clone()
            .or_else(|| provider_key_for_spawn_model(coordinator.model.as_deref(), None)),
        route_api_method: coordinator.route_api_method.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const OPUS: &str = "claude-opus-5-5";
    const HAIKU: &str = "claude-haiku-5-5";

    fn family_default(model: &str) -> String {
        crate::config::config()
            .provider
            .effort_defaults
            .for_model(model)
    }

    #[test]
    fn spawn_policy_request_wins_over_pin_and_inherited_effort() {
        assert_eq!(
            resolve_swarm_spawn_effort(
                Some("xhigh"),
                Some("medium"),
                Some(OPUS),
                Some(OPUS),
                Some("low")
            ),
            Some("xhigh".to_string())
        );
    }

    #[test]
    fn spawn_policy_swarm_effort_pin_beats_inherited_effort() {
        assert_eq!(
            resolve_swarm_spawn_effort(None, Some("medium"), Some(OPUS), Some(OPUS), Some("low")),
            Some("medium".to_string())
        );
    }

    #[test]
    fn spawn_policy_inherits_coordinator_effort_only_for_same_model() {
        assert_eq!(
            resolve_swarm_spawn_effort(None, None, Some(OPUS), Some(OPUS), Some("low")),
            Some("low".to_string())
        );
        // A blank inherited effort is ignored, so the family default applies.
        assert_eq!(
            resolve_swarm_spawn_effort(None, None, Some(OPUS), Some(OPUS), Some("  ")),
            Some(family_default(OPUS))
        );
    }

    #[test]
    fn spawn_policy_family_default_when_worker_model_differs() {
        assert_eq!(
            resolve_swarm_spawn_effort(None, None, Some(HAIKU), Some(OPUS), Some("low")),
            Some(family_default(HAIKU))
        );
        assert_eq!(
            resolve_swarm_spawn_effort(None, None, Some(HAIKU), None, Some("low")),
            Some(family_default(HAIKU))
        );
    }
}
