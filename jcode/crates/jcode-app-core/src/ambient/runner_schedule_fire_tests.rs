//! Step 8c: schedules fired by the supervisor. The queue item is the claim:
//! removing it by id succeeds once, every later fire is a duplicate, and the
//! local loop leaves direct items alone while the supervisor fires them.

use super::super::{AmbientRunnerHandle, FireResult, claim_direct_item, take_local_direct_items};
use super::{EnvVarGuard, TestProvider};
use crate::ambient::{AmbientManager, Priority, ScheduleRequest, ScheduleTarget};
use crate::provider::Provider;
use std::sync::Arc;

fn request(target: ScheduleTarget, wake_at: chrono::DateTime<chrono::Utc>) -> ScheduleRequest {
    ScheduleRequest {
        wake_in_minutes: None,
        wake_at: Some(wake_at),
        context: "check the build".to_string(),
        priority: Priority::Normal,
        target,
        created_by_session: "session_creator".to_string(),
        working_dir: None,
        task_description: Some("check the build".to_string()),
        relevant_files: Vec::new(),
        git_branch: None,
        additional_context: None,
    }
}

fn session_target() -> ScheduleTarget {
    ScheduleTarget::Session {
        session_id: "session_target".to_string(),
    }
}

fn queued_ids() -> Vec<String> {
    AmbientManager::new()
        .expect("manager")
        .queue()
        .items()
        .iter()
        .map(|item| item.id.clone())
        .collect()
}

#[test]
fn claim_direct_item_succeeds_once() {
    let _guard = crate::storage::lock_test_env();
    let temp = tempfile::tempdir().expect("tempdir");
    let _home = EnvVarGuard::set_path("JCODE_HOME", temp.path());

    let id = AmbientManager::new()
        .expect("manager")
        .schedule(request(session_target(), chrono::Utc::now()))
        .expect("schedule");

    let first = claim_direct_item(&id).expect("first claim");
    assert_eq!(first.map(|item| item.id), Some(id.clone()));
    assert!(claim_direct_item(&id).expect("second claim").is_none());
    assert!(queued_ids().is_empty(), "the claim removes the item");
}

#[test]
fn claim_leaves_ambient_items_queued() {
    let _guard = crate::storage::lock_test_env();
    let temp = tempfile::tempdir().expect("tempdir");
    let _home = EnvVarGuard::set_path("JCODE_HOME", temp.path());

    let id = AmbientManager::new()
        .expect("manager")
        .schedule(request(ScheduleTarget::Ambient, chrono::Utc::now()))
        .expect("schedule");

    assert!(claim_direct_item(&id).expect("claim").is_none());
    assert_eq!(queued_ids(), vec![id]);
}

#[tokio::test]
async fn fire_unknown_or_ambient_id_is_duplicate() {
    let _guard = crate::storage::lock_test_env();
    let temp = tempfile::tempdir().expect("tempdir");
    let _home = EnvVarGuard::set_path("JCODE_HOME", temp.path());

    let ambient_id = AmbientManager::new()
        .expect("manager")
        .schedule(request(ScheduleTarget::Ambient, chrono::Utc::now()))
        .expect("schedule");
    let provider: Arc<dyn Provider> = Arc::new(TestProvider);
    let runner = AmbientRunnerHandle::new(Arc::new(crate::safety::SafetySystem::new()));

    let unknown = runner
        .fire_scheduled(Arc::clone(&provider), "sched_unknown")
        .await
        .expect("fire unknown");
    assert_eq!(unknown, FireResult::Duplicate);

    let ambient = runner
        .fire_scheduled(provider, &ambient_id)
        .await
        .expect("fire ambient");
    assert_eq!(ambient, FireResult::Duplicate);
    assert_eq!(queued_ids(), vec![ambient_id], "ambient item stays queued");
}

#[test]
fn local_loop_skips_direct_items_while_supervisor_fires_them() {
    let _guard = crate::storage::lock_test_env();
    let temp = tempfile::tempdir().expect("tempdir");
    let _home = EnvVarGuard::set_path("JCODE_HOME", temp.path());

    let past = chrono::Utc::now() - chrono::Duration::minutes(1);
    let id = AmbientManager::new()
        .expect("manager")
        .schedule(request(session_target(), past))
        .expect("schedule");

    let mut manager = AmbientManager::new().expect("manager");
    let (ready, next_due) = take_local_direct_items(&mut manager, true, false);
    assert!(
        ready.is_empty(),
        "nothing is delivered locally while linked and within the grace"
    );
    let expected_due =
        past + chrono::Duration::seconds(super::super::SUPERVISOR_FALLBACK_GRACE_SECS);
    assert_eq!(
        next_due,
        Some(expected_due),
        "the loop wakes only when the fallback grace runs out"
    );
    assert_eq!(
        queued_ids(),
        vec![id.clone()],
        "the item stays for the fire"
    );

    let mut manager = AmbientManager::new().expect("manager");
    let (ready, _) = take_local_direct_items(&mut manager, false, false);
    assert_eq!(
        ready.into_iter().map(|item| item.id).collect::<Vec<_>>(),
        vec![id],
        "without the supervisor the loop delivers due items itself"
    );
    assert!(queued_ids().is_empty());
}

#[test]
fn local_loop_delivers_items_the_supervisor_left_overdue() {
    let _guard = crate::storage::lock_test_env();
    let temp = tempfile::tempdir().expect("tempdir");
    let _home = EnvVarGuard::set_path("JCODE_HOME", temp.path());

    let long_ago = chrono::Utc::now() - chrono::Duration::minutes(5);
    let recent = chrono::Utc::now() - chrono::Duration::seconds(10);
    let overdue = AmbientManager::new()
        .expect("manager")
        .schedule(request(session_target(), long_ago))
        .expect("schedule");
    let fresh = AmbientManager::new()
        .expect("manager")
        .schedule(request(session_target(), recent))
        .expect("schedule");

    let mut manager = AmbientManager::new().expect("manager");
    let (ready, _) = take_local_direct_items(&mut manager, true, false);
    assert_eq!(
        ready.into_iter().map(|item| item.id).collect::<Vec<_>>(),
        vec![overdue.clone()],
        "an item past the fallback grace is delivered locally even while linked"
    );
    assert_eq!(
        queued_ids(),
        vec![fresh],
        "the recent item is left for the fire"
    );
    assert!(
        claim_direct_item(&overdue).expect("claim").is_none(),
        "a late fire of the fallback item is a duplicate"
    );
}

#[test]
fn records_only_schedules_have_no_local_fallback() {
    let _guard = crate::storage::lock_test_env();
    let temp = tempfile::tempdir().expect("tempdir");
    let _home = EnvVarGuard::set_path("JCODE_HOME", temp.path());

    let long_ago = chrono::Utc::now() - chrono::Duration::minutes(5);
    let id = AmbientManager::new()
        .expect("manager")
        .schedule(request(session_target(), long_ago))
        .expect("schedule");

    let mut manager = AmbientManager::new().expect("manager");
    let (ready, next_due) = take_local_direct_items(&mut manager, true, true);
    assert!(
        ready.is_empty(),
        "in records new the supervisor's wanted row is the only firing path"
    );
    assert_eq!(next_due, None, "the loop does not wake for direct items");
    assert_eq!(queued_ids(), vec![id], "the item stays for the fire");
}
