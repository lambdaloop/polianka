use unicode_width::UnicodeWidthStr;

use super::display_width::{clamp_display_col, display_col_slice_copy, line_display_width};
use super::url_regex_support::link_target_for_display_column;
use super::{CopyViewportData, CopyViewportSnapshot};

pub(super) fn copy_point_from_snapshot(
    snapshot: &CopyViewportSnapshot,
    column: u16,
    row: u16,
) -> Option<crate::tui::CopySelectionPoint> {
    let area = snapshot.content_area;
    if row < area.y
        || row >= area.y.saturating_add(area.height)
        || column < area.x
        || column >= area.x.saturating_add(area.width)
    {
        return None;
    }

    let rel_row = row.saturating_sub(area.y) as usize;
    let abs_line = snapshot.scroll.saturating_add(rel_row);
    if abs_line >= snapshot.visible_end || abs_line >= snapshot.wrapped_plain_line_count() {
        return None;
    }

    let left_margin = snapshot.left_margins.get(rel_row).copied().unwrap_or(0);
    let content_x = area.x.saturating_add(left_margin);
    let rel_col = column.saturating_sub(content_x) as usize;
    let text = snapshot.wrapped_plain_line(abs_line)?;
    let copy_start = snapshot.wrapped_copy_offset(abs_line).unwrap_or(0);
    Some(crate::tui::CopySelectionPoint {
        pane: snapshot.pane,
        abs_line,
        column: clamp_display_col(text, rel_col).max(copy_start),
    })
}

#[derive(Clone, Copy, Debug)]
struct RawSelectionPoint {
    raw_line: usize,
    column: usize,
}

/// Full copy text for a selection: the raw logical-line path first, then the
/// wrapped display-line fallback (used when a selection starts on chrome such
/// as the session header that has no raw map).
pub(super) fn copy_selection_text_any(
    snapshot: &CopyViewportSnapshot,
    start: crate::tui::CopySelectionPoint,
    end: crate::tui::CopySelectionPoint,
) -> Option<String> {
    copy_segment_text(snapshot, start, end)
}

fn copy_segment_text(
    snapshot: &CopyViewportSnapshot,
    start: crate::tui::CopySelectionPoint,
    end: crate::tui::CopySelectionPoint,
) -> Option<String> {
    copy_selection_text_from_raw_lines_base(snapshot, start, end)
        .or_else(|| copy_selection_text_from_wrapped_lines(snapshot, start, end))
}

/// Display-line copy path. Mirrors the raw path but slices wrapped lines and
/// honors per-line copy offsets that skip gutter chrome.
pub(super) fn copy_selection_text_from_wrapped_lines(
    snapshot: &CopyViewportSnapshot,
    start: crate::tui::CopySelectionPoint,
    end: crate::tui::CopySelectionPoint,
) -> Option<String> {
    let mut out = String::new();
    for abs_line in start.abs_line..=end.abs_line {
        if abs_line > start.abs_line {
            out.push('\n');
        }
        let text = snapshot.wrapped_plain_line(abs_line)?;
        let copy_start = snapshot.wrapped_copy_offset(abs_line).unwrap_or(0);
        let start_col = if abs_line == start.abs_line {
            clamp_display_col(text, start.column).max(copy_start)
        } else {
            copy_start
        };
        let end_col = if abs_line == end.abs_line {
            clamp_display_col(text, end.column).max(copy_start)
        } else {
            line_display_width(text)
        };
        if end_col < start_col {
            continue;
        }
        out.push_str(&display_col_slice_copy(text, start_col, end_col));
    }
    Some(out)
}

/// How frame chrome on one raw line is treated when it is part of a selection.
#[derive(Clone, Copy)]
enum FrameChrome {
    /// A `│ ` gutter of this display width precedes the content.
    Gutter(usize),
    /// A `┌─ label` / `└─` border row with no content of its own.
    Border,
}

/// Frame chrome for the raw lines a selection touches, keyed by raw line.
///
/// Code blocks and quotes are drawn with a `│ ` gutter and (for frames)
/// `┌─` / `└─` border rows. None of that is content, so a
/// selection copies the text inside the frame, the same text its copy badge
/// would give for the whole block.
fn frame_chrome_for_selection(
    snapshot: &CopyViewportSnapshot,
    start: crate::tui::CopySelectionPoint,
    end: crate::tui::CopySelectionPoint,
) -> Vec<(usize, FrameChrome)> {
    use jcode_tui_markdown::CopyTargetKind;
    let CopyViewportData::ChatFrame { prepared } = &snapshot.data else {
        return Vec::new();
    };
    let mut chrome = Vec::new();
    for target in prepared.copy_targets.iter() {
        let framed = match &target.kind {
            CopyTargetKind::CodeBlock { .. } => true,
            CopyTargetKind::Blockquote => false,
            CopyTargetKind::Error | CopyTargetKind::ToolOutput => continue,
        };
        let first = target.start_line.max(start.abs_line);
        let last = target.end_line.min(end.abs_line.saturating_add(1));
        for abs_line in first..last {
            let Some(map) = snapshot.wrapped_line_map(abs_line) else {
                continue;
            };
            if chrome.last().is_some_and(|(raw, _)| *raw == map.raw_line) {
                continue;
            }
            let Some(text) = snapshot.raw_plain_line(map.raw_line) else {
                continue;
            };
            let body = text.trim_start();
            let entry = if framed && (body.starts_with("┌─") || body.starts_with("└─")) {
                FrameChrome::Border
            } else {
                let mut rest = body;
                while let Some(next) = rest.strip_prefix("│ ") {
                    rest = next;
                    if framed {
                        break;
                    }
                }
                if rest == "│" {
                    rest = "";
                }
                if rest.len() == body.len() {
                    continue;
                }
                FrameChrome::Gutter(line_display_width(text) - line_display_width(rest))
            };
            chrome.push((map.raw_line, entry));
        }
    }
    chrome.sort_by_key(|(raw, _)| *raw);
    chrome
}

fn frame_chrome_at(chrome: &[(usize, FrameChrome)], raw_line: usize) -> Option<FrameChrome> {
    match chrome.binary_search_by_key(&raw_line, |(raw, _)| *raw) {
        Ok(index) => Some(chrome[index].1),
        // A missing chrome row is ordinary content, not a lookup failure.
        Err(_) => None,
    }
}

fn copy_selection_text_from_raw_lines_base(
    snapshot: &CopyViewportSnapshot,
    start: crate::tui::CopySelectionPoint,
    end: crate::tui::CopySelectionPoint,
) -> Option<String> {
    if snapshot.raw_plain_line_count() == 0 || snapshot.wrapped_line_map(start.abs_line).is_none() {
        return None;
    }

    let chrome = frame_chrome_for_selection(snapshot, start, end);
    let start = raw_selection_point(snapshot, start)?;
    let end = raw_selection_point(snapshot, end)?;
    if start.raw_line >= snapshot.raw_plain_line_count()
        || end.raw_line >= snapshot.raw_plain_line_count()
    {
        return None;
    }
    let multi_line = start.raw_line != end.raw_line;

    let selected_lines = end
        .raw_line
        .saturating_sub(start.raw_line)
        .saturating_add(1);
    let mut out = String::new();
    let mut emitted = false;
    for raw_line in start.raw_line..=end.raw_line {
        let gutter = match frame_chrome_at(&chrome, raw_line) {
            // A border row is only copied when it is all that is selected.
            Some(FrameChrome::Border) if multi_line => continue,
            Some(FrameChrome::Gutter(width)) => width,
            _ => 0,
        };
        if emitted {
            out.push('\n');
        }
        emitted = true;
        let text = snapshot.raw_plain_line(raw_line)?;
        if raw_line != start.raw_line && raw_line != end.raw_line {
            if raw_line == start.raw_line + 1 {
                out.reserve(text.len().saturating_mul(selected_lines.min(8)));
            }
            out.push_str(&display_col_slice_copy(text, gutter, line_display_width(text)));
            continue;
        }
        let line_width = line_display_width(text);
        let start_col = if raw_line == start.raw_line {
            clamp_display_col(text, start.column).max(gutter)
        } else {
            gutter
        };
        let end_col = if raw_line == end.raw_line {
            clamp_display_col(text, end.column)
        } else {
            line_width
        };

        if end_col < start_col {
            continue;
        }

        let slice = display_col_slice_copy(text, start_col, end_col);
        if raw_line == start.raw_line {
            out.reserve(slice.len().saturating_mul(selected_lines.min(8)));
        }
        out.push_str(&slice);
    }

    Some(out)
}

/// Selection metrics (character count and line count) for the raw-lines path,
/// computed without allocating the full joined selection string. Mirrors the
/// slicing in [`copy_selection_text_from_raw_lines`] exactly so the displayed
/// "N chars · M lines" matches what would actually be copied.
pub(super) fn copy_selection_metrics_from_raw_lines(
    snapshot: &CopyViewportSnapshot,
    start: crate::tui::CopySelectionPoint,
    end: crate::tui::CopySelectionPoint,
) -> Option<(usize, usize)> {
    if snapshot.raw_plain_line_count() == 0 || snapshot.wrapped_line_map(start.abs_line).is_none() {
        return None;
    }

    let chrome = frame_chrome_for_selection(snapshot, start, end);
    let start = raw_selection_point(snapshot, start)?;
    let end = raw_selection_point(snapshot, end)?;
    if start.raw_line >= snapshot.raw_plain_line_count()
        || end.raw_line >= snapshot.raw_plain_line_count()
    {
        return None;
    }
    let multi_line = start.raw_line != end.raw_line;

    let mut chars = 0usize;
    let mut lines = 0usize;
    for raw_line in start.raw_line..=end.raw_line {
        let gutter = match frame_chrome_at(&chrome, raw_line) {
            Some(FrameChrome::Border) if multi_line => continue,
            Some(FrameChrome::Gutter(width)) => width,
            _ => 0,
        };
        if lines > 0 {
            chars += 1; // the joining '\n'
        }
        lines += 1;
        let text = snapshot.raw_plain_line(raw_line)?;
        if raw_line != start.raw_line && raw_line != end.raw_line {
            chars += display_col_slice_copy(text, gutter, line_display_width(text))
                .chars()
                .count();
            continue;
        }
        let line_width = line_display_width(text);
        let start_col = if raw_line == start.raw_line {
            clamp_display_col(text, start.column).max(gutter)
        } else {
            gutter
        };
        let end_col = if raw_line == end.raw_line {
            clamp_display_col(text, end.column)
        } else {
            line_width
        };
        if end_col < start_col {
            continue;
        }
        chars += display_col_slice_copy(text, start_col, end_col).chars().count();
    }

    Some((chars, lines.max(1)))
}

pub(super) fn link_target_from_snapshot(
    snapshot: &CopyViewportSnapshot,
    point: crate::tui::CopySelectionPoint,
) -> Option<String> {
    let raw_point = raw_selection_point(snapshot, point)?;
    let raw_text = snapshot.raw_plain_line(raw_point.raw_line)?;
    link_target_for_display_column(raw_text, raw_point.column)
}

fn raw_selection_point(
    snapshot: &CopyViewportSnapshot,
    point: crate::tui::CopySelectionPoint,
) -> Option<RawSelectionPoint> {
    let wrapped_text = snapshot.wrapped_plain_line(point.abs_line)?;
    let map = snapshot.wrapped_line_map(point.abs_line)?;
    let display_copy_start = snapshot
        .wrapped_copy_offset(point.abs_line)
        .unwrap_or(0)
        .min(wrapped_text.width());
    let local_col = clamp_display_col(wrapped_text, point.column).max(display_copy_start);
    let segment_width = map.end_col.saturating_sub(map.start_col);
    Some(RawSelectionPoint {
        raw_line: map.raw_line,
        column: map.start_col
            + local_col
                .saturating_sub(display_copy_start)
                .min(segment_width),
    })
}
