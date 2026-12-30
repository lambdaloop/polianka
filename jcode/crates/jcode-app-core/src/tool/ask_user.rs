//! Interactive question prompt for decisions only the user can make.
//!
//! Modeled on Antigravity's `ask_question` tool: the model sends one or more
//! questions, each with optional multiple-choice options and a multi-select
//! flag, and the interactive client renders a prompt. Selecting an option and
//! typing a free-form answer are both allowed, and a question can be skipped.
//!
//! The prompt travels over the existing stdin-request channel
//! ([`StdinInputRequest::questions`]); the client answers with JSON-encoded
//! [`AskUserAnswer`]s on the response channel.
use super::{StdinInputRequest, Tool, ToolContext, ToolOutput};
use anyhow::Result;
use async_trait::async_trait;
use jcode_message_types::ask_user::{AskUserAnswer, AskUserOption, AskUserQuestion};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};

/// Registry key for this tool.
pub(super) const ASK_USER_TOOL_NAME: &str = "ask_user";

/// Hub-provided equivalent. When a hub registers this tool, the built-in
/// `ask_user` is hidden so the model never sees two competing question tools.
pub(super) const HUB_ASK_TOOL_NAME: &str = "hub_ask";

/// Reply the server sends when the attached client cannot render question
/// prompts (it never advertised `supports_ask_user`), so the tool fails fast
/// instead of waiting for an answer that can never arrive.
pub(crate) const ASK_USER_UNSUPPORTED_REPLY: &str = "ask_user_unsupported";

static REQUEST_COUNTER: AtomicU64 = AtomicU64::new(1);

pub(super) struct AskUserTool;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    questions: Vec<QuestionInput>,
    #[serde(rename = "intent")]
    _intent: Option<String>,
    #[serde(rename = "accept_large_output")]
    _accept_large_output: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct QuestionInput {
    question: String,
    #[serde(default)]
    options: Vec<OptionInput>,
    #[serde(default, alias = "is_multi_select")]
    multi_select: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OptionInput {
    #[serde(default)]
    id: Option<String>,
    label: String,
}

/// Normalize one tool question, filling in stable option ids when the model
/// left them out so a client can answer with either the id or the label.
fn to_question(input: QuestionInput, index: usize) -> Result<AskUserQuestion> {
    let question = input.question.trim().to_string();
    anyhow::ensure!(
        !question.is_empty(),
        "ask_user question {} must not be empty",
        index + 1
    );
    let mut options = Vec::with_capacity(input.options.len());
    for (option_index, option) in input.options.into_iter().enumerate() {
        let label = option.label.trim().to_string();
        anyhow::ensure!(
            !label.is_empty(),
            "ask_user question {} option {} must not be empty",
            index + 1,
            option_index + 1
        );
        let id = option
            .id
            .map(|id| id.trim().to_string())
            .filter(|id| !id.is_empty())
            .unwrap_or_else(|| (option_index + 1).to_string());
        options.push(AskUserOption { id, label });
    }
    let multi_select = input.multi_select;
    anyhow::ensure!(
        !(multi_select && options.is_empty()),
        "ask_user question {} is multi-select without options",
        index + 1
    );
    Ok(AskUserQuestion {
        question,
        options,
        multi_select,
    })
}

/// Plain-text prompt shown by clients that only render the legacy `prompt`
/// field. Interactive clients with structured question support ignore it.
fn prompt_text(questions: &[AskUserQuestion]) -> String {
    let mut text = String::new();
    for (index, question) in questions.iter().enumerate() {
        if index > 0 {
            text.push('\n');
        }
        if questions.len() > 1 {
            text.push_str(&format!("Q{}/{}: ", index + 1, questions.len()));
        }
        text.push_str(&question.question);
        for (option_index, option) in question.options.iter().enumerate() {
            text.push_str(&format!("\n  {}. {}", option_index + 1, option.label));
        }
    }
    text
}

/// Render the user's answers for the model: one block per question, with the
/// chosen option labels or the free-form text.
fn format_answers(questions: &[AskUserQuestion], answers: &[AskUserAnswer]) -> String {
    let mut out = String::from("User answered:");
    for (index, question) in questions.iter().enumerate() {
        out.push_str(&format!("\n{}. {}", index + 1, question.question));
        let answer = answers.get(index);
        let Some(answer) = answer else {
            out.push_str("\n   answer: (no answer)");
            continue;
        };
        if answer.skipped {
            out.push_str("\n   answer: (skipped)");
            continue;
        }
        if !answer.selected_option_ids.is_empty() {
            let labels: Vec<String> = answer
                .selected_option_ids
                .iter()
                .map(|id| {
                    question
                        .options
                        .iter()
                        .find(|option| option.id == *id || option.label == *id)
                        .map(|option| option.label.clone())
                        .unwrap_or_else(|| id.clone())
                })
                .collect();
            out.push_str(&format!("\n   answer: {}", labels.join(", ")));
        }
        let write_in = answer.write_in.trim();
        if !write_in.is_empty() {
            if answer.selected_option_ids.is_empty() {
                out.push_str(&format!("\n   answer: {write_in}"));
            } else {
                out.push_str(&format!("\n   note: {write_in}"));
            }
        }
        if answer.selected_option_ids.is_empty() && write_in.is_empty() {
            out.push_str("\n   answer: (skipped)");
        }
    }
    out
}

fn next_request_id(session_id: &str) -> String {
    let counter = REQUEST_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("ask-user-{session_id}-{counter}")
}

#[async_trait]
impl Tool for AskUserTool {
    fn name(&self) -> &str {
        ASK_USER_TOOL_NAME
    }

    fn background_policy(&self) -> jcode_tool_core::BackgroundPolicy {
        jcode_tool_core::BackgroundPolicy::Never
    }

    fn description(&self) -> &str {
        "Ask the user questions and wait for the answers."
    }

    fn parameters_schema(&self) -> Value {
        json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "questions": {
                    "type": "array",
                    "minItems": 1,
                    "description": "Questions to ask the user. Use only when blocked on a decision, preference, or missing detail only they can supply, and the answer changes what you do next. Batch related questions into one call.",
                    "items": {
                        "type": "object",
                        "additionalProperties": false,
                        "properties": {
                            "question": {"type": "string", "description": "The question to ask the user."},
                            "options": {
                                "type": "array",
                                "description": "Choices offered for this question. Leave empty for a free-form question; the user can always pick options or type their own answer.",
                                "items": {
                                    "type": "object",
                                    "additionalProperties": false,
                                    "properties": {
                                        "id": {"type": "string", "description": "Stable short identifier for the option."},
                                        "label": {"type": "string", "description": "Short option text shown to the user."}
                                    },
                                    "required": ["label"]
                                }
                            },
                            "multi_select": {"type": "boolean", "description": "Allow picking more than one option. Defaults to false."}
                        },
                        "required": ["question"]
                    }
                },
                "intent": super::intent_schema_property()
            },
            "required": ["questions"]
        })
    }

    async fn execute(&self, input: Value, ctx: ToolContext) -> Result<ToolOutput> {
        let input: Input = serde_json::from_value(input)?;
        anyhow::ensure!(
            !input.questions.is_empty(),
            "ask_user requires at least one question"
        );
        let questions = input
            .questions
            .into_iter()
            .enumerate()
            .map(|(index, question)| to_question(question, index))
            .collect::<Result<Vec<_>>>()?;

        let Some(tx) = ctx.stdin_request_tx.clone() else {
            anyhow::bail!(
                "ask_user needs an interactive client to answer questions, and none is attached. Ask the user in your final message instead."
            );
        };
        let (response_tx, response_rx) = tokio::sync::oneshot::channel();
        let request = StdinInputRequest {
            request_id: next_request_id(&ctx.session_id),
            prompt: prompt_text(&questions),
            is_password: false,
            questions: questions.clone(),
            response_tx,
        };
        tx.send(request).map_err(|_| {
            anyhow::anyhow!(
                "the interactive client disconnected before the question could be shown"
            )
        })?;

        let reply = response_rx.await.map_err(|_| {
            anyhow::anyhow!(
                "the question prompt was closed without an answer; ask the user again or continue with your best assumption"
            )
        })?;
        anyhow::ensure!(
            reply != ASK_USER_UNSUPPORTED_REPLY,
            "the connected client cannot show interactive questions. Ask the user in your final message instead."
        );
        let answers: Vec<AskUserAnswer> = serde_json::from_str(&reply).map_err(|err| {
            anyhow::anyhow!("could not read the user's answer ({err}); raw reply: {reply}")
        })?;
        Ok(ToolOutput::new(format_answers(&questions, &answers)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tool::ToolExecutionMode;

    fn context(tx: Option<tokio::sync::mpsc::UnboundedSender<StdinInputRequest>>) -> ToolContext {
        ToolContext {
            session_id: "ask-user-test".into(),
            message_id: "msg".into(),
            tool_call_id: "call".into(),
            working_dir: None,
            stdin_request_tx: tx,
            graceful_shutdown_signal: None,
            execution_mode: ToolExecutionMode::AgentTurn,
            execution_control: Default::default(),
        }
    }

    #[tokio::test]
    async fn ask_user_round_trips_structured_answers() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let run = tokio::spawn({
            let ctx = context(Some(tx));
            async move {
                AskUserTool
                    .execute(
                        json!({
                            "questions": [
                                {"question": "Which database?", "options": [
                                    {"id": "pg", "label": "Postgres"},
                                    {"id": "sqlite", "label": "SQLite"}
                                ]},
                                {"question": "Which features?", "multi_select": true, "options": [
                                    {"label": "Auth"},
                                    {"label": "Billing"}
                                ]},
                                {"question": "Anything else?"}
                            ],
                            "intent": "Ask the user"
                        }),
                        ctx,
                    )
                    .await
            }
        });
        let request = rx.recv().await.unwrap();
        assert!(!request.is_password);
        assert_eq!(request.questions.len(), 3);
        assert_eq!(request.questions[0].options[1].id, "sqlite");
        // Options without explicit ids get positional ids.
        assert_eq!(request.questions[1].options[0].id, "1");
        assert!(request.questions[1].multi_select);
        assert!(request.prompt.contains("1. Postgres"));

        let answers = vec![
            AskUserAnswer {
                selected_option_ids: vec!["pg".into()],
                write_in: String::new(),
                skipped: false,
            },
            AskUserAnswer {
                selected_option_ids: vec!["1".into(), "2".into()],
                write_in: String::new(),
                skipped: false,
            },
            AskUserAnswer {
                selected_option_ids: Vec::new(),
                write_in: "use the existing schema".into(),
                skipped: false,
            },
        ];
        request
            .response_tx
            .send(serde_json::to_string(&answers).unwrap())
            .unwrap();
        let output = run.await.unwrap().unwrap();
        assert!(output.output.contains("answer: Postgres"));
        assert!(output.output.contains("answer: Auth, Billing"));
        assert!(output.output.contains("answer: use the existing schema"));
    }

    #[tokio::test]
    async fn ask_user_marks_skipped_questions() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let run = tokio::spawn({
            let ctx = context(Some(tx));
            async move {
                AskUserTool
                    .execute(json!({"questions": [{"question": "Proceed?"}]}), ctx)
                    .await
            }
        });
        let request = rx.recv().await.unwrap();
        request
            .response_tx
            .send(
                serde_json::to_string(&[AskUserAnswer {
                    selected_option_ids: Vec::new(),
                    write_in: String::new(),
                    skipped: true,
                }])
                .unwrap(),
            )
            .unwrap();
        let output = run.await.unwrap().unwrap();
        assert!(output.output.contains("answer: (skipped)"));
    }

    #[tokio::test]
    async fn ask_user_fails_fast_when_the_client_cannot_show_questions() {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let run = tokio::spawn({
            let ctx = context(Some(tx));
            async move {
                AskUserTool
                    .execute(json!({"questions": [{"question": "Proceed?"}]}), ctx)
                    .await
            }
        });
        let request = rx.recv().await.unwrap();
        request
            .response_tx
            .send(ASK_USER_UNSUPPORTED_REPLY.to_string())
            .unwrap();
        let error = run.await.unwrap().unwrap_err().to_string();
        assert!(
            error.contains("cannot show interactive questions"),
            "{error}"
        );
    }

    #[tokio::test]
    async fn ask_user_requires_an_interactive_client_and_valid_questions() {
        let error = AskUserTool
            .execute(
                json!({"questions": [{"question": "Proceed?"}]}),
                context(None),
            )
            .await
            .unwrap_err()
            .to_string();
        assert!(error.contains("interactive client"), "{error}");
        for input in [
            json!({"questions": []}),
            json!({"questions": [{"question": "  "}]}),
            json!({"questions": [{"question": "Pick", "options": [{"label": ""}]}]}),
            json!({"questions": [{"question": "Pick", "multi_select": true}]}),
            json!({}),
        ] {
            assert!(
                AskUserTool.execute(input, context(None)).await.is_err(),
                "expected schema rejection"
            );
        }
    }

    #[tokio::test]
    async fn ask_user_is_enabled_by_default_and_hidden_when_hub_ask_exists() {
        let registry = crate::tool::Registry::empty();
        // Standalone jcode (no polianka hub) advertises `ask_user` out of the box.
        assert!(crate::tool::Registry::base_tools(&registry.skills).contains_key("ask_user"));
        registry.set_ask_user_enabled(true).await;
        let names = registry.tool_names().await;
        assert!(names.contains(&"ask_user".to_string()));

        // A hub-supplied question tool wins: the built-in is hidden from the
        // model and refuses to run so both never answer the same prompt.
        registry
            .register(
                HUB_ASK_TOOL_NAME.into(),
                std::sync::Arc::new(super::super::user_response::UserResponseTool),
            )
            .await;
        let defs = registry.definitions(None).await;
        assert!(defs.iter().all(|def| def.name != "ask_user"));
        let error = registry
            .execute(
                "ask_user",
                json!({"questions": [{"question": "Proceed?"}]}),
                context(None),
            )
            .await
            .unwrap_err()
            .to_string();
        assert!(error.contains("hub_ask"), "{error}");

        let _ = registry.unregister(HUB_ASK_TOOL_NAME).await;
        let defs = registry.definitions(None).await;
        assert!(defs.iter().any(|def| def.name == "ask_user"));

        registry.set_ask_user_enabled(false).await;
        assert!(registry.definitions(None).await.is_empty());
    }
}
