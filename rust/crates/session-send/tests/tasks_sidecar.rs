//! A window's background task list (`<pid>.background-v1`) and the window it was started from
//! (`<pid>.parent-v1`), and how `session list --json` prints them. Expected values are literals.
mod common;
use claude_state::NativeTurnEnd;
use serde_json::{json, Value};
use tally_session_send::listing::{render_json, ListRow};
use tally_session_send::progress::{clear_on_exit, commit};
use tally_session_send::registry::{publish as publish_address, Reading};
use tally_session_send::resolve::Candidate;
use tally_session_send::lineage::{claim_parent, read_parent};
use tally_session_send::tasks::{self, iso8601, ParentTurn, TaskRow};

const OWNER: &str = "1796648400000000";

fn row(provider: &str) -> ListRow {
    ListRow {
        candidate: Candidate {
            address: Some("ta".into()),
            pid: Some(78),
            supervisor_pid: Some(77),
            provider: Some(provider.into()),
            state: Some("idle".into()),
            supervisor_start: Some(OWNER.into()),
            ..Default::default()
        },
        ..Default::default()
    }
}

fn window(dir: &std::path::Path) -> Value {
    serde_json::from_str::<Value>(&render_json(&[row("claude")], None, dir, None)).unwrap()["windows"][0].clone()
}

fn task(id: &str, started: &str, turn: Option<&str>) -> TaskRow {
    TaskRow {
        id: id.into(),
        kind: "shell".into(),
        started_at: started.into(),
        parent: None,
        parent_turn: turn.map(|t| ParentTurn { conversation_id: "c".into(), turn_id: t.into(), seq: None }),
    }
}

#[test]
fn the_same_list_is_not_written_twice() {
    let dir = common::scratch("tasks-twice");
    let list = || Some(vec![task("b1", "2026-12-12T10:00:00.000Z", None)]);
    assert!(tasks::publish(&dir, 77, OWNER, list()).unwrap());
    let before = std::fs::metadata(tasks::path(&dir, 77)).unwrap().modified().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(30));
    assert!(!tasks::publish(&dir, 77, OWNER, list()).unwrap(), "same content: nothing written");
    assert_eq!(std::fs::metadata(tasks::path(&dir, 77)).unwrap().modified().unwrap(), before);
    assert!(tasks::publish(&dir, 77, OWNER, Some(vec![])).unwrap(), "a changed list is written");
}

#[test]
fn unknown_is_null_none_is_empty_and_another_supervisors_file_is_not_read() {
    let dir = common::scratch("tasks-states");
    assert_eq!((window(&dir)["backgroundTasks"].clone(), window(&dir)["backgroundTasksTotal"].clone()), (Value::Null, Value::Null), "no file");
    tasks::publish(&dir, 77, OWNER, None).unwrap();
    assert_eq!(window(&dir)["backgroundTasks"], Value::Null, "the judge cannot say");
    tasks::publish(&dir, 77, OWNER, Some(vec![])).unwrap();
    let w = window(&dir);
    assert_eq!((w["backgroundTasks"].clone(), w["backgroundTasksTotal"].clone()), (json!([]), json!(0)), "known none");
    assert_eq!(tasks::read(&dir, 77, "someone else"), None, "a reused pid's file");
    let mut other = row("claude");
    other.candidate.supervisor_start = Some("someone else".into());
    let v: Value = serde_json::from_str(&render_json(&[other], None, &dir, None)).unwrap();
    assert_eq!(v["windows"][0]["backgroundTasks"], Value::Null);
}

#[test]
fn nine_tasks_list_the_eight_newest_with_the_real_total() {
    let dir = common::scratch("tasks-cap");
    let all: Vec<TaskRow> = (1..=9).map(|n| task(&format!("b{n}"), &format!("2026-12-12T10:00:0{n}.000Z"), None)).collect();
    tasks::publish(&dir, 77, OWNER, Some(all)).unwrap();
    let w = window(&dir);
    let ids: Vec<&str> = w["backgroundTasks"].as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["b9", "b8", "b7", "b6", "b5", "b4", "b3", "b2"]);
    assert_eq!(w["backgroundTasksTotal"], json!(9));
    assert_eq!(w["backgroundTasks"][0], json!({"id": "b9", "kind": "shell", "startedAt": "2026-12-12T10:00:09.000Z", "parent": null, "parentTurn": null}));
}

fn end(turn: &str, at: &str) -> NativeTurnEnd {
    NativeTurnEnd { conversation_id: "c".into(), turn_id: turn.into(), at: at.into(), outcome: "completed".into() }
}

#[test]
fn the_turn_number_is_the_ledgers_and_waits_for_the_ledger() {
    let dir = common::scratch("tasks-seq");
    tasks::publish(&dir, 77, OWNER, Some(vec![task("b1", "2026-12-12T10:00:00.000Z", Some("t1"))])).unwrap();
    let turn = |w: &Value| w["backgroundTasks"][0]["parentTurn"].clone();
    assert_eq!(turn(&window(&dir)), json!({"conversationId": "c", "turnId": "t1", "seq": null}), "t1 is not in the ledger yet");
    commit(&dir, 77, OWNER, &[end("t0", "2026-12-12T09:00:00.000Z"), end("t1", "2026-12-12T10:01:00.000Z"), end("t2", "2026-12-12T10:02:00.000Z")]).unwrap();
    let w = window(&dir);
    assert_eq!(turn(&w), json!({"conversationId": "c", "turnId": "t1", "seq": 2}));
    assert_eq!(w["lastTurn"]["seq"], json!(3), "the task's turn is not the window's latest");
}

#[test]
fn a_dead_windows_files_go_with_it() {
    let dir = common::scratch("tasks-clear");
    tasks::publish(&dir, 77, OWNER, Some(vec![])).unwrap();
    claim_parent(&dir, 77, OWNER, None, None, None);
    clear_on_exit(&dir, 77, Some("claude"), "claude");
    assert!(tasks::path(&dir, 77).exists() && tally_session_send::lineage::path(&dir, 77).exists(), "a reopen under the same provider keeps them");
    clear_on_exit(&dir, 77, None, "claude");
    assert!(!tasks::path(&dir, 77).exists() && !tally_session_send::lineage::path(&dir, 77).exists());
}

#[test]
fn iso8601_matches_the_hand_computed_instant() {
    // 2026-12-07 is day 20794 (the claude-state timestamp test); 10:00:30.500 into it.
    assert_eq!(iso8601(20794.0 * 86400.0 + 36030.5), "2026-12-07T10:00:30.500Z");
    assert_eq!(iso8601(0.0), "1970-01-01T00:00:00.000Z");
}

fn address_of(state: &std::path::Path, counter: &std::path::Path, pid: u32, start: &str) -> String {
    let reading = Reading {
        supervisor_pid: pid,
        supervisor_start: start.into(),
        provider: "claude".into(),
        checkout: None,
        phase: "running".into(),
        child_pid: Some(pid + 1),
        child_start: Some("1".into()),
        conversation_id: None,
    };
    publish_address(state, counter, &reading).unwrap().address
}

#[test]
fn a_window_names_the_live_supervisor_it_was_started_inside() {
    let state = common::scratch("lineage");
    let counter = common::scratch("lineage-counter");
    let parent = address_of(&state, &counter, 500, "P-START");
    // Environment names pid 500 and its start; the kernel says 500 still has that start.
    assert_eq!(claim_parent(&state, 600, "C-START", Some(500), Some("P-START"), Some("P-START")), Some(parent.clone()));
    assert_eq!(read_parent(&state, 600, "C-START"), Some(parent.clone()));
    // Frozen: a later environment (a self-update exec, a reused pid) does not change the claim.
    assert_eq!(claim_parent(&state, 600, "C-START", None, None, None), Some(parent.clone()));
    assert_eq!(read_parent(&state, 600, "OTHER"), None, "another supervisor's file");

    let none = |pid: u32, env: Option<u32>, start: Option<&str>, live: Option<&str>| claim_parent(&state, pid, "C-START", env, start, live);
    // The pid was reused: the kernel's start is not the one the environment recorded.
    assert_eq!(none(601, Some(500), Some("P-START"), Some("REUSED")), None);
    // The environment names the window itself (a supervisor started with its own variables).
    assert_eq!(none(602, Some(602), Some("P-START"), Some("P-START")), None);
    // Alive and matching, but it never published an address.
    assert_eq!(none(603, Some(999), Some("X"), Some("X")), None);
    // And a "no" freezes as well.
    assert_eq!(none(601, Some(500), Some("P-START"), Some("P-START")), None);
}
