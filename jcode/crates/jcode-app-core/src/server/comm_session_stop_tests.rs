//! `stop_session`: the shared path behind the idle reaper and `session.stop`.

use crate::protocol::ServerEvent;
use crate::server::{SessionManager, SwarmState, stop_session};
use jcode_agent_runtime::InterruptSignal;
use std::collections::HashMap;
use std::sync::Arc;
use tokio::sync::RwLock;

fn empty_subscriptions() -> super::super::ChannelSubscriptions {
    Arc::new(RwLock::new(HashMap::new()))
}

#[tokio::test]
async fn stop_session_removes_the_worker_and_cancels_its_turn() {
    // Closing the agent persists its session, so keep it out of other tests' homes.
    let _env = crate::storage::lock_test_env();
    let home = tempfile::TempDir::new().unwrap();
    let previous = std::env::var_os("JCODE_HOME");
    crate::env::set_var("JCODE_HOME", home.path());
    let worker = format!("stop-worker-{}", std::process::id());
    let agent = super::test_agent_with_working_dir(&worker, "/tmp").await;
    let sessions = Arc::new(SessionManager::from_agents(HashMap::from([(
        worker.clone(),
        agent.clone(),
    )])));
    let state = SwarmState::new(
        HashMap::new(),
        HashMap::new(),
        HashMap::new(),
        HashMap::new(),
    );
    let (member, mut member_rx) = super::member(&worker, Some("swarm-stop"), "agent");
    state.members.write().await.insert(worker.clone(), member);
    state
        .swarms_by_id
        .write()
        .await
        .entry("swarm-stop".to_string())
        .or_default()
        .insert(worker.clone());
    let queues = Arc::new(RwLock::new(HashMap::new()));
    let signal = InterruptSignal::new();
    let _turn = crate::turn_cancel_registry::register_active_turn(&worker, signal.clone());

    let stopped = stop_session(
        &worker,
        "parent closed",
        &sessions,
        &state,
        &empty_subscriptions(),
        &empty_subscriptions(),
        &queues,
    )
    .await;

    assert!(stopped);
    assert!(signal.is_set(), "the worker's running turn is cancelled");
    assert!(sessions.read().await.get(&worker).is_none());
    assert!(!state.members.read().await.contains_key(&worker));
    assert!(
        state
            .swarms_by_id
            .read()
            .await
            .get("swarm-stop")
            .is_none_or(|ids| !ids.contains(&worker))
    );
    match member_rx.try_recv() {
        Ok(ServerEvent::SessionCloseRequested { reason }) => assert_eq!(reason, "parent closed"),
        other => panic!("expected SessionCloseRequested, got {other:?}"),
    }
    drop(agent);
    match previous {
        Some(previous) => crate::env::set_var("JCODE_HOME", previous),
        None => crate::env::remove_var("JCODE_HOME"),
    }
}

#[tokio::test]
async fn stop_session_reports_false_for_an_unknown_session() {
    let sessions = Arc::new(SessionManager::from_agents(HashMap::new()));
    let state = SwarmState::new(
        HashMap::new(),
        HashMap::new(),
        HashMap::new(),
        HashMap::new(),
    );
    let queues = Arc::new(RwLock::new(HashMap::new()));
    assert!(
        !stop_session(
            "no-such-session",
            "parent closed",
            &sessions,
            &state,
            &empty_subscriptions(),
            &empty_subscriptions(),
            &queues,
        )
        .await
    );
}
