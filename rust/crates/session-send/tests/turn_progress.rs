//! The window's ledger of ended turns (`progress`) and what `tally session list --json` says of it.
mod common;
use claude_state::NativeTurnEnd;
use serde_json::{json, Value};
use std::path::Path;
use tally_session_send::listing::{render_json, ListRow};
use tally_session_send::progress::{commit, path, read};
use tally_session_send::resolve::Candidate;

const OWNER: &str = "1796648400000000";

fn end(conversation: &str, turn: &str, at: &str) -> NativeTurnEnd {
    NativeTurnEnd { conversation_id: conversation.into(), turn_id: turn.into(), at: at.into(), outcome: "completed".into() }
}

fn seq(dir: &Path) -> Option<u32> {
    read(dir, 77, OWNER).map(|p| p.turns_completed)
}

#[test]
fn window_progress_survives_handoff_exec_and_replay() {
    let dir = common::scratch("progress");
    assert_eq!(seq(&dir), None, "no turn has ended: unknown, never 0");
    commit(&dir, 77, OWNER, &[]).unwrap();
    assert!(!path(&dir, 77).exists(), "nothing to record writes nothing");
    let two = [end("c", "t1", "2026-12-11T10:00:00.000Z"), end("c", "t2", "2026-12-11T10:05:00.000Z")];
    commit(&dir, 77, OWNER, &two).unwrap();
    assert_eq!(seq(&dir), Some(2));
    // An account handoff or an exec update starts a reader that reads the transcript's tail again.
    let before = std::fs::read(path(&dir, 77)).unwrap();
    commit(&dir, 77, OWNER, &two).unwrap();
    assert_eq!(std::fs::read(path(&dir, 77)).unwrap(), before, "the same turns again write nothing");
    assert_eq!(seq(&dir), Some(2));
    let last = read(&dir, 77, OWNER).unwrap().last_turn;
    assert_eq!((last.turn_id.as_str(), last.ended_at.as_str(), last.outcome.as_str()), ("t2", "2026-12-11T10:05:00.000Z", "completed"));
    // The same prompt id in another conversation is another turn; the next new one is 3.
    commit(&dir, 77, OWNER, &[end("c2", "t2", "2026-12-11T10:06:00.000Z")]).unwrap();
    assert_eq!(seq(&dir), Some(3));
    // Another supervisor under the same pid: not this ledger.
    assert_eq!(read(&dir, 77, "999"), None);
    commit(&dir, 77, "999", &[end("c", "t1", "2026-12-11T11:00:00.000Z")]).unwrap();
    assert_eq!((seq(&dir), read(&dir, 77, "999").map(|p| p.turns_completed)), (None, Some(1)));
}

/// A replay can write an older turn after a newer one. `2026-12-11T13:20:00.100Z` is later than
/// `2026-12-11T13:20:00Z` by 100 ms, while as text `.` sorts before `Z`: only the real time says P2 is last.
#[test]
fn replayed_older_turn_increases_the_count_without_moving_last_turn() {
    let dir = common::scratch("progress-replay");
    commit(&dir, 77, OWNER, &[end("c", "P2", "2026-12-11T13:20:00.100Z")]).unwrap();
    let mut older = end("c", "P1", "2026-12-11T13:20:00Z");
    older.outcome = "interrupted".into();
    commit(&dir, 77, OWNER, &[older]).unwrap();
    let p = read(&dir, 77, OWNER).unwrap();
    assert_eq!(p.turns_completed, 2);
    assert_eq!((p.last_turn.seq, p.last_turn.turn_id.as_str(), p.last_turn.ended_at.as_str(), p.last_turn.outcome.as_str()),
               (1, "P2", "2026-12-11T13:20:00.100Z", "completed"));
    let row = ListRow {
        candidate: Candidate { supervisor_pid: Some(77), supervisor_start: Some(OWNER.into()), provider: Some("claude".into()),
                               address: Some("ta".into()), pid: Some(78), ..Default::default() },
        ..Default::default()
    };
    let w = serde_json::from_str::<Value>(&render_json(&[row], None, &dir, None)).unwrap()["windows"][0].clone();
    assert_eq!(w["turnsCompleted"], json!(2), "the count is the number of entries, not the last one's seq");
    assert_eq!((w["lastTurn"]["turnId"].clone(), w["lastTurn"]["seq"].clone(), w["lastTurn"]["outcome"].clone()),
               (json!("P2"), json!(1), json!("completed")));
}

#[test]
fn a_write_cut_short_is_dropped_and_a_damaged_ledger_is_never_restarted() {
    let dir = common::scratch("progress-torn");
    commit(&dir, 77, OWNER, &[end("c", "t1", "2026-12-11T10:00:00.000Z")]).unwrap();
    let good = std::fs::read(path(&dir, 77)).unwrap();
    // An append that stopped in the middle of a line.
    let mut torn = good.clone();
    torn.extend_from_slice(br#"{"seq":2,"conversationId":"c","turnI"#);
    std::fs::write(path(&dir, 77), &torn).unwrap();
    assert_eq!(seq(&dir), Some(1));
    commit(&dir, 77, OWNER, &[end("c", "t2", "2026-12-11T10:05:00.000Z")]).unwrap();
    assert_eq!(seq(&dir), Some(2), "numbering goes on from the last whole line");
    assert!(std::fs::read(path(&dir, 77)).unwrap().starts_with(&good));
    // A bad line in the middle: unknown to readers, refused to writers, left exactly as it was.
    let mut text = String::from_utf8(std::fs::read(path(&dir, 77)).unwrap()).unwrap();
    text = text.replacen("\"t1\"", "t1-broken", 1);
    std::fs::write(path(&dir, 77), &text).unwrap();
    assert_eq!(seq(&dir), None);
    assert!(commit(&dir, 77, OWNER, &[end("c", "t3", "2026-12-11T10:09:00.000Z")]).is_err());
    assert_eq!(std::fs::read_to_string(path(&dir, 77)).unwrap(), text);
}

fn window(provider: &str, supervisor: u32, start: &str) -> ListRow {
    ListRow {
        candidate: Candidate {
            address: Some("ta".into()),
            pid: Some(supervisor + 1),
            supervisor_pid: Some(supervisor),
            directory: Some("/Users/a/workspace/tally".into()),
            provider: Some(provider.into()),
            state: Some("idle".into()),
            supervisor_start: Some(start.into()),
            binding_id: Some("B".into()),
        },
        send_capabilities: vec!["type".into()],
        ..Default::default()
    }
}

/// The old keys of one window as `session list --json` printed them before the ledger existed.
fn old_keys(w: &Value) -> Value {
    let mut w = w.clone();
    for k in ["stateSource", "turnsCompleted", "lastTurn", "seenTurn", "consumedTurn", "doneUnseen", "parent", "backgroundTasks", "backgroundTasksTotal"] {
        w.as_object_mut().unwrap().remove(k);
    }
    w
}

#[test]
fn window_json_v1_is_additive() {
    let dir = common::scratch("progress-json");
    commit(&dir, 4001, "S", &[end("c", "t1", "2026-12-11T10:00:00.000Z")]).unwrap();
    let rows = [window("claude", 4001, "S"), window("claude", 4002, "S"), window("claude", 4001, "other"), window("codex", 4003, "S")];
    let v: Value = serde_json::from_str(&render_json(&rows, None, &dir, None)).unwrap();
    assert_eq!(v["version"], 1);
    let one = |i: usize| render_json(&rows[i..=i], None, &dir, None);
    let w = |i: usize| serde_json::from_str::<Value>(&one(i)).unwrap()["windows"][0].clone();
    let mine = w(0);
    assert_eq!(
        (mine["state"].clone(), mine["stateSource"].clone(), mine["turnsCompleted"].clone()),
        (json!("idle"), json!("claude_native"), json!(1))
    );
    assert_eq!(mine["lastTurn"], json!({"seq": 1, "conversationId": "c", "turnId": "t1", "endedAt": "2026-12-11T10:00:00.000Z", "outcome": "completed", "source": "claude_transcript"}));
    // Never a turn ended: null, not 0. Another supervisor's ledger under the same pid: null. A Codex window with no ledger: null.
    for i in [1, 2, 3] {
        let other = w(i);
        assert_eq!((other["turnsCompleted"].clone(), other["lastTurn"].clone()), (Value::Null, Value::Null), "row {i}");
    }
    assert_eq!(w(3)["stateSource"], "codex_native");
    // The old keys, value for value.
    assert_eq!(
        old_keys(&mine),
        json!({"label": "tally/claude", "base": "tally/claude", "address": "ta", "provider": "claude", "directory": "/Users/a/workspace/tally",
               "worktree": null, "state": "idle", "pid": 4002, "supervisorPid": 4001, "sendVia": ["type"], "reach": null, "refusal": null, "isSelf": false})
    );
}
