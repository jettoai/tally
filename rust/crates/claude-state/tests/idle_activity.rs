//! The conversation clock. Line shapes follow real transcripts (counted by structure across recent
//! session files, 2026-12-07); the lines here are synthetic and hold no conversation text.
use claude_state::*;
use serde_json::{json, Value};

fn t(hhmm: &str) -> f64 {
    parse_timestamp(&format!("2026-12-07T{hhmm}:00.000Z")).unwrap()
}

fn line(kind: &str, hhmm: &str, extra: Value) -> String {
    let mut o = json!({"type": kind, "timestamp": format!("2026-12-07T{hhmm}:00.000Z"), "isSidechain": false});
    o.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    o.to_string()
}

fn prompt(hhmm: &str) -> String {
    line("user", hhmm, json!({"origin": {"kind": "human"}, "message": {"role": "user", "content": "x"}}))
}

fn reply(hhmm: &str) -> String {
    line("assistant", hhmm, json!({"message": {"role": "assistant", "content": [{"type": "text", "text": "x"}]}}))
}

fn clock(lines: &[String]) -> Option<f64> {
    let mut c = ConversationClock::default();
    lines.iter().for_each(|l| c.feed(l));
    c.last_at()
}

#[test]
fn typed_prompts_of_every_real_shape_count() {
    assert_eq!(clock(&[prompt("01:00")]), Some(t("01:00")));
    // Older transcripts: no origin at all.
    assert_eq!(clock(&[line("user", "01:00", json!({"message": {"content": "x"}}))]), Some(t("01:00")));
    // A prompt with an attachment (text block plus an image).
    let rich = line("user", "01:00", json!({"origin": {"kind": "human"}, "message": {"content": [{"type": "image"}, {"type": "text", "text": "x"}]}}));
    assert_eq!(clock(&[rich]), Some(t("01:00")));
    // A text block next to a tool_result block, with no `toolUseResult`: read as typed (the safe side).
    let mixed = line("user", "01:00", json!({"message": {"content": [{"type": "tool_result"}, {"type": "text", "text": "x"}]}}));
    assert_eq!(clock(&[mixed]), Some(t("01:00")));
    // An origin kind this code has not met is a person until proven otherwise (the safe side).
    let novel = line("user", "01:00", json!({"origin": {"kind": "voice"}, "message": {"content": "x"}}));
    assert_eq!(clock(&[novel]), Some(t("01:00")));
}

#[test]
fn nothing_that_nobody_typed_is_a_conversation() {
    let not_typed = [
        // tool result
        line("user", "01:00", json!({"toolUseResult": {}, "message": {"content": [{"type": "tool_result"}]}})),
        line("user", "01:00", json!({"message": {"content": [{"type": "tool_result", "content": "x"}]}})),
        // a line the tool result rides on, even with a text block in it
        line("user", "01:00", json!({"toolUseResult": {}, "message": {"content": [{"type": "text", "text": "x"}]}})),
        // meta: system reminder, local command echo, caveat
        line("user", "01:00", json!({"isMeta": true, "message": {"content": "x"}})),
        line("user", "01:00", json!({"message": {"content": "<system-reminder>x</system-reminder>"}})),
        line("user", "01:00", json!({"message": {"content": "<local-command-stdout>x</local-command-stdout>"}})),
        // the slash command echo (`/clear`, a model switch)
        line("user", "01:00", json!({"message": {"content": "<command-name>/clear</command-name>"}})),
        // background notification, both spellings
        line("user", "01:00", json!({"origin": {"kind": "task-notification", "producer": "session-task"}, "message": {"content": "x"}})),
        line("user", "01:00", json!({"message": {"content": "<task-notification>x</task-notification>"}})),
        // a peer session's message
        line("user", "01:00", json!({"isMeta": true, "origin": {"kind": "peer", "from": "unknown"}, "message": {"content": "x"}})),
        // a subagent's own prompt and reply
        line("user", "01:00", json!({"isSidechain": true, "message": {"content": "x"}})),
        line("assistant", "01:00", json!({"isSidechain": true, "message": {"content": [{"type": "text", "text": "x"}]}})),
        // not a conversation record at all
        line("system", "01:00", json!({"subtype": "turn_duration"})),
        line("queue-operation", "01:00", json!({"operation": "enqueue"})),
        "not json".to_string(),
        json!({"type": "user", "message": {"content": "x"}}).to_string(), // no timestamp
    ];
    for l in &not_typed {
        assert_eq!(clock(std::slice::from_ref(l)), None, "{l}");
        // Not even as the line after a prompt (the reply rule must not leak to user lines).
        assert_eq!(clock(&[prompt("00:30"), l.clone()]), Some(t("00:30")), "{l}");
    }
}

#[test]
fn a_reply_counts_only_inside_a_turn_a_person_started() {
    // Replies before any prompt are older than the prompt a later read will find.
    assert_eq!(clock(&[reply("01:00")]), None);
    // The turn a person started runs on: replies and tool results keep the clock moving.
    let tool_result = line("user", "01:30", json!({"toolUseResult": {}, "message": {"content": [{"type": "tool_result"}]}}));
    assert_eq!(clock(&[prompt("01:00"), reply("01:05"), tool_result, reply("01:40")]), Some(t("01:40")));
}

#[test]
fn a_notification_starts_a_turn_nobody_is_in() {
    let notice = line("user", "05:00", json!({"origin": {"kind": "task-notification"}, "message": {"content": "x"}}));
    let lines = [prompt("01:00"), reply("01:01"), notice, reply("05:01"), reply("05:09")];
    assert_eq!(clock(&lines), Some(t("01:01")), "the replies to a notification are not conversation");
    // The next typed prompt is, and so is the turn it starts.
    let mut more = lines.to_vec();
    more.extend([prompt("09:00"), reply("09:03")]);
    assert_eq!(clock(&more), Some(t("09:03")));
}
