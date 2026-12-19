//! Which turns of a Codex window ended, read off its verified root rollout alone (`Window::turn_ends`).
use claude_state::codex::{ChildStamp, Window};
use serde_json::json;

const CONV: &str = "conv-1";
const SINCE: f64 = 1_796_648_400.0; // 2026-12-07T13:00:00Z

fn child() -> ChildStamp {
    ChildStamp { pid: 7, start: Some("1".into()) }
}

fn rec(at: &str, payload: serde_json::Value) -> String {
    format!("{}\n", json!({"timestamp": at, "type": "event_msg", "payload": payload}))
}

fn start(turn: &str, at: &str) -> String {
    rec(at, json!({"type": "task_started", "turn_id": turn}))
}

fn done(turn: &str, at: &str) -> String {
    rec(at, json!({"type": "task_complete", "turn_id": turn, "last_agent_message": "ok"}))
}

fn window(rollout: &str) -> Window {
    let mut w = Window::new(SINCE);
    w.feed_rollout(&child(), rollout.as_bytes());
    w
}

fn ends(w: &mut Window) -> Vec<(String, String, String)> {
    w.turn_ends(&child(), CONV, true, true).into_iter().map(|e| (e.turn_id, e.outcome, e.at)).collect()
}

fn one(turn: &str, outcome: &str, at: &str) -> (String, String, String) {
    (turn.into(), outcome.into(), at.into())
}

#[test]
fn completed_failed_and_interrupted_roots_are_each_counted_once() {
    let log = [
        start("A", "2026-12-12T10:00:00.000Z"),
        done("A", "2026-12-12T10:00:05.000Z"),
        start("B", "2026-12-12T10:01:00.000Z"),
        rec("2026-12-12T10:01:05.000Z", json!({"type": "task_complete", "turn_id": "B", "error": {"message": "x"}})),
        start("C", "2026-12-12T10:02:00.000Z"),
        rec("2026-12-12T10:02:05.000Z", json!({"type": "turn_aborted", "turn_id": "C"})),
    ]
    .concat();
    let mut w = window(&log);
    assert_eq!(
        ends(&mut w),
        vec![
            one("A", "completed", "2026-12-12T10:00:05.000Z"),
            one("B", "failed", "2026-12-12T10:01:05.000Z"),
            one("C", "interrupted", "2026-12-12T10:02:05.000Z")
        ]
    );
    assert!(ends(&mut w).is_empty(), "handed out once");
}

#[test]
fn a_sub_turn_a_foreign_thread_and_a_turn_without_its_start_never_count() {
    let log = [
        start("A", "2026-12-12T10:00:00.000Z"),
        // A spawned agent's turn names the parent's turn as its root.
        rec("2026-12-12T10:00:01.000Z", json!({"type": "task_started", "turn_id": "S", "root_turn_id": "A"})),
        rec("2026-12-12T10:00:02.000Z", json!({"type": "task_complete", "turn_id": "S", "root_turn_id": "A"})),
        // Another thread's turn that shares the file.
        rec("2026-12-12T10:00:03.000Z", json!({"type": "task_started", "turn_id": "F", "thread_id": "other"})),
        rec("2026-12-12T10:00:04.000Z", json!({"type": "task_complete", "turn_id": "F", "thread_id": "other"})),
        // An end whose start this file never held.
        done("Z", "2026-12-12T10:00:04.500Z"),
        done("A", "2026-12-12T10:00:05.000Z"),
        // An explicit root id equal to its own turn id is a root.
        rec("2026-12-12T10:01:00.000Z", json!({"type": "task_started", "turn_id": "B", "root_turn_id": "B", "thread_id": CONV})),
        rec("2026-12-12T10:01:05.000Z", json!({"type": "task_complete", "turn_id": "B", "root_turn_id": "B", "thread_id": CONV})),
    ]
    .concat();
    assert_eq!(
        ends(&mut window(&log)),
        vec![one("A", "completed", "2026-12-12T10:00:05.000Z"), one("B", "completed", "2026-12-12T10:01:05.000Z")]
    );
}

#[test]
fn nothing_leaves_before_the_file_is_verified_and_read_to_its_end_but_nothing_is_lost() {
    let mut w = window(&[start("A", "2026-12-12T10:00:00.000Z"), done("A", "2026-12-12T10:00:05.000Z")].concat());
    assert!(w.turn_ends(&child(), CONV, false, true).is_empty(), "not verified");
    assert!(w.turn_ends(&child(), CONV, true, false).is_empty(), "not read to the end");
    assert_eq!(w.turn_ends(&child(), CONV, true, true).len(), 1, "released once both hold");
}

#[test]
fn a_half_read_line_and_a_record_too_big_to_read_hold_nothing_as_an_end() {
    let end = done("A", "2026-12-12T10:00:05.000Z");
    let mut w = window(&start("A", "2026-12-12T10:00:00.000Z"));
    w.feed_rollout(&child(), &end.as_bytes()[..end.len() - 1]);
    assert!(ends(&mut w).is_empty(), "the end waits for its newline");
    w.feed_rollout(&child(), b"\n");
    assert_eq!(ends(&mut w).len(), 1);
    // A completion record over the line limit: whether it carried an error is not known.
    let big = format!(
        "{{\"timestamp\":\"2026-12-12T10:02:05.000Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"task_complete\",\"turn_id\":\"B\",\"last_agent_message\":\"{}\"}}}}\n",
        "x".repeat(2 << 20)
    );
    w.feed_rollout(&child(), start("B", "2026-12-12T10:02:00.000Z").as_bytes());
    w.feed_rollout(&child(), big.as_bytes());
    assert!(ends(&mut w).is_empty());
}

#[test]
fn a_turn_stamped_before_this_launch_is_a_previous_process_s() {
    let log = [start("old", "2026-12-07T12:00:00.000Z"), done("old", "2026-12-07T12:00:05.000Z")].concat();
    assert!(ends(&mut window(&log)).is_empty());
}

#[test]
fn codex_osc_done_alone_counts_nothing() {
    // The window still reads `done` / `error` when the ends are asked for.
    for last in ["done", "error"] {
        let mut w = Window::new(SINCE);
        w.feed_output(&child(), format!("\x1b]7501;state=working:app=codex\x1b\\\x1b]7501;state={last}:app=codex\x1b\\").as_bytes());
        assert!(ends(&mut w).is_empty(), "{last}");
    }
}

fn user(turn: &str, text: &str, at: &str) -> String {
    rec(at, json!({"type": "item_completed", "turn_id": turn, "item": {"type": "UserMessage", "content": [{"type": "text", "text": text}]}}))
}

#[test]
fn the_initialization_turn_is_excluded_only_by_the_prompt_tally_typed() {
    let prompt = "Tally session initialization. Reply TALLY_SESSION_READY";
    let log = [
        start("I", "2026-12-12T10:00:00.000Z"),
        user("I", prompt, "2026-12-12T10:00:00.100Z"),
        done("I", "2026-12-12T10:00:05.000Z"),
        // A person's turn whose answer (or question) mentions the token still counts.
        start("P", "2026-12-12T10:01:00.000Z"),
        user("P", "why did you reply TALLY_SESSION_READY", "2026-12-12T10:01:00.100Z"),
        done("P", "2026-12-12T10:01:05.000Z"),
    ]
    .concat();
    let mut typed = Window::new(SINCE);
    typed.set_initialization(Some(prompt.into()));
    typed.feed_rollout(&child(), log.as_bytes());
    assert_eq!(ends(&mut typed), vec![one("P", "completed", "2026-12-12T10:01:05.000Z")]);
    // Tally typed nothing: the same first turn is the person's.
    assert_eq!(ends(&mut window(&log)).len(), 2);
}
