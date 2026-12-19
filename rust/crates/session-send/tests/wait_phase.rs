//! `phase` of a `--wait` that ran out of time: it is read from the window's state card the caller
//! reports with `note_window`, never from silence. Every expected value is a literal.
mod common;
mod wait_records;
use serde_json::{json, Value};
use std::path::Path;
use std::time::Duration;
use tally_session_send::request::Pin;
use tally_session_send::result::{sent, Receipt as DocReceipt};
use tally_session_send::wait::{End, Poll, Receipt, Wait};
use wait_records::*;

fn pin(provider: &str, child: Option<u32>) -> Pin {
    Pin {
        request_id: "req-1".into(),
        address: "t1".into(),
        provider: provider.into(),
        supervisor_pid: 100,
        supervisor_start: "s".into(),
        child_pid: child,
        child_start: Some("c".into()),
        conversation_id: None,
        binding_id: "b".into(),
        deadline_ms: i64::MAX,
    }
}

fn receipt_for(provider: &str, turn: Option<&str>) -> Receipt {
    let released_by = if provider == "claude" { "claudeQuietComposer" } else { "codexObserverIdle" };
    Receipt { version: 1, request_id: "req-1".into(), child_pid: 200, child_start: "c".into(), released_by: released_by.into(), return_at_ms: now_ms(), turn_id: turn.map(Into::into) }
}

// ---- Claude records -------------------------------------------------------------------------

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

fn claude_history() -> String {
    [prompt("P0", None, "first"), asst("A0", "P0"), system("stop_hook_summary", "S0", "A0"), system("turn_duration", "D0", "S0")].concat()
}

// ---- Codex records --------------------------------------------------------------------------

fn complete(turn: &str) -> String {
    event(json!({"type": "task_complete", "turn_id": turn, "root_turn_id": turn, "last_agent_message": "done"}))
}

fn codex_history() -> String {
    [line(json!({"type": "session_meta", "payload": {"id": THREAD}})), started("S0"), user("S0", "first"), complete("S0")].concat()
}

// ---- helpers --------------------------------------------------------------------------------

/// A wait with the receipt of a typed line attached (the pin names child 200).
fn typed(provider: &str, path: &Path, timeout: Duration) -> Wait {
    let mut w = Wait::open(provider, path, "do it", timeout).unwrap();
    let turn = if provider == "codex" { Some("T") } else { None };
    w.attach(&pin(provider, Some(200)), receipt_for(provider, turn)).unwrap();
    w
}

/// A Claude window with this request's prompt in the record and the turn still open (a tool call).
fn claude_running(tag: &str, timeout: Duration) -> (std::path::PathBuf, Wait) {
    let path = file_with(tag, &claude_history());
    let w = typed("claude", &path, timeout);
    append(&path, &[prompt("R", Some("D0"), "do it"), tool_use("T1", "R")].concat());
    (path, w)
}

/// A Codex window with this request's turn T open in the record.
fn codex_running(tag: &str, timeout: Duration) -> (std::path::PathBuf, Wait) {
    let path = file_with(tag, &codex_history());
    let w = typed("codex", &path, timeout);
    append(&path, &[started("T"), user("T", "do it")].concat());
    (path, w)
}

/// The `completion` object, with the exit code that went with it.
fn finish(provider: &str, w: &mut Wait) -> (Value, i32) {
    let c = done(w.poll());
    let code = c.exit_code();
    (doc(provider, c)["completion"].clone(), code)
}

fn phase_of(c: &Value) -> (Option<&str>, Option<&str>) {
    (c["phase"].as_str(), c["blockedOn"].as_str())
}

/// Long enough that a loaded machine still polls once before it passes; the tests sleep past it.
const STILL: Duration = Duration::from_millis(1000);

// ---- blocked ----------------------------------------------------------------------------------

#[test]
fn p1_p2_claude_dialog_at_the_deadline_is_blocked_with_its_kind() {
    for (card, kind) in [("permission", "permission"), ("question", "question")] {
        let (_p, mut w) = claude_running(&format!("p1-{card}"), Duration::ZERO);
        w.note_window(Some(card), Some(200));
        let (c, code) = finish("claude", &mut w);
        assert_eq!((c["state"].as_str(), c["reason"].as_str()), (Some("timed_out"), Some("no_turn_duration")));
        assert_eq!(phase_of(&c), (Some("blocked"), Some(kind)));
        assert_eq!(code, 124);
    }
}

#[test]
fn p3_p4_codex_dialog_at_the_deadline_is_blocked_with_its_kind() {
    for (card, kind) in [("permission", "permission"), ("question", "question")] {
        let (_p, mut w) = codex_running(&format!("p3-{card}"), Duration::ZERO);
        w.note_window(Some(card), Some(200));
        let (c, code) = finish("codex", &mut w);
        assert_eq!((c["state"].as_str(), c["reason"].as_str()), (Some("timed_out"), Some("turn_running")));
        assert_eq!(phase_of(&c), (Some("blocked"), Some(kind)));
        assert_eq!(code, 124);
    }
}

fn dialog_closes(provider: &str, w: &mut Wait) {
    w.note_window(Some("permission"), Some(200));
    assert!(matches!(w.poll(), Poll::Pending));
    w.note_window(Some("running"), Some(200));
    std::thread::sleep(Duration::from_millis(1100));
    let (c, _) = finish(provider, w);
    assert_eq!(phase_of(&c), (Some("running"), None));
    assert!(c.as_object().unwrap().get("blockedOn").is_none());
}

#[test]
fn p5_the_dialog_closing_moves_the_phase_back_to_running() {
    let (_p, mut w) = claude_running("p5-claude", STILL);
    dialog_closes("claude", &mut w);
    let (_p, mut w) = codex_running("p5-codex", STILL);
    dialog_closes("codex", &mut w);
}

#[test]
fn p6_a_dialog_opening_late_moves_the_phase_to_blocked() {
    for provider in ["claude", "codex"] {
        let (_p, mut w) = if provider == "claude" { claude_running("p6-c", STILL) } else { codex_running("p6-x", STILL) };
        w.note_window(Some("running"), Some(200));
        assert!(matches!(w.poll(), Poll::Pending));
        w.note_window(Some("permission"), Some(200));
        std::thread::sleep(Duration::from_millis(1100));
        let (c, _) = finish(provider, &mut w);
        assert_eq!(phase_of(&c), (Some("blocked"), Some("permission")));
    }
}

// ---- counter-examples: no dialog signal, no `blocked` --------------------------------------------

fn long_silence(provider: &str) {
    for reading in [(Some("idleReady"), Some(200)), (None, None)] {
        let (_p, mut w) = if provider == "claude" { claude_running("p7-c", STILL) } else { codex_running("p7-x", STILL) };
        // No record is written after the prompt for the whole wait; each poll reads the same non-dialog card.
        for _ in 0..3 {
            w.note_window(reading.0, reading.1);
            let p = w.poll();
            assert!(matches!(p, Poll::Pending), "{provider} {reading:?} {p:?}");
            std::thread::sleep(Duration::from_millis(100));
        }
        std::thread::sleep(Duration::from_millis(1000));
        w.note_window(reading.0, reading.1);
        let (c, code) = finish(provider, &mut w);
        assert_eq!(phase_of(&c), (Some("running"), None), "{provider} {reading:?}");
        assert_eq!(code, 124);
    }
}

#[test]
fn p7_claude_long_silence_without_a_dialog_signal_is_running_never_blocked() {
    long_silence("claude");
}

#[test]
fn p7_codex_long_silence_without_a_dialog_signal_is_running_never_blocked() {
    long_silence("codex");
}

#[test]
fn p8_a_dialog_of_another_child_is_not_blocked() {
    let (_p, mut w) = claude_running("p8", Duration::ZERO);
    w.note_window(Some("permission"), Some(201));
    let (c, _) = finish("claude", &mut w);
    assert_eq!(phase_of(&c), (Some("running"), None));
}

#[test]
fn p9_cards_that_are_not_a_confirmed_dialog_are_not_blocked() {
    for card in ["loginFailed", "unknown", "runningWithBackground", "running", "Permission", "permission "] {
        let (_p, mut w) = claude_running("p9", Duration::ZERO);
        w.note_window(Some(card), Some(200));
        let (c, _) = finish("claude", &mut w);
        assert_eq!(phase_of(&c), (Some("running"), None), "card {card}");
    }
}

#[test]
fn p10_a_pin_without_a_child_never_reports_blocked() {
    // The wait only takes a receipt for a pin that names a child, so the pin's child is None on a wait
    // that never attached; the dialog then is not read as anything.
    let path = file_with("p10", &claude_history());
    let mut w = Wait::open("claude", &path, "do it", Duration::ZERO).unwrap();
    w.note_window(Some("permission"), None);
    append(&path, &[prompt("R", Some("D0"), "do it"), tool_use("T1", "R")].concat());
    let c = done(w.poll());
    assert_eq!((c.state, c.phase), ("unconfirmed", None));
}

#[test]
fn p16_a_dialog_of_a_later_turn_is_not_this_requests_but_the_same_turns_is() {
    // This request R has its Stop but no turn_duration (sdk-cli never writes one); the same child then opens turn N.
    let stop = |p: &std::path::PathBuf| append(p, &system("stop_hook_summary", "S1", "T1"));
    let (p, mut w) = claude_running("p16-later", Duration::ZERO);
    stop(&p);
    append(&p, &[prompt("N", Some("S1"), "another"), tool_use("T2", "N")].concat());
    w.note_window(Some("permission"), Some(200));
    let (c, code) = finish("claude", &mut w);
    assert_eq!((c["state"].as_str(), c["reason"].as_str()), (Some("timed_out"), Some("no_turn_duration")));
    assert_eq!(phase_of(&c), (Some("running"), None));
    assert!(c.as_object().unwrap().get("blockedOn").is_none());
    assert_eq!(code, 124);
    // Control: no later prompt, the same card is this request's.
    let (p, mut w) = claude_running("p16-same", Duration::ZERO);
    stop(&p);
    w.note_window(Some("permission"), Some(200));
    let (c, _) = finish("claude", &mut w);
    assert_eq!(phase_of(&c), (Some("blocked"), Some("permission")));
}

// ---- the other phases ---------------------------------------------------------------------------

#[test]
fn p11_a_line_that_never_reached_the_window_is_queued() {
    let path = file_with("p11", &claude_history());
    let mut w = Wait::open("claude", &path, "do it", Duration::from_secs(60)).unwrap();
    w.note_window(Some("permission"), Some(200));
    let c = w.end(End::NotTyped);
    assert_eq!(c.exit_code(), 124);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["reason"].as_str(), d["completion"]["phase"].as_str()), (Some("not_typed"), Some("queued")));
    assert!(d["completion"].as_object().unwrap().get("blockedOn").is_none());
}

#[test]
fn p12_p13_typed_but_the_prompt_not_in_the_record_is_sent_or_blocked() {
    let path = file_with("p12", &claude_history());
    let mut w = typed("claude", &path, Duration::ZERO);
    let (c, _) = finish("claude", &mut w);
    assert_eq!((c["reason"].as_str(), phase_of(&c)), (Some("prompt_not_seen"), (Some("sent"), None)));
    let path = file_with("p13", &claude_history());
    let mut w = typed("claude", &path, Duration::ZERO);
    w.note_window(Some("question"), Some(200));
    let (c, _) = finish("claude", &mut w);
    assert_eq!((c["reason"].as_str(), phase_of(&c)), (Some("prompt_not_seen"), (Some("blocked"), Some("question"))));
}

#[test]
fn p14_only_timed_out_carries_a_phase() {
    // completed, even with a dialog card noted
    let path = file_with("p14-done", &claude_history());
    let mut w = typed("claude", &path, Duration::from_secs(60));
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("stop_hook_summary", "S1", "A1"), system("turn_duration", "D1", "S1")].concat());
    w.note_window(Some("permission"), Some(200));
    let (c, code) = finish("claude", &mut w);
    assert_eq!((c["state"].as_str(), code), (Some("completed"), 0));
    assert_eq!(phase_of(&c), (None, None));
    assert!(c.as_object().unwrap().get("phase").is_none());
    // closed window, no evidence, and a wait that never got evidence
    let path = file_with("p14-end", &claude_history());
    let mut w = typed("claude", &path, Duration::from_secs(60));
    w.note_window(Some("permission"), Some(200));
    for how in [End::WindowClosed, End::NoEvidence] {
        let c = doc("claude", w.end(how))["completion"].clone();
        assert!(c.as_object().unwrap().get("phase").is_none() && c.as_object().unwrap().get("blockedOn").is_none(), "{how:?}");
    }
    let mut bare = Wait::open("claude", &path, "do it", Duration::ZERO).unwrap();
    bare.note_window(Some("permission"), Some(200));
    let c = doc("claude", done(bare.poll()))["completion"].clone();
    assert_eq!(c["state"], "unconfirmed");
    assert!(c.as_object().unwrap().get("phase").is_none());
}

#[test]
fn p15_what_does_not_wait_stays_byte_for_byte() {
    let mut s = sent(None, "type", "submitted", DocReceipt { state: "unconfirmed", evidence: None });
    s.request_id = "r".into();
    assert_eq!(
        s.to_json(),
        r#"{"schemaVersion":1,"requestId":"r","target":null,"transport":{"kind":"type","state":"submitted","written":"unknown"},"receipt":{"state":"unconfirmed","evidence":null},"completion":{"state":"not_requested","turnId":null,"cursor":null},"error":null}"#
    );
    // A completed wait has exactly the keys it had before phase existed.
    let path = file_with("p15", &claude_history());
    let mut w = typed("claude", &path, Duration::from_secs(60));
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("stop_hook_summary", "S1", "A1"), system("turn_duration", "D1", "S1")].concat());
    let (c, _) = finish("claude", &mut w);
    let mut keys: Vec<&str> = c.as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(keys, ["cursor", "elapsedMs", "evidence", "reason", "state", "turnId"]);
}
