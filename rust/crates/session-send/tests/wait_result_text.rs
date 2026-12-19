//! `--result-text`: a completed wait carries the answer of the turn it judged, capped at 4 KiB on a
//! character boundary, and nothing else ever does. Every expected value is a literal.
mod common;
mod wait_records;
use serde_json::{json, Value};
use std::path::Path;
use std::time::Duration;
use tally_session_send::request::Pin;
use tally_session_send::permit::WriteState;
use tally_session_send::result::{receipt, waited, Written};
use tally_session_send::wait::{End, Receipt, Wait};
use wait_records::*;

fn pin(provider: &str) -> Pin {
    Pin {
        request_id: "req-1".into(),
        address: "t1".into(),
        provider: provider.into(),
        supervisor_pid: 100,
        supervisor_start: "s".into(),
        child_pid: Some(200),
        child_start: Some("c".into()),
        conversation_id: None,
        binding_id: "b".into(),
        deadline_ms: i64::MAX,
    }
}

fn receipt_for(provider: &str) -> Receipt {
    let released_by = if provider == "claude" { "claudeQuietComposer" } else { "codexObserverIdle" };
    let turn = (provider == "codex").then(|| "T".to_string());
    Receipt { version: 1, request_id: "req-1".into(), child_pid: 200, child_start: "c".into(), released_by: released_by.into(), return_at_ms: now_ms(), turn_id: turn }
}

// ---- Claude records -------------------------------------------------------------------------

fn asst_blocks(uuid: &str, parent: &str, blocks: Value) -> String {
    let mut v = rec("assistant", uuid, Some(parent));
    v["message"] = json!({"role": "assistant", "content": blocks});
    line(v)
}

fn asst_text(uuid: &str, parent: &str, text: &str) -> String {
    asst_blocks(uuid, parent, json!([{"type": "text", "text": text}]))
}

fn tool_use(uuid: &str, parent: &str) -> String {
    asst_blocks(uuid, parent, json!([{"type": "tool_use", "id": "tu1", "name": "Bash", "input": {}}]))
}

fn thinking(uuid: &str, parent: &str) -> String {
    asst_blocks(uuid, parent, json!([{"type": "thinking", "thinking": "hmm"}]))
}

fn tool_result(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent));
    v["message"] = json!({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "tu1", "content": "out"}]});
    line(v)
}

fn close(tag: &str, parent: &str) -> String {
    [system("stop_hook_summary", &format!("S{tag}"), parent), system("turn_duration", &format!("D{tag}"), &format!("S{tag}"))].concat()
}

fn claude_history() -> String {
    [prompt("P0", None, "first"), asst_text("A0", "P0", "previous"), close("0", "A0")].concat()
}

// ---- Codex records --------------------------------------------------------------------------

fn complete(turn: &str, last: Option<&str>) -> String {
    let mut p = json!({"type": "task_complete", "turn_id": turn, "root_turn_id": turn});
    if let Some(t) = last {
        p["last_agent_message"] = json!(t);
    }
    event(p)
}

fn codex_history() -> String {
    [line(json!({"type": "session_meta", "payload": {"id": THREAD}})), started("S0"), user("S0", "first"), complete("S0", Some("previous"))].concat()
}

// ---- helpers --------------------------------------------------------------------------------

/// A typed wait (receipt attached); `want` asks for the result text.
fn open(provider: &str, path: &Path, want: bool) -> Wait {
    let mut w = Wait::open(provider, path, "do it", Duration::from_secs(60)).unwrap();
    w.attach(&pin(provider), receipt_for(provider)).unwrap();
    if want {
        w.want_result_text();
    }
    w
}

/// A Claude turn for "do it" whose records after the prompt are `body`, then closed.
fn claude_turn(tag: &str, body: &[String], want: bool) -> Value {
    let path = file_with(tag, &claude_history());
    let mut w = open("claude", &path, want);
    append(&path, &[vec![prompt("R", Some("D0"), "do it")], body.to_vec(), vec![close("1", "R")]].concat().concat());
    doc("claude", done(w.poll()))["completion"].clone()
}

/// A Codex turn T for "do it" whose end record is `end`; `after` is written in the same batch.
fn codex_turn(tag: &str, end: &str, after: &str, want: bool) -> Value {
    let path = file_with(tag, &codex_history());
    let mut w = open("codex", &path, want);
    append(&path, &[started("T"), user("T", "do it"), end.to_string(), after.to_string()].concat());
    doc("codex", done(w.poll()))["completion"].clone()
}

fn text_of(c: &Value) -> (Option<&str>, Option<&str>, Option<bool>) {
    let r = &c["resultText"];
    (r["text"].as_str(), r["source"].as_str(), r["truncated"].as_bool())
}

// ---- which text ---------------------------------------------------------------------------------

#[test]
fn r1_claude_the_last_text_of_the_turn_not_a_tool_call_or_thinking_after_it() {
    let c = claude_turn(
        "r1",
        &[asst_text("A1", "R", "first"), tool_use("A2", "A1"), tool_result("U1", "A2"), asst_text("A3", "U1", "final"), thinking("A4", "A3"), tool_use("A5", "A4")],
        true,
    );
    assert_eq!(c["state"], "completed");
    assert_eq!(text_of(&c), (Some("final"), Some("claude_transcript"), Some(false)));
}

#[test]
fn r2_claude_a_next_turn_written_right_behind_the_close_is_not_the_answer() {
    let path = file_with("r2", &claude_history());
    let mut w = open("claude", &path, true);
    append(
        &path,
        &[prompt("R", Some("D0"), "do it"), asst_text("A1", "R", "final"), close("1", "A1"), prompt("Q", Some("D1"), "something else"), asst_text("B1", "Q", "next-turn"), close("2", "B1")].concat(),
    );
    let c = doc("claude", done(w.poll()))["completion"].clone();
    assert_eq!(c["state"], "completed");
    assert_eq!(text_of(&c), (Some("final"), Some("claude_transcript"), Some(false)));
}

#[test]
fn r3_claude_a_turn_without_text_does_not_borrow_the_previous_turns_answer() {
    let c = claude_turn("r3", &[tool_use("A1", "R")], true);
    assert_eq!(c["state"], "completed");
    assert_eq!(text_of(&c), (Some(""), Some("claude_transcript"), Some(false)));
}

#[test]
fn r4_claude_a_sidechain_text_is_not_the_answer() {
    let mut side = rec("assistant", "X1", Some("A1"));
    side["isSidechain"] = json!(true);
    side["message"] = json!({"role": "assistant", "content": [{"type": "text", "text": "agent"}]});
    let c = claude_turn("r4", &[asst_text("A1", "R", "final"), line(side)], true);
    assert_eq!(text_of(&c), (Some("final"), Some("claude_transcript"), Some(false)));
}

#[test]
fn r4b_claude_several_text_blocks_of_the_last_record_are_joined_with_a_newline() {
    let c = claude_turn("r4b", &[asst_blocks("A1", "R", json!([{"type": "text", "text": "one"}, {"type": "thinking", "thinking": "x"}, {"type": "text", "text": "two"}]))], true);
    assert_eq!(text_of(&c), (Some("one\ntwo"), Some("claude_transcript"), Some(false)));
}

#[test]
fn r5_codex_a_next_turn_written_in_the_same_batch_is_not_the_answer() {
    let after = [started("U"), user("U", "something else"), complete("U", Some("next"))].concat();
    let c = codex_turn("r5", &complete("T", Some("final")), &after, true);
    assert_eq!(c["state"], "completed");
    assert_eq!(text_of(&c), (Some("final"), Some("codex_rollout"), Some(false)));
}

#[test]
fn r6_codex_a_turn_without_a_last_message_does_not_borrow_the_previous_turns() {
    for end in [complete("T", None), event(json!({"type": "task_complete", "turn_id": "T", "root_turn_id": "T", "last_agent_message": null}))] {
        let c = codex_turn("r6", &end, "", true);
        assert_eq!(c["state"], "completed");
        assert_eq!(text_of(&c), (Some(""), Some("codex_rollout"), Some(false)));
    }
}

// ---- the 4 KiB cap --------------------------------------------------------------------------------

/// (text length in bytes, truncated, characters) of the answer both providers give for `answer`.
fn capped(answer: &str) -> Vec<(String, bool)> {
    let claude = claude_turn("cap-c", &[asst_text("A1", "R", answer)], true);
    let codex = codex_turn("cap-x", &complete("T", Some(answer)), "", true);
    [claude, codex].iter().map(|c| (c["resultText"]["text"].as_str().unwrap().to_string(), c["resultText"]["truncated"].as_bool().unwrap())).collect()
}

#[test]
fn r7_the_cap_is_4096_bytes_on_a_character_boundary_for_both_providers() {
    let exact = "a".repeat(4096);
    for (t, trunc) in capped(&exact) {
        assert_eq!((t.len(), trunc), (4096, false));
    }
    let over = "a".repeat(4097);
    for (t, trunc) in capped(&over) {
        assert_eq!((t.len(), trunc), (4096, true));
    }
    // 2000 x 3-byte characters: 4095 bytes fit, the 1366th character would end at 4098.
    let han = "中".repeat(2000);
    for (t, trunc) in capped(&han) {
        assert_eq!((t.len(), trunc), (4095, true));
        assert!(han.starts_with(&t) && !t.contains('\u{FFFD}'));
    }
    // 1100 x 4-byte characters: exactly 1024 fit.
    let faces = "😀".repeat(1100);
    for (t, trunc) in capped(&faces) {
        assert_eq!((t.len(), t.chars().count(), trunc), (4096, 1024, true));
    }
}

// ---- only completed, only when asked ------------------------------------------------------------

fn has_no_result_text(c: &Value) -> bool {
    c.as_object().unwrap().get("resultText").is_none()
}

#[test]
fn r8_nothing_but_a_completed_turn_carries_a_result_text() {
    let said = asst_text("A1", "R", "something was said");
    // interrupted
    let mut v = rec("user", "I1", Some("A1"));
    v["message"] = json!({"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]});
    let path = file_with("r8-int", &claude_history());
    let mut w = open("claude", &path, true);
    append(&path, &[prompt("R", Some("D0"), "do it"), said.clone(), line(v)].concat());
    let c = doc("claude", done(w.poll()))["completion"].clone();
    assert_eq!(c["state"], "interrupted");
    assert!(has_no_result_text(&c));
    // failed
    let mut err = rec("assistant", "E1", Some("A1"));
    err["isApiErrorMessage"] = json!(true);
    err["message"] = json!({"role": "assistant", "content": [{"type": "text", "text": "API Error"}]});
    let path = file_with("r8-fail", &claude_history());
    let mut w = open("claude", &path, true);
    append(&path, &[prompt("R", Some("D0"), "do it"), said.clone(), line(err)].concat());
    let c = doc("claude", done(w.poll()))["completion"].clone();
    assert_eq!(c["state"], "failed");
    assert!(has_no_result_text(&c));
    // timed out
    let path = file_with("r8-time", &claude_history());
    let mut w = Wait::open("claude", &path, "do it", Duration::ZERO).unwrap();
    w.attach(&pin("claude"), receipt_for("claude")).unwrap();
    w.want_result_text();
    append(&path, &[prompt("R", Some("D0"), "do it"), said.clone()].concat());
    let c = doc("claude", done(w.poll()))["completion"].clone();
    assert_eq!(c["state"], "timed_out");
    assert!(has_no_result_text(&c));
    // window closed, and a wait that never got evidence (unconfirmed) even though the turn closed
    let path = file_with("r8-end", &claude_history());
    let w = open("claude", &path, true);
    assert!(has_no_result_text(&doc("claude", w.end(End::WindowClosed))["completion"]));
    let path = file_with("r8-noev", &claude_history());
    let mut bare = Wait::open("claude", &path, "do it", Duration::from_secs(60)).unwrap();
    bare.want_result_text();
    append(&path, &[prompt("R", Some("D0"), "do it"), said, close("1", "A1")].concat());
    let c = doc("claude", done(bare.poll()))["completion"].clone();
    assert_eq!(c["state"], "unconfirmed");
    assert!(has_no_result_text(&c));
    // Codex aborted
    let c = codex_turn("r8-abort", &event(json!({"type": "turn_aborted", "turn_id": "T", "reason": "interrupted"})), "", true);
    assert_eq!(c["state"], "interrupted");
    assert!(has_no_result_text(&c));
}

#[test]
fn r9_without_the_flag_a_completed_wait_has_the_keys_it_always_had() {
    for c in [claude_turn("r9-c", &[asst_text("A1", "R", "final")], false), codex_turn("r9-x", &complete("T", Some("final")), "", false)] {
        assert_eq!(c["state"], "completed");
        let mut keys: Vec<&str> = c.as_object().unwrap().keys().map(String::as_str).collect();
        keys.sort_unstable();
        assert_eq!(keys, ["cursor", "elapsedMs", "evidence", "reason", "state", "turnId"]);
    }
}

#[test]
fn r10_the_document_names_the_source_kind_and_never_a_path() {
    let path = file_with("r10", &claude_history());
    let dir = path.parent().unwrap().to_string_lossy().to_string();
    let mut w = open("claude", &path, true);
    append(&path, &[prompt("R", Some("D0"), "do it"), asst_text("A1", "R", "final"), close("1", "A1")].concat());
    let json = waited(None, "type", "submitted", Written::Known(WriteState::Whole), receipt("claude", false), done(w.poll())).to_json();
    assert!(!json.contains(&dir) && !json.contains("record.jsonl"), "{json}");
}
