//! What the composer on a whole Claude Code screen says about typing into it. Used only by the cap
//! resume (B-5936): a child that has not reported what it is doing (`notReporting`) may still be
//! sitting on an empty prompt, and this is the evidence that it is. Pure text in, one word out.
//!
//! The shape it reads (Claude Code 2.1.3xx, 11 real windows of 2026-12-11): an UPPER rule that starts
//! with a run of `─` and ends with one, with the conversation's title between them when it has one; one
//! prompt line, `❯` and then a space or U+00A0; a LOWER rule that is `─` alone; then the status footer,
//! which runs from 3 to 7 lines (background task lists make it long). An empty prompt may show the
//! placeholder `Try "..."`.
//!
//! A screen proves an empty composer only when that frame is whole, nothing in the footer is the trace
//! of a menu or a dialog (an option row, `esc to cancel`, `enter to confirm`), and the footer does not say
//! a turn is running. A hint counts only when it stands on its own between the footer's `·` separators:
//! history above the frame and a background agent's name may quote the words. Everything else is a word
//! that is not `Empty`.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ComposerRead {
    /// A prompt with nothing typed after it (or only the `Try "..."` placeholder), in a whole frame.
    Empty,
    /// Something is typed after the prompt, or the frame holds more than the one prompt line.
    Draft,
    /// The screen says a turn is running (`esc to interrupt`).
    Busy,
    /// No complete composer frame: a partial screen, a menu, a dialog.
    NoComposer,
}

/// A loose bound on the footer, so a frame far above a long dialog is not taken for the composer.
const FOOTER_LINES_MAX: usize = 15;
const RULE_MIN: usize = 10;
const MENU_TRACES: [&str; 5] = ["esc to cancel", "esc to exit", "esc to close", "esc to go back", "enter to confirm"];
/// Claude Code's own example prompts, in the fixed sentences found in its 2.1.345 binary or on a real screen;
/// the `<file>` ones take one file name, the only free part. A sentence not listed reads as a draft, which
/// holds the line back instead of typing over somebody's words.
const EXAMPLES: [&str; 3] = ["fix lint errors", "fix typecheck errors", "how do I log an error?"];
const EXAMPLES_WITH_FILE: [(&str, &str); 2] = [("how does ", " work?"), ("write a test for ", "")];

/// A hint standing on its own between the `·` separators of one footer line, in any letter case.
fn has_segment(line: &str, hint: &str) -> bool {
    line.split('·').any(|s| s.trim().eq_ignore_ascii_case(hint))
}

fn is_example_prompt(text: &str) -> bool {
    let Some(inner) = text.strip_prefix("Try \"").and_then(|t| t.strip_suffix('"')) else { return false };
    EXAMPLES.contains(&inner)
        || EXAMPLES_WITH_FILE.iter().any(|(a, b)| {
            inner.strip_prefix(a).and_then(|t| t.strip_suffix(b)).is_some_and(|f| !f.is_empty() && !f.contains(char::is_whitespace))
        })
}

fn is_pure_rule(line: &str) -> bool {
    let t = line.trim();
    t.chars().count() >= RULE_MIN && t.chars().all(|c| c == '─')
}

/// The upper rule: a run of at least `RULE_MIN` `─` at the start and a `─` at the end, anything between.
fn is_upper_rule(line: &str) -> bool {
    let t = line.trim();
    t.chars().take_while(|&c| c == '─').count() >= RULE_MIN && t.ends_with('─')
}

/// An option row (`❯ 1. Yes`, `2. No`) or one of the dialog footers.
fn is_menu_trace(line: &str) -> bool {
    let t = line.trim();
    let row = t.strip_prefix('❯').map(str::trim_start).unwrap_or(t);
    let digits = row.chars().take_while(char::is_ascii_digit).count();
    (digits > 0 && row[digits..].starts_with('.'))
        || MENU_TRACES.iter().any(|m| has_segment(t, m))
        || t.split('·').any(|s| s.trim().to_lowercase().ends_with("to navigate"))
}

/// Where the frame is: the index of the upper rule and of the lower one.
fn frame(lines: &[&str]) -> Option<(usize, usize)> {
    let lower = lines.iter().rposition(|l| is_pure_rule(l))?;
    let upper = lines[..lower].iter().rposition(|l| is_upper_rule(l))?;
    Some((upper, lower))
}

pub fn read_composer(screen: &str) -> ComposerRead {
    let lines: Vec<&str> = screen.lines().collect();
    let Some((upper, lower)) = frame(&lines) else { return ComposerRead::NoComposer };
    let footer: Vec<&str> = lines[lower + 1..].iter().copied().filter(|l| !l.trim().is_empty()).collect();
    // Only the footer says a turn is running: history above the frame may quote the words (B-5936).
    if footer.iter().any(|l| has_segment(l, "esc to interrupt")) {
        return ComposerRead::Busy;
    }
    if footer.len() > FOOTER_LINES_MAX || footer.iter().any(|l| is_menu_trace(l)) {
        return ComposerRead::NoComposer;
    }
    let inside: Vec<&str> = lines[upper + 1..lower].iter().map(|l| l.trim()).filter(|l| !l.is_empty()).collect();
    match inside.as_slice() {
        [prompt] => match prompt.strip_prefix('❯') {
            Some(rest) => {
                let rest = rest.trim();
                if rest.is_empty() || is_example_prompt(rest) {
                    ComposerRead::Empty
                } else {
                    ComposerRead::Draft
                }
            }
            None => ComposerRead::NoComposer,
        },
        [] => ComposerRead::NoComposer,
        _ => ComposerRead::Draft,
    }
}

/// What two readings are compared on to say the screen has stood still: the screen down to and including
/// the lower rule, and only when the composer reads `Empty`. The footer is left out on purpose: the status
/// line and a background task clock change every second, and comparing them would never be stable.
pub fn composer_frame(screen: &str) -> Option<String> {
    if read_composer(screen) != ComposerRead::Empty {
        return None;
    }
    let lines: Vec<&str> = screen.lines().collect();
    let (_, lower) = frame(&lines)?;
    Some(lines[..=lower].join("\n"))
}

/// What a screen whose composer reads `Draft` has typed in it (the text between the two rules), or None.
/// Two readings are compared on it, so a draft that changes is told from one that stands.
pub fn composer_draft(screen: &str) -> Option<String> {
    if read_composer(screen) != ComposerRead::Draft {
        return None;
    }
    let lines: Vec<&str> = screen.lines().collect();
    let (upper, lower) = frame(&lines)?;
    Some(lines[upper + 1..lower].iter().map(|l| l.trim()).collect::<Vec<_>>().join("\n"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const RULE: &str = "────────────────────────────────────────";
    const IDLE: &str = include_str!("../../../../tests/supervisor/fixtures/menu-footer-claude-2.1.345-composer-idle-2026-12-11.txt");
    const DRAFT: &str = include_str!("../../../../tests/supervisor/fixtures/menu-footer-claude-2.1.345-composer-draft-2026-12-11.txt");
    const MODEL: &str = include_str!("../../../../tests/supervisor/fixtures/menu-footer-claude-2.1.345-model-2026-12-11.txt");
    const REWIND: &str = include_str!("../../../../tests/supervisor/fixtures/menu-footer-claude-2.1.345-rewind-2026-12-11.txt");
    const OWNER_ASK: &str = include_str!("../../../../tests/supervisor/fixtures/owner-dialog-ask-claude-2.1.341-2026-12-11.txt");
    const OWNER_CONFIRM: &str = include_str!("../../../../tests/supervisor/fixtures/owner-dialog-confirm-claude-2.1.345-2026-12-11.txt");

    fn screen(inside: &[&str], footer: &[&str]) -> String {
        let mut v = vec!["⏺ earlier output", "", RULE];
        v.extend_from_slice(inside);
        v.push(RULE);
        v.extend_from_slice(footer);
        v.join("\n")
    }

    #[test]
    fn the_real_screens_of_2_1_345() {
        // expected words come from what each screen is, not from the reader
        assert_eq!(read_composer(IDLE), ComposerRead::Empty);
        assert_eq!(read_composer(DRAFT), ComposerRead::Draft);
        for (name, s) in [("model", MODEL), ("rewind", REWIND), ("owner ask", OWNER_ASK), ("owner confirm", OWNER_CONFIRM)] {
            assert_ne!(read_composer(s), ComposerRead::Empty, "{name}");
            assert_eq!(read_composer(s), ComposerRead::NoComposer, "{name}");
        }
    }

    #[test]
    fn empty_prompt_in_a_whole_frame() {
        assert_eq!(read_composer(&screen(&["❯ "], &["  ⏵⏵ auto mode on (shift+tab to cycle)"])), ComposerRead::Empty);
        assert_eq!(read_composer(&screen(&["❯"], &[])), ComposerRead::Empty);
    }

    #[test]
    fn a_titled_upper_rule_and_a_no_break_space_after_the_prompt() {
        let upper = format!("{RULE} 修正登入流程，順便清理 (draft) ─");
        let s = ["⏺ done".to_string(), upper, "❯\u{a0}".to_string(), RULE.to_string(), "  ⏵⏵ auto".to_string()].join("\n");
        assert_eq!(read_composer(&s), ComposerRead::Empty);
        let typed = s.replace("❯\u{a0}", "❯\u{a0}hello");
        assert_eq!(read_composer(&typed), ComposerRead::Draft);
    }

    #[test]
    fn a_long_footer_is_still_the_composer() {
        let footer = ["  …/proj  main* | Opus 5.5", "  ✦ Tally · acct", "  ⏵⏵ bypass permissions on", "  background: 3 tasks", "  · build 0:12", "  · tests 1:40", "  · lint 0:03"];
        assert_eq!(read_composer(&screen(&["❯ "], &footer)), ComposerRead::Empty);
    }

    #[test]
    fn the_placeholder_is_empty_but_other_text_is_a_draft() {
        assert_eq!(read_composer(&screen(&["❯ Try \"how does <filepath> work?\""], &[])), ComposerRead::Empty);
        assert_eq!(read_composer(&screen(&["❯ Try this instead"], &[])), ComposerRead::Draft);
        assert_eq!(read_composer(&screen(&["❯ fix the"], &[])), ComposerRead::Draft);
        assert_eq!(read_composer(&screen(&["❯ ", "  more"], &[])), ComposerRead::Draft);
    }

    #[test]
    fn a_quoted_draft_that_looks_like_the_placeholder_is_a_draft() {
        // the real idle screen with the placeholder swapped for words somebody pasted (B-5936)
        let typed = IDLE.replace("how does <filepath> work?", "enable verbose logging");
        assert_eq!(read_composer(&typed), ComposerRead::Draft);
        assert_eq!(composer_frame(&typed), None);
        assert_eq!(composer_draft(&typed).as_deref(), Some("❯\u{a0}Try \"enable verbose logging\""));
        assert_eq!(composer_draft(IDLE), None);
        for example in ["fix lint errors", "fix typecheck errors", "how do I log an error?", "how does Supervisor.swift work?", "write a test for main.rs"] {
            let s = IDLE.replace("how does <filepath> work?", example);
            assert_eq!(read_composer(&s), ComposerRead::Empty, "{example}");
        }
        for typed in ["refactor the login flow", "write a test for the login flow", "how does the login work?", "how does  work?"] {
            let s = IDLE.replace("how does <filepath> work?", typed);
            assert_eq!(read_composer(&s), ComposerRead::Draft, "{typed}");
        }
    }

    #[test]
    fn history_that_quotes_the_busy_words_is_not_a_running_turn() {
        let quoted = format!("⏺ 畫面上有 Esc to interrupt 這行就算忙碌\n{IDLE}");
        assert_eq!(read_composer(&quoted), ComposerRead::Empty);
        assert!(composer_frame(&quoted).is_some());
        let running = IDLE.replace("⏵⏵ bypass permissions on (shift+tab to cycle) · ctrl+t to show tasks",
            "⏵⏵ bypass permissions on · 17 background tasks · esc to interrupt · ctrl+t to hide tasks · ↓ to manage");
        assert_ne!(running, IDLE);
        assert_eq!(read_composer(&running), ComposerRead::Busy);
        assert_eq!(composer_frame(&running), None);
        // a background agent whose NAME holds the words is not the hint standing on its own
        let named = format!("{IDLE}\n  ◯ executor  查 esc to interrupt 誤判\n  ◯ review  Esc to cancel 誤判");
        assert_eq!(read_composer(&named), ComposerRead::Empty);
    }

    #[test]
    fn a_running_turn_is_busy_even_with_an_empty_prompt() {
        let s = screen(&["❯ "], &["  ⏵⏵ auto mode on · esc to interrupt · ctrl+t to show tasks"]);
        assert_eq!(read_composer(&s), ComposerRead::Busy);
        assert_eq!(read_composer(&screen(&["❯ "], &["  ⏵⏵ auto mode on · ESC TO INTERRUPT"])), ComposerRead::Busy);
    }

    #[test]
    fn half_drawn_frames_and_menus_are_no_composer() {
        assert_eq!(read_composer(&format!("{RULE}\n❯ ")), ComposerRead::NoComposer);
        assert_eq!(read_composer(&format!("{RULE}\n  ❯ 1. Yes\n    2. No\n\n  Esc to cancel")), ComposerRead::NoComposer);
        assert_eq!(read_composer("────\n❯ \n────"), ComposerRead::NoComposer);
        assert_eq!(read_composer(""), ComposerRead::NoComposer);
        assert_eq!(read_composer(&screen(&["  1. Yes"], &[])), ComposerRead::NoComposer);
    }

    #[test]
    fn an_old_composer_far_above_a_dialog_is_not_the_composer() {
        let s = format!("{}\nPermission request\n  ❯ 1. Yes\n    2. No\n\n\n  Esc to cancel", screen(&["❯ "], &[]));
        assert_eq!(read_composer(&s), ComposerRead::NoComposer);
        // a dialog that is short, and whose only trace is its footer
        assert_eq!(read_composer(&screen(&["❯ "], &["  enter to confirm · esc to cancel"])), ComposerRead::NoComposer);
    }

    #[test]
    fn stability_compares_down_to_the_lower_rule_and_not_the_footer() {
        let a = screen(&["❯ "], &["  status 0:01", "  task 0:12"]);
        let b = screen(&["❯ "], &["  status 0:02", "  task 0:13", "  extra line"]);
        assert_eq!(composer_frame(&a), composer_frame(&b));
        assert!(composer_frame(&a).is_some());
        let moved = a.replace("earlier output", "later output");
        assert_ne!(composer_frame(&a), composer_frame(&moved));
        assert_eq!(composer_frame(&screen(&["❯ typed"], &[])), None);
    }
}
