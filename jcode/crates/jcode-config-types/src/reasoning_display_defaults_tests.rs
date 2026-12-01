use super::*;

#[test]
fn anthropic_effort_defaults_to_unset_family_default() {
    // Unset means the model's family default from `effort_defaults`, never low.
    let config = ProviderConfig::default();
    assert_eq!(config.anthropic_reasoning_effort, None);
    assert_eq!(config.openai_reasoning_effort, None);
    let parsed: ProviderConfig = serde_json::from_str("{}").unwrap();
    assert_eq!(parsed.anthropic_reasoning_effort, None);
    assert_eq!(parsed.openai_reasoning_effort, None);
    assert_eq!(parsed.effort_defaults, EffortDefaults::default());
}

#[test]
fn swarm_root_effort_follows_family_default_not_low() {
    let agents = AgentsConfig::default();
    let defaults = EffortDefaults::default();
    assert_eq!(
        agents.root_effort_for_swarm("claude-opus-5-5", &defaults),
        "medium"
    );
    assert_eq!(
        agents.root_effort_for_swarm("claude-haiku-5-5", &defaults),
        "xhigh"
    );
    assert_eq!(
        agents.root_effort_for_swarm("gpt-5.6-sol", &defaults),
        "xhigh"
    );
    let explicit = AgentsConfig {
        swarm_root_effort: Some("none".to_string()),
        ..AgentsConfig::default()
    };
    assert_eq!(
        explicit.root_effort_for_swarm("claude-opus-5-5", &defaults),
        "none"
    );
    let invalid = AgentsConfig {
        swarm_root_effort: Some("bogus".to_string()),
        ..AgentsConfig::default()
    };
    assert_eq!(
        invalid.root_effort_for_swarm("claude-sonnet-5-5", &defaults),
        "high"
    );
}

#[test]
fn proactive_floor_defaults_and_legacy_config() {
    let config = CompactionConfig::default();
    assert_eq!(config.reactive_threshold, 0.80);
    assert_eq!(config.reactive_threshold_tokens, 400_000);
    assert_eq!(config.proactive_floor, 0.40);
    assert_eq!(config.proactive_floor_tokens, 150_000);
    let parsed: CompactionConfig = serde_json::from_str(r#"{"proactive_floor":0.15}"#).unwrap();
    assert_eq!(parsed.proactive_floor, 0.15);
    assert_eq!(parsed.proactive_floor_tokens, 150_000);
    assert_eq!(parsed.reactive_threshold, 0.80);
    assert_eq!(parsed.reactive_threshold_tokens, 400_000);
}

#[test]
fn explicit_reasoning_display_is_distinguishable_from_the_legacy_fallback() {
    // Front-ends (the desktop) apply their own default only when the user
    // has not chosen one, so this flag must not be true just because
    // `show_thinking` happens to be set.
    let mut display = DisplayConfig {
        reasoning_display: None,
        show_thinking: true,
        ..DisplayConfig::default()
    };
    assert!(!display.has_explicit_reasoning_display());
    assert_eq!(display.reasoning_display(), ReasoningDisplayMode::Full);

    display.set_reasoning_display(ReasoningDisplayMode::Current);
    assert!(display.has_explicit_reasoning_display());
    assert_eq!(display.reasoning_display(), ReasoningDisplayMode::Current);
    assert!(
        display.show_thinking,
        "any active display mode must keep reasoning requested from the provider"
    );

    display.set_reasoning_display(ReasoningDisplayMode::Off);
    assert!(display.has_explicit_reasoning_display());
    assert!(!display.show_thinking);
}
