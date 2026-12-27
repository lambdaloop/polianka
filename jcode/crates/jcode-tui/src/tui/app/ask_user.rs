//! Interactive prompt flow for the `ask_user` tool.
//!
//! The server sends structured questions on a `StdinRequest`; while one is
//! pending every composer submission is consumed as an answer instead of being
//! forwarded to the agent. The parsing/advance step is pure so it can be
//! unit-tested without a live connection.

use crate::tui::backend::RemoteConnection;
use anyhow::Result;
use jcode_message_types::ask_user::{AskUserAnswer, AskUserQuestion};
use jcode_tui_messages::DisplayMessage;

use super::App;

/// Escape hatch that skips the current question and every remaining one.
const CANCEL_COMMAND: &str = "/cancel";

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

    let answer = if current.options.is_empty() {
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
    if pending.answers.len() > pending.index {
        pending.answers[pending.index] = answer;
    } else {
        pending.answers.push(answer);
    }
    pending.index += 1;
    if pending.index < pending.questions.len() {
        AskUserOutcome::Advanced
    } else {
        AskUserOutcome::Finished(std::mem::take(&mut pending.answers))
    }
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
        return format!("type your answer, or {} to skip", CANCEL_COMMAND);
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
        });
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
        match apply_ask_user_input(&mut pending, raw_input) {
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
        Ok(true)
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
}
