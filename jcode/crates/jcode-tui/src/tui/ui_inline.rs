use super::*;
use ratatui::widgets::{Block, BorderType, Borders, Paragraph};
use unicode_width::UnicodeWidthStr;

fn inline_view_display_width(text: &str) -> usize {
    UnicodeWidthStr::width(text)
}

pub(super) fn inline_ui_height(app: &dyn TuiState) -> u16 {
    if let Some(prompt) = app.ask_user_prompt() {
        return ask_user_prompt_height(&prompt);
    }
    match app.inline_ui_state() {
        Some(crate::tui::InlineUiStateRef::Interactive(picker)) => {
            // Model choices replace the command suggestions, without reflowing chat.
            if picker.kind == crate::tui::PickerKind::Model {
                return 0;
            }
            let visible_rows = picker.filtered.len() as u16;
            let rows_needed = visible_rows + 1 + 2; // header + rounded border
            rows_needed.min(20)
        }
        Some(crate::tui::InlineUiStateRef::View(view)) => {
            let visible_rows = view.lines.len().max(1) as u16;
            let rows_needed = visible_rows + 1 + 2; // header + rounded border
            rows_needed.min(10)
        }
        None => 0,
    }
}

pub(super) fn draw_inline_ui(frame: &mut Frame, app: &dyn TuiState, area: Rect) {
    if let Some(prompt) = app.ask_user_prompt() {
        draw_ask_user_prompt(frame, &prompt, area);
        return;
    }
    match app.inline_ui_state() {
        Some(crate::tui::InlineUiStateRef::Interactive(picker))
            if picker.kind != crate::tui::PickerKind::Model =>
        {
            super::inline_interactive_ui::draw_inline_interactive(frame, app, area)
        }
        Some(crate::tui::InlineUiStateRef::View(view)) => draw_inline_view(frame, app, view, area),
        _ => {}
    }
}

fn draw_inline_view(
    frame: &mut Frame,
    app: &dyn TuiState,
    view: &crate::tui::InlineViewState,
    area: Rect,
) {
    let height = area.height as usize;
    let width = area.width as usize;
    if height <= 2 || width <= 2 {
        return;
    }

    let mut content_width = inline_view_display_width(view.title.as_str());
    if let Some(status) = view.status.as_ref() {
        content_width = content_width.max(inline_view_display_width(status.as_str()) + 2);
    }
    for line in &view.lines {
        content_width = content_width.max(inline_view_display_width(line.as_str()));
    }
    let content_width = content_width.min(width.saturating_sub(2)).max(1);
    let outer_width = content_width.saturating_add(2).min(width);
    let horizontal_offset = if app.centered_mode() {
        area.width.saturating_sub(outer_width as u16) / 2
    } else {
        0
    };
    let render_area = Rect {
        x: area.x + horizontal_offset,
        y: area.y,
        width: outer_width as u16,
        height: area.height,
    };

    let block = Block::default()
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::default().fg(rgb(85, 85, 110)))
        .style(Style::default().bg(rgb(18, 18, 26)));
    frame.render_widget(block.clone(), render_area);

    let inner = block.inner(render_area);
    if inner.height == 0 || inner.width == 0 {
        return;
    }

    let mut lines: Vec<Line> = Vec::new();
    let mut header_spans = vec![Span::styled(
        view.title.clone(),
        Style::default().fg(Color::White).bold(),
    )];
    if let Some(status) = view.status.as_ref() {
        header_spans.push(Span::styled(
            format!("  {}", status),
            Style::default().fg(dim_color()).italic(),
        ));
    }
    lines.push(Line::from(header_spans));

    for line in &view.lines {
        lines.push(Line::from(Span::styled(
            line.clone(),
            Style::default().fg(rgb(200, 200, 220)),
        )));
    }

    frame.render_widget(Paragraph::new(lines), inner);
}

/// Rows the `ask_user` prompt needs: header + question + one row per option +
/// the write-in row, framed by the rounded border.
fn ask_user_prompt_height(prompt: &crate::tui::app::ask_user::AskUserPromptView) -> u16 {
    let rows_needed = prompt.options.len() as u16 + 5;
    rows_needed.min(20)
}

fn draw_ask_user_prompt(
    frame: &mut Frame,
    prompt: &crate::tui::app::ask_user::AskUserPromptView,
    area: Rect,
) {
    if area.height <= 2 || area.width <= 4 {
        return;
    }

    let block = Block::default()
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::default().fg(rgb(120, 140, 190)))
        .style(Style::default().bg(rgb(18, 18, 26)));
    frame.render_widget(block.clone(), area);

    let inner = block.inner(area);
    if inner.height == 0 || inner.width == 0 {
        return;
    }

    let hint = if prompt.has_typed_answer {
        "Enter sends your typed answer"
    } else if prompt.write_in_cursor {
        "type your answer · Enter sends it · Esc skip"
    } else if prompt.multi_select {
        "↑↓ move · Space toggle · Enter submit · Esc skip"
    } else if prompt.options.is_empty() {
        "type your answer · /cancel skips"
    } else {
        "↑↓ move · Enter select · ↓ to type your own · Esc skip"
    };
    let mut lines = vec![Line::from(vec![
        Span::styled(
            format!("Ask user {}/{}", prompt.index + 1, prompt.total),
            Style::default().fg(Color::White).bold(),
        ),
        Span::styled(
            format!("  {}", hint),
            Style::default().fg(dim_color()).italic(),
        ),
    ])];

    let marker = if prompt.multi_select {
        " [multi-select]"
    } else {
        ""
    };
    lines.push(Line::from(Span::styled(
        format!("{}{}", prompt.question, marker),
        Style::default().fg(rgb(200, 200, 220)),
    )));

    for (option_index, option) in prompt.options.iter().enumerate() {
        let prefix = if option.cursor { "❯ " } else { "  " };
        let checkbox = if prompt.multi_select {
            if option.selected { "[x] " } else { "[ ] " }
        } else {
            ""
        };
        let text = format!(
            "{}{}{}. {}",
            prefix,
            checkbox,
            option_index + 1,
            option.label
        );
        let style = if option.cursor {
            Style::default().fg(rgb(140, 220, 255)).bold()
        } else if option.selected {
            Style::default().fg(rgb(180, 230, 180))
        } else {
            Style::default().fg(rgb(200, 200, 220))
        };
        lines.push(Line::from(Span::styled(text, style)));
    }

    let write_in_prefix = if prompt.write_in_cursor { "❯ " } else { "  " };
    let write_in_style = if prompt.write_in_cursor {
        Style::default().fg(rgb(140, 220, 255)).bold()
    } else {
        Style::default().fg(rgb(150, 150, 175))
    };
    lines.push(Line::from(Span::styled(
        format!("{}✎ Type your own answer", write_in_prefix),
        write_in_style,
    )));

    frame.render_widget(Paragraph::new(lines), inner);
}

#[cfg(test)]
mod ask_user_prompt_tests {
    use super::*;
    use crate::tui::app::ask_user::{AskUserPromptOption, AskUserPromptView};
    use ratatui::{Terminal, backend::TestBackend};

    fn option(label: &str, selected: bool, cursor: bool) -> AskUserPromptOption {
        AskUserPromptOption {
            label: label.to_string(),
            selected,
            cursor,
        }
    }

    fn render_prompt(prompt: &AskUserPromptView, width: u16, height: u16) -> Vec<String> {
        let mut terminal = Terminal::new(TestBackend::new(width, height)).unwrap();
        terminal
            .draw(|frame| draw_ask_user_prompt(frame, prompt, frame.area()))
            .unwrap();
        let buf = terminal.backend().buffer();
        (0..height)
            .map(|y| (0..width).map(|x| buf[(x, y)].symbol()).collect())
            .collect()
    }

    #[test]
    fn prompt_box_renders_header_question_and_cursor_option() {
        let prompt = AskUserPromptView {
            index: 0,
            total: 2,
            question: "Which database?".to_string(),
            multi_select: false,
            options: vec![
                option("Postgres", false, false),
                option("SQLite", true, true),
                option("DuckDB", false, false),
            ],
            write_in_cursor: false,
            has_typed_answer: false,
        };
        assert_eq!(ask_user_prompt_height(&prompt), 8);
        let rows = render_prompt(&prompt, 60, 8);
        let joined = rows.join("\n");
        assert!(rows[0].starts_with('╭'), "{joined}");
        assert!(rows[7].starts_with('╰'), "{joined}");
        assert!(rows[1].contains("Ask user 1/2"), "{joined}");
        assert!(rows[1].contains("Enter select"), "{joined}");
        assert!(rows[2].contains("Which database?"), "{joined}");
        assert!(rows[3].contains("  1. Postgres"), "{joined}");
        assert!(rows[4].contains("❯ 2. SQLite"), "{joined}");
        assert!(!rows[3].contains('❯'), "{joined}");
        assert!(rows[5].contains("  3. DuckDB"), "{joined}");
        assert!(rows[6].contains("  ✎ Type your own answer"), "{joined}");
        assert!(!joined.contains("[x]"), "single select has no checkboxes");
    }

    #[test]
    fn write_in_row_can_take_the_highlight() {
        let prompt = AskUserPromptView {
            index: 0,
            total: 1,
            question: "Which database?".to_string(),
            multi_select: false,
            options: vec![option("Postgres", false, false)],
            write_in_cursor: true,
            has_typed_answer: false,
        };
        assert_eq!(ask_user_prompt_height(&prompt), 6);
        let rows = render_prompt(&prompt, 70, 6);
        let joined = rows.join("\n");
        assert!(rows[1].contains("type your answer"), "{joined}");
        assert!(rows[3].contains("  1. Postgres"), "{joined}");
        assert!(!rows[3].contains('❯'), "{joined}");
        assert!(rows[4].contains("❯ ✎ Type your own answer"), "{joined}");
        assert!(rows[5].starts_with('╰'), "{joined}");
    }

    #[test]
    fn multi_select_prompt_shows_checkboxes_and_toggle_hint() {
        let prompt = AskUserPromptView {
            index: 1,
            total: 2,
            question: "Which features?".to_string(),
            multi_select: true,
            options: vec![
                option("Auth", true, false),
                option("Billing", false, false),
                option("Search", true, true),
            ],
            write_in_cursor: false,
            has_typed_answer: false,
        };
        let rows = render_prompt(&prompt, 70, 8);
        let joined = rows.join("\n");
        assert!(rows[1].contains("Ask user 2/2"), "{joined}");
        assert!(rows[1].contains("Space toggle"), "{joined}");
        assert!(rows[2].contains("[multi-select]"), "{joined}");
        assert!(rows[3].contains("[x] 1. Auth"), "{joined}");
        assert!(rows[4].contains("[ ] 2. Billing"), "{joined}");
        assert!(rows[5].contains("❯ [x] 3. Search"), "{joined}");
    }

    #[test]
    fn typed_answer_hint_replaces_the_option_hint() {
        let prompt = AskUserPromptView {
            index: 0,
            total: 1,
            question: "Describe it".to_string(),
            multi_select: false,
            options: Vec::new(),
            write_in_cursor: true,
            has_typed_answer: true,
        };
        let rows = render_prompt(&prompt, 60, 5);
        assert!(
            rows[1].contains("Enter sends your typed answer"),
            "{rows:?}"
        );
        assert!(rows[2].contains("Describe it"), "{rows:?}");
    }
}
