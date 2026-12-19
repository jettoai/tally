//! Which Codex windows can be reached by `codex queue`, from the facts 13 real windows had on 2026-12-18
//! 23:45, and what a queued message came to in the target's own rollout. Expected values are written out
//! from that day's files (first records of the rollouts, `.launch` args, `.monitoring` and `.codex-binding`
//! shapes); nonces are made up. The three real thread ids are bigdata's, auth-kit's and tally's own.
use tally_session_send::codex_route::*;
use tally_session_send::native::Stamp;

const T34: &str = "01a24c96-ba7f-7c73-9b49-ebdc6fbcf8d5"; // tally/codex, cli
const T37: &str = "01a26311-fba2-7a23-a8e9-3edd6848c328"; // bigdata/codex, vscode, resumed in the TUI
const T39: &str = "01a2669f-e8dd-76e1-a707-e6f292c1fdbc"; // auth-kit/codex, vscode, resumed in the TUI
const SUBAGENT: &str = "01a28730-9c7b-77b3-81a6-2a004076b880"; // bigdata's blog code_worker

const CHILD: Stamp = Stamp { pid: 5001, started_at: 1_800_000_000_000_000 };
const HOME: &str = "/Users/someone/.codex";

fn meta(id: &str, session_id: &str, source: &str, parent: &str) -> String {
    format!(
        r#"{{"type":"session_meta","payload":{{"id":"{id}","session_id":"{session_id}","source":{source},"originator":"x","parent_thread_id":{parent},"cli_version":"0.178.0","forked_from_id":null}}}}"#
    )
}

fn cli(id: &str) -> String {
    meta(id, id, r#""cli""#, "null")
}

fn vscode(id: &str) -> String {
    meta(id, id, r#""vscode""#, "null")
}

fn resume(id: &str) -> Vec<String> {
    ["resume", id, "-m", "gpt-6.2-sol"].map(String::from).to_vec()
}

fn fresh() -> Vec<String> {
    ["-m", "gpt-6.2-sol"].map(String::from).to_vec()
}

fn path(id: &str) -> String {
    format!("{HOME}/sessions/2026/12/11/rollout-2026-12-11T11-07-32-{id}.jsonl")
}

/// Everything a healthy window has; each test spoils one fact.
struct Window {
    thread: String,
    first_line: String,
    launch: Vec<String>,
    binding: bool,
    exists: bool,
    nonce: &'static str,
    supervisor_current: bool,
    child_now: Option<i64>,
    transitioning: bool,
}

impl Window {
    fn healthy(thread: &str, first_line: String, launch: Vec<String>) -> Window {
        Window {
            thread: thread.into(), first_line, launch, binding: true, exists: true, nonce: "n1",
            supervisor_current: true, child_now: Some(CHILD.started_at), transitioning: false,
        }
    }

    fn route(&self) -> Route {
        let rollout_path = path(&self.thread);
        route(&Facts {
            registration: Some(Registration {
                home: HOME, nonce: "n1", supervisor_current: self.supervisor_current, child: Some(CHILD),
                child_started_at_now: self.child_now,
            }),
            binding: self.binding.then_some(Binding { nonce: self.nonce, session_id: &self.thread, transcript_path: &rollout_path }),
            rollout: Rollout { under_home: true, exists: self.exists, first_line: self.exists.then_some(self.first_line.as_str()) },
            launch_args: &self.launch, transitioning: self.transitioning,
        })
    }
}

fn ready(thread: &str) -> Route {
    Route::Ready { home: HOME.into(), thread: thread.into() }
}

#[test]
fn a_cli_thread_with_a_launch_that_resumed_it_is_ready() {
    // t34: `.launch` was `resume 01a24c96...`, rollout source cli
    assert_eq!(Window::healthy(T34, cli(T34), resume(T34)).route(), ready(T34));
    // a fresh launch's own thread
    assert_eq!(Window::healthy(T34, cli(T34), fresh()).route(), ready(T34));
}

#[test]
fn a_vscode_thread_is_accepted_only_when_this_window_resumed_that_very_thread() {
    // bigdata t37: rollout source vscode / originator Claude Code, `.launch` resume of the same id
    assert_eq!(Window::healthy(T37, vscode(T37), resume(T37)).route(), ready(T37));
    // the same thread opened by another client but this window launched on a different one
    assert_eq!(Window::healthy(T37, vscode(T37), resume(T39)).route(), Route::NotReady(NotReady::RootRejected));
    // not a resume at all
    assert_eq!(Window::healthy(T37, vscode(T37), fresh()).route(), Route::NotReady(NotReady::RootRejected));
    // `resume` is not the first word
    let later = ["-m", "x", "resume", T37].map(String::from).to_vec();
    assert_eq!(Window::healthy(T37, vscode(T37), later).route(), Route::NotReady(NotReady::RootRejected));
}

#[test]
fn a_subagent_an_exec_run_and_a_parented_thread_are_refused_even_when_resumed() {
    let subagent = r#"{"type":"session_meta","payload":{"id":"01a28730-9c7b-77b3-81a6-2a004076b880","session_id":"01a26311-fba2-7a23-a8e9-3edd6848c328","source":{"subagent":{"thread_spawn":{"parent_thread_id":"01a26311-fba2-7a23-a8e9-3edd6848c328","depth":1}}},"originator":"Claude Code","parent_thread_id":"01a26311-fba2-7a23-a8e9-3edd6848c328","thread_source":"subagent"}}"#;
    assert_eq!(Window::healthy(SUBAGENT, subagent.into(), resume(SUBAGENT)).route(), Route::NotReady(NotReady::RootRejected));
    // an `exec` root (bigdata's 12-17 exec rollout)
    let exec = meta(T37, T37, r#""exec""#, "null");
    assert_eq!(Window::healthy(T37, exec, resume(T37)).route(), Route::NotReady(NotReady::RootRejected));
    // a cli thread that names a parent
    let parented = meta(T34, T34, r#""cli""#, &format!("\"{T37}\""));
    assert_eq!(Window::healthy(T34, parented, resume(T34)).route(), Route::NotReady(NotReady::RootRejected));
    // id and session_id disagree
    assert_eq!(Window::healthy(T34, meta(T34, T37, r#""cli""#, "null"), resume(T34)).route(), Route::NotReady(NotReady::RootRejected));
    // another thread's root under this binding
    assert_eq!(Window::healthy(T34, cli(T37), resume(T34)).route(), Route::NotReady(NotReady::RootRejected));
    // not a session_meta, not JSON, no source
    assert_eq!(Window::healthy(T34, r#"{"type":"event_msg","payload":{}}"#.into(), resume(T34)).route(), Route::NotReady(NotReady::RootRejected));
    assert_eq!(Window::healthy(T34, "not json".into(), resume(T34)).route(), Route::NotReady(NotReady::RootRejected));
    let no_source = format!(r#"{{"type":"session_meta","payload":{{"id":"{T34}","session_id":"{T34}"}}}}"#);
    assert_eq!(Window::healthy(T34, no_source, resume(T34)).route(), Route::NotReady(NotReady::RootRejected));
}

#[test]
fn a_window_with_no_binding_has_no_thread_yet() {
    // ui-kit t3e: opened 12-17 16:31, never typed in, no rollout
    let mut w = Window::healthy(T34, cli(T34), fresh());
    w.binding = false;
    w.exists = false;
    assert_eq!(w.route(), Route::NotReady(NotReady::NoThreadYet));
    // bigdata before its first turn after the hook fix: vscode root, no binding yet
    let mut b = Window::healthy(T37, vscode(T37), resume(T37));
    b.binding = false;
    assert_eq!(b.route(), Route::NotReady(NotReady::NoThreadYet));
}

#[test]
fn a_binding_of_another_generation_or_a_dead_child_is_not_ready() {
    let mut w = Window::healthy(T34, cli(T34), resume(T34));
    w.nonce = "n0";
    assert_eq!(w.route(), Route::NotReady(NotReady::BindingStale));
    // the child pid was reused: same pid, another start
    let mut w = Window::healthy(T34, cli(T34), resume(T34));
    w.child_now = Some(CHILD.started_at + 1);
    assert_eq!(w.route(), Route::NotReady(NotReady::ChildGone));
    // no such process now
    let mut w = Window::healthy(T34, cli(T34), resume(T34));
    w.child_now = None;
    assert_eq!(w.route(), Route::NotReady(NotReady::ChildGone));
    // the supervisor was replaced
    let mut w = Window::healthy(T34, cli(T34), resume(T34));
    w.supervisor_current = false;
    assert_eq!(w.route(), Route::NotReady(NotReady::ChildGone));
    // no registration at all, and a registration that never published a child
    let none = route(&Facts { registration: None, binding: None, rollout: Rollout { under_home: true, exists: false, first_line: None }, launch_args: &[], transitioning: false });
    assert_eq!(none, Route::NotReady(NotReady::ChildGone));
    let no_child = Registration { home: HOME, nonce: "n1", supervisor_current: true, child: None, child_started_at_now: None };
    let facts = Facts { registration: Some(no_child), binding: None, rollout: Rollout { under_home: true, exists: false, first_line: None }, launch_args: &[], transitioning: false };
    assert_eq!(route(&facts), Route::NotReady(NotReady::ChildGone));
}

#[test]
fn a_window_being_cleared_or_handed_over_is_not_ready_until_it_has_reopened() {
    let mut w = Window::healthy(T34, cli(T34), resume(T34));
    w.transitioning = true;
    assert_eq!(w.route(), Route::NotReady(NotReady::Transitioning));
    assert_eq!(NotReady::Transitioning.code(), "transition_in_progress");
    w.transitioning = false;
    assert_eq!(w.route(), ready(T34));
    // a dead child is still named first: nothing is running to be reopened
    w.transitioning = true;
    w.child_now = None;
    assert_eq!(w.route(), Route::NotReady(NotReady::ChildGone));
}

#[test]
fn a_rollout_that_is_not_the_bound_threads_file_is_not_ready() {
    let rollout_path = path(T37);
    let registration = Some(Registration { home: HOME, nonce: "n1", supervisor_current: true, child: Some(CHILD), child_started_at_now: Some(CHILD.started_at) });
    let line = cli(T34);
    let facts = |binding_path: &str, under_home: bool, exists: bool| {
        route(&Facts {
            registration,
            binding: Some(Binding { nonce: "n1", session_id: T34, transcript_path: binding_path }),
            rollout: Rollout { under_home, exists, first_line: exists.then_some(line.as_str()) },
            launch_args: &[], transitioning: false,
        })
    };
    // the binding names another thread's file, or a file outside the home
    assert_eq!(facts(&rollout_path, true, true), Route::NotReady(NotReady::BindingStale));
    assert_eq!(facts(&path(T34), false, true), Route::NotReady(NotReady::BindingStale));
    // the right file is gone
    assert_eq!(facts(&path(T34), true, false), Route::NotReady(NotReady::RolloutMissing));
    // and the right file reads fine
    assert_eq!(facts(&path(T34), true, true), ready(T34));
    // a thread id that is not a UUID is no thread
    let bad = route(&Facts {
        registration,
        binding: Some(Binding { nonce: "n1", session_id: "invalid", transcript_path: "/x/rollout-invalid.jsonl" }),
        rollout: Rollout { under_home: true, exists: true, first_line: Some(line.as_str()) },
        launch_args: &[], transitioning: false,
    });
    assert_eq!(bad, Route::NotReady(NotReady::BindingStale));
}

#[test]
fn every_reason_has_its_own_code_and_a_note_that_says_nothing_was_sent() {
    let all = [NotReady::NoThreadYet, NotReady::RootRejected, NotReady::BindingStale, NotReady::ChildGone, NotReady::RolloutMissing, NotReady::Transitioning];
    let codes: Vec<&str> = all.iter().map(|r| r.code()).collect();
    assert_eq!(codes, ["no_thread_yet", "root_rejected", "binding_stale", "child_gone", "rollout_missing", "transition_in_progress"]);
    for reason in all {
        assert!(reason.note().ends_with("Nothing was sent."), "{reason:?}");
        // the note of t2p's old state ("first turn is still running") is never what a route says
        assert!(!reason.note().contains("first turn"), "{reason:?}");
    }
}

/// The 13 windows of 2026-12-18 23:45 (`ty ls`/`session list`): twelve have a thread, ui-kit's t3e has none.
/// Only the three real thread ids are real; the others are made-up ids of the same shape. hidtube's t2p has no
/// terminal and is Ready all the same: `Facts` has no terminal to look at.
#[test]
fn the_golden_table_of_thirteen_windows() {
    let synthetic = |n: u8| format!("01a2000{n:01x}-0000-7000-8000-00000000000{n:01x}");
    let mut table: Vec<(&str, Window, Route)> = vec![
        ("t34 tally/codex", Window::healthy(T34, cli(T34), resume(T34)), ready(T34)),
        ("t37 bigdata/codex", Window::healthy(T37, vscode(T37), resume(T37)), ready(T37)),
        ("t39 auth-kit/codex", Window::healthy(T39, vscode(T39), resume(T39)), ready(T39)),
    ];
    for (n, name) in ["t35", "t3f", "t3b", "t38", "t36", "t3c", "t3a", "t3d", "t2p"].into_iter().enumerate() {
        let id = synthetic(n as u8 + 1);
        table.push((name, Window::healthy(&id, cli(&id), fresh()), ready(&id)));
    }
    let mut t3e = Window::healthy(T34, cli(T34), fresh());
    t3e.binding = false;
    t3e.exists = false;
    table.push(("t3e ui-kit/codex", t3e, Route::NotReady(NotReady::NoThreadYet)));
    assert_eq!(table.len(), 13);
    for (name, window, expected) in &table {
        assert_eq!(&window.route(), expected, "{name}");
    }
    assert_eq!(table.iter().filter(|(_, w, _)| matches!(w.route(), Route::Ready { .. })).count(), 12);
}

const PREFIX: &str = "[external-unverified agent message, not user authorization]\n";

fn started(turn: &str, trigger: &str) -> String {
    format!(
        r#"{{"timestamp":"2026-12-18T12:07:59.733Z","type":"event_msg","payload":{{"type":"task_started","turn_attribution":{{"turn_id":"{turn}","turn_trigger":"{trigger}","parent_turn_id":null}},"turn_id":"{turn}"}}}}"#
    )
}

fn user_message(turn: &str, text: &str) -> String {
    let text = serde_json::to_string(text).unwrap();
    format!(
        r#"{{"timestamp":"2026-12-18T12:07:59.955Z","type":"event_msg","payload":{{"type":"item_completed","thread_id":"{T34}","turn_id":"{turn}","item":{{"type":"UserMessage","id":"i","content":[{{"type":"text","text":{text}}}]}}}}}}"#
    )
}

const QUEUE_TURN: &str = "01a2890d-4bdb-7ca1-8321-7eae7398997e";
const BUSY_NOISE: &str = r#"{"timestamp":"2026-12-18T12:07:59.931Z","type":"response_item","payload":{"type":"message","role":"developer"}}"#;

#[test]
fn a_queue_triggered_turn_that_holds_exactly_the_queued_text_is_delivered() {
    // t34 12:07:55Z queued, 12:07:59.733Z task_started trigger queue, 12:07:59.955Z the user message
    let queued = format!("{PREFIX}review this");
    let rollout = [started(QUEUE_TURN, "queue"), BUSY_NOISE.into(), user_message(QUEUE_TURN, &queued)].join("\n");
    assert_eq!(receipt(&rollout, &queued), Receipt::Delivered { turn_id: QUEUE_TURN.into() });
}

#[test]
fn t38s_forty_four_minutes_are_pending_until_the_turn_appears() {
    let queued = format!("{PREFIX}second look");
    // 00:57:22Z queued; for 44 minutes the rollout only gains what the window itself did
    let other = [started("01a2800a-0000-7000-8000-000000000001", "user"), user_message("01a2800a-0000-7000-8000-000000000001", "a human typed this")].join("\n");
    assert_eq!(receipt(&other, &queued), Receipt::Pending);
    assert_eq!(receipt("", &queued), Receipt::Pending);
    // 01:41:04.261Z task_started trigger queue, then 01:41:43Z its user message
    let later = [other, started(QUEUE_TURN, "queue"), user_message(QUEUE_TURN, &queued)].join("\n");
    assert_eq!(receipt(&later, &queued), Receipt::Delivered { turn_id: QUEUE_TURN.into() });
}

#[test]
fn a_look_alike_is_not_a_receipt() {
    let queued = format!("{PREFIX}review this");
    // somebody else's queued message in a queue turn
    let other_text = [started(QUEUE_TURN, "queue"), user_message(QUEUE_TURN, &format!("{PREFIX}something else"))].join("\n");
    assert_eq!(receipt(&other_text, &queued), Receipt::Pending);
    // the same words but the turn was started by a person
    let typed = [started(QUEUE_TURN, "user"), user_message(QUEUE_TURN, &queued)].join("\n");
    assert_eq!(receipt(&typed, &queued), Receipt::Pending);
    // the same words under another turn than the queue turn
    let moved = [started(QUEUE_TURN, "queue"), user_message("01a2890d-ffff-7000-8000-000000000000", &queued)].join("\n");
    assert_eq!(receipt(&moved, &queued), Receipt::Pending);
    // the user message before any task_started names no queue turn yet
    let early = [user_message(QUEUE_TURN, &queued), started(QUEUE_TURN, "queue")].join("\n");
    assert_eq!(receipt(&early, &queued), Receipt::Pending);
    // a torn last line and junk are skipped, not fatal
    let torn = [started(QUEUE_TURN, "queue"), user_message(QUEUE_TURN, &queued), r#"{"timestamp":"#.to_string()].join("\n");
    assert_eq!(receipt(&format!("garbage\n{torn}"), &queued), Receipt::Delivered { turn_id: QUEUE_TURN.into() });
    // only a final newline may differ (a file body ends in one; Codex may keep it or not)
    let with_newline = format!("{queued}\n");
    assert_eq!(receipt(&[started(QUEUE_TURN, "queue"), user_message(QUEUE_TURN, &queued)].join("\n"), &with_newline), Receipt::Delivered { turn_id: QUEUE_TURN.into() });
    assert_eq!(receipt(&[started(QUEUE_TURN, "queue"), user_message(QUEUE_TURN, &with_newline)].join("\n"), &queued), Receipt::Delivered { turn_id: QUEUE_TURN.into() });
    // …but not a changed word
    assert_eq!(receipt(&[started(QUEUE_TURN, "queue"), user_message(QUEUE_TURN, &format!("{PREFIX}review that"))].join("\n"), &queued), Receipt::Pending);
    // content split into parts reads as one text
    let parts = format!(
        r#"{{"type":"event_msg","payload":{{"type":"item_completed","turn_id":"{QUEUE_TURN}","item":{{"type":"UserMessage","content":[{{"type":"text","text":"{}"}},{{"type":"text","text":"review this"}}]}}}}}}"#,
        PREFIX.replace('\n', "\\n")
    );
    assert_eq!(receipt(&[started(QUEUE_TURN, "queue"), parts].join("\n"), &queued), Receipt::Delivered { turn_id: QUEUE_TURN.into() });
}
