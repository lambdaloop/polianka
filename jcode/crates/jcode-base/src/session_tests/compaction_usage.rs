use super::*;
use jcode_session_types::{StoredCompactionUsage, StoredTokenUsage};

fn billed(input: u64, output: u64) -> StoredCompactionUsage {
    StoredCompactionUsage {
        model: "claude-opus-5-5".into(),
        input_tokens: input,
        output_tokens: output,
        ..Default::default()
    }
}

#[test]
fn compaction_usage_adds_input_and_output_to_session_totals_only() {
    let mut session = Session::create_with_id("session_compaction_usage_totals".into(), None, None);
    session.add_message_ext(
        Role::Assistant,
        vec![],
        None,
        Some(StoredTokenUsage {
            prompt_tokens: Some(10_000),
            input_tokens: 1_000,
            output_tokens: 100,
            cache_read_input_tokens: Some(7_000),
            cache_creation_input_tokens: Some(2_000),
        }),
    );
    let before = session.token_usage_totals();
    session.compaction_usage.push(billed(120, 8));
    session.compaction_usage.push(billed(20, 4));
    let after = session.token_usage_totals();
    assert_eq!(after.input_tokens, before.input_tokens + 140);
    assert_eq!(after.output_tokens, before.output_tokens + 12);
    assert_eq!(
        after.messages_with_token_usage,
        before.messages_with_token_usage
    );
    assert_eq!(after.cache_prompt_tokens, before.cache_prompt_tokens);
    assert_eq!(
        after.cache_reported_input_tokens,
        before.cache_reported_input_tokens
    );
    assert_eq!(
        after.cache_read_input_tokens,
        before.cache_read_input_tokens
    );
    assert_eq!(
        after.cache_creation_input_tokens,
        before.cache_creation_input_tokens
    );
}

#[test]
fn compaction_usage_survives_save_and_load_through_the_journal() -> anyhow::Result<()> {
    struct RestoreHome(Option<std::ffi::OsString>);
    impl Drop for RestoreHome {
        fn drop(&mut self) {
            if let Some(home) = &self.0 {
                crate::env::set_var("JCODE_HOME", home);
            } else {
                crate::env::remove_var("JCODE_HOME");
            }
        }
    }
    let _lock = crate::storage::lock_test_env();
    let home = tempfile::tempdir()?;
    let _restore = RestoreHome(std::env::var_os("JCODE_HOME"));
    crate::env::set_var("JCODE_HOME", home.path());
    let mut session =
        Session::create_with_id("session_compaction_usage_persist".into(), None, None);
    session.add_message(
        Role::User,
        vec![ContentBlock::Text {
            text: "original transcript".into(),
            cache_control: None,
        }],
    );
    session.compaction_usage.push(billed(120, 8));
    session.save()?;
    assert_eq!(
        Session::load(&session.id)?.compaction_usage,
        vec![billed(120, 8)]
    );
    session.compaction_usage.push(billed(20, 4));
    session.save()?;
    let reloaded = Session::load(&session.id)?;
    assert_eq!(reloaded.compaction_usage, session.compaction_usage);
    assert_eq!(reloaded.token_usage_totals().input_tokens, 140);
    Ok(())
}

#[test]
fn compaction_usage_is_omitted_when_empty_and_defaults_for_legacy_sessions() {
    let session = Session::create_with_id("session_compaction_usage_legacy".into(), None, None);
    let mut value = serde_json::to_value(&session).unwrap();
    assert!(value.get("compaction_usage").is_none());
    value.as_object_mut().unwrap().remove("compaction_usage");
    let loaded: Session = serde_json::from_value(value).unwrap();
    assert!(loaded.compaction_usage.is_empty());
}
