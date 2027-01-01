use super::*;
use jcode_message_types::{ContentBlock, Message, Role};
use serde_json::json;

fn msg(role: Role, blocks: Vec<ContentBlock>) -> Message {
    Message {
        role,
        content: blocks.into(),
        timestamp: None,
        tool_duration_ms: None,
    }
}

fn text_block(text: &str) -> ContentBlock {
    ContentBlock::Text {
        text: text.to_string(),
        cache_control: None,
    }
}

fn tool_use(id: &str, name: &str, input: serde_json::Value) -> ContentBlock {
    ContentBlock::ToolUse {
        id: id.to_string(),
        name: name.to_string(),
        input,
        thought_signature: None,
    }
}

fn tool_result(id: &str, content: &str, is_error: bool) -> ContentBlock {
    ContentBlock::ToolResult {
        tool_use_id: id.to_string(),
        content: content.to_string(),
        is_error: if is_error { Some(true) } else { None },
    }
}

fn bash_pair(command: &str, output: &str, id: &str) -> Vec<Message> {
    vec![
        msg(
            Role::Assistant,
            vec![tool_use(id, "bash", json!({ "command": command }))],
        ),
        msg(Role::User, vec![tool_result(id, output, false)]),
    ]
}

/// A range long enough that a 3 KB prompt cap really has to truncate it.
fn long_messages() -> Vec<Message> {
    let mut messages = vec![Message::user(&"detailed exploration note ".repeat(120))];
    messages.extend(bash_pair("cargo test -p jcode-compaction-core", "exit code: 0", "c1"));
    messages
}

fn calls_with_ref(messages: &[Message]) -> String {
    extractive_fold(messages, |index| format!("m{:05}", index + 1))
}

// ---------------------------------------------------------------------------
// 4.1 Extraction renderer
// ---------------------------------------------------------------------------

#[test]
fn render_has_goal_header_and_not_lost_note() {
    let mut messages = vec![Message::user("Fix the parser bug in src/lib.rs")];
    messages.extend(bash_pair("cargo test -p jcode-compaction-core", "exit code: 0", "c1"));

    let rendered = render_fold_input(&messages, Some("Ship Phase 4 fold summaries"));
    assert!(rendered.contains("## Session goal\nShip Phase 4 fold summaries"));
    assert!(rendered.contains("Originals are not lost"));
    assert!(rendered.contains("### m00001 User"));
    assert!(rendered.contains("### m00002 Assistant"));
    assert!(rendered.contains("[Tool call `bash`: command: cargo test -p jcode-compaction-core]"));
    assert!(rendered.contains("[Tool result m00003 for `bash` (call m00002)]"));
    assert!(rendered.contains("exit code: 0"));
}

#[test]
fn render_falls_back_to_first_user_text_as_goal() {
    let messages = vec![Message::user("Rewrite the compaction prompts")];
    let rendered = render_fold_input(&messages, None);
    assert!(rendered.contains("## Session goal\nRewrite the compaction prompts"));
}

#[test]
fn render_shows_command_paths_exit_code_and_error_lines() {
    let messages = vec![
        msg(
            Role::Assistant,
            vec![tool_use(
                "c1",
                "bash",
                json!({ "command": "cargo build --manifest-path crates/jcode/Cargo.toml" }),
            )],
        ),
        msg(
            Role::User,
            vec![tool_result(
                "c1",
                "   Compiling jcode v0.1.0\nerror[E0308]: mismatched types\n  --> src/sys.rs:42:9\n   |\n42 |     ptr\n   |     --- expected `*const u8`\n\nexit code: 101\n",
                false,
            )],
        ),
    ];
    let rendered = render_fold_input(&messages, None);
    assert!(rendered.contains("call: command: cargo build --manifest-path crates/jcode/Cargo.toml"));
    assert!(rendered.contains("paths: crates/jcode/Cargo.toml"));
    assert!(rendered.contains("exit code: 101"));
    assert!(rendered.contains("error lines ("));
    assert!(rendered.contains("error[E0308]: mismatched types"));
    assert!(rendered.contains("--> src/sys.rs:42:9"));
}

#[test]
fn render_keeps_head_and_tail_lines_of_tool_output() {
    let output: String = (1..=100)
        .map(|n| format!("line {n} of the build log with something on it\n"))
        .collect();
    let content = format!("{output}exit code: 1\n");
    let messages = bash_pair("cargo test", &content, "c1");
    let rendered = render_fold_input(&messages, None);
    assert!(rendered.contains("first 40 and last 20 shown"));
    assert!(rendered.contains("  line 1 of the build log"));
    assert!(rendered.contains("  line 40 of the build log"));
    assert!(rendered.contains("  line 100 of the build log"));
    assert!(!rendered.contains("line 50 of the build log"));
    assert!(rendered.contains("lines omitted"));
}

#[test]
fn render_caps_each_tool_result_at_8kib() {
    let mut big = String::from("error: the first failure\n");
    for n in 0..400 {
        big.push_str(&format!(
            "error: failing case {n} with a long explanatory tail that repeats to grow the block\n"
        ));
    }
    big.push_str("exit code: 1\n");
    let messages = bash_pair("pytest -q tests/", &big, "c1");
    let rendered = render_fold_input(&messages, None);
    let start = rendered
        .find("[Tool result")
        .expect("rendered tool result header");
    let end = rendered[start..]
        .find("\n### ")
        .map(|offset| start + offset)
        .unwrap_or(rendered.len());
    let block = &rendered[start..end];
    assert!(
        block.len() <= TOOL_RESULT_INPUT_CAP_BYTES,
        "tool result block is {} bytes, cap is {}",
        block.len(),
        TOOL_RESULT_INPUT_CAP_BYTES
    );
    assert!(block.contains("error: the first failure"));
}

#[test]
fn render_marks_reasoning_and_quotes_first_400_chars() {
    let reasoning: String = (0..200).map(|n| format!("step{n} ")).collect();
    let messages = vec![msg(
        Role::Assistant,
        vec![
            ContentBlock::Reasoning {
                text: reasoning.clone(),
            },
            text_block("Final answer."),
        ],
    )];
    let rendered = render_fold_input(&messages, None);
    assert!(rendered.contains("[Reasoning (not a fact; may be wrong or abandoned): "));
    let expected: String = reasoning.chars().take(400).collect();
    assert!(rendered.contains(&format!("{expected}...")));
    let quoted: String = reasoning.chars().skip(400).take(20).collect();
    assert!(!rendered.contains(&quoted));
}

#[test]
fn render_collapses_images_to_markers_with_the_call() {
    let png = "A".repeat(4096);
    let messages = vec![msg(
        Role::Assistant,
        vec![
            tool_use("c1", "read", json!({ "file_path": "shots/ui.png" })),
            ContentBlock::Image {
                media_type: "image/png".to_string(),
                data: png.clone(),
            },
        ],
    )];
    let rendered = render_fold_input(&messages, None);
    assert!(rendered.contains("[Image image/png 3 KB; call was `read`: shots/ui.png]"));
    assert!(!rendered.contains("AAAAAAAA"));
}

#[test]
fn render_is_deterministic_byte_for_byte() {
    let mut messages = vec![Message::user("Diagnose the flaky test in crates/jcode/src/lib.rs")];
    messages.extend(bash_pair(
        "cargo test --profile selfdev -p jcode-compaction-core",
        "test result: FAILED. 3 passed; 1 failed\nerror: test failed\nexit code: 101\n",
        "c1",
    ));
    messages.push(msg(
        Role::Assistant,
        vec![
            tool_use(
                "c2",
                "edit",
                json!({ "file_path": "src/fold_summary.rs", "old_string": "a", "new_string": "b" }),
            ),
            ContentBlock::Reasoning {
                text: "maybe the fold budget is too small".to_string(),
            },
        ],
    ));
    messages.push(msg(
        Role::User,
        vec![tool_result("c2", "Edited lines 120-128 of src/fold_summary.rs", false)],
    ));

    let first = render_fold_input(&messages, Some("Keep fold facts"));
    let second = render_fold_input(&messages, Some("Keep fold facts"));
    assert_eq!(first, second);

    let prompt_a = build_fold_summary_prompt(&messages, Some("Keep fold facts"), 24_000);
    let prompt_b = build_fold_summary_prompt(&messages, Some("Keep fold facts"), 24_000);
    assert_eq!(prompt_a, prompt_b);
    assert_eq!(
        extractive_fold(&messages, |index| format!("m{:05}", index + 1)),
        calls_with_ref(&messages)
    );
}

// ---------------------------------------------------------------------------
// 4.1 Prompt spec
// ---------------------------------------------------------------------------

#[test]
fn system_prompt_states_the_contract() {
    let prompt = fold_summary_system_prompt();
    for needle in [
        "What must survive",
        "file paths with line numbers",
        "Decisions with their reasons",
        "exact error messages",
        "open TODOs",
        "user's goal",
        "1,200",
        "4,000",
        "Never invent",
        "Worked example",
        "output only the summary",
    ] {
        assert!(
            prompt.to_ascii_lowercase().contains(&needle.to_ascii_lowercase()),
            "system prompt is missing {needle:?}"
        );
    }
}

#[test]
fn build_prompt_pairs_range_with_instructions_under_cap() {
    let mut messages = vec![Message::user("Summarise me")];
    messages.extend(bash_pair("cargo test", "exit code: 0", "c1"));

    let prompt = build_fold_summary_prompt(&messages, None, 20_000);
    assert!(prompt.contains("## Messages"));
    assert!(prompt.contains(FOLD_SUMMARY_INSTRUCTIONS));
    assert!(prompt.len() <= 20_000);

    let capped = build_fold_summary_prompt(&long_messages(), None, 3_000);
    assert!(capped.len() <= 3_000);
    assert!(capped.contains("range truncated"));
    assert!(capped.contains(FOLD_SUMMARY_INSTRUCTIONS));

    let tiny = build_fold_summary_prompt(&messages, None, 16);
    assert!(tiny.len() <= 16);
}

// ---------------------------------------------------------------------------
// 4.2 Language-neutral validation
// ---------------------------------------------------------------------------

const GOOD_EN: &str = "The fold summary keeps src/fold_summary.rs:120 with fold_summary and 42 tests passing; decisions and open TODOs are listed for the next agent to continue the work.";
const GOOD_CJK: &str = "已修复 src/fold_summary.rs:42 的验证问题，保留路径与决策原因，下一步检查剩余测试并补充文档说明。";
const GOOD_THAI: &str = "ตรวจสอบ src/fold_summary.rs และแก้ไขปัญหาเรียบร้อยแล้ว บันทึกการตัดสินใจและรายการที่ยังค้างไว้สำหรับรอบถัดไป";

#[test]
fn validate_accepts_english_with_concrete_token() {
    assert!(validate_summary(GOOD_EN, 1000).is_ok());
}

#[test]
fn validate_accepts_unspaced_cjk_and_thai() {
    // Both are far below 120 characters, so the 40-char unspaced floor applies.
    assert!(GOOD_CJK.chars().count() < MIN_SUMMARY_CHARS);
    assert!(validate_summary(GOOD_CJK, 1000).is_ok());
    assert!(GOOD_THAI.chars().count() < MIN_SUMMARY_CHARS);
    assert!(validate_summary(GOOD_THAI, 1000).is_ok());
}

#[test]
fn validate_rejects_short_summaries_with_the_threshold() {
    let err = validate_summary("Fixed the bug in src/lib.rs:10 and added tests.", 1000)
        .expect_err("47 chars is below the 120-char floor");
    assert!(err.contains("120"), "error must state the floor: {err}");

    let short_cjk = "已修复验证问题，保留路径与决策原因，下一步检查测试。";
    assert!(short_cjk.chars().count() < MIN_SUMMARY_UNSPACED_CHARS);
    let err = validate_summary(short_cjk, 1000).expect_err("26 CJK chars is below the 40-char floor");
    assert!(err.contains("40"), "error must state the unspaced floor: {err}");
    assert!(err.contains("without spaces"), "error must explain the floor: {err}");

    let short_thai = "ตรวจสอบปัญหาและแก้ไขแล้ว บันทึกไว้";
    assert!(short_thai.chars().count() < MIN_SUMMARY_UNSPACED_CHARS);
    let err = validate_summary(short_thai, 1000).expect_err("34 Thai chars is below the floor");
    assert!(err.contains("40"), "error must state the unspaced floor: {err}");
}

#[test]
fn validate_accepts_emoji_and_rejects_vacuous_prose() {
    let with_emoji = format!("✅ {GOOD_EN} 🎉");
    assert!(validate_summary(&with_emoji, 1000).is_ok());

    let vacuous = "Everything went well and the team discussed all of the important matters at length before agreeing that the overall direction was reasonable and the work should continue as planned into the next steps.";
    let err = validate_summary(vacuous, 1000).expect_err("no concrete token anywhere");
    assert!(err.contains("concrete token"), "error must name the check: {err}");
}

#[test]
fn validate_rejects_summaries_over_40_percent_of_the_range() {
    let err = validate_summary(GOOD_EN, 100).expect_err("163 chars is over 40% of 100");
    assert!(err.contains("40%"), "error must state the ratio: {err}");
    assert!(err.contains("100"), "error must state the range size: {err}");
}

#[test]
fn validate_rejects_byte_bloat_and_placeholders() {
    let huge = format!("{GOOD_EN} {}", "padding ".repeat(9_000));
    assert!(huge.len() > MAX_SUMMARY_BYTES);
    let err = validate_summary(&huge, huge.chars().count() * 4).expect_err("over 64 KiB");
    assert!(err.contains("64 KiB"), "error must state the ceiling: {err}");

    let err = validate_summary("[fold summary of m00001-m00040]", 1000).expect_err("placeholder");
    assert!(err.contains("placeholder"), "{err}");

    let pointer = "See above for the details; nothing to report here about the work done in the previous messages.";
    let err = validate_summary(pointer, 1000).expect_err("pointer summary");
    assert!(err.contains("points at other context"), "{err}");

    assert!(validate_summary("   \n  ", 1000).is_err());
}

#[test]
fn validate_rejects_a_byte_identical_existing_summary() {
    let err = validate_summary_against(GOOD_EN, 1000, [GOOD_EN])
        .expect_err("identical summaries must be rejected");
    assert!(err.contains("byte-identical"), "{err}");

    let other = format!("{GOOD_EN} Extra: line 121.");
    assert!(validate_summary_against(&other, 1000, [GOOD_EN]).is_ok());
    // Plain `validate_summary` has no existing summaries to compare against.
    assert!(validate_summary(GOOD_EN, 1000).is_ok());
}

// ---------------------------------------------------------------------------
// 4.3 Extractive fold
// ---------------------------------------------------------------------------

#[test]
fn extractive_header_counts_and_bullets() {
    let messages = vec![
        msg(
            Role::Assistant,
            vec![tool_use(
                "c1",
                "edit",
                json!({ "file_path": "src/a.rs", "old_string": "a", "new_string": "b" }),
            )],
        ),
        msg(
            Role::User,
            vec![tool_result("c1", "Edited lines 10-12 of src/a.rs", false)],
        ),
        msg(
            Role::Assistant,
            vec![tool_use("c2", "bash", json!({ "command": "cargo test -p jcode-compaction-core" }))],
        ),
        msg(
            Role::User,
            vec![tool_result(
                "c2",
                "error[E0308]: mismatched types\n  --> src/a.rs:10:5\ntest result: FAILED. 3 passed; 2 failed; 0 ignored\n\nexit code: 101\n",
                false,
            )],
        ),
    ];

    let out = calls_with_ref(&messages);
    assert!(
        out.starts_with("[folds m00001-m00004: 4 msgs, 2 tool calls, 1 edits, 1 failed commands]"),
        "unexpected header: {}",
        out.lines().next().unwrap_or("")
    );
    assert!(out.contains("- edit src/a.rs:10-12 [m00002]"), "{out}");
    assert!(out.contains("- bash `cargo test -p jcode-compaction-core` -> exit 101 [m00004]"), "{out}");
    assert!(out.contains("- error: error[E0308]: mismatched types [m00004]"), "{out}");
    assert!(out.contains("test result: FAILED. 3 passed; 2 failed; 0 ignored"), "{out}");
    assert!(out.contains("--> src/a.rs:10:5"), "{out}");
}

#[test]
fn extractive_read_bullets_carry_line_ranges() {
    let messages = vec![
        msg(
            Role::Assistant,
            vec![tool_use("c1", "read", json!({ "file_path": "src/fold_summary.rs", "offset": 99, "limit": 40 }))],
        ),
        msg(
            Role::User,
            vec![tool_result(
                "c1",
                "100\tfn render_fold_input() {\n101\t    todo!()\n120\t}\n",
                false,
            )],
        ),
    ];
    let out = calls_with_ref(&messages);
    assert!(out.contains("- read src/fold_summary.rs:100-120 [m00002]"), "{out}");
}

#[test]
fn extractive_drops_trivial_shell_and_ranks_newest_ties() {
    let mut messages = bash_pair("ls", "a\nb\n", "c0");
    for n in 0..20 {
        messages.push(msg(
            Role::Assistant,
            vec![tool_use(
                &format!("r{n}"),
                "read",
                json!({ "file_path": format!("src/file_{n}.rs", n = n) }),
            )],
        ));
        messages.push(msg(
            Role::User,
            vec![tool_result(
                &format!("r{n}"),
                "1\tfn main() {}\n2\t// filler\n",
                false,
            )],
        ));
    }

    let out = calls_with_ref(&messages);
    assert!(!out.contains("bash `ls`"), "trivial ls call must be dropped: {out}");
    assert!(out.contains("read src/file_19.rs"), "{out}");
    // 20 reads exceed MAX_BLOCKS, so only the newest 16 (file_4..file_19) survive.
    assert!(out.contains("read src/file_4.rs"), "{out}");
    assert!(!out.contains("read src/file_0.rs"), "{out}");

    // With a tight budget, the newest equal-score reads win.
    let tight = extractive_fold_with_budget(&messages, &|index: usize| format!("m{:05}", index + 1), Some(320));
    assert!(tight.contains("read src/file_19.rs"), "{tight}");
    assert!(!tight.contains("read src/file_0.rs"), "{tight}");
    assert!(tight.len() <= 320);
}

#[test]
fn extractive_budget_is_quarter_of_range_capped() {
    assert_eq!(extractive_char_budget(1_000, true), EXTRACTIVE_MIN_BUDGET);
    assert_eq!(extractive_char_budget(1_000, false), EXTRACTIVE_MIN_BUDGET);
    assert_eq!(extractive_char_budget(0, true), EXTRACTIVE_MIN_BUDGET);
    assert_eq!(extractive_char_budget(8_000, true), 2_000.min(EXTRACTIVE_TOOL_ONLY_BUDGET));
    assert_eq!(extractive_char_budget(100_000, true), EXTRACTIVE_TOOL_ONLY_BUDGET);
    assert_eq!(extractive_char_budget(100_000, false), EXTRACTIVE_PROSE_BUDGET);
    assert_eq!(EXTRACTIVE_TOOL_ONLY_BUDGET, 1_200);
    assert!(EXTRACTIVE_MIN_BUDGET <= EXTRACTIVE_TOOL_ONLY_BUDGET);

    let messages = bash_pair(
        "cargo test -p jcode-compaction-core",
        &format!("{}\nexit code: 0\n", "ok line\n".repeat(40)),
        "c1",
    );
    let out = calls_with_ref(&messages);
    let budget = extractive_char_budget(range_char_count(&messages), range_is_tool_only(&messages));
    assert!(out.len() <= budget, "fold is {} bytes, budget {budget}", out.len());
}

#[test]
fn extractive_snippets_large_outputs_head_and_tail() {
    let content = format!(
        "HEAD line\nerror: the build broke here\n{}\nTAIL line\nexit code: 1\n",
        "x".repeat(6_000)
    );
    assert!(content.len() > LARGE_OUTPUT_CHARS);
    let messages = bash_pair("cargo build", &content, "c1");

    let out = calls_with_ref(&messages);
    assert!(out.contains("output "), "{out}");
    assert!(out.contains("HEAD line"), "{out}");
    assert!(out.contains("TAIL line"), "{out}");
    assert!(out.contains("chars omitted"), "{out}");
    assert!(!out.contains(&"x".repeat(2_000)), "snippet must stay clipped");
}

#[test]
fn extractive_fold_is_deterministic_and_uses_custom_refs() {
    let messages = bash_pair("cargo test --profile selfdev", "test result: ok. 12 passed\nexit code: 0\n", "c1");
    let first = extractive_fold(&messages, |index| format!("m{:05}", 40 + index));
    let second = extractive_fold(&messages, |index| format!("m{:05}", 40 + index));
    assert_eq!(first, second);
    assert!(first.starts_with("[folds m00040-m00041"), "{first}");
    assert!(first.contains("[m00041]"), "{first}");

    let empty = extractive_fold(&[], |index| format!("m{:05}", index));
    assert!(empty.contains("0 msgs"), "{empty}");
}

// ---------------------------------------------------------------------------
// Prose retention
// ---------------------------------------------------------------------------

#[test]
fn extractive_fold_keeps_user_requirements_and_decisions_over_tool_noise() {
    // An extractive fold has to keep the sentence a user asked for and the
    // decision with its reason even when tool output floods the range.
    let requirement = "Requirement: the sweep must stop folding prose ranges extractively.";
    let decision = "Decision: skip prose ranges in the sweep gate and let the model route own them, because an extractive bullet drops the reason.";
    let mut messages = vec![Message::user(requirement)];
    messages.push(msg(
        Role::Assistant,
        vec![text_block(decision), tool_use("c1", "bash", json!({ "command": "cargo build" }))],
    ));
    messages.push(msg(
        Role::User,
        vec![tool_result(
            "c1",
            &format!(
                "error[E0308]: mismatched types\n  --> src/a.rs:10:5\ntest result: FAILED. 1 passed; 9 failed\n{}",
                "ok line\n".repeat(200)
            ),
            false,
        )],
    ));
    // Enough tool noise to push every prose block past the block cap if prose
    // did not outrank it.
    for n in 0..30 {
        messages.extend(bash_pair(
            &format!("cargo test -p crate{n}"),
            "error[E0308]: mismatched types\nexit code: 101\n",
            &format!("t{n}"),
        ));
    }

    let out = calls_with_ref(&messages);
    assert!(
        out.contains("Requirement: the sweep must stop folding prose ranges extractively."),
        "user requirement lost: {out}"
    );
    assert!(
        out.contains("let the model route own them, because an extractive bullet drops the reason"),
        "decision with its reason lost: {out}"
    );
}

#[test]
fn prose_blocks_are_scored_above_tool_facts() {
    let mut messages = vec![Message::user("Goal: keep the fold facts.")];
    messages.extend(bash_pair(
        "cargo test -p jcode-compaction-core",
        "error[E0308]: mismatched types\nexit code: 101\n",
        "c1",
    ));
    // A tiny budget forces the ranking to choose: prose wins, so the error
    // fact is what gets dropped.
    let out = extractive_fold_with_budget(&messages, &|index: usize| format!("m{:05}", index + 1), Some(180));
    assert!(out.contains("Goal: keep the fold facts."), "{out}");
    assert!(out.len() <= 180, "{out}");
}

#[test]
fn extractive_prose_excerpt_keeps_more_than_the_old_cap() {
    let tail = "the per-call instruction keeps RETENTION_SENTENCE";
    // The tail sits past the old 220-char cap but inside the new one.
    let text = format!("Requirement: {}{tail}", "detail ".repeat(30));
    let messages = vec![Message::user(&text)];
    let out = calls_with_ref(&messages);
    assert!(out.contains(tail), "prose excerpt truncated too early: {out}");
    assert!(EXTRACTIVE_PROSE_EXCERPT_CHARS > 220);
}

// ---------------------------------------------------------------------------
// Kind rule
// ---------------------------------------------------------------------------

#[test]
fn fold_kind_rule_and_selection() {
    let tool_only = bash_pair("cargo test", "exit code: 0", "c1");
    assert!(range_is_tool_only(&tool_only));
    assert_eq!(fold_kind_for_range(&tool_only), FoldKind::Extractive);

    let mut with_prose = vec![Message::user("Please fix the build")];
    with_prose.extend(tool_only.clone());
    assert!(!range_is_tool_only(&with_prose));
    assert_eq!(fold_kind_for_range(&with_prose), FoldKind::Model);

    // Extractive is the fallback when no summarizer is available.
    assert_eq!(
        choose_fold_kind(&with_prose, None, false, false),
        FoldKind::Extractive
    );
    assert_eq!(
        choose_fold_kind(&tool_only, None, false, true),
        FoldKind::Extractive
    );
    assert_eq!(choose_fold_kind(&with_prose, None, false, true), FoldKind::Model);
    // A focus request always wants a model summary.
    assert_eq!(choose_fold_kind(&tool_only, None, true, true), FoldKind::Model);
    // An explicit override wins over the range rule.
    assert_eq!(
        choose_fold_kind(&with_prose, Some(FoldKind::Extractive), false, true),
        FoldKind::Extractive
    );
    assert_eq!(
        choose_fold_kind(&tool_only, Some(FoldKind::Model), false, true),
        FoldKind::Model
    );
}

#[test]
fn fold_kind_round_trips_through_strings() {
    assert_eq!(FoldKind::Model.as_str(), "model");
    assert_eq!(FoldKind::Extractive.as_str(), "extractive");
    assert_eq!(FoldKind::parse("model"), Some(FoldKind::Model));
    assert_eq!(FoldKind::parse("extractive"), Some(FoldKind::Extractive));
    assert_eq!(FoldKind::parse(" EXTRACTIVE "), Some(FoldKind::Extractive));
    assert_eq!(FoldKind::parse("summary"), None);
    assert_eq!(FoldKind::Model.to_string(), "model");
    assert_eq!("extractive".parse::<FoldKind>().unwrap(), FoldKind::Extractive);
    assert!("nope".parse::<FoldKind>().is_err());
}
