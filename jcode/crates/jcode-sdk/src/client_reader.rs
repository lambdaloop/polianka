use super::*;

/// The reader thread: correlates replies, fans stream events out.
pub(super) fn spawn_reader(inner: Arc<Inner>, mut reader: Box<dyn BufRead + Send>) {
    std::thread::spawn(move || {
        loop {
            let (frame, seq) = match read_frame_with_seq(&mut reader) {
                Ok(read) => read,
                Err(error) => {
                    // Publish before closing pending requests/subscriptions, so
                    // awakened callers observe the actual cause, not generic EOF.
                    if let Ok(mut reason) = inner.disconnect_reason.lock() {
                        *reason = Some(error.into());
                    }
                    break;
                }
            };
            // Unknown kinds are skipped silently, per the protocol's
            // forward-compatibility rule.
            if matches!(frame.event, ApiEvent::Unknown) {
                continue;
            }
            note_frame(&inner, &frame, seq);
            if let Some(reply_to) = frame.reply_to {
                let waiter = inner
                    .pending
                    .lock()
                    .ok()
                    .and_then(|mut pending| pending.remove(&reply_to));
                if let Some(waiter) = waiter {
                    let _ = waiter.send(frame);
                    continue;
                }
            }
            // Not a reply anyone is waiting on: a stream event. Dead
            // subscriptions are dropped here as well as in `EventStream::drop`,
            // so a leaked stream cannot grow the fan-out list forever.
            if let Ok(mut subs) = inner.subscribers.lock() {
                let session = event_session(&frame.event);
                subs.retain(|(_, filter, sink)| {
                    match (filter, session) {
                        // A filtered subscription only wants its own session's
                        // events. Events that name *no* session still go to it:
                        // `error` is the one that matters, since the harness
                        // sends it instead of `turn_done`, and dropping it
                        // leaves a turn waiting forever for an end that will
                        // never come.
                        (Some(want), Some(got)) if want != got => true,
                        _ => sink.send(frame.event.clone()).is_ok(),
                    }
                });
            }
        }
        if let Some(shutdown) = &inner.shutdown {
            shutdown();
        }
        inner.closed.store(true, Ordering::Relaxed);
        // Fail everything in flight rather than leaving callers blocked on a
        // reply that can never arrive.
        if let Ok(mut pending) = inner.pending.lock() {
            pending.clear();
        }
        if let Ok(mut subs) = inner.subscribers.lock() {
            subs.clear();
        }
    });
}

/// Record connection-level facts carried by a frame: the `ready` event, the
/// current session, and the highest event `seq`.
fn note_frame(inner: &Inner, frame: &ServerFrame, seq: Option<u64>) {
    match &frame.event {
        ApiEvent::Ready {
            daemon_epoch,
            sessions,
            version,
        } => {
            if let Ok(mut ready) = inner.ready.lock() {
                *ready = Some(ReadyInfo {
                    daemon_epoch: daemon_epoch.clone(),
                    sessions: sessions.clone(),
                    version: version.clone(),
                });
                inner.ready_signal.notify_all();
            }
        }
        ApiEvent::Attached { session } => {
            if let Ok(mut state) = inner.seq.lock() {
                state.current = Some(session.session_id.clone());
            }
        }
        ApiEvent::ResyncRequired {
            session_id,
            latest_seq,
        } => {
            // The gap is unrecoverable, so continue from where the bridge is.
            if let Ok(mut state) = inner.seq.lock() {
                state.last.insert(session_id.clone(), *latest_seq);
            }
        }
        _ => {}
    }
    let Some(seq) = seq else { return };
    if let Ok(mut state) = inner.seq.lock() {
        let key = event_session(&frame.event)
            .map(str::to_owned)
            .or_else(|| state.current.clone());
        if let Some(key) = key {
            let last = state.last.entry(key).or_insert(0);
            *last = (*last).max(seq);
        }
    }
}
