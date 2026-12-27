//! Interactive prompt flow for the `ask_user` tool.
//!
//! The server sends structured questions on a `StdinRequest`; while one is
//! pending every composer submission is consumed as an answer instead of being
//! forwarded to the agent. The parsing/advance step is pure so it can be
//! unit-tested without a live connection.

use crate::tui::backend::RemoteConnection;
use anyhow::Result;
use crossterm::event::{KeyCode, KeyModifiers};
use jcode_message_types::ask_user::{AskUserAnswer, AskUserQuestion};
use jcode_tui_messages::DisplayMessage;

use super::App;

/// Escape hatch that skips the current question and every remaining one.
const CANCEL_COMMAND: &str = "/cancel";

/// One option row rendered in the inline `ask_user` prompt.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AskUserPromptOption {
    /// Option text as the model wrote it.
    pub label: String,
    /// Toggled on in a multi-select question.
    pub selected: bool,
    /// Highlighted row that Enter answers.
    pub cursor: bool,
}

/// Inline prompt rendered above the composer while `ask_user` waits.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AskUserPromptView {
    /// Zero-based index of the current question.
    pub index: usize,
    /// Number of questions in the pending request.
    pub total: usize,
    /// Question text for the current question.
    pub question: String,
    /// Whether the current question accepts several options.
    pub multi_select: bool,
    /// Option rows in the model's order.
    pub options: Vec<AskUserPromptOption>,
    /// The highlight is on the write-in row instead of an option.
    pub write_in_highlight: bool,
    /// Text typed straight into the prompt box, not yet submitted.
    pub write_in_text: String,
    /// Caret position inside `write_in_text`, as a byte offset.
    pub write_in_caret: usize,
    /// The composer holds a typed write-in answer.
    pub has_typed_answer: bool,
}

/// Editing state kept per question so stepping forward and back never drops a
/// half-typed answer, the cursor position or the toggled options.
#[derive(Clone, Debug, Default)]
struct QuestionDraft {
    cursor: usize,
    toggled: Vec<usize>,
    write_in: String,
    write_in_caret: usize,
}

/// A structured `ask_user` prompt waiting for the user's replies.
#[derive(Clone, Debug)]
pub(super) struct PendingAskUser {
    /// Server-side request id echoed back on `StdinResponse`.
    pub(super) request_id: String,
    /// Questions in the order the server asked them.
    pub(super) questions: Vec<AskUserQuestion>,
    /// Answers recorded so far, aligned with `questions[..index]`.
    pub(super) answers: Vec<AskUserAnswer>,
    /// Index of the question the user is currently answering.
    pub(super) index: usize,
    /// Highlighted option row for the current question.
    pub(super) cursor: usize,
    /// Toggled option rows for a multi-select question.
    pub(super) toggled: Vec<usize>,
    /// Write-in answer typed directly into the prompt box.
    pub(super) write_in: String,
    /// Caret position inside `write_in`, as a byte offset on a char boundary.
    pub(super) write_in_caret: usize,
    /// Drafts for every question, indexed like `questions`.
    drafts: Vec<QuestionDraft>,
}

impl PendingAskUser {
    /// Question the user is currently answering.
    fn current(&self) -> Option<&AskUserQuestion> {
        self.questions.get(self.index)
    }

    /// Number of option rows on the current question.
    fn option_count(&self) -> usize {
        self.current().map_or(0, |question| question.options.len())
    }

    /// Rows the highlight can land on: the options plus the write-in row, which
    /// is always present so a custom answer is always one key away.
    fn row_count(&self) -> usize {
        self.option_count() + 1
    }

    /// Highlighted row clamped into the current question's rows.
    fn cursor_row(&self) -> usize {
        self.cursor.min(self.row_count() - 1)
    }

    /// Highlighted option row clamped into the current question's options.
    fn cursor_index(&self) -> usize {
        let count = self.option_count();
        if count == 0 {
            0
        } else {
            self.cursor_row().min(count - 1)
        }
    }

    /// Whether the highlight sits on the write-in row.
    fn on_write_in_row(&self) -> bool {
        self.cursor_row() >= self.option_count()
    }

    /// Move the highlight by `delta` rows, wrapping around the options and the
    /// write-in row.
    fn move_cursor(&mut self, delta: isize) {
        let count = self.row_count();
        self.cursor = (self.cursor_row() as isize + delta).rem_euclid(count as isize) as usize;
    }

    /// Toggle the highlighted option on a multi-select question.
    ///
    /// The write-in row has nothing to toggle, so it hands the key back to the
    /// composer.
    fn toggle_cursor(&mut self) -> bool {
        let Some(question) = self.current() else {
            return false;
        };
        if !question.multi_select || question.options.is_empty() || self.on_write_in_row() {
            return false;
        }
        let option_index = self.cursor_index();
        match self.toggled.iter().position(|index| *index == option_index) {
            Some(position) => {
                self.toggled.remove(position);
            }
            None => {
                self.toggled.push(option_index);
                self.toggled.sort_unstable();
            }
        }
        true
    }

    /// Apply a readline editing chord to the inline write-in answer.
    ///
    /// Returns `false` for unbound chords so Ctrl+C and friends keep their
    /// usual meaning.
    fn apply_readline_chord(&mut self, code: KeyCode, modifiers: KeyModifiers) -> bool {
        let control = modifiers.contains(KeyModifiers::CONTROL);
        let alt = modifiers.contains(KeyModifiers::ALT);
        match (code, control, alt) {
            (KeyCode::Char('a'), true, _) => set_write_in_caret(self, 0),
            (KeyCode::Char('e'), true, _) => {
                let end = self.write_in.len();
                set_write_in_caret(self, end)
            }
            (KeyCode::Char('b'), true, _) | (KeyCode::Left, _, true) => self.word_left(),
            (KeyCode::Char('f'), true, _) | (KeyCode::Right, _, true) => self.word_right(),
            (KeyCode::Left, true, _) | (KeyCode::Char('b'), _, true) => self.word_left(),
            (KeyCode::Right, true, _) | (KeyCode::Char('f'), _, true) => self.word_right(),
            // Terminals send Ctrl+Backspace as either `^H` or a modified
            // Backspace, so both spellings delete the word before the caret.
            (KeyCode::Char('w'), true, _)
            | (KeyCode::Backspace, _, true)
            | (KeyCode::Backspace, true, _) => self.delete_word_backward(),
            (KeyCode::Delete, true, _) => self.delete_word_forward(),
            (KeyCode::Char('h'), true, _) => self.backspace_write_in(),
            (KeyCode::Char('d'), true, _) => self.delete_write_in(),
            (KeyCode::Char('d'), _, true) => self.delete_word_forward(),
            (KeyCode::Char('u'), true, _) => self.delete_to_start(),
            (KeyCode::Char('k'), true, _) => self.delete_to_end(),
            (KeyCode::Char('t'), true, _) => self.transpose_chars(),
            _ => return false,
        };
        // Editing always lands on the write-in row so the caret stays in view.
        self.cursor = self.option_count();
        true
    }

    /// Remember the cursor, toggles and typed text of the current question.
    fn save_draft(&mut self) {
        if self.drafts.len() < self.questions.len() {
            self.drafts
                .resize(self.questions.len(), QuestionDraft::default());
        }
        let draft = QuestionDraft {
            cursor: self.cursor_row(),
            toggled: self.toggled.clone(),
            write_in: self.write_in.clone(),
            write_in_caret: self.write_in_caret,
        };
        if let Some(slot) = self.drafts.get_mut(self.index) {
            *slot = draft;
        }
    }

    /// Restore the draft saved for the current question, or a fresh one.
    fn load_draft(&mut self) {
        let draft = self.drafts.get(self.index).cloned().unwrap_or_default();
        self.cursor = draft.cursor;
        self.toggled = draft.toggled;
        self.write_in = draft.write_in;
        self.write_in_caret = draft.write_in_caret.min(self.write_in.len());
    }

    /// Option ids of the toggled rows, in toggle order.
    fn toggled_option_ids(&self) -> Vec<String> {
        let Some(question) = self.current() else {
            return Vec::new();
        };
        self.toggled
            .iter()
            .filter_map(|index| question.options.get(*index))
            .map(|option| option.id.clone())
            .collect()
    }

    /// Whether the user has typed an inline write-in answer.
    fn has_write_in(&self) -> bool {
        !self.write_in.trim().is_empty()
    }

    /// Type `c` into the inline write-in answer, focusing the write-in row.
    fn push_write_in(&mut self, c: char) {
        // Typing always lands on the write-in row so the highlight matches
        // where the text is going.
        self.cursor = self.option_count();
        self.write_in.insert(self.write_in_caret, c);
        self.write_in_caret += c.len_utf8();
    }

    /// Delete the character before the caret. Returns false when the answer is
    /// already empty.
    fn backspace_write_in(&mut self) -> bool {
        let Some(previous) = self.write_in[..self.write_in_caret]
            .chars()
            .next_back()
            .map(|c| self.write_in_caret - c.len_utf8())
        else {
            return false;
        };
        self.write_in.remove(previous);
        self.write_in_caret = previous;
        true
    }

    /// Delete the character under the caret. Returns false at the end of the
    /// answer.
    fn delete_write_in(&mut self) -> bool {
        if self.write_in_caret >= self.write_in.len() {
            return false;
        }
        self.write_in.remove(self.write_in_caret);
        true
    }

    /// Move the caret one character left. Returns false at the start.
    fn caret_left(&mut self) -> bool {
        match self.write_in[..self.write_in_caret].chars().next_back() {
            Some(c) => {
                self.write_in_caret -= c.len_utf8();
                true
            }
            None => false,
        }
    }

    /// Move the caret one character right. Returns false at the end.
    fn caret_right(&mut self) -> bool {
        match self.write_in[self.write_in_caret..].chars().next() {
            Some(c) => {
                self.write_in_caret += c.len_utf8();
                true
            }
            None => false,
        }
    }

    /// Move the caret to the start of the previous word (readline backward-word).
    fn word_left(&mut self) -> bool {
        let head = &self.write_in[..self.write_in_caret];
        let trimmed = head.trim_end();
        if trimmed.is_empty() {
            if self.write_in_caret == 0 {
                return false;
            }
            self.write_in_caret = 0;
            return true;
        }
        let start = trimmed
            .char_indices()
            .rev()
            .find(|(_, c)| c.is_whitespace())
            .map_or(0, |(index, c)| index + c.len_utf8());
        self.write_in_caret = start;
        true
    }

    /// Move the caret past the end of the next word (readline forward-word).
    fn word_right(&mut self) -> bool {
        let tail = &self.write_in[self.write_in_caret..];
        let skipped = tail.len() - tail.trim_start().len();
        let rest = &tail[skipped..];
        let word = rest
            .char_indices()
            .find(|(_, c)| c.is_whitespace())
            .map_or(rest.len(), |(index, _)| index);
        let advance = skipped + word;
        if advance == 0 {
            return false;
        }
        self.write_in_caret += advance;
        true
    }

    /// Delete the word before the caret (Ctrl+W, Alt+Backspace).
    fn delete_word_backward(&mut self) -> bool {
        let previous = self.write_in_caret;
        if !self.word_left() {
            return false;
        }
        let start = self.write_in_caret;
        self.write_in.replace_range(start..previous, "");
        true
    }

    /// Delete the word after the caret (Alt+D).
    fn delete_word_forward(&mut self) -> bool {
        let start = self.write_in_caret;
        if !self.word_right() {
            return false;
        }
        self.write_in.replace_range(start..self.write_in_caret, "");
        self.write_in_caret = start;
        true
    }

    /// Delete everything before the caret (Ctrl+U).
    fn delete_to_start(&mut self) -> bool {
        if self.write_in_caret == 0 {
            return false;
        }
        self.write_in.replace_range(..self.write_in_caret, "");
        self.write_in_caret = 0;
        true
    }

    /// Delete everything after the caret (Ctrl+K).
    fn delete_to_end(&mut self) -> bool {
        if self.write_in_caret >= self.write_in.len() {
            return false;
        }
        self.write_in.truncate(self.write_in_caret);
        true
    }

    /// Swap the characters around the caret and step forward (Ctrl+T).
    fn transpose_chars(&mut self) -> bool {
        let begin = if self.write_in_caret < self.write_in.len() {
            let Some(previous) = self.write_in[..self.write_in_caret].chars().next_back() else {
                return false;
            };
            self.write_in_caret - previous.len_utf8()
        } else {
            // At the end of the answer readline swaps the final two characters.
            let Some(last) = self.write_in[..self.write_in_caret].chars().next_back() else {
                return false;
            };
            let before_last = self.write_in_caret - last.len_utf8();
            let Some(older) = self.write_in[..before_last].chars().next_back() else {
                return false;
            };
            before_last - older.len_utf8()
        };
        let mut chars = self.write_in[begin..].chars();
        let first = chars.next().expect("the pair starts inside the answer");
        let second = chars.next().expect("the pair holds two characters");
        let after = begin + first.len_utf8() + second.len_utf8();
        let mut updated = String::with_capacity(self.write_in.len());
        updated.push_str(&self.write_in[..begin]);
        updated.push(second);
        updated.push(first);
        updated.push_str(&self.write_in[after..]);
        self.write_in = updated;
        self.write_in_caret = after;
        true
    }

    /// Step back to the previous question so its answer can be redone.
    fn rewind(&mut self) -> bool {
        if self.index == 0 {
            return false;
        }
        self.save_draft();
        self.index -= 1;
        self.answers.truncate(self.index);
        self.load_draft();
        true
    }

    /// Inline view for the current question, if one is still unanswered.
    fn prompt_view(&self, has_typed_answer: bool) -> Option<AskUserPromptView> {
        let question = self.current()?;
        let cursor = self.cursor_index();
        let write_in_highlight = self.on_write_in_row();
        Some(AskUserPromptView {
            index: self.index,
            total: self.questions.len(),
            question: question.question.trim().to_string(),
            multi_select: question.multi_select,
            options: question
                .options
                .iter()
                .enumerate()
                .map(|(option_index, option)| AskUserPromptOption {
                    label: option.label.clone(),
                    selected: self.toggled.contains(&option_index),
                    cursor: !write_in_highlight && option_index == cursor,
                })
                .collect(),
            write_in_highlight,
            write_in_text: self.write_in.clone(),
            write_in_caret: self.write_in_caret,
            has_typed_answer,
        })
    }
}

/// Result of feeding one composer submission to [`apply_ask_user_input`].
#[derive(Debug, PartialEq, Eq)]
pub(super) enum AskUserOutcome {
    /// The answer was recorded and more questions remain.
    Advanced,
    /// Every question is answered; the payload is ready to send.
    Finished(Vec<AskUserAnswer>),
    /// Nothing was recorded; the prompt stays armed with a hint.
    Rejected(String),
}

/// Apply one composer submission to the pending prompt.
///
/// `/cancel` skips the current question and every remaining one. With options,
/// option numbers select them (comma or space separated; single-select takes
/// the first number) and anything else becomes a write-in. Without options the
/// typed text is the answer. Out-of-range option numbers reject the input and
/// leave the prompt on the same question.
pub(super) fn apply_ask_user_input(
    pending: &mut PendingAskUser,
    raw_input: &str,
) -> AskUserOutcome {
    if pending.index >= pending.questions.len() {
        return AskUserOutcome::Finished(std::mem::take(&mut pending.answers));
    }

    let trimmed = raw_input.trim();
    if trimmed == CANCEL_COMMAND {
        return finish_skipped(pending);
    }

    let current = &pending.questions[pending.index];
    if trimmed.is_empty() {
        return AskUserOutcome::Rejected(answer_hint(current));
    }

    let answer = if current.options.is_empty() || pending.on_write_in_row() {
        // Write-ins are allowed even when options exist, mirroring Antigravity's
        // ask_question flow. The dedicated write-in row keeps the typed text
        // literal, so an answer that looks like an option number still lands.
        AskUserAnswer {
            write_in: trimmed.to_string(),
            ..Default::default()
        }
    } else if let Some(numbers) = parse_option_numbers(trimmed) {
        match resolve_selection(current, &numbers) {
            Ok(selected_option_ids) => AskUserAnswer {
                selected_option_ids,
                ..Default::default()
            },
            Err(message) => return AskUserOutcome::Rejected(message),
        }
    } else {
        // Write-ins are allowed even when options exist, mirroring Antigravity's
        // ask_question flow.
        AskUserAnswer {
            write_in: trimmed.to_string(),
            ..Default::default()
        }
    };

    record_answer(pending, answer)
}

/// Parse one or more 1-based option numbers (`"2"`, `"2,4"`, `"2 4"`).
fn parse_option_numbers(input: &str) -> Option<Vec<usize>> {
    let mut numbers = Vec::new();
    for token in input
        .split(|c: char| c == ',' || c.is_whitespace())
        .filter(|token| !token.is_empty())
    {
        numbers.push(token.parse::<usize>().ok()?);
    }
    (!numbers.is_empty()).then_some(numbers)
}

/// Resolve 1-based option numbers into option ids in the question's order.
fn resolve_selection(question: &AskUserQuestion, numbers: &[usize]) -> Result<Vec<String>, String> {
    let option_count = question.options.len();
    let mut indices = Vec::new();
    for &number in numbers {
        if number == 0 || number > option_count {
            return Err(format!(
                "Option {} is out of range (valid: 1-{}). {}",
                number,
                option_count,
                answer_hint(question)
            ));
        }
        indices.push(number - 1);
        if !question.multi_select {
            break;
        }
    }
    indices.sort_unstable();
    indices.dedup();
    Ok(indices
        .into_iter()
        .map(|index| question.options[index].id.clone())
        .collect())
}

/// Record an answer for the current question and advance (or finish).
fn record_answer(pending: &mut PendingAskUser, answer: AskUserAnswer) -> AskUserOutcome {
    pending.save_draft();
    if pending.answers.len() > pending.index {
        pending.answers[pending.index] = answer;
    } else {
        pending.answers.push(answer);
    }
    pending.index += 1;
    pending.load_draft();
    if pending.index < pending.questions.len() {
        AskUserOutcome::Advanced
    } else {
        AskUserOutcome::Finished(std::mem::take(&mut pending.answers))
    }
}

/// Answer the current question with the highlighted option (or the toggled
/// options of a multi-select question).
///
/// The write-in row and questions without options still need typed text, so
/// they reject and leave the prompt armed for typing.
pub(super) fn submit_highlighted(pending: &mut PendingAskUser) -> AskUserOutcome {
    let Some(question) = pending.current().cloned() else {
        return AskUserOutcome::Finished(std::mem::take(&mut pending.answers));
    };
    if question.options.is_empty() || pending.on_write_in_row() {
        return AskUserOutcome::Rejected(write_in_hint());
    }
    let answer = if question.multi_select {
        if pending.toggled.is_empty() {
            return AskUserOutcome::Rejected(
                "Select at least one option with Space, or type a free-form answer".to_string(),
            );
        }
        let selected_option_ids = pending
            .toggled
            .iter()
            .filter_map(|index| question.options.get(*index))
            .map(|option| option.id.clone())
            .collect();
        AskUserAnswer {
            selected_option_ids,
            ..Default::default()
        }
    } else {
        let option = &question.options[pending.cursor_index()];
        AskUserAnswer {
            selected_option_ids: vec![option.id.clone()],
            ..Default::default()
        }
    };
    record_answer(pending, answer)
}

/// Answer the current question with the text typed into the prompt box.
///
/// `/cancel` keeps its meaning here: it skips the current question and every
/// remaining one, the same as typing it in the composer.
pub(super) fn submit_write_in(pending: &mut PendingAskUser) -> AskUserOutcome {
    let trimmed = pending.write_in.trim().to_string();
    if trimmed.is_empty() {
        return AskUserOutcome::Rejected(write_in_hint());
    }
    if trimmed == CANCEL_COMMAND {
        return finish_skipped(pending);
    }
    // A multi-select question can combine toggled options with a write-in.
    let selected_option_ids = pending.toggled_option_ids();
    record_answer(
        pending,
        AskUserAnswer {
            selected_option_ids,
            write_in: trimmed,
            ..Default::default()
        },
    )
}

/// Move the write-in caret to an absolute position, reporting whether it moved.
fn set_write_in_caret(pending: &mut PendingAskUser, caret: usize) -> bool {
    let caret = caret.min(pending.write_in.len());
    if pending.write_in_caret == caret {
        return false;
    }
    pending.write_in_caret = caret;
    true
}

/// Mark only the current question skipped and advance.
pub(super) fn skip_current(pending: &mut PendingAskUser) -> AskUserOutcome {
    record_answer(
        pending,
        AskUserAnswer {
            skipped: true,
            ..Default::default()
        },
    )
}

/// Mark the current and every remaining question skipped and finish.
fn finish_skipped(pending: &mut PendingAskUser) -> AskUserOutcome {
    while pending.answers.len() < pending.questions.len() {
        pending.answers.push(AskUserAnswer {
            skipped: true,
            ..Default::default()
        });
    }
    pending.index = pending.questions.len();
    AskUserOutcome::Finished(std::mem::take(&mut pending.answers))
}

/// Render one question for the transcript: `Q1/2: <question>` plus options.
pub(super) fn render_question(questions: &[AskUserQuestion], index: usize) -> String {
    let Some(question) = questions.get(index) else {
        return String::new();
    };
    let marker = if question.multi_select {
        " [multi-select]"
    } else {
        ""
    };
    let mut lines = vec![format!(
        "Q{}/{}: {}{}",
        index + 1,
        questions.len(),
        question.question.trim(),
        marker
    )];
    for (option_index, option) in question.options.iter().enumerate() {
        lines.push(format!("  {}. {}", option_index + 1, option.label));
    }
    if question.options.is_empty() {
        lines.push("  (free-form answer)".to_string());
    }
    lines.join("\n")
}

/// Status-line guidance for how to answer a question.
pub(super) fn question_status_notice(questions: &[AskUserQuestion], index: usize) -> String {
    match questions.get(index) {
        Some(question) => format!(
            "Q{}/{}: {}",
            index + 1,
            questions.len(),
            answer_hint(question)
        ),
        None => "Answer the pending question".to_string(),
    }
}

/// How the user can answer `question`, including the cancel escape hatch.
fn answer_hint(question: &AskUserQuestion) -> String {
    if question.options.is_empty() {
        return write_in_hint();
    }
    let option_count = question.options.len();
    if question.multi_select {
        format!(
            "type option numbers separated by commas or spaces (1-{}), type a free-form answer, or {} to skip",
            option_count, CANCEL_COMMAND
        )
    } else {
        format!(
            "type an option number (1-{}), type a free-form answer, or {} to skip",
            option_count, CANCEL_COMMAND
        )
    }
}

/// Guidance when the only way forward is typed text.
fn write_in_hint() -> String {
    format!("type your answer, or {} to skip", CANCEL_COMMAND)
}

/// Render a transcript summary of the submitted answers.
pub(super) fn summarize_answers(
    questions: &[AskUserQuestion],
    answers: &[AskUserAnswer],
) -> String {
    let mut lines = vec!["Answered ask_user prompt:".to_string()];
    for (index, answer) in answers.iter().enumerate() {
        let question = questions.get(index);
        let title = question
            .map(|question| format!("Q{}: {}", index + 1, question.question.trim()))
            .unwrap_or_else(|| format!("Q{}", index + 1));
        lines.push(format!(
            "  {} -> {}",
            title,
            describe_answer(question, answer)
        ));
    }
    lines.join("\n")
}

/// One answer rendered with option labels instead of raw ids.
fn describe_answer(question: Option<&AskUserQuestion>, answer: &AskUserAnswer) -> String {
    if answer.skipped {
        return "skipped".to_string();
    }
    let mut parts = Vec::new();
    if !answer.selected_option_ids.is_empty() {
        let labels = answer
            .selected_option_ids
            .iter()
            .map(|id| {
                question
                    .and_then(|question| question.options.iter().find(|option| &option.id == id))
                    .map(|option| option.label.clone())
                    .unwrap_or_else(|| id.clone())
            })
            .collect::<Vec<_>>();
        parts.push(labels.join(", "));
    }
    let write_in = answer.write_in.trim();
    if !write_in.is_empty() {
        parts.push(write_in.to_string());
    }
    if parts.is_empty() {
        "skipped".to_string()
    } else {
        parts.join(" / ")
    }
}

impl App {
    /// Arm a structured `ask_user` prompt and render its first question.
    ///
    /// Replaces any pending prompt: the newest `request_id` wins so a stale
    /// question can never answer a newer request.
    pub(super) fn begin_ask_user_prompt(
        &mut self,
        request_id: String,
        questions: Vec<AskUserQuestion>,
    ) {
        let message = render_question(&questions, 0);
        if !message.is_empty() {
            self.push_display_message(DisplayMessage::system(message));
        }
        self.set_status_notice(question_status_notice(&questions, 0));
        self.pending_ask_user = Some(PendingAskUser {
            request_id,
            questions,
            answers: Vec::new(),
            index: 0,
            cursor: 0,
            toggled: Vec::new(),
            write_in: String::new(),
            write_in_caret: 0,
            drafts: Vec::new(),
        });
    }

    /// Inline prompt view for a pending `ask_user` prompt.
    pub(super) fn ask_user_prompt_view(&self) -> Option<AskUserPromptView> {
        let pending = self.pending_ask_user.as_ref()?;
        pending.prompt_view(!self.input.trim().is_empty())
    }

    /// Route a key press to the pending prompt before the composer sees it.
    ///
    /// While the composer is empty every printable key types into the prompt's
    /// own write-in row, so answers never have to travel through the composer.
    /// Returns `false` so the key falls through to the composer: Ctrl/Alt
    /// chords, edits with nothing to change, and everything typed while the
    /// composer already holds text.
    pub(super) async fn handle_ask_user_prompt_key(
        &mut self,
        code: KeyCode,
        modifiers: KeyModifiers,
        remote: &mut RemoteConnection,
    ) -> Result<bool> {
        if self.pending_ask_user.is_none() {
            return Ok(false);
        }
        // The composer keeps priority while it holds text, so a long answer can
        // still be written there.
        let composer_busy = !self.input.trim().is_empty();
        if modifiers.intersects(KeyModifiers::CONTROL | KeyModifiers::ALT) {
            if composer_busy {
                return Ok(false);
            }
            return Ok(self.readline_ask_user_write_in(code, modifiers));
        }
        match code {
            KeyCode::Up => Ok(self.move_ask_user_cursor(-1)),
            KeyCode::Down => Ok(self.move_ask_user_cursor(1)),
            KeyCode::Left if !composer_busy => Ok(self.edit_ask_user_caret(-1)),
            KeyCode::Right if !composer_busy => Ok(self.edit_ask_user_caret(1)),
            KeyCode::Home if !composer_busy => Ok(self.jump_ask_user_caret(false)),
            KeyCode::End if !composer_busy => Ok(self.jump_ask_user_caret(true)),
            KeyCode::Backspace if !composer_busy => Ok(self.backspace_ask_user_write_in()),
            KeyCode::Delete if !composer_busy => Ok(self.delete_ask_user_write_in()),
            KeyCode::Char(' ') if !composer_busy => {
                if self.toggle_ask_user_option() {
                    return Ok(true);
                }
                Ok(self.type_ask_user_write_in(' '))
            }
            KeyCode::Char(c) if !composer_busy => Ok(self.type_ask_user_write_in(c)),
            KeyCode::Esc => {
                self.skip_ask_user_question(remote).await?;
                Ok(true)
            }
            KeyCode::Enter if !composer_busy => {
                self.submit_ask_user_answer(remote).await?;
                Ok(true)
            }
            _ => Ok(false),
        }
    }

    /// Readline editing keys for the inline write-in answer. Ctrl+C and other
    /// unbound chords fall through so they keep their usual meaning.
    fn readline_ask_user_write_in(&mut self, code: KeyCode, modifiers: KeyModifiers) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        pending.apply_readline_chord(code, modifiers)
    }

    /// Type one character into the prompt's inline write-in answer.
    fn type_ask_user_write_in(&mut self, c: char) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        pending.push_write_in(c);
        true
    }

    /// Delete the character before the inline write-in caret.
    fn backspace_ask_user_write_in(&mut self) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        pending.backspace_write_in()
    }

    /// Delete the character after the inline write-in caret.
    fn delete_ask_user_write_in(&mut self) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        pending.delete_write_in()
    }

    /// Move the inline write-in caret. Left at the start of the text steps back
    /// to the previous question instead.
    fn edit_ask_user_caret(&mut self, direction: isize) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        if direction < 0 {
            if pending.caret_left() {
                return true;
            }
        } else {
            return pending.caret_right();
        }
        self.rewind_ask_user_question()
    }

    /// Jump the inline write-in caret to either end of the typed answer.
    fn jump_ask_user_caret(&mut self, to_end: bool) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        if pending.write_in.is_empty() {
            return false;
        }
        pending.write_in_caret = if to_end { pending.write_in.len() } else { 0 };
        true
    }

    /// Move the highlighted option row, taking the key only when there is a row
    /// to move between.
    fn move_ask_user_cursor(&mut self, delta: isize) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        if pending.option_count() == 0 {
            return false;
        }
        pending.move_cursor(delta);
        true
    }

    /// Toggle the highlighted multi-select option (Space while the composer is
    /// empty).
    fn toggle_ask_user_option(&mut self) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        pending.toggle_cursor()
    }

    /// Step back to the previous question to redo its answer.
    fn rewind_ask_user_question(&mut self) -> bool {
        let Some(pending) = self.pending_ask_user.as_mut() else {
            return false;
        };
        if !pending.rewind() {
            return false;
        }
        let index = pending.index;
        let notice = question_status_notice(&pending.questions, index);
        self.set_status_notice(notice);
        true
    }

    /// Answer the current question with the typed write-in text when there is
    /// one, otherwise with the highlighted row.
    async fn submit_ask_user_answer(&mut self, remote: &mut RemoteConnection) -> Result<()> {
        let Some(mut pending) = self.pending_ask_user.take() else {
            return Ok(());
        };
        let outcome = if pending.has_write_in() {
            submit_write_in(&mut pending)
        } else {
            submit_highlighted(&mut pending)
        };
        self.apply_ask_user_outcome(pending, outcome, remote).await
    }

    /// Skip the current question and advance (Esc).
    async fn skip_ask_user_question(&mut self, remote: &mut RemoteConnection) -> Result<()> {
        let Some(mut pending) = self.pending_ask_user.take() else {
            return Ok(());
        };
        let outcome = skip_current(&mut pending);
        self.apply_ask_user_outcome(pending, outcome, remote).await
    }

    /// Consume a composer submission as an answer to the pending prompt.
    ///
    /// Returns `false` when no `ask_user` prompt is pending so the caller can
    /// continue with the normal submit path.
    pub(super) async fn feed_pending_ask_user(
        &mut self,
        remote: &mut RemoteConnection,
        raw_input: &str,
    ) -> Result<bool> {
        let Some(mut pending) = self.pending_ask_user.take() else {
            return Ok(false);
        };
        let outcome = apply_ask_user_input(&mut pending, raw_input);
        self.apply_ask_user_outcome(pending, outcome, remote)
            .await?;
        Ok(true)
    }

    /// React to the outcome of an answer attempt, keeping the prompt armed
    /// until every question is answered.
    async fn apply_ask_user_outcome(
        &mut self,
        pending: PendingAskUser,
        outcome: AskUserOutcome,
        remote: &mut RemoteConnection,
    ) -> Result<()> {
        match outcome {
            AskUserOutcome::Rejected(hint) => {
                self.pending_ask_user = Some(pending);
                self.set_status_notice(hint);
            }
            AskUserOutcome::Advanced => {
                let index = pending.index;
                let message = render_question(&pending.questions, index);
                if !message.is_empty() {
                    self.push_display_message(DisplayMessage::system(message));
                }
                self.set_status_notice(question_status_notice(&pending.questions, index));
                self.pending_ask_user = Some(pending);
            }
            AskUserOutcome::Finished(answers) => {
                let summary = summarize_answers(&pending.questions, &answers);
                let request_id = pending.request_id;
                match remote.send_ask_user_response(&request_id, answers).await {
                    Ok(()) => {
                        self.push_display_message(DisplayMessage::system(summary));
                        self.set_status_notice("Answer sent");
                    }
                    Err(error) => {
                        self.push_display_message(DisplayMessage::error(format!(
                            "Failed to send answer: {error}"
                        )));
                        self.set_status_notice("Answer not sent");
                    }
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use jcode_message_types::ask_user::AskUserOption;

    use super::*;

    fn option(id: &str, label: &str) -> AskUserOption {
        AskUserOption {
            id: id.to_string(),
            label: label.to_string(),
        }
    }

    fn question(text: &str, options: Vec<AskUserOption>, multi_select: bool) -> AskUserQuestion {
        AskUserQuestion {
            question: text.to_string(),
            options,
            multi_select,
        }
    }

    fn pending(questions: Vec<AskUserQuestion>) -> PendingAskUser {
        PendingAskUser {
            request_id: "req-1".to_string(),
            questions,
            answers: Vec::new(),
            index: 0,
            cursor: 0,
            toggled: Vec::new(),
            write_in: String::new(),
            write_in_caret: 0,
            drafts: Vec::new(),
        }
    }

    fn three_options(text: &str, multi_select: bool) -> AskUserQuestion {
        question(
            text,
            vec![
                option("a", "Alpha"),
                option("b", "Beta"),
                option("c", "Gamma"),
            ],
            multi_select,
        )
    }

    #[test]
    fn single_select_by_number_records_option_id() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        let outcome = apply_ask_user_input(&mut pending, "2");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![AskUserAnswer {
                selected_option_ids: vec!["b".to_string()],
                ..Default::default()
            }])
        );
    }

    #[test]
    fn single_select_takes_first_number_only() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        let outcome = apply_ask_user_input(&mut pending, "3 1");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![AskUserAnswer {
                selected_option_ids: vec!["c".to_string()],
                ..Default::default()
            }])
        );
    }

    #[test]
    fn multi_select_numbers_return_ids_in_option_order() {
        let mut pending = pending(vec![three_options("Pick many", true)]);
        let outcome = apply_ask_user_input(&mut pending, "3, 1 3");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![AskUserAnswer {
                selected_option_ids: vec!["a".to_string(), "c".to_string()],
                ..Default::default()
            }])
        );
    }

    #[test]
    fn write_in_is_allowed_when_options_exist() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        let outcome = apply_ask_user_input(&mut pending, "something custom");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![AskUserAnswer {
                write_in: "something custom".to_string(),
                ..Default::default()
            }])
        );
    }

    #[test]
    fn free_form_answer_used_when_question_has_no_options() {
        let mut pending = pending(vec![question("Describe it", Vec::new(), false)]);
        let outcome = apply_ask_user_input(&mut pending, "  plain text  ");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![AskUserAnswer {
                write_in: "plain text".to_string(),
                ..Default::default()
            }])
        );
    }

    #[test]
    fn cancel_skips_current_and_remaining_questions() {
        let mut pending = pending(vec![
            three_options("First", false),
            three_options("Second", true),
            question("Third", Vec::new(), false),
        ]);
        assert_eq!(
            apply_ask_user_input(&mut pending, "1"),
            AskUserOutcome::Advanced
        );
        let outcome = apply_ask_user_input(&mut pending, "/cancel");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![
                AskUserAnswer {
                    selected_option_ids: vec!["a".to_string()],
                    ..Default::default()
                },
                AskUserAnswer {
                    skipped: true,
                    ..Default::default()
                },
                AskUserAnswer {
                    skipped: true,
                    ..Default::default()
                },
            ])
        );
        assert!(pending.answers.is_empty());
    }

    #[test]
    fn cancel_on_first_question_skips_everything() {
        let mut pending = pending(vec![
            three_options("First", false),
            question("Second", Vec::new(), false),
        ]);
        let outcome = apply_ask_user_input(&mut pending, "/cancel");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![
                AskUserAnswer {
                    skipped: true,
                    ..Default::default()
                },
                AskUserAnswer {
                    skipped: true,
                    ..Default::default()
                },
            ])
        );
    }

    #[test]
    fn out_of_range_number_re_arms_same_question() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        let outcome = apply_ask_user_input(&mut pending, "7");
        let AskUserOutcome::Rejected(hint) = outcome else {
            panic!("expected rejection, got {outcome:?}");
        };
        assert!(hint.contains("out of range"));
        assert!(hint.contains("1-3"));
        assert_eq!(pending.index, 0);
        assert!(pending.answers.is_empty());
        assert!(pending.questions.len() == 1);
    }

    #[test]
    fn empty_input_re_arms_same_question() {
        let mut pending = pending(vec![question("Describe it", Vec::new(), false)]);
        let outcome = apply_ask_user_input(&mut pending, "   ");
        assert!(matches!(outcome, AskUserOutcome::Rejected(_)));
        assert_eq!(pending.index, 0);
        assert!(pending.answers.is_empty());
    }

    #[test]
    fn advances_through_questions_producing_one_answer_each_in_order() {
        let mut pending = pending(vec![
            three_options("First", false),
            three_options("Second", true),
            question("Third", Vec::new(), false),
        ]);
        assert_eq!(
            apply_ask_user_input(&mut pending, "2"),
            AskUserOutcome::Advanced
        );
        assert_eq!(pending.index, 1);
        assert_eq!(
            apply_ask_user_input(&mut pending, "3 2"),
            AskUserOutcome::Advanced
        );
        assert_eq!(pending.index, 2);
        let outcome = apply_ask_user_input(&mut pending, "final words");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![
                AskUserAnswer {
                    selected_option_ids: vec!["b".to_string()],
                    ..Default::default()
                },
                AskUserAnswer {
                    selected_option_ids: vec!["b".to_string(), "c".to_string()],
                    ..Default::default()
                },
                AskUserAnswer {
                    write_in: "final words".to_string(),
                    ..Default::default()
                },
            ])
        );
    }

    #[test]
    fn render_question_numbers_options_and_marks_multi_select() {
        let questions = vec![
            three_options("Pick one", false),
            three_options("Pick many", true),
            question("Describe it", Vec::new(), false),
        ];
        assert_eq!(
            render_question(&questions, 0),
            "Q1/3: Pick one\n  1. Alpha\n  2. Beta\n  3. Gamma"
        );
        assert!(render_question(&questions, 1).starts_with("Q2/3: Pick many [multi-select]"));
        assert_eq!(
            render_question(&questions, 2),
            "Q3/3: Describe it\n  (free-form answer)"
        );
    }

    #[test]
    fn status_notice_explains_how_to_answer() {
        let questions = vec![three_options("Pick one", false)];
        let notice = question_status_notice(&questions, 0);
        assert!(notice.starts_with("Q1/1: "));
        assert!(notice.contains("type an option number (1-3)"));
        assert!(notice.contains("/cancel"));

        let multi = vec![three_options("Pick many", true)];
        assert!(question_status_notice(&multi, 0).contains("separated by commas or spaces (1-3)"));

        let free = vec![question("Describe it", Vec::new(), false)];
        assert!(question_status_notice(&free, 0).contains("type your answer"));
    }

    #[test]
    fn summarize_answers_uses_labels_write_ins_and_skipped() {
        let questions = vec![
            three_options("First", false),
            three_options("Second", true),
            question("Third", Vec::new(), false),
        ];
        let answers = vec![
            AskUserAnswer {
                selected_option_ids: vec!["b".to_string()],
                write_in: String::new(),
                skipped: false,
            },
            AskUserAnswer {
                selected_option_ids: vec!["a".to_string(), "c".to_string()],
                write_in: "plus more".to_string(),
                skipped: false,
            },
            AskUserAnswer {
                skipped: true,
                ..Default::default()
            },
        ];
        let summary = summarize_answers(&questions, &answers);
        assert!(summary.contains("Q1: First -> Beta"));
        assert!(summary.contains("Q2: Second -> Alpha, Gamma / plus more"));
        assert!(summary.contains("Q3: Third -> skipped"));
    }

    #[test]
    fn cursor_moves_over_options_and_the_write_in_row() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        pending.move_cursor(1);
        assert_eq!(pending.cursor, 1);
        pending.move_cursor(1);
        assert_eq!(pending.cursor, 2);
        pending.move_cursor(1);
        assert_eq!(pending.cursor, 3);
        assert!(pending.on_write_in_row());
        pending.move_cursor(1);
        assert_eq!(pending.cursor, 0);
        pending.move_cursor(-1);
        assert_eq!(pending.cursor, 3);
        assert!(pending.on_write_in_row());
    }

    #[test]
    fn cursor_stays_put_without_options() {
        let mut pending = pending(vec![question("Describe it", Vec::new(), false)]);
        pending.move_cursor(1);
        assert_eq!(pending.cursor, 0);
        assert_eq!(pending.option_count(), 0);
        assert!(pending.on_write_in_row());
    }

    #[test]
    fn enter_selects_the_highlighted_option() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        pending.move_cursor(1);
        assert_eq!(
            submit_highlighted(&mut pending),
            AskUserOutcome::Finished(vec![AskUserAnswer {
                selected_option_ids: vec!["b".to_string()],
                ..Default::default()
            }])
        );
    }

    #[test]
    fn space_toggles_only_multi_select_options() {
        let mut single = pending(vec![three_options("Pick one", false)]);
        assert!(!single.toggle_cursor());
        assert!(single.toggled.is_empty());

        let mut multi = pending(vec![three_options("Pick many", true)]);
        assert!(multi.toggle_cursor());
        multi.move_cursor(2);
        assert!(multi.toggle_cursor());
        assert_eq!(multi.toggled, vec![0, 2]);
        multi.move_cursor(-2);
        assert!(multi.toggle_cursor());
        assert_eq!(multi.toggled, vec![2]);
    }

    #[test]
    fn multi_select_enter_requires_a_toggle_then_sends_toggled_ids() {
        let mut pending = pending(vec![three_options("Pick many", true)]);
        let outcome = submit_highlighted(&mut pending);
        let AskUserOutcome::Rejected(hint) = outcome else {
            panic!("expected rejection, got {outcome:?}");
        };
        assert!(hint.contains("Space"));
        assert_eq!(pending.index, 0);

        pending.toggle_cursor();
        pending.move_cursor(2);
        pending.toggle_cursor();
        assert_eq!(
            submit_highlighted(&mut pending),
            AskUserOutcome::Finished(vec![AskUserAnswer {
                selected_option_ids: vec!["a".to_string(), "c".to_string()],
                ..Default::default()
            }])
        );
    }

    #[test]
    fn highlight_submit_rejects_free_form_questions() {
        let mut pending = pending(vec![question("Describe it", Vec::new(), false)]);
        let outcome = submit_highlighted(&mut pending);
        let AskUserOutcome::Rejected(hint) = outcome else {
            panic!("expected rejection, got {outcome:?}");
        };
        assert!(hint.contains("type your answer"));
        assert_eq!(pending.index, 0);
    }

    #[test]
    fn escape_skips_only_the_current_question() {
        let mut pending = pending(vec![
            three_options("First", false),
            three_options("Second", false),
        ]);
        assert_eq!(skip_current(&mut pending), AskUserOutcome::Advanced);
        assert_eq!(pending.index, 1);
        assert!(pending.answers[0].skipped);
        assert_eq!(
            submit_highlighted(&mut pending),
            AskUserOutcome::Finished(vec![
                AskUserAnswer {
                    skipped: true,
                    ..Default::default()
                },
                AskUserAnswer {
                    selected_option_ids: vec!["a".to_string()],
                    ..Default::default()
                },
            ])
        );
    }

    #[test]
    fn advancing_resets_cursor_and_toggles() {
        let mut pending = pending(vec![
            three_options("First", true),
            three_options("Second", true),
        ]);
        pending.move_cursor(2);
        pending.toggle_cursor();
        assert_eq!(submit_highlighted(&mut pending), AskUserOutcome::Advanced);
        assert_eq!(pending.index, 1);
        assert_eq!(pending.cursor, 0);
        assert!(pending.toggled.is_empty());
    }

    #[test]
    fn rewind_returns_to_the_previous_question_and_drops_its_answer() {
        let mut pending = pending(vec![
            three_options("First", false),
            three_options("Second", false),
        ]);
        assert!(!pending.rewind());
        pending.move_cursor(1);
        assert_eq!(submit_highlighted(&mut pending), AskUserOutcome::Advanced);
        pending.move_cursor(2);
        assert!(pending.rewind());
        assert_eq!(pending.index, 0);
        assert!(pending.answers.is_empty());
        // Stepping back restores where the cursor was, and the first question
        // can still be answered differently.
        assert_eq!(pending.cursor, 1);
        pending.cursor = 2;
        assert_eq!(submit_highlighted(&mut pending), AskUserOutcome::Advanced);
        assert_eq!(
            submit_highlighted(&mut pending),
            AskUserOutcome::Finished(vec![
                AskUserAnswer {
                    selected_option_ids: vec!["c".to_string()],
                    ..Default::default()
                },
                AskUserAnswer {
                    selected_option_ids: vec!["c".to_string()],
                    ..Default::default()
                },
            ])
        );
    }

    #[test]
    fn prompt_view_marks_cursor_and_toggled_rows() {
        let mut pending = pending(vec![
            three_options("Pick many", true),
            question("Describe it", Vec::new(), false),
        ]);
        pending.move_cursor(1);
        pending.toggle_cursor();
        pending.move_cursor(1);
        pending.toggle_cursor();
        pending.move_cursor(-1);

        let view = pending.prompt_view(false).expect("prompt view");
        assert_eq!(view.index, 0);
        assert_eq!(view.total, 2);
        assert_eq!(view.question, "Pick many");
        assert!(view.multi_select);
        assert!(!view.has_typed_answer);
        assert_eq!(
            view.options,
            vec![
                AskUserPromptOption {
                    label: "Alpha".to_string(),
                    selected: false,
                    cursor: false,
                },
                AskUserPromptOption {
                    label: "Beta".to_string(),
                    selected: true,
                    cursor: true,
                },
                AskUserPromptOption {
                    label: "Gamma".to_string(),
                    selected: true,
                    cursor: false,
                },
            ]
        );
    }

    #[test]
    fn prompt_view_is_none_when_every_question_is_answered() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        assert!(matches!(
            submit_highlighted(&mut pending),
            AskUserOutcome::Finished(_)
        ));
        assert!(pending.prompt_view(false).is_none());
    }

    #[test]
    fn write_in_row_is_always_reachable_from_the_arrow_keys() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        for _ in 0..3 {
            pending.move_cursor(1);
        }
        assert!(pending.on_write_in_row());
        let view = pending.prompt_view(false).expect("prompt view");
        assert!(view.write_in_highlight);
        assert!(view.write_in_text.is_empty());
        assert_eq!(view.write_in_caret, 0);
        assert!(view.options.iter().all(|option| !option.cursor));
    }

    #[test]
    fn enter_on_the_write_in_row_keeps_the_prompt_armed() {
        let question = three_options("Pick one", false);
        let mut pending = pending(vec![question]);
        pending.move_cursor(3);
        let outcome = submit_highlighted(&mut pending);
        let AskUserOutcome::Rejected(hint) = outcome else {
            panic!("expected rejection, got {outcome:?}");
        };
        assert!(hint.contains("type your answer"));
        assert_eq!(pending.index, 0);
        assert!(pending.on_write_in_row());
    }

    #[test]
    fn typed_numbers_on_the_write_in_row_stay_literal() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        pending.move_cursor(3);
        let outcome = apply_ask_user_input(&mut pending, "2");
        assert_eq!(
            outcome,
            AskUserOutcome::Finished(vec![AskUserAnswer {
                write_in: "2".to_string(),
                ..Default::default()
            }])
        );
    }

    #[test]
    fn space_does_not_toggle_on_the_write_in_row() {
        let mut pending = pending(vec![three_options("Pick many", true)]);
        pending.move_cursor(3);
        assert!(pending.on_write_in_row());
        assert!(!pending.toggle_cursor());
        assert!(pending.toggled.is_empty());
    }

    #[test]
    fn typing_moves_the_highlight_to_the_write_in_row() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        pending.push_write_in('h');
        pending.push_write_in('i');
        assert!(pending.on_write_in_row());
        assert_eq!(pending.write_in, "hi");
        assert_eq!(pending.write_in_caret, 2);
        assert!(pending.has_write_in());
        let view = pending.prompt_view(false).expect("prompt view");
        assert!(view.write_in_highlight);
        assert_eq!(view.write_in_text, "hi");
        assert_eq!(view.write_in_caret, 2);
    }

    #[test]
    fn write_in_edits_handle_caret_moves_and_deletes() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        for c in "abcd".chars() {
            pending.push_write_in(c);
        }
        assert!(pending.caret_left());
        assert!(pending.caret_left());
        assert_eq!(pending.write_in_caret, 2);
        assert!(pending.delete_write_in());
        assert_eq!(pending.write_in, "abd");
        assert!(pending.backspace_write_in());
        assert_eq!(pending.write_in, "ad");
        assert_eq!(pending.write_in_caret, 1);
        assert!(pending.caret_right());
        assert!(!pending.caret_right());
        assert!(!pending.delete_write_in());
        while pending.backspace_write_in() {}
        assert!(!pending.backspace_write_in());
        assert!(!pending.has_write_in());
    }

    #[test]
    fn inline_write_in_answer_is_recorded_on_submit() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        for c in "mysql".chars() {
            pending.push_write_in(c);
        }
        assert_eq!(
            submit_write_in(&mut pending),
            AskUserOutcome::Finished(vec![AskUserAnswer {
                write_in: "mysql".to_string(),
                ..Default::default()
            }])
        );
    }

    #[test]
    fn inline_write_in_combines_toggled_options_on_multi_select() {
        let mut pending = pending(vec![three_options("Pick many", true)]);
        pending.move_cursor(2);
        assert!(pending.toggle_cursor());
        for c in "and more".chars() {
            pending.push_write_in(c);
        }
        assert_eq!(
            submit_write_in(&mut pending),
            AskUserOutcome::Finished(vec![AskUserAnswer {
                selected_option_ids: vec!["c".to_string()],
                write_in: "and more".to_string(),
                ..Default::default()
            }])
        );
    }

    #[test]
    fn inline_cancel_skips_current_and_remaining_questions() {
        let mut pending = pending(vec![
            three_options("First", false),
            question("Second", Vec::new(), false),
        ]);
        for c in "/cancel".chars() {
            pending.push_write_in(c);
        }
        assert_eq!(
            submit_write_in(&mut pending),
            AskUserOutcome::Finished(vec![
                AskUserAnswer {
                    skipped: true,
                    ..Default::default()
                },
                AskUserAnswer {
                    skipped: true,
                    ..Default::default()
                },
            ])
        );
    }

    #[test]
    fn empty_inline_write_in_keeps_the_prompt_armed() {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        pending.push_write_in(' ');
        let AskUserOutcome::Rejected(hint) = submit_write_in(&mut pending) else {
            panic!("expected rejection");
        };
        assert!(hint.contains("type your answer"));
        assert_eq!(pending.index, 0);
    }

    #[test]
    fn advancing_clears_the_inline_write_in_buffer() {
        let mut pending = pending(vec![
            three_options("First", false),
            three_options("Second", false),
        ]);
        for c in "custom".chars() {
            pending.push_write_in(c);
        }
        assert_eq!(submit_write_in(&mut pending), AskUserOutcome::Advanced);
        assert!(pending.write_in.is_empty());
        assert_eq!(pending.write_in_caret, 0);
        assert_eq!(pending.cursor, 0);
    }

    fn pending_with_text(text: &str) -> PendingAskUser {
        let mut pending = pending(vec![three_options("Pick one", false)]);
        for c in text.chars() {
            pending.push_write_in(c);
        }
        pending
    }

    #[test]
    fn word_movement_walks_over_whitespace_separated_words() {
        let mut pending = pending_with_text("keep two words");
        assert!(pending.word_left());
        assert_eq!(pending.write_in_caret, "keep two ".len());
        assert!(pending.word_left());
        assert_eq!(pending.write_in_caret, "keep ".len());
        assert!(pending.word_left());
        assert_eq!(pending.write_in_caret, 0);
        assert!(!pending.word_left());
        assert!(pending.word_right());
        assert_eq!(pending.write_in_caret, "keep".len());
        assert!(pending.word_right());
        assert_eq!(pending.write_in_caret, "keep two".len());
        assert!(pending.word_right());
        assert_eq!(pending.write_in_caret, pending.write_in.len());
        assert!(!pending.word_right());
    }

    #[test]
    fn ctrl_w_deletes_the_word_before_the_caret() {
        let mut pending = pending_with_text("keep two words");
        assert!(pending.delete_word_backward());
        assert_eq!(pending.write_in, "keep two ");
        assert_eq!(pending.write_in_caret, "keep two ".len());
        assert!(pending.delete_word_backward());
        assert_eq!(pending.write_in, "keep ");
        assert!(pending.delete_word_backward());
        assert_eq!(pending.write_in, "");
        assert_eq!(pending.write_in_caret, 0);
        assert!(!pending.delete_word_backward());
    }

    #[test]
    fn alt_d_deletes_the_word_after_the_caret() {
        let mut pending = pending_with_text("drop one word here");
        pending.write_in_caret = 0;
        assert!(pending.delete_word_forward());
        assert_eq!(pending.write_in, " one word here");
        assert_eq!(pending.write_in_caret, 0);
        assert!(pending.delete_word_forward());
        assert_eq!(pending.write_in, " word here");
        pending.write_in_caret = pending.write_in.len();
        assert!(!pending.delete_word_forward());
    }

    #[test]
    fn ctrl_u_and_ctrl_k_kill_to_the_edges() {
        let mut pending = pending_with_text("keep middle tail");
        pending.write_in_caret = "keep middle".len();
        assert!(pending.delete_to_end());
        assert_eq!(pending.write_in, "keep middle");
        assert_eq!(pending.write_in_caret, "keep middle".len());
        assert!(!pending.delete_to_end());
        pending.write_in_caret = "keep".len();
        assert!(pending.delete_to_start());
        assert_eq!(pending.write_in, " middle");
        assert_eq!(pending.write_in_caret, 0);
        assert!(!pending.delete_to_start());
    }

    #[test]
    fn ctrl_t_transposes_the_characters_around_the_caret() {
        let mut pending = pending_with_text("ab");
        assert!(pending.transpose_chars());
        assert_eq!(pending.write_in, "ba");
        assert_eq!(pending.write_in_caret, 2);
        pending.write_in_caret = 1;
        assert!(pending.transpose_chars());
        assert_eq!(pending.write_in, "ab");
        pending.write_in.clear();
        pending.write_in_caret = 0;
        assert!(!pending.transpose_chars());
    }

    #[test]
    fn readline_movement_is_unicode_safe() {
        let mut pending = pending_with_text("héllo wörld");
        assert!(pending.word_left());
        assert_eq!(pending.write_in_caret, "héllo ".len());
        assert!(pending.delete_word_backward());
        assert_eq!(pending.write_in, "wörld");
        assert!(pending.word_right());
        assert_eq!(pending.write_in_caret, pending.write_in.len());
        pending.push_write_in('!');
        assert_eq!(pending.write_in, "wörld!");
    }

    #[test]
    fn stepping_between_questions_keeps_each_draft() {
        let mut pending = pending(vec![
            three_options("First", false),
            three_options("Second", false),
        ]);
        for c in "first answer".chars() {
            pending.push_write_in(c);
        }
        assert_eq!(submit_write_in(&mut pending), AskUserOutcome::Advanced);
        assert!(pending.write_in.is_empty());
        for c in "second answer".chars() {
            pending.push_write_in(c);
        }
        assert!(pending.rewind());
        assert_eq!(pending.index, 0);
        assert_eq!(pending.write_in, "first answer");
        assert_eq!(pending.write_in_caret, "first answer".len());
        assert!(pending.on_write_in_row());
        // Advancing again brings the second question's draft back.
        assert_eq!(submit_write_in(&mut pending), AskUserOutcome::Advanced);
        assert_eq!(pending.write_in, "second answer");
        assert_eq!(pending.write_in_caret, "second answer".len());
    }

    #[test]
    fn toggled_options_are_kept_per_question() {
        let mut pending = pending(vec![
            three_options("First", true),
            three_options("Second", true),
        ]);
        pending.move_cursor(1);
        assert!(pending.toggle_cursor());
        assert_eq!(submit_highlighted(&mut pending), AskUserOutcome::Advanced);
        assert!(pending.toggled.is_empty());
        pending.move_cursor(2);
        assert!(pending.toggle_cursor());
        assert!(pending.rewind());
        assert_eq!(pending.toggled, vec![1]);
        assert_eq!(pending.cursor, 1);
    }

    #[test]
    fn ctrl_backspace_deletes_the_word_before_the_caret() {
        let mut pending = pending_with_text("drop two words");
        assert!(pending.apply_readline_chord(KeyCode::Backspace, KeyModifiers::CONTROL));
        assert_eq!(pending.write_in, "drop two ");
        assert!(pending.on_write_in_row());
        assert!(pending.apply_readline_chord(KeyCode::Backspace, KeyModifiers::ALT));
        assert_eq!(pending.write_in, "drop ");
        // Ctrl+Delete (and Alt+D) delete the word ahead instead.
        assert!(pending.apply_readline_chord(KeyCode::Delete, KeyModifiers::CONTROL));
        assert_eq!(pending.write_in, "drop ");
        assert_eq!(pending.write_in_caret, 5);
        pending.write_in_caret = 0;
        assert!(pending.apply_readline_chord(KeyCode::Delete, KeyModifiers::CONTROL));
        assert_eq!(pending.write_in, " ");
    }
}
