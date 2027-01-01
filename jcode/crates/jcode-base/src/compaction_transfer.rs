use super::*;

pub async fn build_transfer_compaction_state(
    provider: Arc<dyn Provider>,
    messages: Vec<Message>,
    existing_state: Option<crate::session::StoredCompactionState>,
) -> Result<Option<crate::session::StoredCompactionState>> {
    let existing_summary = existing_state.as_ref().map(|state| Summary {
        text: state.summary_text.clone(),
        openai_encrypted_content: state.openai_encrypted_content.clone(),
        covers_up_to_turn: state.covers_up_to_turn,
        original_turn_count: state.original_turn_count,
    });

    if messages.is_empty() {
        return Ok(existing_state.map(|mut state| {
            state.compacted_count = 0;
            // The carried summary now sits in front of a transcript with no
            // turns of its own, so it covers zero turns of the new session.
            state.covers_up_to_turn = 0;
            state
        }));
    }

    let prior_turns = existing_state
        .as_ref()
        .map(|state| state.original_turn_count.max(state.covers_up_to_turn))
        .unwrap_or(0);
    let result = generate_compaction_artifact(provider, messages.clone(), existing_summary).await?;
    let total_turns = prior_turns + messages.len();

    Ok(Some(crate::session::StoredCompactionState {
        folds: Vec::new(),
        summary_text: result.summary_text,
        openai_encrypted_content: result.openai_encrypted_content.map(Into::into),
        // `compacted_count = 0` keeps every turn of the new session visible, so
        // the carried summary must not claim to cover those turns. The original
        // turn count still tracks where the summary came from for chained
        // transfers.
        covers_up_to_turn: 0,
        original_turn_count: total_turns,
        compacted_count: 0,
        // Pins describe ranges in the transcript being left behind.
        pins: Vec::new(),
    }))
}
