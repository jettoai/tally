//! `result_text()` of the two turn judges: Some only for a `Completed` verdict, and only the judged
//! turn's own last answer. The JSON shape and the 4 KiB cases live in session-send's wait_result_text.rs.
use claude_state::codex::CodexTurn;
use claude_state::{ClaudeTurn, WaitEvidence};
use serde_json::{json, Value};

fn line(v: Value) -> String {
    format!("{v}\n")
}

fn ts() -> String {
    "2026-12-08T10:00:00.000Z".to_string()
}

fn evidence(turn: Option<&str>) -> WaitEvidence {
    WaitEvidence { released_by: "claudeQuietComposer".into(), return_at_ms: 1_796_724_000_000 - 1000, turn_id: turn.map(Into::into) }
}

fn claude(uuid: &str, ty: &str, parent: Option<&str>, message: Value) -> String {
    line(json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": "s", "timestamp": ts(), "message": message}))
}

fn claude_close(parent: &str) -> String {
    line(json!({"type": "system", "subtype": "turn_duration", "uuid": "D", "parentUuid": parent, "isSidechain": false, "sessionId": "s", "timestamp": ts()}))
}

fn codex(payload: Value) -> String {
    line(json!({"timestamp": ts(), "type": "event_msg", "payload": payload}))
}

#[test]
fn claude_result_text_is_some_only_once_the_turn_is_completed() {
    let mut t = ClaudeTurn::new("go");
    t.feed(claude("P0", "user", None, json!({"role": "user", "content": "old"})).as_bytes());
    t.submit();
    t.set_evidence(evidence(None));
    t.feed(claude("R", "user", Some("P0"), json!({"role": "user", "content": "go"})).as_bytes());
    t.feed(claude("A1", "assistant", Some("R"), json!({"role": "assistant", "content": [{"type": "text", "text": "answer"}]})).as_bytes());
    assert_eq!(t.result_text(), None, "a turn that has not closed has no result");
    t.feed(claude_close("A1").as_bytes());
    t.seal();
    let r = t.result_text().unwrap();
    assert_eq!((r.text.as_str(), r.source, r.truncated), ("answer", "claude_transcript", false));
}

#[test]
fn claude_result_text_is_none_for_a_turn_that_did_not_complete() {
    let mut t = ClaudeTurn::new("go");
    t.submit();
    t.feed(claude("R", "user", None, json!({"role": "user", "content": "go"})).as_bytes());
    t.feed(claude("A1", "assistant", Some("R"), json!({"role": "assistant", "content": [{"type": "text", "text": "answer"}]})).as_bytes());
    t.feed(claude_close("A1").as_bytes());
    t.seal();
    // No receipt: the close is held as unconfirmed, never as an answer.
    assert_eq!(t.result_text(), None);
}

#[test]
fn codex_result_text_is_the_bound_turns_own_last_message() {
    let mut t = CodexTurn::new("go");
    t.submit();
    t.set_evidence(evidence(Some("T")));
    t.feed(codex(json!({"type": "task_started", "turn_id": "T"})).as_bytes());
    t.feed(codex(json!({"type": "item_completed", "thread_id": "x", "turn_id": "T", "item": {"type": "UserMessage", "id": "i", "content": [{"type": "text", "text": "go", "text_elements": []}]}})).as_bytes());
    assert_eq!(t.result_text(), None);
    t.feed(codex(json!({"type": "task_complete", "turn_id": "T", "last_agent_message": "mine"})).as_bytes());
    t.feed(codex(json!({"type": "task_complete", "turn_id": "OTHER", "last_agent_message": "not mine"})).as_bytes());
    t.seal();
    let r = t.result_text().unwrap();
    assert_eq!((r.text.as_str(), r.source, r.truncated), ("mine", "codex_rollout", false));
}
