//! A Codex window's ledger of ended turns: same file and reader as Claude's, rows saying `codex_rollout`.
mod common;
use claude_state::NativeTurnEnd;
use serde_json::{json, Value};
use tally_session_send::listing::{render_json, ListRow};
use tally_session_send::progress::{clear_on_exit, commit, commit_codex, path, read, retain_on_clear};
use tally_session_send::resolve::Candidate;

const OWNER: &str = "1796648400000000";

fn end(turn: &str, outcome: &str, at: &str) -> NativeTurnEnd {
    NativeTurnEnd { conversation_id: "c".into(), turn_id: turn.into(), at: at.into(), outcome: outcome.into() }
}

fn row(provider: &str, supervisor: u32, start: &str) -> ListRow {
    ListRow {
        candidate: Candidate {
            address: Some("ta".into()),
            pid: Some(supervisor + 1),
            supervisor_pid: Some(supervisor),
            provider: Some(provider.into()),
            state: Some("idle".into()),
            supervisor_start: Some(start.into()),
            ..Default::default()
        },
        ..Default::default()
    }
}

#[test]
fn a_codex_window_lists_its_count_from_null_to_one_two_three() {
    let dir = common::scratch("codex-progress");
    let window = |d: &std::path::Path| serde_json::from_str::<Value>(&render_json(&[row("codex", 77, OWNER)], None, d, None)).unwrap()["windows"][0].clone();
    assert_eq!((window(&dir)["turnsCompleted"].clone(), window(&dir)["lastTurn"].clone()), (Value::Null, Value::Null));
    for (n, (turn, at)) in [("t1", "2026-12-12T10:00:05.000Z"), ("t2", "2026-12-12T10:05:05.000Z"), ("t3", "2026-12-12T10:09:05.000Z")].into_iter().enumerate() {
        commit_codex(&dir, 77, OWNER, &[end(turn, "completed", at)]).unwrap();
        let w = window(&dir);
        assert_eq!(w["turnsCompleted"], json!(n + 1));
        assert_eq!(w["lastTurn"], json!({"seq": n + 1, "conversationId": "c", "turnId": turn, "endedAt": at, "outcome": "completed", "source": "codex_rollout"}));
        assert_eq!(w["stateSource"], "codex_native");
    }
    // The same supervisor pid started again (another start time) is another window's ledger.
    let other = serde_json::from_str::<Value>(&render_json(&[row("codex", 77, "other")], None, &dir, None)).unwrap()["windows"][0].clone();
    assert_eq!(other["turnsCompleted"], Value::Null);
    // And the same Codex ledger is read back whole after the rows are replayed.
    let before = std::fs::read(path(&dir, 77)).unwrap();
    commit_codex(&dir, 77, OWNER, &[end("t1", "completed", "2026-12-12T10:00:05.000Z"), end("t3", "completed", "2026-12-12T10:09:05.000Z")]).unwrap();
    assert_eq!(std::fs::read(path(&dir, 77)).unwrap(), before, "a replay writes nothing");
}

#[test]
fn disagreeing_ends_become_unknown_once_and_a_replay_adds_nothing() {
    let dir = common::scratch("codex-conflict");
    // Same batch: one turn, two ends that disagree. One row, unknown, at the first end's time.
    commit_codex(&dir, 77, OWNER, &[end("t1", "completed", "2026-12-12T10:00:05.000Z"), end("t1", "interrupted", "2026-12-12T10:00:06.000Z")]).unwrap();
    let p = read(&dir, 77, OWNER).unwrap();
    assert_eq!((p.turns_completed, p.last_turn.outcome.as_str(), p.last_turn.ended_at.as_str()), (1, "unknown", "2026-12-12T10:00:05.000Z"));
    // Across batches: the ledger says completed, a later batch says interrupted: same key, same seq, a correction line.
    commit_codex(&dir, 77, OWNER, &[end("t2", "completed", "2026-12-12T10:05:05.000Z")]).unwrap();
    commit_codex(&dir, 77, OWNER, &[end("t2", "interrupted", "2026-12-12T10:07:00.000Z")]).unwrap();
    let text = std::fs::read_to_string(path(&dir, 77)).unwrap();
    assert_eq!(text.lines().count(), 1 + 1 + 1 + 1, "header, t1, t2, t2's correction");
    let p = read(&dir, 77, OWNER).unwrap();
    assert_eq!((p.turns_completed, p.last_turn.seq, p.last_turn.outcome.as_str(), p.last_turn.ended_at.as_str()), (2, 2, "unknown", "2026-12-12T10:05:05.000Z"));
    // Replaying either end, or both, appends nothing.
    commit_codex(&dir, 77, OWNER, &[end("t2", "completed", "2026-12-12T10:05:05.000Z"), end("t2", "interrupted", "2026-12-12T10:07:00.000Z")]).unwrap();
    commit_codex(&dir, 77, OWNER, &[end("t2", "interrupted", "2026-12-12T10:07:00.000Z")]).unwrap();
    assert_eq!(std::fs::read_to_string(path(&dir, 77)).unwrap(), text);
}

#[test]
fn a_correction_line_is_not_a_way_to_damage_a_claude_row_or_another_turn() {
    let dir = common::scratch("codex-correction-guard");
    commit(&dir, 77, OWNER, &[end("t1", "completed", "2026-12-12T10:00:05.000Z")]).unwrap();
    // A Codex end for the same key as a Claude row never rewrites it.
    commit_codex(&dir, 77, OWNER, &[end("t1", "interrupted", "2026-12-12T10:00:09.000Z")]).unwrap();
    assert_eq!(read(&dir, 77, OWNER).unwrap().last_turn.outcome, "completed");
    // A hand-damaged correction naming another turn makes the ledger unreadable, never repaired.
    commit_codex(&dir, 77, OWNER, &[end("t2", "completed", "2026-12-12T10:05:05.000Z")]).unwrap();
    let mut text = std::fs::read_to_string(path(&dir, 77)).unwrap();
    text.push_str("{\"seq\":2,\"conversationId\":\"c\",\"turnId\":\"t9\",\"endedAt\":\"x\",\"outcome\":\"unknown\",\"source\":\"codex_rollout\"}\n");
    std::fs::write(path(&dir, 77), &text).unwrap();
    assert_eq!(read(&dir, 77, OWNER), None);
    assert!(commit_codex(&dir, 77, OWNER, &[end("t3", "completed", "2026-12-12T10:09:05.000Z")]).is_err());
}

#[test]
fn the_ledger_survives_a_continuing_window_and_goes_with_a_real_exit() {
    // image start, handoff, exec update, reopen as the same provider: kept. Real exit, reopen as another provider: removed.
    assert!(retain_on_clear(true, false, false, None, "codex"));
    assert!(retain_on_clear(false, true, false, None, "codex"));
    assert!(retain_on_clear(false, false, true, None, "codex"));
    assert!(retain_on_clear(false, false, false, Some("codex"), "codex"));
    assert!(!retain_on_clear(false, false, false, None, "codex"));
    assert!(!retain_on_clear(false, false, false, Some("claude"), "codex"));
}

/// C3 (f6721dd): the same supervisor pid and start carry a Claude window over `tally session clear`
/// into `tally codex --new`, and a Codex image start keeps the ledger. The new Codex window has run
/// no turn, so both fields are null until its first, which is 1.
#[test]
fn a_claude_window_reopened_as_codex_does_not_hand_its_turns_to_the_codex_window() {
    let dir = common::scratch("claude-to-codex");
    let window = |provider: &str| serde_json::from_str::<Value>(&render_json(&[row(provider, 77, OWNER)], None, &dir, None)).unwrap()["windows"][0].clone();
    let ends = [("p1", "2026-12-12T09:00:00.000Z"), ("p2", "2026-12-12T09:10:00.000Z"), ("p3", "2026-12-12T09:20:00.000Z")].map(|(t, at)| end(t, "completed", at));
    commit(&dir, 77, OWNER, &ends).unwrap();
    assert_eq!(window("claude")["turnsCompleted"], json!(3));
    // Claude exits to reopen as Codex, then the Codex image starts: each asks Rust what to keep.
    clear_on_exit(&dir, 77, Some("codex"), "claude");
    if !retain_on_clear(true, false, false, None, "codex") {
        std::fs::remove_file(path(&dir, 77)).ok();
    }
    let fresh = window("codex");
    assert_eq!((fresh["turnsCompleted"].clone(), fresh["lastTurn"].clone()), (Value::Null, Value::Null));
    commit_codex(&dir, 77, OWNER, &[end("t1", "completed", "2026-12-12T09:30:00.000Z")]).unwrap();
    let first = window("codex");
    assert_eq!((first["turnsCompleted"].clone(), first["lastTurn"]["source"].clone()), (json!(1), json!("codex_rollout")));
    // A reopen as Claude again is the same provider: its turns stay.
    let own = common::scratch("claude-to-claude");
    commit(&own, 77, OWNER, &ends).unwrap();
    clear_on_exit(&own, 77, Some("claude"), "claude");
    assert_eq!(read(&own, 77, OWNER).map(|p| p.turns_completed), Some(3));
}
