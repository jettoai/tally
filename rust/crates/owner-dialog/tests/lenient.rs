//! Named screens for the lenient reader. Expected values are written by hand from what the dialog
//! draws (src/lenient.rs head); the old-Swift differential (tests/ownerparity/run.sh) is the
//! bulk check, this keeps the shapes pinned when the old reader is not around.
use tally_owner_dialog::{stage, Stage};

const RULE: &str = "────────────────────────────────────────────";

fn ask(extra_title: &str) -> String {
    [
        "⏺ Done.", RULE, &format!("  This session belongs to another account{extra_title}"), "",
        "  Started as    another account", "  Logged in as  albert6@bigdata.com.tw", "",
        "  ❯ Exit Claude Code", "    Change login", "    Copy to albert6@bigdata.com.tw and continue", "",
        "  Enter to confirm · Esc to exit",
    ]
    .join("\n")
}

fn confirm(cursor_on: &str) -> String {
    let (cont, back) = if cursor_on == "back" { ("    Continue", "  ❯ Go Back") } else { ("  ❯ Continue", "    Go Back") };
    [
        "⏺ Done.", RULE, "  Copy this session to albert6@bigdata.com.tw?", "",
        "  Continuing this conversation in a new account shares its history, including the files that Claude",
        "  read, with that account.", "", cont, back, "", "  Enter to confirm · Esc to cancel",
    ]
    .join("\n")
}

#[test]
fn both_stages_read() {
    assert_eq!(stage(&ask("")), Some(Stage::Ask));
    assert_eq!(stage(&confirm("back")), Some(Stage::Confirm));
    // No border at all: the whole screen is read.
    assert_eq!(stage(&ask("").replace(RULE, "")), Some(Stage::Ask));
}

#[test]
fn a_wrapped_pane_still_reads() {
    let wrapped = ask("").replace("Started as    another account", "Star\nted as   another account");
    assert_eq!(stage(&wrapped), Some(Stage::Ask));
    let spaced = ask("").replace("This session belongs", "This  session\u{a0}belo ngs");
    assert_eq!(stage(&spaced), Some(Stage::Ask));
}

#[test]
fn text_that_is_not_the_dialog_is_nothing() {
    // Quoted in the conversation: a composer border is under it.
    let quoted = format!("{}\n{RULE}\n  ❯ \n{RULE}\n  ? for shortcuts", ask("").split_once(RULE).unwrap().1);
    assert_eq!(stage(&quoted), None);
    assert_eq!(stage(&format!("⏺ Done.\n{RULE}\n  ❯ \n{RULE}\n  ? for shortcuts")), None);
    assert_eq!(stage(&ask("").replace("❯ Exit Claude Code", "  Exit Claude Code and more")), None);
    // The lenient reader asks that the Go Back row is drawn, not where the cursor is.
    assert_eq!(stage(&confirm("front")), Some(Stage::Confirm));
    assert_eq!(stage(&confirm("front").replace("Go Back", "Stay")), None);
}

#[test]
fn a_character_is_not_a_char() {
    // A combining mark makes `belongs` a different Character: not the title.
    assert_eq!(stage(&ask("").replace("belongs", "belongs\u{301}")), None);
    // A flag after the title is part of its own Character and changes nothing.
    assert_eq!(stage(&ask("\u{1f1f9}\u{1f1fc}")), Some(Stage::Ask));
    // A space with a mark on it is one whitespace Character, packed out whole.
    assert_eq!(stage(&ask("").replace("This session", "This \u{301}session")), Some(Stage::Ask));
    // Foundation trims a zero width space off a row's ends though Unicode does not call it a space.
    assert_eq!(stage(&ask("").replace("  ❯ Exit Claude Code", "\u{200b} ❯ Exit Claude Code\u{200b}")), Some(Stage::Ask));
    // An account drawn with a precomposed letter and the same account decomposed (NFC and NFD) read alike.
    assert_eq!(stage(&ask("").replace("albert6", "caf\u{e9}")), Some(Stage::Ask));
    assert_eq!(stage(&ask("").replace("albert6", "cafe\u{301}")), Some(Stage::Ask));
}
