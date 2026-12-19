//! Whether a Gemini 0.35.3 screen shows an idle, empty input box, and what the box holds after a
//! line was typed. A positive reading only: the box is found by its shape and its contents have to be
//! exactly the resting prompt (or exactly the typed line), with the idle hint on the line above the
//! footer rule. Anything else is a refusal naming what was seen instead.
//!
//! LAYOUT (recorded in `tests/fixtures/gemini-0.35.3/`), top to bottom: the transcript, the hint line
//! (`? for shortcuts`, right aligned, present only while Gemini is idle), a full-width `─` rule, a
//! status line, a full-width `▀` row, the input row(s), a full-width `▄` row, a menu if one is open
//! (`/` and `@` open one), two footer lines (the first starts `workspace (`). Only what is below the
//! LAST `─` rule counts: earlier boxes on the screen are history.
//!
//! The input rows: the first starts ` > `, a soft-wrapped line continues on rows that start with three
//! spaces, and the wrap swallows the space it broke at (`wrapped-line`). A box in shell mode starts
//! ` !`, which this code does not read.
//!
//! Named blind spots: a layout other than 0.35.3's (the version gate in `gate` keeps those out), and
//! a line with a word longer than a row (the wrap point is then not a space; `read_back` accepts a
//! break with or without one, so it still matches what was typed and nothing else).

const MIN_RULE: usize = 20;
/// The resting prompt of an empty box, as recorded, spacing included.
pub const EMPTY_PROMPT: &str = ">   Type your message or @path/to/file";
const HINT: &str = "? for shortcuts";
/// The longest line `tally send gemini` types (the same limit as a Claude or Codex send).
pub const MAX_LINE_BYTES: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Compose {
    Idle,
    /// The code names why the screen is not an idle, empty box.
    Refused(&'static str),
}

/// What the input box holds compared with the line that was typed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadBack {
    /// Exactly the resting prompt.
    Empty,
    /// Exactly the typed line.
    Whole,
    /// This many leading bytes of the typed line and nothing else.
    Prefix(usize),
    /// Something else in the box.
    Other,
    /// No box, or a box this code does not read (shell mode).
    Unreadable,
}

fn is_row(line: &str, glyph: char) -> bool {
    let t = line.trim();
    t.chars().count() >= MIN_RULE && t.chars().all(|c| c == glyph)
}

/// A numbered choice row inside a box (`│ ● 1. Allow once │`): the options of a live dialog. The
/// manifest can miss a dialog whose question it does not know; its options still show here.
fn is_option_row(line: &str) -> bool {
    let t = line.trim();
    let Some(inner) = t.strip_prefix('│').and_then(|r| r.strip_suffix('│')) else { return false };
    let inner = inner.trim().trim_start_matches(['●', '❯']).trim_start();
    let digits = inner.chars().take_while(char::is_ascii_digit).count();
    digits > 0 && inner[digits..].starts_with(". ")
}

fn last_rule(lines: &[&str]) -> Option<usize> {
    lines.iter().rposition(|l| is_row(l, '─'))
}

/// The input box under the rule at `rule`: the index of its `▄` row and the rows between its `▀` and `▄`.
fn box_after<'a>(lines: &[&'a str], rule: usize) -> Option<(usize, Vec<&'a str>)> {
    let below = &lines[rule + 1..];
    let bottom = below.iter().rposition(|l| is_row(l, '▄'))?;
    let top = below[..bottom].iter().rposition(|l| is_row(l, '▀'))?;
    Some((rule + 1 + bottom, below[top + 1..bottom].to_vec()))
}

/// The first line of the part of the screen a live dialog can be on: after the last message box (`▄`
/// row) above the last rule, or above the end of the screen when it has no rule. A dialog before it was
/// answered (the recorded `working` screen still shows a trust dialog above the message that followed
/// it), and a quotation in the history is not a dialog at all.
pub fn live_start(lines: &[&str]) -> usize {
    let end = last_rule(lines).unwrap_or(lines.len());
    lines[..end].iter().rposition(|l| is_row(l, '▄')).map_or(0, |i| i + 1)
}

pub fn judge(text: &str) -> Compose {
    let lines: Vec<&str> = text.lines().collect();
    let Some(rule) = last_rule(&lines) else { return Compose::Refused("no_composer") };
    let after_last_message = live_start(&lines);
    if lines[after_last_message..rule].iter().any(|l| is_option_row(l)) {
        return Compose::Refused("blocked");
    }
    let Some((_, rows)) = box_after(&lines, rule) else { return Compose::Refused("no_composer") };
    let input: Vec<&str> = rows.iter().map(|l| l.trim()).collect();
    match input.as_slice() {
        [] => return Compose::Refused("no_composer"),
        [only] if *only == EMPTY_PROMPT => {}
        [only] if only.starts_with('!') => return Compose::Refused("shell_mode"),
        [only] if only.starts_with('>') => return Compose::Refused("draft"),
        // Several rows: a draft that wrapped (or a box this code does not know).
        [first, ..] if first.starts_with('>') || first.starts_with('!') => return Compose::Refused("draft"),
        _ => return Compose::Refused("unreadable"),
    }
    let hint = lines[..rule].iter().rev().map(|l| l.trim()).find(|l| !l.is_empty());
    if hint == Some(HINT) {
        Compose::Idle
    } else {
        Compose::Refused("no_hint")
    }
}

/// What the input box holds, read against `sent` (the line that was typed; see `check_line`).
pub fn read_back(text: &str, sent: &str) -> ReadBack {
    let lines: Vec<&str> = text.lines().collect();
    let Some((_, rows)) = last_rule(&lines).and_then(|r| box_after(&lines, r)) else { return ReadBack::Unreadable };
    if rows.len() == 1 && rows[0].trim() == EMPTY_PROMPT {
        return ReadBack::Empty;
    }
    let content: Option<Vec<&str>> = rows.iter().enumerate().map(|(i, r)| r.trim_end().strip_prefix(if i == 0 { " > " } else { "   " })).collect();
    let Some(content) = content else { return ReadBack::Unreadable };
    let mut at = 0;
    for (i, row) in content.iter().enumerate() {
        // The wrap swallows the space it broke at.
        if i > 0 && sent[at..].starts_with(' ') {
            at += 1;
        }
        if row.is_empty() || !sent[at..].starts_with(row) {
            return ReadBack::Other;
        }
        at += row.len();
    }
    if at == sent.len() {
        ReadBack::Whole
    } else {
        ReadBack::Prefix(at)
    }
}

/// Whether a menu (`/` commands, `@` files and agents) is open under the input box. Where the footer
/// that closes the screen cannot be found, a menu is assumed: Return would select from it.
pub fn menu_open(text: &str) -> bool {
    let lines: Vec<&str> = text.lines().collect();
    let Some((bottom, _)) = last_rule(&lines).and_then(|r| box_after(&lines, r)) else { return true };
    let below = &lines[bottom + 1..];
    match below.iter().position(|l| l.trim_start().starts_with("workspace (")) {
        Some(footer) => below[..footer].iter().any(|l| !l.trim().is_empty()),
        None => true,
    }
}

/// Why `text` may not be typed as one line into the box, or Ok. Leading, trailing and doubled spaces are
/// refused because the wrap swallows a space and the read-back could then not tell them from a lost one.
pub fn check_line(text: &str) -> Result<(), &'static str> {
    if text.trim().is_empty() {
        Err("empty")
    } else if text.len() > MAX_LINE_BYTES {
        Err("too_long")
    } else if text.chars().any(char::is_control) {
        Err("control_character")
    } else if text.starts_with('!') {
        // Gemini turns a leading `!` into shell mode: the line would run as a command.
        Err("bang_prefix")
    } else if text != text.trim() || text.contains("  ") {
        Err("odd_spacing")
    } else {
        Ok(())
    }
}
