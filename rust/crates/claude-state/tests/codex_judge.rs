//! Codex window verdict: replays of the startup and turn sequences, and the five guards.
//! Sequences marked "sampled" were read off a real Codex 0.174.0; the rest are source-derived
//! (see fixtures/codex/startup.tsv) or synthetic rollouts.
use claude_state::codex::{ChildStamp, Observation, Window, BACKGROUND_UNKNOWN, NO_STATUS, SIGN_IN};
use claude_state::{Background, Card, Foreground};

const IDLE: &[u8] = b"\x1b]7501;state=idle:app=codex\x1b\\";
const WORKING: &[u8] = b"\x1b]7501;state=working:app=codex\x1b\\";
const DONE: &[u8] = b"\x1b]7501;state=done:app=codex\x1b\\";
const TRUST: &[u8] = b"\x1b]7501;state=blocked:app=codex:kind=permission:id=startup/trust\x1b\\";
const TRUST_CLEAR: &[u8] = b"\x1b]7501;state=clear:id=startup/trust\x1b\\";
const HOOKS: &[u8] = b"\x1b]7501;state=blocked:app=codex:kind=permission:id=startup/hooks\x1b\\";
const HOOKS_CLEAR: &[u8] = b"\x1b]7501;state=clear:id=startup/hooks\x1b\\";
const UPDATE: &[u8] = b"\x1b]7501;state=blocked:app=codex:kind=question:id=startup/update\x1b\\";
const AUTH: &[u8] = b"\x1b]7501;state=blocked:app=codex:kind=auth\x1b\\";

const START_A: &str = r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}"#;
const DONE_A: &str = r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"a"}}"#;
const SPAWN: &str = r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c"}}"#;

fn child(pid: u32) -> ChildStamp {
    ChildStamp { pid, start: Some("1796648400000000".into()) }
}

fn obs(pid: u32) -> Observation {
    Observation { child: child(pid), fresh_launch: true, rollout_caught_up: false, permission_hook_pending: false }
}

fn caught_up(pid: u32) -> Observation {
    Observation { rollout_caught_up: true, ..obs(pid) }
}

fn rollout(w: &mut Window, pid: u32, lines: &[&str]) {
    w.feed_rollout(&child(pid), (lines.join("\n") + "\n").as_bytes());
}

#[test]
fn a_fresh_launch_reads_idle_before_any_binding() {
    let mut w = Window::default();
    assert_eq!(w.observe(&obs(1)).card, Card::Unknown, "nothing heard yet");
    w.feed_output(&child(1), IDLE);
    let v = w.observe(&obs(1));
    assert_eq!((v.card, v.foreground, v.background, v.reason), (Card::IdleReady, Foreground::Idle, Background::None, None));
}

#[test]
fn a_resume_does_not_take_the_first_idle_on_trust() {
    let mut w = Window::default();
    w.feed_output(&child(1), IDLE);
    let resumed = Observation { fresh_launch: false, ..obs(1) };
    assert_eq!(w.observe(&resumed).card, Card::Unknown);
}

#[test]
fn startup_dialogs_block_until_withdrawn_then_the_real_state_returns() {
    for (open, close) in [(TRUST, TRUST_CLEAR), (HOOKS, HOOKS_CLEAR)] {
        let mut w = Window::default();
        w.feed_output(&child(1), open);
        assert_eq!(w.observe(&obs(1)).card, Card::Permission);
        w.feed_output(&child(1), close);
        assert_eq!(w.observe(&obs(1)).card, Card::Unknown, "dialog gone, Codex has said nothing else yet");
        w.feed_output(&child(1), IDLE);
        assert_eq!(w.observe(&obs(1)).card, Card::IdleReady);
    }
    let mut w = Window::default();
    w.feed_output(&child(1), UPDATE);
    assert_eq!(w.observe(&obs(1)).card, Card::Question);
}

#[test]
fn a_sign_in_report_blocks_with_the_fixed_reason_and_no_report_stays_unknown() {
    let mut w = Window::default();
    w.feed_output(&child(1), AUTH);
    let v = w.observe(&obs(1));
    assert_eq!((v.card, v.reason), (Card::Question, Some(SIGN_IN)));
    // Sampled: Codex 0.174.0 on the sign-in menu (empty home) prints no report at all.
    let v = Window::default().observe(&obs(1));
    assert_eq!((v.card, v.reason), (Card::Unknown, Some(NO_STATUS)));
}

#[test]
fn a_turn_without_background_work_ends_idle() {
    let mut w = Window::default();
    w.feed_output(&child(1), IDLE);
    w.feed_output(&child(1), WORKING);
    rollout(&mut w, 1, &[START_A]);
    assert_eq!(w.observe(&caught_up(1)).card, Card::Running);
    w.feed_output(&child(1), DONE);
    rollout(&mut w, 1, &[DONE_A]);
    assert_eq!(w.observe(&caught_up(1)).card, Card::IdleReady);
}

#[test]
fn an_open_turn_wins_over_an_idle_report() {
    let mut w = Window::default();
    w.feed_output(&child(1), IDLE);
    rollout(&mut w, 1, &[START_A]);
    assert_eq!(w.observe(&caught_up(1)).foreground, Foreground::Running);
}

#[test]
fn root_done_keeps_live_background() {
    let mut w = Window::default();
    w.feed_output(&child(1), WORKING);
    rollout(&mut w, 1, &[START_A, SPAWN, DONE_A]);
    w.feed_output(&child(1), DONE);
    let v = w.observe(&caught_up(1));
    assert_eq!((v.card, v.background, v.reason), (Card::Unknown, Background::Unknown, Some(BACKGROUND_UNKNOWN)));
    assert_ne!(v.card, Card::IdleReady, "the main turn finishing is not the window finishing");
}

#[test]
fn clear_is_scoped_to_its_record() {
    let mut w = Window::default();
    w.feed_output(&child(1), TRUST);
    w.feed_output(&child(1), HOOKS);
    w.feed_output(&child(1), TRUST_CLEAR);
    assert_eq!(w.observe(&obs(1)).card, Card::Permission, "the hooks review is still open");
    w.feed_output(&child(1), HOOKS_CLEAR);
    assert_eq!(w.observe(&obs(1)).card, Card::Unknown);
    // The root's own clear does not touch a dialog either.
    let mut w = Window::default();
    w.feed_output(&child(1), TRUST);
    w.feed_output(&child(1), b"\x1b]7501;state=clear\x1b\\");
    assert_eq!(w.observe(&obs(1)).card, Card::Permission);
}

#[test]
fn previous_child_cannot_reopen_wait() {
    let mut w = Window::default();
    w.feed_output(&child(1), TRUST);
    assert_eq!(w.observe(&obs(1)).card, Card::Permission);
    // The window's next child (same window, new process) has said nothing: the old dialog died with it.
    assert_eq!(w.observe(&obs(2)).card, Card::Unknown);
    // The same pid with another start time is another process too.
    let mut w = Window::default();
    w.feed_output(&child(1), TRUST);
    let reborn = Observation { child: ChildStamp { pid: 1, start: Some("1796648460000000".into()) }, ..obs(1) };
    assert_eq!(w.observe(&reborn).card, Card::Unknown);
}

#[test]
fn partial_rollout_cannot_report_completion() {
    let mut w = Window::default();
    w.feed_output(&child(1), WORKING);
    rollout(&mut w, 1, &[START_A, DONE_A]);
    w.feed_output(&child(1), DONE);
    assert_eq!(w.observe(&caught_up(1)).card, Card::IdleReady, "read to the end, no background call");
    // Behind the file's end: a spawn call may be in the part not read yet.
    let v = w.observe(&obs(1));
    assert_eq!((v.card, v.background), (Card::Unknown, Background::Unknown));
    // A line half read is the same.
    let mut w = Window::default();
    w.feed_output(&child(1), WORKING);
    w.feed_output(&child(1), DONE);
    w.feed_rollout(&child(1), format!("{START_A}\n{DONE_A}\n{}", &SPAWN[..40]).as_bytes());
    assert_eq!(w.observe(&caught_up(1)).card, Card::Unknown);
}

#[test]
fn auto_approved_hook_does_not_show_wait() {
    let mut w = Window::default();
    w.feed_output(&child(1), IDLE);
    let hooked = Observation { permission_hook_pending: true, ..obs(1) };
    let v = w.observe(&hooked);
    assert_ne!(v.card, Card::Permission, "a hook that fired may have been approved by another hook");
    assert_eq!(v.card, Card::Unknown, "but a tool is in flight, so it is not idle either");
    assert_eq!(w.observe(&obs(1)).card, Card::IdleReady, "no hint, back to what Codex reported");
}

/// Rebinding voids the file, not the fact that this child once started work the log never ends:
/// the new file shows the turn start and end, and still says nothing about the agent it spawned.
#[test]
fn a_rebound_rollout_keeps_the_background_it_voided() {
    let mut w = Window::default();
    w.feed_output(&child(1), WORKING);
    rollout(&mut w, 1, &[START_A, SPAWN, DONE_A]);
    w.feed_output(&child(1), DONE);
    assert_eq!(w.observe(&caught_up(1)).card, Card::Unknown);
    w.reset_rollout(&child(1));
    rollout(&mut w, 1, &[START_A, DONE_A]);
    let v = w.observe(&caught_up(1));
    assert_eq!((v.card, v.background, v.reason), (Card::Unknown, Background::Unknown, Some(BACKGROUND_UNKNOWN)));
}

fn rec(outer: &str, payload: serde_json::Value) -> String {
    serde_json::json!({"timestamp": "2026-12-07T10:00:00.000Z", "type": outer, "payload": payload}).to_string()
}

fn call(name: &str, id: &str) -> String {
    rec("response_item", serde_json::json!({"type": "function_call", "name": name, "arguments": "{}", "call_id": id}))
}

fn answer(id: &str, text: &str) -> String {
    rec("response_item", serde_json::json!({"type": "function_call_output", "call_id": id, "output": text}))
}

/// What the window says once a root turn holding `between` has ended and the rollout is read to its end.
fn after_turn(between: &[String]) -> (Card, Background, Option<&'static str>) {
    let mut w = Window::default();
    w.feed_output(&child(1), WORKING);
    let mut lines = vec![START_A.to_string()];
    lines.extend_from_slice(between);
    lines.push(DONE_A.to_string());
    let lines: Vec<&str> = lines.iter().map(String::as_str).collect();
    rollout(&mut w, 1, &lines);
    w.feed_output(&child(1), DONE);
    let v = w.observe(&caught_up(1));
    (v.card, v.background, v.reason)
}

const UNKNOWN_BG: (Card, Background, Option<&str>) = (Card::Unknown, Background::Unknown, Some(BACKGROUND_UNKNOWN));
const IDLE_NONE: (Card, Background, Option<&str>) = (Card::IdleReady, Background::None, None);

/// An exec that handed control back while its process still runs (a session id, no exit code) is
/// background work the log never ends. Two shapes: Codex's plain header, and code mode's JSON
/// (fixtures/codex/exec-yield.jsonl, sampled from Codex 0.174.0).
#[test]
fn an_exec_that_yielded_with_its_process_alive_is_background() {
    let live = answer("e1", "Chunk ID: 1\nWall time: 1.0000 seconds\nProcess running with session ID 1651\nOutput:\n");
    assert_eq!(after_turn(&[call("exec_command", "e1"), live]), UNKNOWN_BG);
    let sampled: Vec<String> = include_str!("fixtures/codex/exec-yield.jsonl").lines().map(String::from).collect();
    assert_eq!(after_turn(&sampled[..2]), UNKNOWN_BG);
    // shortcut: the later poll that sees the exit is not paired back to its session, so it stays unknown.
    assert_eq!(after_turn(&sampled), UNKNOWN_BG);
}

fn exec_answer(id: &str, items: &[&str]) -> String {
    let items: Vec<_> = items.iter().map(|t| serde_json::json!({"type": "input_text", "text": t})).collect();
    rec("response_item", serde_json::json!({"type": "custom_tool_call_output", "call_id": id, "output": items}))
}

const LIVE: &str = r#"{"session_id":34452,"output":""}"#;
const EXITED: &str = r#"{"exit_code":0,"output":"ok\n"}"#;

/// One reply can hold several results: any one still running keeps the window unknown, in either order.
/// Only results that all ended read idle; a native header counts only before `Output:`.
#[test]
fn a_reply_mixing_a_live_and_an_exited_result_is_background_in_either_order() {
    let run = |items: &[&str]| after_turn(&[call("exec", "x"), exec_answer("x", items)]);
    assert_eq!(run(&[LIVE, EXITED]), UNKNOWN_BG, "C");
    assert_eq!(run(&[EXITED, LIVE]), UNKNOWN_BG, "D");
    assert_eq!(run(&[LIVE]), UNKNOWN_BG, "A");
    assert_eq!(run(&[EXITED]), IDLE_NONE, "B");
    assert_eq!(run(&[&format!("{LIVE}\n{EXITED}")]), UNKNOWN_BG, "two objects in one text");
    assert_eq!(run(&[r#"{"session_id":7,"output":"Output:\n"}"#]), UNKNOWN_BG, "stdout words inside JSON");
    let ended = r#"{"session_id":34452,"exit_code":0,"output":""}"#;
    assert_eq!(run(&[LIVE, ended]), IDLE_NONE, "G: the same session later exited");
    assert_eq!(run(&[""]), IDLE_NONE, "H");
}

#[test]
fn a_finished_command_whose_stdout_says_a_process_runs_is_not_background() {
    let done = "Wall time: 0.1 seconds\nProcess exited with code 0\nOutput:\nProcess running with session ID 9\n";
    assert_eq!(after_turn(&[call("exec_command", "e1"), answer("e1", done)]), IDLE_NONE, "E");
    let live = "Wall time: 1.0 seconds\nProcess running with session ID 9\nOutput:\n";
    assert_eq!(after_turn(&[call("exec_command", "e1"), answer("e1", live)]), UNKNOWN_BG, "F");
    assert_eq!(after_turn(&[call("exec_command", "e1"), exec_answer("e1", &[done])]), IDLE_NONE, "E in an array");
}

/// Only the answer to an exec call is asked whether its process lives: a file read or an MCP result
/// that happens to hold the same words (a `session_id`, no `exit_code`) is just text.
#[test]
fn text_that_looks_like_a_live_process_in_another_tools_answer_is_not_background() {
    let text = "Process running with session ID 5\n{\"session_id\":45191,\"output\":\"\"}";
    assert_eq!(after_turn(&[call("read_file", "r1"), answer("r1", text)]), IDLE_NONE);
    assert_eq!(after_turn(&[answer("never-called", text)]), IDLE_NONE, "an answer to no call read here");
}

/// The exec call was read from the old file and its answer would have come after the rebind.
#[test]
fn an_exec_with_no_answer_in_a_voided_rollout_keeps_the_window_unknown() {
    let mut w = Window::default();
    w.feed_output(&child(1), WORKING);
    let old = [START_A.to_string(), call("exec_command", "e1")];
    rollout(&mut w, 1, &old.iter().map(String::as_str).collect::<Vec<_>>());
    w.reset_rollout(&child(1));
    let live = answer("e1", "Wall time: 1.0000 seconds\nProcess running with session ID 1651\nOutput:\n");
    rollout(&mut w, 1, &[START_A, &live, DONE_A]);
    w.feed_output(&child(1), DONE);
    let v = w.observe(&caught_up(1));
    assert_eq!((v.card, v.background, v.reason), UNKNOWN_BG);
}

#[test]
fn an_exec_that_finished_inside_its_yield_is_not_background() {
    let done = answer("e1", "Chunk ID: 1\nWall time: 0.1000 seconds\nProcess exited with code 0\nOutput:\n");
    assert_eq!(after_turn(&[call("exec_command", "e1"), done]), IDLE_NONE);
}

#[test]
fn a_spawn_codex_refused_is_not_background_but_an_accepted_or_unanswered_one_is() {
    let refused = answer("s1", "Agent depth limit reached. Solve the task yourself.");
    assert_eq!(after_turn(&[call("spawn_agent", "s1"), refused]), IDLE_NONE);
    // The shape every real answer has (Codex 0.174.0 to 0.177.3 rollouts).
    let accepted = answer("s1", r#"{"task_name":"/root/readback"}"#);
    assert_eq!(after_turn(&[call("spawn_agent", "s1"), accepted]), UNKNOWN_BG);
    let old_shape = answer("s1", r#"{"agent_id":"019aa","nickname":null}"#);
    assert_eq!(after_turn(&[call("spawn_agent", "s1"), old_shape]), UNKNOWN_BG);
    // A key Codex may add later still counts as launched; a bare array is not an answer to a launch.
    let unknown_key = answer("s1", r#"{"thread":"/root/readback"}"#);
    assert_eq!(after_turn(&[call("spawn_agent", "s1"), unknown_key]), UNKNOWN_BG);
    let array = answer("s1", r#"["/root/readback"]"#);
    assert_eq!(after_turn(&[call("spawn_agent", "s1"), array]), IDLE_NONE);
    assert_eq!(after_turn(&[call("spawn_agent", "s1")]), UNKNOWN_BG, "no answer read: it may have started");
}

/// The file is gone for good (replaced or truncated under the reader): the turns it showed still
/// happened, and what ran behind them can no longer be known.
#[test]
fn a_voided_rollout_after_a_turn_is_unknown_not_none() {
    let mut w = Window::default();
    w.feed_output(&child(1), IDLE);
    rollout(&mut w, 1, &[START_A, DONE_A]);
    assert_eq!(w.observe(&caught_up(1)).card, Card::IdleReady);
    w.reset_rollout(&child(1));
    let v = w.observe(&obs(1));
    assert_eq!((v.card, v.background), (Card::Unknown, Background::Unknown));
}

fn activity(kind: &str, agent: &str) -> String {
    rec("event_msg", serde_json::json!({"type": "item_completed", "thread_id": "T", "turn_id": "a",
        "item": {"type": "SubAgentActivity", "kind": kind, "agent_thread_id": agent, "agent_path": "/root/x"}}))
}

/// The window once a turn holding one accepted spawn (and `activities`) has ended and the log is read whole.
fn verdict_after_spawn(activities: &[String]) -> claude_state::codex::Verdict {
    let mut w = Window::default();
    w.feed_output(&child(1), WORKING);
    let mut lines = vec![rec("session_meta", serde_json::json!({"id": "T"})), START_A.to_string(), call("spawn_agent", "s1")];
    lines.extend_from_slice(activities);
    lines.extend([answer("s1", r#"{"task_name":"/root/x"}"#), DONE_A.to_string()]);
    rollout(&mut w, 1, &lines.iter().map(String::as_str).collect::<Vec<_>>());
    w.feed_output(&child(1), DONE);
    w.observe(&caught_up(1))
}

#[test]
fn codex_background_count_comes_from_activity() {
    let running = verdict_after_spawn(&[activity("started", "g1")]);
    assert_eq!((running.card, running.background, running.background_count), (Card::RunningWithBackground, Background::Present, Some(1)));
    assert_eq!(running.background_tasks.len(), 1);
    let over = verdict_after_spawn(&[activity("started", "g1"), activity("completed", "g1")]);
    assert_eq!((over.card, over.background, over.background_count), (Card::IdleReady, Background::None, None));
    // The spawn was accepted and nothing says it started: still unknown, never idle.
    let unplaced = verdict_after_spawn(&[]);
    assert_eq!((unplaced.card, unplaced.background, unplaced.background_count), (Card::Unknown, Background::Unknown, None));
}
