//! The last-response age label only changes once a minute, so an idle screen
//! repaints at each minute boundary and stays quiet between them.
use super::*;
use crate::tui::redraw_schedule::{current_full_frame_redraw_reason, periodic_redraw_required};

fn deep_idle_state_with_response_age(age: Duration) -> TestState {
    TestState {
        time_since_activity: Some(Duration::from_secs(300)),
        time_since_user_interaction: Some(Duration::from_secs(300)),
        time_since_last_response: Some(age),
        ..Default::default()
    }
}

#[test]
fn idle_screen_wakes_just_after_each_last_response_minute_boundary() {
    let _guard = viewport_snapshot_test_lock();
    let state = deep_idle_state_with_response_age(Duration::from_millis(60_500));
    assert!(periodic_redraw_required(&state));
    assert_eq!(
        current_full_frame_redraw_reason(&state),
        Some("last_response_age")
    );
}

#[test]
fn idle_screen_does_not_repaint_between_last_response_minute_boundaries() {
    let _guard = viewport_snapshot_test_lock();
    for age_ms in [40_000, 90_000] {
        let state = deep_idle_state_with_response_age(Duration::from_millis(age_ms));
        assert!(!periodic_redraw_required(&state), "age {age_ms}ms");
        assert_eq!(current_full_frame_redraw_reason(&state), None);
    }
}
