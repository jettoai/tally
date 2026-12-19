//! A `--wait`'s one slot per window, the record it may follow, and the order a typed wait ends in.
//! Expected values are literals; the records are the wait tests' own (wait_records).
mod common;
#[allow(dead_code)]
mod wait_records;
use serde_json::{json, Value};
use std::cell::RefCell;
use std::time::Duration;
use tally_session_send::request::Pin;
use tally_session_send::wait::{Receipt, Wait};
use tally_session_send::wait_run::{await_typed, record_path, take_slot, Around, RecordFacts, Take, NO_RECORD, SLOT_SUFFIX};
use wait_records::{append, doc, file_with, line, now_ms, prompt, rec, system};

// ---- the slot -----------------------------------------------------------------------------

#[test]
fn one_wait_per_window_and_the_lock_is_the_file_every_build_flocks() {
    let dir = common::scratch("slot").join("state/nested");
    let Take::Held(first) = take_slot(&dir, "4242") else { panic!("the first wait takes the slot") };
    assert!(matches!(take_slot(&dir, "4242"), Take::Busy));
    assert!(matches!(take_slot(&dir, "4243"), Take::Held(_)), "another window is not affected");
    // A build that still locks the file itself (open, LOCK_EX|LOCK_NB) meets the same refusal, and the other way round.
    let file = dir.join(format!("4242{SLOT_SUFFIX}"));
    assert_eq!(SLOT_SUFFIX, ".send-wait-lock");
    let other = std::fs::OpenOptions::new().read(true).write(true).open(&file).unwrap();
    assert!(matches!(other.try_lock(), Err(std::fs::TryLockError::WouldBlock)));
    drop(first);
    other.try_lock().expect("dropping the slot released the lock");
    assert!(matches!(take_slot(&dir, "4242"), Take::Busy), "now the other holder is the one in the way");
    drop(other);
    assert!(matches!(take_slot(&dir, "4242"), Take::Held(_)));
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
}

#[test]
fn a_slot_that_cannot_be_opened_is_failed_not_busy() {
    let blocker = common::scratch("slot-blocked").join("file");
    std::fs::write(&blocker, "x").unwrap();
    assert!(matches!(take_slot(&blocker, "4242"), Take::Failed));
}

// ---- whose record -------------------------------------------------------------------------

const ID: &str = "0b1116de-a6be-4d98-aa00-ed7a9871b461";

fn claude(id: Option<&'static str>, path: Option<&'static str>, pinned: Option<&'static str>) -> RecordFacts<'static> {
    RecordFacts { provider: "claude", claude_id: id, claude_path: path, pinned_conversation: pinned, ..Default::default() }
}

#[test]
fn claude_record_is_followed_only_when_it_is_its_own_conversation() {
    let path = "/home/x/projects/-work/0b1116de-a6be-4d98-aa00-ed7a9871b461.jsonl";
    assert_eq!(record_path(&claude(Some(ID), Some(path), Some(ID))), Ok(path.to_string()));
    assert_eq!(record_path(&claude(Some(ID), Some(path), None)), Ok(path.to_string()), "an unpinned conversation matches any");
    assert_eq!(record_path(&claude(None, None, Some(ID))), Err(NO_RECORD), "nothing reported");
    assert_eq!(record_path(&claude(Some(ID), None, Some(ID))), Err(NO_RECORD));
    assert_eq!(record_path(&claude(Some(ID), Some(path), Some("ffffffff-a6be-4d98-aa00-ed7a9871b461"))), Err(NO_RECORD));
    assert_eq!(record_path(&claude(Some(ID), Some("/home/x/elsewhere.jsonl"), Some(ID))), Err(NO_RECORD));
}

#[test]
fn codex_record_needs_its_thread_binding_and_a_rollout() {
    let f = |t, b, r| RecordFacts { provider: "codex", codex_thread: t, codex_binding: b, codex_rollout: r, ..Default::default() };
    assert_eq!(record_path(&f(Some("th-1"), Some("th-1"), Some("/h/sessions/r.jsonl"))), Ok("/h/sessions/r.jsonl".to_string()));
    assert_eq!(record_path(&f(Some("th-1"), Some("th-2"), Some("/h/sessions/r.jsonl"))), Err(NO_RECORD));
    assert_eq!(record_path(&f(Some("th-1"), Some("th-1"), None)), Err(NO_RECORD));
    assert_eq!(record_path(&f(None, Some("th-1"), Some("/h/sessions/r.jsonl"))), Err(NO_RECORD));
    assert_eq!(record_path(&f(Some("th-1"), None, Some("/h/sessions/r.jsonl"))), Err(NO_RECORD));
    // Claude facts never stand in for a Codex window.
    let mixed = RecordFacts { provider: "codex", claude_id: Some(ID), claude_path: Some("/x/0b1116de-a6be-4d98-aa00-ed7a9871b461.jsonl"), ..Default::default() };
    assert_eq!(record_path(&mixed), Err(NO_RECORD));
}

// ---- the order a typed wait ends in -------------------------------------------------------

struct Fake {
    card: Option<&'static str>,
    gone: bool,
    calls: RefCell<Vec<&'static str>>,
}

impl Fake {
    fn new(card: Option<&'static str>, gone: bool) -> Self {
        Fake { card, gone, calls: RefCell::new(vec![]) }
    }
}

impl Around for Fake {
    fn window(&self) -> (Option<String>, Option<u32>) {
        self.calls.borrow_mut().push("window");
        (self.card.map(Into::into), Some(200))
    }
    fn abandoned(&self) -> bool {
        self.calls.borrow_mut().push("abandoned");
        self.gone
    }
    fn sleep(&self) {
        self.calls.borrow_mut().push("sleep");
    }
}

fn pin() -> Pin {
    Pin {
        request_id: "req-1".into(),
        address: "t1".into(),
        provider: "claude".into(),
        supervisor_pid: 100,
        supervisor_start: "s".into(),
        child_pid: Some(200),
        child_start: Some("c".into()),
        conversation_id: None,
        binding_id: "b".into(),
        deadline_ms: i64::MAX,
    }
}

fn receipt(request: &str) -> Receipt {
    Receipt { version: 1, request_id: request.into(), child_pid: 200, child_start: "c".into(), released_by: "claudeQuietComposer".into(), return_at_ms: now_ms(), turn_id: None }
}

fn asst(uuid: &str, parent: &str) -> String {
    let mut v = rec("assistant", uuid, Some(parent));
    v["message"] = json!({"role": "assistant", "stop_reason": "end_turn", "content": [{"type": "text", "text": "ok"}]});
    line(v)
}

fn tool_use(uuid: &str, parent: &str) -> String {
    let mut v = rec("assistant", uuid, Some(parent));
    v["message"] = json!({"role": "assistant", "stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "tu1", "name": "Bash", "input": {}}]});
    line(v)
}

fn history() -> String {
    [prompt("P0", None, "first"), asst("A0", "P0"), system("stop_hook_summary", "S0", "A0"), system("turn_duration", "D0", "S0")].concat()
}

fn finished_turn() -> String {
    [prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("stop_hook_summary", "S1", "A1"), system("turn_duration", "D1", "S1")].concat()
}

fn open(tag: &str, timeout: Duration) -> (std::path::PathBuf, Wait) {
    let path = file_with(tag, &history());
    let w = Wait::open("claude", &path, "do it", timeout).unwrap();
    (path, w)
}

fn completion(c: tally_session_send::result::Completion) -> (Value, i32) {
    let code = c.exit_code();
    (doc("claude", c)["completion"].clone(), code)
}

fn state(c: &Value) -> (Option<&str>, Option<&str>) {
    (c["state"].as_str(), c["reason"].as_str())
}

#[test]
fn a_turn_the_record_proved_is_not_turned_into_a_closed_window() {
    let (path, mut w) = open("proved", Duration::from_secs(60));
    let r = receipt("req-1");
    append(&path, &finished_turn());
    let around = Fake::new(None, true);
    let (c, code) = completion(await_typed(&mut w, &pin(), Some(r), &around));
    assert_eq!((state(&c), code), ((Some("completed"), Some("closed")), 0));
    assert_eq!(*around.calls.borrow(), ["window"], "the window is read, then the record answers; the supervisor is not asked");
}

#[test]
fn a_window_that_left_before_any_verdict_invalidates_the_wait() {
    let (path, mut w) = open("gone", Duration::from_secs(60));
    let r = receipt("req-1");
    append(&path, &[prompt("R", Some("D0"), "do it"), tool_use("T1", "R")].concat());
    let around = Fake::new(None, true);
    let (c, code) = completion(await_typed(&mut w, &pin(), Some(r), &around));
    assert_eq!((state(&c), code), ((Some("invalidated"), Some("window_closed")), 1));
    assert_eq!(*around.calls.borrow(), ["window", "abandoned"]);
}

#[test]
fn a_wait_sleeps_while_nothing_has_ended_and_reads_the_window_each_round() {
    let (path, mut w) = open("rounds", Duration::from_secs(60));
    let r = receipt("req-1");
    append(&path, &[prompt("R", Some("D0"), "do it"), tool_use("T1", "R")].concat());
    struct ThirdRound(Fake, std::cell::Cell<u32>);
    impl Around for ThirdRound {
        fn window(&self) -> (Option<String>, Option<u32>) {
            self.0.window()
        }
        fn abandoned(&self) -> bool {
            self.0.abandoned() || self.1.get() >= 2
        }
        fn sleep(&self) {
            self.1.set(self.1.get() + 1);
            self.0.sleep();
        }
    }
    let around = ThirdRound(Fake::new(None, false), std::cell::Cell::new(0));
    let (c, _) = completion(await_typed(&mut w, &pin(), Some(r), &around));
    assert_eq!(state(&c), (Some("invalidated"), Some("window_closed")));
    assert_eq!(*around.0.calls.borrow(), ["window", "abandoned", "sleep", "window", "abandoned", "sleep", "window", "abandoned"]);
}

#[test]
fn a_receipt_that_is_not_this_requests_ends_unconfirmed_before_the_window_is_looked_at() {
    for (label, evidence) in [("another request", Some(receipt("req-OTHER"))), ("none", None)] {
        let (path, mut w) = open(&format!("noevidence-{label}"), Duration::from_secs(60));
        // The record already holds a finished turn with this very text: nothing may borrow it.
        append(&path, &finished_turn());
        let around = Fake::new(None, false);
        let (c, code) = completion(await_typed(&mut w, &pin(), evidence, &around));
        assert_eq!((state(&c), code), ((Some("unconfirmed"), Some("no_wait_evidence")), 1), "{label}");
        assert!(around.calls.borrow().is_empty(), "{label}: nothing was read");
    }
}

#[test]
fn the_window_card_reaches_the_wait_before_the_poll_that_ends_on_the_clock() {
    let (path, mut w) = open("card", Duration::ZERO);
    let r = receipt("req-1");
    append(&path, &[prompt("R", Some("D0"), "do it"), tool_use("T1", "R")].concat());
    let (c, code) = completion(await_typed(&mut w, &pin(), Some(r), &Fake::new(Some("permission"), false)));
    assert_eq!((state(&c), code), ((Some("timed_out"), Some("no_turn_duration")), 124));
    assert_eq!((c["phase"].as_str(), c["blockedOn"].as_str()), (Some("blocked"), Some("permission")));
}

// MARK: - after_line: what a waiting send does once its line was queued

use tally_session_send::line_end::LineEnd;
use tally_session_send::result::ErrorKind;
use tally_session_send::wait_run::{after_line, Next};

fn answered_end(outcome: &str, written: Option<&str>, flag: Option<bool>, ok: bool) -> LineEnd {
    LineEnd::Answered { outcome: outcome.into(), written: written.map(Into::into), may_have_written: flag, ok, message: String::new() }
}

#[test]
fn only_an_answer_that_says_delivered_with_rc_0_goes_on_to_wait() {
    let delivered = answered_end("submitted", Some("whole"), None, true);
    let a = after_line(&delivered, 0, Some("submitted"));
    assert_eq!((a.next, a.native_prompt_seen), (Next::Await, true));
    // A window closed by moving is a delivery but never a native prompt.
    let a = after_line(&answered_end("moved-account", None, None, true), 0, Some("moved-account"));
    assert_eq!((a.next, a.native_prompt_seen), (Next::Await, false));
    // rc 0 alone is not typed: a queued line, an unanswered one and an unknown word go no further, and keep the code queueing returned.
    for (end, answer) in [(LineEnd::LeftQueued, None), (LineEnd::Unrecorded { exit_code: 0 }, None), (answered_end("injected", None, None, false), Some("injected"))] {
        assert_eq!(after_line(&end, 0, answer).next, Next::Finish(0), "{end:?}");
    }
    // A delivered answer behind a non-zero code is not waited on either.
    assert_eq!(after_line(&delivered, 3, Some("submitted")).next, Next::Finish(3));
}

#[test]
fn a_line_refused_before_a_write_ends_with_its_kinds_own_code_and_never_saw_a_prompt() {
    let a = after_line(&answered_end("refused-dialog", None, None, false), 3, Some("refused-dialog"));
    assert_eq!((a.next, a.native_prompt_seen), (Next::Finish(6), false));
    assert_eq!(after_line(&answered_end("stale-target", None, None, false), 3, Some("stale-target")).next, Next::Finish(4));
    // It may have written: the queueing's own code stands.
    assert_eq!(after_line(&answered_end("refused-dialog", None, Some(true), false), 3, Some("refused-dialog")).next, Next::Finish(3));
    assert_eq!(after_line(&LineEnd::Refused { kind: ErrorKind::Usage, message: String::new() }, 3, None).next, Next::Finish(2));
}

#[test]
fn the_clock_is_asked_before_anything_else() {
    // A withdrawn line, and an answer of refused-expired or refused-not-reporting, end the wait as expired even at rc 0.
    assert_eq!(after_line(&LineEnd::Withdrawn { message: String::new() }, 5, None).next, Next::Expired);
    assert_eq!(after_line(&answered_end("refused-expired", None, None, false), 3, Some("refused-expired")).next, Next::Expired);
    assert_eq!(after_line(&answered_end("refused-not-reporting", None, None, false), 0, Some("refused-not-reporting")).next, Next::Expired);
}
