//! Named shapes for the proving reader. Expected values are written by hand from what the dialog
//! draws and from the stop each rule makes (src/proof.rs head); the old-Swift differential
//! (tests/ownerparity/run.sh) is the bulk check, this keeps the shapes pinned without it.
use tally_owner_dialog::{proof, Proof, Row, Skip, Stage};

const RULE: &str = "────────────────────────────────────────────";
const TO: &str = "albert6@bigdata.com.tw";
const CLIP: &str = include_str!("../../../../tests/supervisor/fixtures/owner-dialog-altscreen-clip-2026-12-09.txt");

struct Ask<'a> {
    source: &'a str,
    label: &'a str,
    login: &'a str,
    cursor: usize,
    change_login: bool,
    note: Option<&'a str>,
}

impl Default for Ask<'_> {
    fn default() -> Self {
        Ask { source: "another account", label: "Logged in as  ", login: TO, cursor: 0, change_login: true, note: None }
    }
}

impl Ask<'_> {
    fn screen(&self) -> String {
        let mut rows = vec!["Exit Claude Code".to_string()];
        if self.change_login {
            rows.push("Change login".into());
        }
        if self.note.is_none() {
            rows.push(format!("Copy to {} and continue", self.login));
        }
        let rows: Vec<String> =
            rows.iter().enumerate().map(|(i, r)| if i == self.cursor { format!("  ❯ {r}") } else { format!("    {r}") }).collect();
        let mut lines = vec![
            "⏺ Done.".to_string(), RULE.into(), "  This session belongs to another account".into(), "".into(),
            format!("  Started as    {}", self.source), format!("  {}{}", self.label, self.login),
        ];
        lines.extend(self.note.map(|n| format!("  {n}")));
        lines.extend(rows);
        lines.extend(["".into(), "  Enter to confirm · Esc to exit".into()]);
        lines.join("\n")
    }
}

fn confirm(go_back_first: bool, cursor: usize) -> String {
    let mut rows = ["Continue", "Go Back"];
    if go_back_first {
        rows.reverse();
    }
    let rows: Vec<String> = rows.iter().enumerate().map(|(i, r)| format!("{}{r}", if i == cursor { "  ❯ " } else { "    " })).collect();
    let mut lines = vec![
        "⏺ Done.".to_string(), RULE.into(), format!("  Copy this session to {TO}?"), "".into(),
        "  Continuing this conversation in a new account shares its history, including the files that Claude".into(),
        "  read, with that account.".into(), "".into(),
    ];
    lines.extend(rows);
    lines.extend(["".into(), "  Enter to confirm · Esc to cancel".into()]);
    lines.join("\n")
}

fn ask_ok(rows: &[Row], cursor: Row) -> Result<Proof, Skip> {
    Ok(Proof { stage: Stage::Ask, rows: rows.to_vec(), cursor })
}

#[test]
fn the_ask_stage_is_proved_for_the_move_it_was_drawn_for() {
    let all = [Row::Exit, Row::Login, Row::Copy];
    assert_eq!(proof(&Ask::default().screen(), TO, None), ask_ok(&all, Row::Exit));
    assert_eq!(proof(&Ask::default().screen(), TO, Some("albert@example.com")), ask_ok(&all, Row::Exit));
    assert_eq!(proof(&Ask { source: "albert@example.com", ..Ask::default() }.screen(), TO, Some("albert@example.com")), ask_ok(&all, Row::Exit));
    assert_eq!(proof(&Ask { cursor: 2, ..Ask::default() }.screen(), TO, None), ask_ok(&all, Row::Copy));
    assert_eq!(proof(&Ask { label: "Using         ", change_login: false, ..Ask::default() }.screen(), TO, None), ask_ok(&[Row::Exit, Row::Copy], Row::Exit));
}

#[test]
fn the_confirmation_is_proved_in_either_order() {
    let ok = |rows: &[Row], cursor| Ok(Proof { stage: Stage::Confirm, rows: rows.to_vec(), cursor });
    assert_eq!(proof(&confirm(false, 1), TO, None), ok(&[Row::Confirm, Row::Back], Row::Back));
    assert_eq!(proof(&confirm(true, 0), TO, None), ok(&[Row::Back, Row::Confirm], Row::Back));
}

#[test]
fn every_stop_has_its_reason() {
    assert_eq!(proof(&Ask { login: "other@x.example", ..Ask::default() }.screen(), TO, None), Err(Skip::Target));
    assert_eq!(proof(&Ask { source: "someone@else.example", ..Ask::default() }.screen(), TO, Some("albert@example.com")), Err(Skip::Source));
    assert_eq!(proof(&Ask::default().screen(), "", None), Err(Skip::Target));
    assert_eq!(proof("⏺ Done.\n  nothing here", TO, None), Err(Skip::NotDialog));
    let kept = "This session has held a conversation from an organization whose policy disables using it outside that organization, so it can\u{2019}t be copied.";
    assert_eq!(proof(&Ask { note: Some(kept), ..Ask::default() }.screen(), TO, None), Err(Skip::NoCopy));
    // Two rows carry the cursor: nothing says which one Return picks.
    let two = Ask::default().screen().replace("    Change login", "  ❯ Change login");
    assert_eq!(proof(&two, TO, None), Err(Skip::Cursor));
    // A word the layout does not draw, after the footer.
    assert_eq!(proof(&format!("{}\n  one more line", Ask::default().screen()), TO, None), Err(Skip::Shape));
    // The confirmation for another account.
    assert_eq!(proof(&confirm(false, 1), "other@x.example", None), Err(Skip::Target));
}

#[test]
fn a_cut_line_that_is_as_wide_as_the_widest_is_a_stop() {
    // tmux 3.6a cut the alternate screen to 44 columns instead of wrapping it: `Started as` then holds
    // the cut `albert.long.name@example.com`, and that line is as wide as the rule above it (R3).
    let from = "albert.long.name@example.com";
    assert_eq!(proof(CLIP, "a6@example.com.tw", Some(from)), Err(Skip::Source));
    assert_eq!(proof(CLIP.trim(), "a6@example.com.tw", Some(from)), Err(Skip::Source));
    // The same dialog drawn whole, with the placeholder as its source, is proved.
    assert_eq!(proof(&Ask { login: "a6@example.com.tw", ..Ask::default() }.screen(), "a6@example.com.tw", Some(from)),
               ask_ok(&[Row::Exit, Row::Login, Row::Copy], Row::Exit));
}

/// The confirmation carries the address mid-line (a `?` follows it), so it is the stage where a
/// non-ASCII address can be proved at all; the ask stage ends its lines with it and stops (R3).
fn confirm_for(address: &str) -> String {
    confirm(false, 1).replace(TO, address)
}

#[test]
fn a_character_is_not_a_char_and_case_is_folded_scalar_by_scalar() {
    let ok = || Ok(Proof { stage: Stage::Confirm, rows: vec![Row::Confirm, Row::Back], cursor: Row::Back });
    // Whitespace is packed out and a capital sigma folds to the medial sigma wherever it stands;
    // `str::to_lowercase` would make the lone `to` end in a final sigma and miss the screen's.
    assert_eq!(proof(&confirm_for("\u{3b1} \u{3a3}@x.example"), "\u{3b1}\u{3a3}@x.example", None), ok());
    // NFD and NFC spellings of one address are one address.
    assert_eq!(proof(&confirm_for("cafe\u{301}@x.example"), "caf\u{e9}@x.example", None), ok());
    // A dotted capital I folds to `i` and a combining dot; a Kelvin sign to `k`.
    assert_eq!(proof(&confirm_for("\u{130}stanbul@x.example"), "i\u{307}stanbul@x.example", None), ok());
    assert_eq!(proof(&confirm_for("\u{212a}@x.example"), "k@x.example", None), ok());
    // A combining mark on the screen only makes a different address.
    assert_eq!(proof(&confirm_for("albert\u{301}@x.example"), "albert@x.example", None), Err(Skip::Target));
    // The ask stage ends its lines with the address: on a non-ASCII line that is a stop.
    let ask = Ask { login: "caf\u{e9}@x.example", ..Ask::default() }.screen();
    assert_eq!(proof(&ask, "caf\u{e9}@x.example", None), Err(Skip::Target));
}
