//! The dialog as the real Claude Code binary drew it (B-5936). Captured with `tmux capture-pane -p`
//! from 2.1.341 (ask stage) and 2.1.345 (confirm stage), the account address swapped for
//! `me@example.test`. From 2.1.341 the footers are lower case (`enter to confirm · esc to exit`); 2.1.340
//! drew `Enter to confirm · Esc to exit`, which is what every other screen in this crate's tests has.
//! The lenient reader missed the lower case ask footer, so no window on 2.1.341 or later was ever seen
//! standing on the dialog and nothing was pressed (input.log 2026-12-11 01:36Z, pid 65724).
use tally_owner_dialog::{proof, stage, Row, Stage};

const ASK: &str = include_str!("../../../../tests/supervisor/fixtures/owner-dialog-ask-claude-2.1.341-2026-12-11.txt");
const CONFIRM: &str =
    include_str!("../../../../tests/supervisor/fixtures/owner-dialog-confirm-claude-2.1.345-2026-12-11.txt");
const ME: &str = "me@example.test";

#[test]
fn the_lower_case_ask_screen_is_the_dialog() {
    assert!(ASK.contains("enter to confirm · esc to exit"), "the fixture is the lower case footer");
    assert_eq!(stage(ASK), Some(Stage::Ask));
    let walked = proof(ASK, ME, None).expect("the press proves the same screen");
    assert_eq!(walked.stage, Stage::Ask);
    assert_eq!(walked.rows, [Row::Exit, Row::Login, Row::Copy]);
    assert_eq!(walked.cursor, Row::Exit);
}

#[test]
fn the_lower_case_confirm_screen_is_the_dialog() {
    assert!(CONFIRM.contains("enter to confirm · esc to cancel"));
    assert_eq!(stage(CONFIRM), Some(Stage::Confirm));
    let walked = proof(CONFIRM, ME, None).expect("the press proves the same screen");
    assert_eq!(walked.stage, Stage::Confirm);
    assert_eq!(walked.cursor, Row::Back);
}

#[test]
fn the_footer_is_still_required() {
    // Only the case was loosened: an ask screen without its footer words is not the dialog.
    assert_eq!(stage(&ASK.replace("esc to exit", "esc to leave")), None);
    assert_eq!(stage(&ASK.replace("esc to exit", "")), None);
}
