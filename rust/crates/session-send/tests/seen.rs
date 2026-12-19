//! The look-at ledger (`seen`): what a person saw or a `--wait` took, and `doneUnseen` in `session list --json`.
mod common;
use claude_state::NativeTurnEnd;
use serde_json::{json, Value};
use std::sync::{Arc, Barrier};
use tally_session_send::listing::{render_json, ListRow};
use tally_session_send::progress::{self, commit};
use tally_session_send::resolve::Candidate;
use tally_session_send::seen::{self, done_unseen, Marks, UnseenFacts};

const OWNER: &str = "1796648400000000";

fn end(turn: &str) -> NativeTurnEnd {
    NativeTurnEnd { conversation_id: "c".into(), turn_id: turn.into(), at: "2026-12-12T10:00:00.000Z".into(), outcome: "completed".into() }
}

fn ledger(dir: &std::path::Path, turns: u32) {
    let ends: Vec<_> = (1..=turns).map(|i| end(&format!("t{i}"))).collect();
    commit(dir, 77, OWNER, &ends).unwrap();
}

fn facts(turns: Option<u32>, seen: u32, consumed: u32, state: Option<&str>) -> bool {
    done_unseen(&UnseenFacts { turns_completed: turns, seen, consumed, state })
}

#[test]
fn done_unseen_truth_table() {
    assert!(!facts(None, 0, 0, Some("idle")), "an unknown count is not 0 and not done");
    assert!(!facts(Some(3), 3, 0, Some("idle")), "looked at everything");
    assert!(facts(Some(3), 2, 0, Some("idle")));
    assert!(!facts(Some(3), 2, 0, Some("working")));
    assert!(!facts(Some(3), 2, 0, Some("blocked")), "a window asking for someone is not done");
    assert!(!facts(Some(3), 0, 3, Some("idle")), "a --wait took it");
    assert!(facts(Some(3), 2, 0, Some("sleeping")));
    assert!(!facts(Some(3), 2, 0, Some("unknown")));
    assert!(!facts(Some(3), 2, 0, None));
    assert!(facts(Some(3), 2, 2, Some("idle")), "seen and consumed do not add up: the larger one counts, 3 > 2");
}

#[test]
fn two_writers_keep_the_max() {
    let dir = common::scratch("seen-max");
    let gate = Arc::new(Barrier::new(2));
    let spawn = |n: u32| {
        let (dir, gate) = (dir.clone(), gate.clone());
        std::thread::spawn(move || {
            gate.wait();
            for _ in 0..50 {
                seen::merge_seen(&dir, 77, OWNER, n).unwrap();
            }
        })
    };
    let (a, b) = (spawn(5), spawn(3));
    a.join().unwrap();
    b.join().unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER).seen, 5);
    // 5 first, then a slower reader that saw 3: still 5, and a later 6 still moves it.
    seen::merge_seen(&dir, 77, OWNER, 3).unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER).seen, 5);
    seen::merge_seen(&dir, 77, OWNER, 6).unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER).seen, 6);
}

#[test]
fn mark_seen_follows_the_ledger_and_writes_nothing_without_one() {
    let dir = common::scratch("seen-mark");
    assert_eq!(seen::mark_seen(&dir, 77, OWNER).unwrap(), None);
    assert!(!seen::path(&dir, 77).exists());
    ledger(&dir, 3);
    assert_eq!(seen::mark_seen(&dir, 77, OWNER).unwrap(), Some(3));
    assert_eq!(seen::read(&dir, 77, OWNER), Marks { seen: 3, consumed: vec![] });
}

#[test]
fn consumed_before_the_ledger_has_the_turn() {
    let dir = common::scratch("seen-early");
    ledger(&dir, 3);
    assert!(seen::mark_consumed(&dir, 77, OWNER, "c", "t4", "completed").unwrap());
    let seq = |dir: &std::path::Path| seen::consumed_seq(&seen::read(dir, 77, OWNER), &progress::entries(dir, 77, OWNER).unwrap());
    assert_eq!(seq(&dir), 0, "the ledger does not hold t4 yet");
    ledger(&dir, 4);
    assert_eq!(seq(&dir), 4, "the key finds its number once the supervisor has written the turn");
    assert_eq!(seen::read(&dir, 77, OWNER).seen, 0, "taking a turn is not looking at the window");
}

#[test]
fn only_completed_is_consumed() {
    let dir = common::scratch("seen-state");
    for state in ["interrupted", "failed", "timeout", "unknown", ""] {
        assert!(!seen::mark_consumed(&dir, 77, OWNER, "c", "t1", state).unwrap(), "{state}");
    }
    assert!(!seen::path(&dir, 77).exists());
}

#[test]
fn owner_and_clear_rules() {
    let dir = common::scratch("seen-owner");
    seen::merge_seen(&dir, 77, "old", 9).unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER), Marks::default(), "another supervisor's marks under a reused pid");
    seen::merge_seen(&dir, 77, OWNER, 2).unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER).seen, 2, "the stranger's file was overwritten, not merged");
    ledger(&dir, 2);
    progress::clear_on_exit(&dir, 77, None, "claude");
    assert!(!seen::path(&dir, 77).exists() && !seen::lock_path(&dir, 77).exists() && !progress::path(&dir, 77).exists());
    for (reopen, provider) in [(Some("claude"), "claude"), (Some("codex"), "claude")] {
        ledger(&dir, 2);
        seen::merge_seen(&dir, 77, OWNER, 2).unwrap();
        progress::clear_on_exit(&dir, 77, reopen, provider);
        assert_eq!(seen::path(&dir, 77).exists(), reopen == Some(provider), "reopen {reopen:?} as {provider}");
        progress::clear_on_exit(&dir, 77, None, "claude");
    }
}

#[test]
fn unreadable_marks_read_as_empty() {
    let dir = common::scratch("seen-bad");
    std::fs::write(seen::path(&dir, 77), "{not json\n").unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER), Marks::default());
    std::fs::write(seen::path(&dir, 77), format!("{{\"owner\":\"{OWNER}\"}}\n{{broken\n")).unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER), Marks::default());
    assert!(facts(Some(3), 0, 0, Some("idle")), "a damaged file only makes the window show done");
    seen::merge_seen(&dir, 77, OWNER, 1).unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER).seen, 1, "the next write replaces it");
}

fn row(state: &str, supervisor: u32, start: &str) -> ListRow {
    ListRow {
        candidate: Candidate {
            address: Some("ta".into()),
            pid: Some(supervisor + 1),
            supervisor_pid: Some(supervisor),
            provider: Some("claude".into()),
            state: Some(state.into()),
            supervisor_start: Some(start.into()),
            ..Default::default()
        },
        ..Default::default()
    }
}

#[test]
fn session_list_json_carries_the_marks() {
    let dir = common::scratch("seen-json");
    let w = |r: ListRow, dir: &std::path::Path| serde_json::from_str::<Value>(&render_json(&[r], None, dir, None)).unwrap()["windows"][0].clone();
    let keys = |w: &Value| (w["seenTurn"].clone(), w["consumedTurn"].clone(), w["doneUnseen"].clone());
    // No ledger, no marks file: the count is unknown, so are the marks, and the window is not "done".
    assert_eq!(keys(&w(row("idle", 77, OWNER), &dir)), (Value::Null, Value::Null, json!(false)));
    ledger(&dir, 3);
    // Old data: a ledger from before this file existed reads as nothing seen.
    assert_eq!(keys(&w(row("idle", 77, OWNER), &dir)), (json!(0), json!(0), json!(true)));
    assert_eq!(keys(&w(row("working", 77, OWNER), &dir)), (json!(0), json!(0), json!(false)));
    seen::merge_seen(&dir, 77, OWNER, 2).unwrap();
    assert_eq!(keys(&w(row("idle", 77, OWNER), &dir)), (json!(2), json!(0), json!(true)));
    seen::mark_consumed(&dir, 77, OWNER, "c", "t3", "completed").unwrap();
    assert_eq!(keys(&w(row("idle", 77, OWNER), &dir)), (json!(2), json!(3), json!(false)));
    // Another supervisor under the same pid: not this window's marks.
    assert_eq!(keys(&w(row("idle", 77, "other"), &dir)), (Value::Null, Value::Null, json!(false)));
}

/// B-5936: the same supervisor pid and start carry a Codex window over `tally session clear` into Claude.
/// Codex's clear asks Rust (`retain_on_clear`, then `clear_on_exit` for what it does not keep): the new
/// Claude window's first turns are unseen, however many the Codex one had been looked at. A reopen as
/// Codex again keeps both files.
#[test]
fn a_codex_window_reopened_as_claude_starts_with_nothing_seen() {
    let codex_clear = |dir: &std::path::Path, reopen: &str| {
        if !progress::retain_on_clear(false, false, false, Some(reopen), "codex") {
            progress::clear_on_exit(dir, 77, None, "codex");
        }
    };
    let dir = common::scratch("seen-codex-to-claude");
    let turns: Vec<_> = (1..=3).map(|i| end(&format!("u{i}"))).collect();
    progress::commit_codex(&dir, 77, OWNER, &turns).unwrap();
    seen::mark_seen(&dir, 77, OWNER).unwrap();
    assert_eq!(seen::read(&dir, 77, OWNER).seen, 3);
    codex_clear(&dir, "claude");
    assert!(!seen::path(&dir, 77).exists() && !seen::lock_path(&dir, 77).exists() && !progress::path(&dir, 77).exists());
    commit(&dir, 77, OWNER, &[end("t1")]).unwrap();
    let w = serde_json::from_str::<Value>(&render_json(&[row("idle", 77, OWNER)], None, &dir, None)).unwrap()["windows"][0].clone();
    assert_eq!((w["turnsCompleted"].clone(), w["seenTurn"].clone(), w["doneUnseen"].clone()), (json!(1), json!(0), json!(true)));

    let same = common::scratch("seen-codex-to-codex");
    progress::commit_codex(&same, 77, OWNER, &turns).unwrap();
    seen::mark_seen(&same, 77, OWNER).unwrap();
    codex_clear(&same, "codex");
    assert!(seen::path(&same, 77).exists() && progress::path(&same, 77).exists());
    assert_eq!(seen::read(&same, 77, OWNER).seen, 3);
}
