//! Ended root turns read off a transcript with nobody waiting on a request (`ClaudeTurnStream`).
//! Records use the shapes of tests/claude_turn.rs; every expected value is a literal.
use claude_state::{ClaudeTurnStream, NativeTurnEnd};
use serde_json::{json, Value};

const SESSION: &str = "sess-1";
const TS: &str = "2026-12-08T10:00:00.000Z";
/// The same instant as TS, in epoch milliseconds: a child that started exactly then.
const START_MS: i64 = 1_796_724_000_000;

fn rec(ty: &str, uuid: &str, parent: Option<&str>, ts: &str) -> Value {
    json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": SESSION, "timestamp": ts})
}

fn prompt(uuid: &str, parent: Option<&str>) -> String {
    let mut v = rec("user", uuid, parent, TS);
    v["message"] = json!({"role": "user", "content": "do it"});
    v.to_string()
}

fn asst(uuid: &str, parent: &str) -> String {
    let mut v = rec("assistant", uuid, Some(parent), TS);
    v["message"] = json!({"role": "assistant", "content": [{"type": "text", "text": "ok"}]});
    v.to_string()
}

fn feedback(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent), TS);
    v["isMeta"] = json!(true);
    v["message"] = json!({"role": "user", "content": "Stop hook feedback:\nkeep going"});
    v.to_string()
}

fn system(subtype: &str, uuid: &str, parent: &str, ts: &str) -> String {
    let mut v = rec("system", uuid, Some(parent), ts);
    v["subtype"] = json!(subtype);
    v.to_string()
}

fn sum(uuid: &str, parent: &str) -> String {
    system("stop_hook_summary", uuid, parent, TS)
}

fn dur(uuid: &str, parent: &str) -> String {
    system("turn_duration", uuid, parent, TS)
}

fn marker(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent), TS);
    v["message"] = json!({"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]});
    v.to_string()
}

fn sidechain_close(uuid: &str, parent: &str) -> String {
    let mut v: Value = serde_json::from_str(&dur(uuid, parent)).unwrap();
    v["isSidechain"] = json!(true);
    v.to_string()
}

fn feed(s: &mut ClaudeTurnStream, lines: &[String]) -> Vec<(String, String)> {
    ends(s.feed(SESSION, START_MS, lines))
}

fn ends(e: Vec<NativeTurnEnd>) -> Vec<(String, String)> {
    e.into_iter().map(|e| (e.turn_id, e.outcome)).collect()
}

fn done(id: &str) -> (String, String) {
    (id.to_string(), "completed".to_string())
}

#[test]
fn claude_blocked_stop_only_counts_the_later_root_close() {
    let mut s = ClaudeTurnStream::default();
    // A Stop the hook blocked: the summary, the feedback, the model going on. No close yet.
    let blocked = [prompt("R", None), asst("A1", "R"), feedback("F1", "A1"), sum("S1", "F1")];
    assert_eq!(feed(&mut s, &blocked), vec![]);
    assert_eq!(feed(&mut s, &[asst("A2", "S1"), sum("S2", "A2")]), vec![], "a Stop alone is not an end");
    let close = [dur("D2", "S2")];
    assert_eq!(feed(&mut s, &close), vec![done("R")]);
    assert_eq!(feed(&mut s, &close), vec![], "the close replayed is the same turn");
}

#[test]
fn only_root_turns_advance() {
    let mut s = ClaudeTurnStream::default();
    // Three root turns; two of them have a subagent finish inside them, before the root's own close.
    assert_eq!(feed(&mut s, &[prompt("R1", None), asst("A1", "R1"), sidechain_close("SC1", "A1")]), vec![], "a subagent's end is not the turn's");
    assert_eq!(feed(&mut s, &[dur("D1", "A1"), prompt("R2", Some("D1")), asst("A2", "R2")]), vec![done("R1")]);
    assert_eq!(feed(&mut s, &[sidechain_close("SC2", "A2")]), vec![]);
    assert_eq!(feed(&mut s, &[dur("D2", "A2"), prompt("R3", Some("D2")), asst("A3", "R3"), dur("D3", "A3")]), vec![done("R2"), done("R3")]);
}

#[test]
fn a_close_that_cannot_be_traced_to_a_prompt_ends_nothing() {
    let mut s = ClaudeTurnStream::default();
    // The prompt is before what this stream saw (the file was read from its tail).
    assert_eq!(feed(&mut s, &[asst("A1", "GONE"), dur("D1", "A1")]), vec![]);
    // Another conversation's records, and a close with no assistant at all.
    let mut foreign: Value = serde_json::from_str(&prompt("X", None)).unwrap();
    foreign["sessionId"] = json!("other");
    let lines = [foreign.to_string(), prompt("R", None), dur("D", "R")];
    assert_eq!(feed(&mut s, &lines), vec![]);
}

#[test]
fn an_interrupt_and_an_api_error_end_the_turn_once() {
    let mut s = ClaudeTurnStream::default();
    let lines = [prompt("R1", None), asst("A1", "R1"), marker("M1", "A1"), dur("D1", "M1")];
    assert_eq!(feed(&mut s, &lines), vec![("R1".to_string(), "interrupted".to_string())]);
    let mut err = rec("assistant", "E2", Some("P2"), TS);
    err["isApiErrorMessage"] = json!(true);
    err["error"] = json!("rate_limit");
    let lines = [prompt("P2", None), err.to_string(), dur("D2", "E2")];
    assert_eq!(feed(&mut s, &lines), vec![("P2".to_string(), "failed".to_string())]);
}

/// The words of the interrupt marker, typed by a person (they carry `promptSource`), are a prompt of
/// their own: a turn that starts and ends, not the end of the one before it.
#[test]
fn a_typed_interrupt_lookalike_is_a_separate_completed_turn() {
    let mut s = ClaudeTurnStream::default();
    let mut typed: Value = serde_json::from_str(&marker("M", "D1")).unwrap();
    typed["promptSource"] = json!("typed");
    let lines = [prompt("p", None), asst("A1", "p"), dur("D1", "A1"), typed.to_string(), asst("A2", "M"), dur("D2", "A2")];
    assert_eq!(feed(&mut s, &lines), vec![done("p"), done("M")]);
}

#[test]
fn a_close_older_than_the_child_is_not_this_windows_turn() {
    let mut s = ClaudeTurnStream::default();
    let old = system("turn_duration", "D1", "A1", "2026-12-08T09:59:59.999Z");
    assert_eq!(feed(&mut s, &[prompt("R1", None), asst("A1", "R1"), old]), vec![]);
    // The same stream goes on: the next turn, after the child began, counts.
    assert_eq!(feed(&mut s, &[prompt("R2", Some("D1")), asst("A2", "R2"), dur("D2", "A2")]), vec![done("R2")]);
}
