use super::*;
use crate::compaction::CompactionManager;
use jcode_compaction_core::folding::{ContextFold, FoldKind};
use std::sync::Arc;

fn text_message(session: &mut Session, role: Role, text: &str) {
    session.add_message(
        role,
        vec![ContentBlock::Text {
            text: text.to_string(),
            cache_control: None,
        }],
    );
}

fn roundtrip(dir: &std::path::Path, name: &str, session: &Session) -> Session {
    let path = dir.join(format!("session_{name}.json"));
    std::fs::write(&path, serde_json::to_vec(session).expect("serialize")).expect("write");
    Session::load_from_path(&path).expect("load fixture")
}

fn base_session(id: &str, messages: usize) -> Session {
    let mut session = Session::create_with_id(id.to_string(), None, Some("fixture".into()));
    for i in 0..messages {
        let role = if i % 2 == 0 { Role::User } else { Role::Assistant };
        text_message(
            &mut session,
            role,
            &format!("message {i} content for the schema shape fixture"),
        );
    }
    session
}

fn fold(id: u64, start: usize, end: usize, summary: &str, active: bool) -> ContextFold {
    ContextFold {
        id,
        start,
        end,
        summary: summary.to_string(),
        active,
        auto: false,
        kind: FoldKind::Model,
        ..Default::default()
    }
}

fn state(folds: Vec<ContextFold>, compacted_count: usize) -> StoredCompactionState {
    StoredCompactionState {
        summary_text: String::new(),
        openai_encrypted_content: None,
        covers_up_to_turn: 0,
        original_turn_count: 0,
        compacted_count,
        folds,
        pins: Vec::new(),
    }
}

/// Shape 1: an ordinary session with no compaction state loads and restores.
#[test]
fn normal_session_roundtrips_without_compaction() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let session = base_session("fixture_normal", 4);
    let loaded = roundtrip(dir.path(), "normal", &session);
    assert_eq!(loaded.messages.len(), 4);
    assert!(loaded.compaction.is_none());
    let manager = CompactionManager::new();
    let messages = loaded.messages_for_provider_uncached();
    let snapshot = manager.context_snapshot_with(&messages);
    assert!(snapshot.estimated_tokens > 0);
    Ok(())
}

/// Shape 2: deep folds with a parent/children tree survive save and load.
#[test]
fn deep_fold_tree_roundtrips() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let mut session = base_session("fixture_deep_folds", 40);
    let mut folds = Vec::new();
    for id in 1..=8u64 {
        let start = ((id - 1) * 4) as usize;
        let summary = format!("fold {id} covers messages {start}..{}", start + 3);
        let mut record = fold(id, start, start + 3, &summary, true);
        if id == 8 {
            record.children = vec![6, 7];
        }
        folds.push(record);
    }
    folds[0].active = false;
    folds[0].superseded_by = Some(8);
    session.compaction = Some(Arc::new(state(folds, 0)));
    let loaded = roundtrip(dir.path(), "deep_folds", &session);
    let stored = loaded.compaction.as_ref().expect("compaction kept");
    assert_eq!(stored.folds.len(), 8);
    assert!(!stored.folds[0].active);
    assert_eq!(stored.folds[0].superseded_by, Some(8));
    assert_eq!(stored.folds[7].children, vec![6, 7]);
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(stored, loaded.messages.len());
    assert_eq!(manager.folds().len(), 8);
    assert!(manager.persisted_state_matches(Some(stored)));
    Ok(())
}

/// Shape 3: a legacy `compacted_count` that lands inside an active fold is
/// clamped back to the fold start so the fold stays whole.
#[test]
fn legacy_compacted_count_inside_fold_clamps_to_fold_start() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let mut session = base_session("fixture_legacy_mid_fold", 12);
    let mut stored = state(vec![fold(1, 0, 9, "one fold over the first ten messages", true)], 5);
    stored.summary_text = "older summary".into();
    stored.covers_up_to_turn = 5;
    session.compaction = Some(Arc::new(stored.clone()));
    let loaded = roundtrip(dir.path(), "legacy_mid_fold", &session);
    let restored = loaded.compaction.as_ref().expect("compaction kept");
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(restored, loaded.messages.len());
    assert_eq!(manager.compacted_count(), 0, "boundary must snap to the fold start");
    assert!(manager.folds().iter().any(|f| f.id == 1 && f.active));
    Ok(())
}

/// Shape 4: a legacy OpenAI native checkpoint restores into an inactive
/// `is_compaction_summary` fold record that is derived, not persisted.
#[test]
fn openai_native_checkpoint_restores_without_dirtying_persisted_state() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let mut session = base_session("fixture_native_checkpoint", 8);
    let mut stored = state(Vec::new(), 3);
    stored.openai_encrypted_content = Some("encrypted-native-checkpoint".into());
    stored.covers_up_to_turn = 3;
    stored.original_turn_count = 3;
    session.compaction = Some(Arc::new(stored.clone()));
    let loaded = roundtrip(dir.path(), "native_checkpoint", &session);
    let restored = loaded.compaction.as_ref().expect("compaction kept");
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(restored, loaded.messages.len());
    let synthetic = manager
        .folds()
        .iter()
        .find(|f| f.is_compaction_summary)
        .expect("native checkpoint record");
    assert!(!synthetic.active);
    assert_eq!((synthetic.start, synthetic.end), (0, 2));
    assert!(
        manager.persisted_state_matches(Some(restored)),
        "derived record must not make the state look dirty"
    );
    let exported = manager.persisted_state().expect("summary persists");
    assert!(exported.folds.is_empty());
    assert!(exported.openai_encrypted_content.is_some());
    Ok(())
}

/// Shape 5: CJK summaries survive a round trip and stay countable.
#[test]
fn cjk_summary_survives_roundtrip() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let mut session = base_session("fixture_cjk", 12);
    let summary = "折叠摘要：修复了上下文计量错误，并保留了全部原始消息以便回溯。";
    // The fold must cover more characters than the summary plus the rendered
    // recall-note wrapper, or it saves nothing on this fixture.
    session.compaction = Some(Arc::new(state(vec![fold(1, 0, 8, summary, true)], 0)));
    let loaded = roundtrip(dir.path(), "cjk", &session);
    let stored = loaded.compaction.as_ref().expect("compaction kept");
    assert_eq!(stored.folds[0].summary, summary);
    let mut manager = CompactionManager::new();
    manager.restore_persisted_state(stored, loaded.messages.len());
    let messages = loaded.messages_for_provider_uncached();
    let snapshot = manager.context_snapshot_with(&messages);
    assert!(snapshot.folded_chars_saved > 0);
    Ok(())
}

/// Shape 6: a large base64 image is charged by its token cost, not its byte
/// length.
#[test]
fn image_blocks_are_charged_by_token_cost_not_base64_length() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let mut session = base_session("fixture_big_image", 2);
    session.add_message(
        Role::User,
        vec![ContentBlock::Image {
            media_type: "image/png".into(),
            data: "A".repeat(64 * 1024),
        }],
    );
    let loaded = roundtrip(dir.path(), "big_image", &session);
    let manager = CompactionManager::new();
    let messages = loaded.messages_for_provider_uncached();
    let snapshot = manager.context_snapshot_with(&messages);
    assert!(
        snapshot.buckets.image <= jcode_compaction_core::IMAGE_TOKEN_COST as u64 + 8,
        "image bucket {} should be the fixed image cost, not 64 KiB / 4",
        snapshot.buckets.image
    );
    Ok(())
}
