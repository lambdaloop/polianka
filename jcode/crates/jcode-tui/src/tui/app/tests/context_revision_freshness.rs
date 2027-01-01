// Usage reports are labelled with the context shape revision they were
// measured against. A report from before a fold must never reinstall the old
// number, and the meter falls back to the fold-aware estimate until a report
// measured on the new shape arrives (issue #441).

fn remote_freshness_app() -> App {
    let mut app = create_test_app();
    app.is_remote = true;
    app.runtime_mode = AppRuntimeMode::RemoteClient;
    app.remote_provider_name = Some("Claude".to_string());
    app.remote_provider_model = Some("claude-opus-5-5".to_string());
    app
}

#[test]
fn context_usage_report_sets_and_clears_freshness_by_revision() {
    let mut app = remote_freshness_app();
    assert!(app.apply_stream_usage_input_report(Some(120_000), Some(30_000), None, Some(4)));
    assert_eq!(app.current_stream_context_tokens(), Some(150_000));
    // The transcript shape moved on (a fold committed) without a new report.
    app.note_context_shape_revision(5);
    assert_eq!(app.current_stream_context_tokens(), None);
    // A report measured against the new shape drives the meter again.
    assert!(app.apply_stream_usage_input_report(Some(70_000), Some(5_000), None, Some(5)));
    assert_eq!(app.current_stream_context_tokens(), Some(75_000));
}

#[test]
fn late_pre_fold_usage_report_does_not_reinstall_the_old_number() {
    let mut app = remote_freshness_app();
    assert!(app.apply_stream_usage_input_report(Some(200_000), None, None, Some(6)));
    assert_eq!(app.current_stream_context_tokens(), Some(200_000));
    app.note_context_shape_revision(7);
    // Late report stamped with the revision the fold replaced.
    app.apply_stream_usage_input_report(Some(200_000), None, None, Some(6));
    assert_eq!(app.current_stream_context_tokens(), None);
    assert_eq!(app.current_context_shape_revision(), 7);
}

#[test]
fn local_usage_report_without_revision_reads_the_manager_revision() {
    let mut app = create_test_app();
    app.streaming.context_shape_revision = 3;
    assert!(app.apply_stream_usage_input_report(Some(50_000), None, None, None));
    assert_eq!(
        app.streaming.streaming_usage_revision,
        app.current_context_shape_revision()
    );
    assert_eq!(app.current_stream_context_tokens(), Some(50_000));
}
