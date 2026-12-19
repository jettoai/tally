//! Claude request-to-turn evidence: C1..C9 of the enumeration, plus the chunking, sealing and receipt
//! rules. Records are built in the shapes read off real transcripts (see src/turn.rs); every expected
//! value below is a literal, not something the judge computed.
use claude_state::{judge_claude_turn, ClaudeTurn, TurnState, TurnVerdict, WaitEvidence};
use serde_json::{json, Value};

const SESSION: &str = "sess-1";
/// Every record is stamped TS unless a test says otherwise; the receipt's Return is RETURN_MS (the same instant).
const TS: &str = "2026-12-08T10:00:00.000Z";
const RETURN_MS: i64 = 1_796_724_000_000;

fn ev() -> WaitEvidence {
    WaitEvidence { released_by: "claudeQuietComposer".into(), return_at_ms: RETURN_MS, turn_id: None }
}

fn line(v: Value) -> String {
    format!("{v}\n")
}

fn rec(ty: &str, uuid: &str, parent: Option<&str>) -> Value {
    json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": SESSION, "timestamp": TS})
}

fn prompt(uuid: &str, parent: Option<&str>, text: &str) -> String {
    let mut v = rec("user", uuid, parent);
    v["message"] = json!({"role": "user", "content": text});
    line(v)
}

fn asst(uuid: &str, parent: &str) -> String {
    let mut v = rec("assistant", uuid, Some(parent));
    v["message"] = json!({"role": "assistant", "stop_reason": "end_turn", "content": [{"type": "text", "text": "ok"}]});
    line(v)
}

fn tool_result(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent));
    v["message"] = json!({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "x"}]});
    line(v)
}

fn feedback(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent));
    v["isMeta"] = json!(true);
    v["message"] = json!({"role": "user", "content": "Stop hook feedback:\nkeep going"});
    line(v)
}

fn marker(uuid: &str, parent: Option<&str>, text: &str) -> String {
    let mut v = rec("user", uuid, parent);
    v["message"] = json!({"role": "user", "content": [{"type": "text", "text": text}]});
    line(v)
}

fn system(subtype: &str, uuid: &str, parent: Option<&str>) -> String {
    let mut v = rec("system", uuid, parent);
    v["subtype"] = json!(subtype);
    line(v)
}

fn sum(uuid: &str, parent: &str) -> String {
    system("stop_hook_summary", uuid, Some(parent))
}

fn dur(uuid: &str, parent: &str) -> String {
    system("turn_duration", uuid, Some(parent))
}

fn sidechain(mut v: Value) -> String {
    v["isSidechain"] = json!(true);
    line(v)
}

/// `old` is what the file held at the submit cursor, `new` what was written after it; the receipt is `ev()`.
fn judge(old: &[String], new: &[String], text: &str) -> TurnVerdict {
    judge_with(old, new, text, Some(ev()))
}

fn judge_with(old: &[String], new: &[String], text: &str, evidence: Option<WaitEvidence>) -> TurnVerdict {
    let (old, new) = (old.concat(), new.concat());
    judge_claude_turn(format!("{old}{new}").as_bytes(), old.len(), text, evidence)
}

/// A streamed turn that was handed the receipt and sealed, the way `Wait` does after it read the snapshot.
fn streamed(old: &str) -> ClaudeTurn {
    let mut t = ClaudeTurn::new("do it");
    t.feed(old.as_bytes());
    t.submit();
    t.set_evidence(ev());
    t
}

/// A prompt stamped `ts` instead of TS.
fn prompt_at(uuid: &str, parent: Option<&str>, text: &str, ts: Option<&str>) -> String {
    let mut v = rec("user", uuid, parent);
    v["message"] = json!({"role": "user", "content": text});
    match ts {
        Some(t) => v["timestamp"] = json!(t),
        None => {
            v.as_object_mut().unwrap().remove("timestamp");
        }
    }
    line(v)
}

/// A finished earlier turn: P0 -> A0 -> S0 -> D0.
fn history() -> Vec<String> {
    vec![prompt("P0", None, "first"), asst("A0", "P0"), sum("S0", "A0"), dur("D0", "S0")]
}

fn kinds(v: &TurnVerdict) -> Vec<&'static str> {
    v.evidence.iter().map(|e| e.kind).collect()
}

#[test]
fn c1_previous_turn_just_stopped_and_this_prompt_has_no_answer_yet() {
    let v = judge(&history(), &[prompt("R", Some("D0"), "do it")], "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Pending, Some("R")));
}

#[test]
fn c1_the_old_turns_close_written_after_the_cursor_is_not_this_requests() {
    // The cursor was taken before the previous turn wrote its Stop and close; they land after it.
    let old = vec![prompt("P0", None, "first"), asst("A0", "P0")];
    let new = vec![sum("S0", "A0"), dur("D0", "S0"), prompt("R", Some("D0"), "do it")];
    let v = judge(&old, &new, "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Pending, Some("R")));
}

#[test]
fn c1_before_the_prompt_is_written_nothing_is_attributed() {
    let v = judge(&history(), &[], "do it");
    assert_eq!((v.state, v.turn_id, v.reason), (TurnState::Pending, None, Some("prompt_not_seen")));
}

#[test]
fn c2_normal_completion_names_the_prompt_uuid_and_its_evidence() {
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), sum("S1", "A1"), dur("D1", "S1")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Completed, Some("R")));
    assert_eq!(kinds(&v), ["prompt", "assistant", "stop", "close"]);
    assert_eq!(v.evidence[3].id.as_deref(), Some("D1"));
}

#[test]
fn c2_a_stop_without_the_close_is_not_a_completion() {
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), sum("S1", "A1")];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Pending);
}

#[test]
fn c2_tool_rounds_inside_the_turn_keep_the_root() {
    let new = [
        prompt("R", Some("D0"), "do it"),
        asst("A1", "R"),
        tool_result("T1", "A1"),
        asst("A2", "T1"),
        sum("S1", "A2"),
        dur("D1", "S1"),
    ];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Completed);
}

#[test]
fn c2_a_close_with_no_assistant_answer_in_the_turn_is_unconfirmed() {
    let new = [prompt("R", Some("D0"), "do it"), dur("D1", "R")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("close_without_assistant")));
}

#[test]
fn c3_a_blocked_stop_does_not_count_only_the_real_stop_does() {
    let blocked = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), feedback("F1", "A1"), sum("S1", "F1")];
    let v = judge(&history(), &blocked, "do it");
    assert_eq!(v.state, TurnState::Pending);
    assert!(kinds(&v).contains(&"stop_hook_feedback"));
    let all = [blocked.to_vec(), vec![asst("A2", "S1"), sum("S2", "A2"), dur("D2", "S2")]].concat();
    let v = judge(&history(), &all, "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Completed, Some("R")));
}

#[test]
fn c4_a_subagent_stop_inside_the_turn_leaves_the_main_turn_pending() {
    let new = [
        prompt("R", Some("D0"), "do it"),
        asst("A1", "R"),
        sidechain(json!({"type": "assistant", "uuid": "SA1", "parentUuid": "A1", "sessionId": SESSION})),
        sidechain(json!({"type": "system", "subtype": "stop_hook_summary", "uuid": "SS1", "parentUuid": "SA1"})),
        sidechain(json!({"type": "system", "subtype": "turn_duration", "uuid": "SD1", "parentUuid": "SS1"})),
    ];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Pending);
}

#[test]
fn c5_user_interrupt_marks_the_turn_interrupted() {
    for text in ["[Request interrupted by user]", "[Request interrupted by user for tool use]"] {
        let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), marker("M1", Some("A1"), text)];
        let v = judge(&history(), &new, "do it");
        assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Interrupted, Some("R")), "{text}");
    }
}

#[test]
fn c6_an_api_error_ends_the_turn_failed_and_the_close_that_follows_does_not_undo_it() {
    let mut err = rec("assistant", "E1", Some("R"));
    err["isApiErrorMessage"] = json!(true);
    err["error"] = json!("rate_limit");
    let new = [prompt("R", Some("D0"), "do it"), line(err), dur("D1", "E1")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Failed, Some("R")));
}

#[test]
fn c7_a_close_without_parent_is_unconfirmed_when_another_root_could_own_it() {
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), prompt("N1", Some("A1"), "task note"), system("turn_duration", "D9", None)];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("close_unattributed")));
}

#[test]
fn c7_a_close_without_parent_before_any_answer_is_unconfirmed() {
    let new = [prompt("R", Some("D0"), "do it"), system("turn_duration", "D9", None)];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Unconfirmed);
}

#[test]
fn c7_a_close_without_parent_is_never_taken_even_when_this_is_the_only_live_root() {
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("turn_duration", "D9", None)];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("close_unattributed")));
}

#[test]
fn c7_a_close_that_belongs_to_an_older_root_is_never_taken_as_orphan() {
    // D0 is known to be the previous turn's; it must not be mistaken for an unrooted close.
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), dur("D0b", "S0")];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Pending);
}

#[test]
fn c8_the_same_text_twice_is_ambiguous_even_after_the_first_closed() {
    let first = [prompt("R1", Some("D0"), "go"), asst("A1", "R1"), sum("S1", "A1"), dur("D1", "S1")];
    // Control: one prompt of the text, closed, with the receipt: completed.
    assert_eq!(judge(&history(), &first, "go").state, TurnState::Completed);
    let both = [first.to_vec(), vec![prompt("R2", Some("D1"), "go"), asst("A2", "R2")]].concat();
    let v = judge(&history(), &both, "go");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("same_text_twice"), Some("R1")));
    // The first one is still unanswered while the second sits behind it.
    let v = judge(&history(), &[prompt("R1", Some("D0"), "go"), prompt("R2", Some("R1"), "go")], "go");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("same_text_twice")));
}

#[test]
fn a_second_prompt_of_the_text_in_a_later_chunk_changes_a_held_completion() {
    let first = [prompt("R1", Some("D0"), "go"), asst("A1", "R1"), dur("D1", "A1")].concat();
    let mut t = ClaudeTurn::new("go");
    t.feed(history().concat().as_bytes());
    t.submit();
    t.set_evidence(ev());
    t.feed(first.as_bytes());
    assert_eq!((t.verdict().state, t.candidate(), t.settled()), (TurnState::Completed, true, false));
    t.feed(prompt("R2", Some("D1"), "go").as_bytes());
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Unconfirmed, Some("same_text_twice")));
    assert!(t.settled());
}

#[test]
fn c8_the_same_text_before_the_cursor_is_history_not_this_request() {
    let old = [history(), vec![prompt("P1", Some("D0"), "go"), asst("A1", "P1"), sum("S1", "A1"), dur("D1", "S1")]].concat();
    let v = judge(&old, &[prompt("R", Some("D1"), "go")], "go");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Pending, Some("R")));
}

#[test]
fn a_prompt_with_other_text_is_skipped_and_the_matching_one_still_binds() {
    let new = [prompt("X1", Some("D0"), "something else"), prompt("R", Some("X1"), "do it"), asst("A1", "R"), dur("D1", "A1")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Completed, Some("R")));
}

#[test]
fn the_text_is_compared_trimmed_and_across_text_blocks() {
    let mut multi = rec("user", "R", Some("D0"));
    multi["message"] = json!({"content": [{"type": "text", "text": "do "}, {"type": "text", "text": "it\n"}]});
    let v = judge(&history(), &[line(multi)], "  do it ");
    assert_eq!(v.turn_id.as_deref(), Some("R"));
}

#[test]
fn c9_clear_after_the_cursor_invalidates_a_request_without_an_end() {
    let mut clear = rec("system", "L1", Some("D0"));
    clear["subtype"] = json!("local_command");
    clear["commandRun"] = json!({"command": "clear", "args": ""});
    let v = judge(&history(), &[line(clear.clone()), prompt("R", Some("L1"), "do it")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Invalidated, Some("conversation_cleared")));
    // ...but it does not take back a completion already read.
    let done = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), dur("D1", "A1"), line(clear)];
    assert_eq!(judge(&history(), &done, "do it").state, TurnState::Completed);
}

#[test]
fn c9_another_session_id_after_the_cursor_invalidates() {
    let mut other = rec("user", "R", Some("D0"));
    other["sessionId"] = json!("sess-2");
    other["message"] = json!({"content": "do it"});
    let v = judge(&history(), &[line(other)], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Invalidated, Some("conversation_changed")));
}

#[test]
fn c9_a_cursor_past_the_end_or_inside_a_line_is_invalidated() {
    let file = history().concat();
    let v = judge_claude_turn(file.as_bytes(), file.len() + 1, "x", None);
    assert_eq!((v.state, v.reason), (TurnState::Invalidated, Some("cursor_beyond_record")));
    let v = judge_claude_turn(file.as_bytes(), 5, "x", None);
    assert_eq!((v.state, v.reason), (TurnState::Invalidated, Some("cursor_not_on_record_boundary")));
}

#[test]
fn c9_the_caller_can_invalidate_a_file_it_saw_replaced_until_the_answer_is_sealed() {
    let mut t = ClaudeTurn::new("do it");
    t.feed(history().concat().as_bytes());
    t.submit();
    t.invalidate("file_replaced");
    assert_eq!(t.verdict().state, TurnState::Invalidated);
    let done = [prompt("R", None, "do it"), asst("A1", "R"), dur("D1", "A1")].concat();
    // Not sealed yet: a held completion is only a candidate and a replaced file takes it back.
    let mut t = streamed("");
    t.feed(done.as_bytes());
    assert_eq!(t.verdict().state, TurnState::Completed);
    t.invalidate("file_replaced");
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Invalidated, Some("file_replaced")));
    // Sealed: it keeps itself.
    let mut t = streamed("");
    t.feed(done.as_bytes());
    t.seal();
    t.invalidate("file_replaced");
    assert_eq!(t.verdict().state, TurnState::Completed);
}

#[test]
fn text_typed_into_a_running_turn_is_queued_not_a_turn_of_its_own() {
    let mut q = rec("attachment", "Q1", Some("A0"));
    q["attachment"] = json!({"type": "queued_command", "prompt": "do it", "commandMode": "prompt"});
    let v = judge(&[prompt("P0", None, "first"), asst("A0", "P0")], &[line(q)], "do it");
    assert_eq!((v.state, v.reason, v.turn_id), (TurnState::Unconfirmed, Some("queued_into_running_turn"), None));
}

#[test]
fn a_line_that_cannot_be_read_blocks_a_completion_it_might_contradict() {
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), "{not json\n".to_string(), dur("D1", "A1")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("unreadable_record")));
}

#[test]
fn any_chunking_reads_the_same_and_a_partial_line_waits() {
    let old = history().concat();
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), sum("S1", "A1"), dur("D1", "S1")].concat();
    let expect = judge_claude_turn(format!("{old}{new}").as_bytes(), old.len(), "do it", Some(ev()));
    assert_eq!(expect.state, TurnState::Completed);
    for size in [1, 3, 17, 4096] {
        let mut t = streamed(&old);
        for chunk in new.as_bytes().chunks(size) {
            t.feed(chunk);
        }
        assert_eq!(t.verdict(), expect, "chunk {size}");
    }
    let mut t = ClaudeTurn::new("do it");
    t.submit();
    let p = prompt("R", None, "do it");
    t.feed(&p.as_bytes()[..p.len() - 1]);
    assert_eq!(t.verdict().turn_id, None, "no newline yet");
    t.feed(b"\n");
    assert_eq!(t.verdict().turn_id.as_deref(), Some("R"));
}

#[test]
fn evidence_offsets_point_at_the_record_start() {
    let old = history().concat();
    let p = prompt("R", Some("D0"), "do it");
    let a = asst("A1", "R");
    let d = dur("D1", "A1");
    let v = judge_claude_turn(format!("{old}{p}{a}{d}").as_bytes(), old.len(), "do it", Some(ev()));
    let at: Vec<usize> = v.evidence.iter().map(|e| e.offset).collect();
    assert_eq!(at, [old.len(), old.len() + p.len(), old.len() + p.len() + a.len()]);
}

// Closing review: a failed request stays failed, a late close is not this request's, a streamed
// submit mid-line is refused like the one-shot form does. Expected values are literals.
fn clear_record(uuid: &str, parent: &str) -> String {
    let mut c = rec("system", uuid, Some(parent));
    (c["subtype"], c["commandRun"]) = (json!("local_command"), json!({"command": "clear", "args": ""}));
    line(c)
}

/// (state, reason, turn id) after each of `steps` is fed to a turn that was submitted after `old`.
fn stepwise(old: &[String], steps: &[String], text: &str) -> Vec<(TurnState, Option<&'static str>, Option<String>)> {
    let mut t = ClaudeTurn::new(text);
    t.feed(old.concat().as_bytes());
    t.submit();
    steps
        .iter()
        .map(|s| {
            t.feed(s.as_bytes());
            let v = t.verdict();
            (v.state, v.reason, v.turn_id)
        })
        .collect()
}

#[test]
fn clear_then_matching_turn_stays_invalidated() {
    let steps = [clear_record("L1", "D0"), prompt("R", Some("L1"), "do it"), asst("A1", "R"), dur("D1", "A1")];
    let got = stepwise(&history(), &steps, "do it");
    assert_eq!(got, vec![(TurnState::Invalidated, Some("conversation_cleared"), None); 4]);
}

#[test]
fn session_change_on_matching_prompt_stays_invalidated() {
    let moved = |mut v: Value| {
        v["sessionId"] = json!("sess-2");
        line(v)
    };
    let mut r = rec("user", "R", Some("D0"));
    r["message"] = json!({"content": "do it"});
    let mut d = rec("system", "D1", Some("A1"));
    d["subtype"] = json!("turn_duration");
    let steps = [moved(r), moved(rec("assistant", "A1", Some("R"))), moved(d)];
    let got = stepwise(&history(), &steps, "do it");
    assert_eq!(got, vec![(TurnState::Invalidated, Some("conversation_changed"), None); 3]);
}

#[test]
fn queued_then_clear_stays_invalidated() {
    let mut q = rec("attachment", "Q1", Some("A0"));
    q["attachment"] = json!({"type": "queued_command", "prompt": "do it", "commandMode": "prompt"});
    let steps = [line(q), clear_record("L1", "Q1"), prompt("R", Some("L1"), "do it"), asst("A1", "R"), dur("D1", "A1")];
    let got = stepwise(&[prompt("P0", None, "first"), asst("A0", "P0")], &steps, "do it");
    assert_eq!(got[0], (TurnState::Unconfirmed, Some("queued_into_running_turn"), None));
    assert_eq!(got[1..], vec![(TurnState::Invalidated, Some("conversation_cleared"), None); 4]);
}

#[test]
fn invalidated_verdict_is_frozen() {
    let mut late_interrupt = rec("user", "I1", Some("A1"));
    late_interrupt["message"] = json!({"content": [{"type": "text", "text": "[Request interrupted by user]"}]});
    let mut queued = rec("attachment", "Q9", Some("A1"));
    queued["attachment"] = json!({"type": "queued_command", "prompt": "do it"});
    let later = [asst("A2", "A1"), dur("D1", "A1"), line(queued), line(late_interrupt), clear_record("L2", "A1")];
    for (i, record) in later.iter().enumerate() {
        let mut t = ClaudeTurn::new("do it");
        t.feed(history().concat().as_bytes());
        t.submit();
        t.feed([prompt("R", Some("D0"), "do it"), asst("A1", "R")].concat().as_bytes());
        t.invalidate("file_replaced");
        t.invalidate("second_reason");
        t.feed(record.as_bytes());
        let v = t.verdict();
        assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Invalidated, Some("file_replaced"), Some("R")), "record {i}");
        assert_eq!(kinds(&v), ["prompt", "assistant"], "record {i}");
    }
}

#[test]
fn a_sealed_completion_is_frozen_and_a_clear_after_the_close_does_not_take_it_back() {
    let done = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), dur("D1", "A1")];
    let mut t = streamed(&history().concat());
    t.feed(done.concat().as_bytes());
    t.seal();
    let before = t.verdict();
    t.invalidate("file_replaced");
    t.feed([asst("A2", "A1"), clear_record("L2", "D1")].concat().as_bytes());
    assert_eq!((before.state, before.reason), (TurnState::Completed, Some("closed")));
    assert_eq!(t.verdict(), before);
    // Unsealed, a clear written after the close is still not this request's to void.
    let mut t = streamed(&history().concat());
    t.feed([done.concat(), clear_record("L2", "D1")].concat().as_bytes());
    assert_eq!(t.verdict().state, TurnState::Completed);
}

fn old_turn_open() -> Vec<String> { vec![prompt("P0", None, "first"), asst("A0", "P0")] }

#[test]
fn late_old_close_with_null_parent_is_unattributed() {
    let new = [prompt("R", Some("A0"), "do it"), asst("A1", "R"), system("turn_duration", "D0", None)];
    let v = judge(&old_turn_open(), &new, "do it");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("close_unattributed"), Some("R")));
    assert_eq!(kinds(&v), ["prompt", "assistant"]);
}

#[test]
fn late_old_close_with_unknown_parent_is_unattributed() {
    let new = [prompt("R", Some("A0"), "do it"), asst("A1", "R"), dur("D0", "zzz")];
    let v = judge(&old_turn_open(), &new, "do it");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("close_unattributed"), Some("R")));
    assert_eq!(kinds(&v), ["prompt", "assistant"]);
}

#[test]
fn a_known_late_close_of_the_old_root_does_not_make_a_parentless_close_this_requests() {
    let mut t = streamed(&old_turn_open().concat());
    t.feed([prompt("R", Some("A0"), "do it"), asst("A1", "R"), dur("D0", "A0")].concat().as_bytes());
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Pending, Some("turn_running")));
    // The old root is closed and R is the only open root, yet a close with no parent is still nobody's.
    t.feed(system("turn_duration", "D9", None).as_bytes());
    let v = t.verdict();
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("close_unattributed")));
    // Its own, traced close completes it.
    t.feed(dur("D1", "A1").as_bytes());
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Completed, Some("closed")));
}

#[test]
fn submit_inside_old_prompt_refuses_cursor() {
    let old = [history().concat(), prompt("OLD", Some("D0"), "do it")].concat();
    let cut = old.len() - 1;
    let mut t = ClaudeTurn::new("do it");
    t.feed(&old.as_bytes()[..cut]);
    t.submit();
    let read = |t: &ClaudeTurn| {
        let v = t.verdict();
        (v.state, v.reason, v.turn_id, v.evidence.len())
    };
    assert_eq!(read(&t), (TurnState::Invalidated, Some("cursor_not_on_record_boundary"), None, 0));
    t.feed([&old.as_bytes()[cut..], asst("A1", "OLD").as_bytes(), dur("D1", "A1").as_bytes()].concat().as_slice());
    assert_eq!(read(&t), (TurnState::Invalidated, Some("cursor_not_on_record_boundary"), None, 0));
    // One line later the same text is only history: nothing is attributed yet.
    let mut t = ClaudeTurn::new("do it");
    t.feed(old.as_bytes());
    t.submit();
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Pending, Some("prompt_not_seen")));
}

#[test]
fn cursor_positions_match_one_shot() {
    let old = history().concat();
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), dur("D1", "A1")].concat();
    let whole = format!("{old}{new}");
    for (cursor, state, reason) in [
        (0, TurnState::Completed, Some("closed")),
        (old.len(), TurnState::Completed, Some("closed")),
        (old.len() - 1, TurnState::Invalidated, Some("cursor_not_on_record_boundary")),
    ] {
        let one_shot = judge_claude_turn(whole.as_bytes(), cursor, "do it", Some(ev()));
        let mut t = ClaudeTurn::new("do it");
        t.set_evidence(ev());
        t.feed(&whole.as_bytes()[..cursor]);
        t.submit();
        t.feed(&whole.as_bytes()[cursor..]);
        assert_eq!((one_shot.state, one_shot.reason), (state, reason), "one-shot at {cursor}");
        assert_eq!(t.verdict(), one_shot, "streamed at {cursor}");
    }
}

fn interrupted_old_root() -> Vec<String> {
    let mut old = history();
    old.extend([prompt("OLD", Some("D0"), "old"), asst("AO", "OLD"), marker("M", Some("AO"), "[Request interrupted by user]")]);
    old
}

#[test]
fn an_interrupted_root_may_still_close_so_an_unowned_close_is_unattributed() {
    let new = [prompt("R", Some("M"), "do it"), asst("A1", "R"), system("turn_duration", "LATE_OLD", None)];
    let v = judge(&interrupted_old_root(), &new, "do it");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("close_unattributed"), Some("R")));
    assert_eq!(kinds(&v), ["prompt", "assistant"]);
    // Control: the same close traced to the interrupt marker is the old turn's; R is still running.
    let new = [prompt("R", Some("M"), "do it"), asst("A1", "R"), dur("LATE_OLD", "M")];
    let v = judge(&interrupted_old_root(), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Pending, Some("turn_running")));
}

#[test]
fn settled_is_false_while_a_later_record_can_still_change_the_verdict() {
    let mut t = streamed(&history().concat());
    t.feed([prompt("R", Some("D0"), "do it"), asst("A1", "R")].concat().as_bytes());
    assert!(!t.settled());
    t.feed([prompt("X", None, "other"), system("turn_duration", "DX", None)].concat().as_bytes());
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Unconfirmed, Some("close_unattributed")));
    assert!(!t.settled());
    t.feed(dur("D1", "A1").as_bytes());
    // A held end is a candidate until the caller has read to its snapshot and sealed it.
    assert_eq!((t.verdict().state, t.candidate(), t.settled()), (TurnState::Completed, true, false));
    t.seal();
    assert_eq!((t.candidate(), t.settled()), (false, true));
    let mut t = ClaudeTurn::new("do it");
    t.feed(history().concat().as_bytes());
    t.invalidate("file_replaced");
    assert!(t.settled());
}

// Closing review round 2: an interrupt that cannot be traced to a root must not retire it.
const INTERRUPT: &str = "[Request interrupted by user]";

/// Q0 is open and answered, Q1 (opened later) closed; then `tail` is written before the cursor.
fn open_q0_closed_q1(tail: Vec<String>) -> Vec<String> {
    let mut o = history();
    o.extend([prompt("Q0", Some("D0"), "a"), asst("B0", "Q0"), prompt("Q1", Some("B0"), "b"), asst("B1", "Q1"), dur("E1", "B1")]);
    o.extend(tail);
    o
}

#[test]
fn an_unowned_history_interrupt_does_not_retire_the_root_so_a_late_unowned_close_stays_unconfirmed() {
    let new = [prompt("R", Some("E1"), "do it"), asst("A1", "R"), system("turn_duration", "LATE_Q0", None)];
    let v = judge(&open_q0_closed_q1(vec![marker("M0", None, INTERRUPT)]), &new, "do it");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("close_unattributed"), Some("R")));
    // Control: the same interrupt traced to Q0's answer was already unconfirmed (c4).
    let v = judge(&open_q0_closed_q1(vec![marker("M0", Some("B0"), INTERRUPT)]), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("close_unattributed")));
    // Even once the late close is traced to Q0, R's own parentless close is not taken as R's.
    let new = [prompt("R", Some("E1"), "do it"), asst("A1", "R"), dur("LATE_Q0", "B0"), system("turn_duration", "DR", None)];
    let v = judge(&open_q0_closed_q1(vec![marker("M0", None, INTERRUPT)]), &new, "do it");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("close_unattributed"), Some("R")));
}

// The event sequences of the three retirement rules that were deleted (an interrupted root retired by
// a later close, an unowned history close retiring the one open root, the same after an unowned
// interrupt). Each ended `completed` on R's own parentless close; now none of them may.
#[test]
fn the_retirement_sequences_never_complete_on_a_parentless_close() {
    let mut retired = interrupted_old_root();
    retired.extend([prompt("X", Some("M"), "x"), asst("XA", "X"), dur("XD", "XA")]);
    let after_unowned_interrupt = open_q0_closed_q1(vec![marker("M0", None, INTERRUPT), system("turn_duration", "EX", None)]);
    let mut open_then_ex = history();
    open_then_ex.extend([prompt("Q0", Some("D0"), "a"), asst("B0", "Q0"), prompt("Q1", Some("B0"), "b"), asst("B1", "Q1"), dur("E1", "B1"), system("turn_duration", "EX", None)]);
    for (old, parent) in [(retired, "XD"), (after_unowned_interrupt, "EX"), (open_then_ex, "EX")] {
        let new = [prompt("R", Some(parent), "do it"), asst("A1", "R"), system("turn_duration", "DR", None)];
        let v = judge(&old, &new, "do it");
        assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("close_unattributed"), Some("R")), "after {parent}");
    }
}

// ---- the supervisor's receipt: who typed it. Pairs share the records and swap only the receipt or the clock.

fn finished(ts: Option<&str>) -> Vec<String> {
    vec![prompt_at("R", Some("D0"), "do it", ts), asst("A1", "R"), sum("S1", "A1"), dur("D1", "S1")]
}

#[test]
fn without_a_receipt_a_complete_single_prompt_turn_is_never_completed() {
    // The core counterexample: one prompt of the text, a traceable close, and nothing that says
    // whose Return opened the turn. It cannot tell "this request" from "another input".
    let v = judge_with(&history(), &finished(Some(TS)), "do it", None);
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("no_wait_evidence"), Some("R")));
    assert_eq!(judge(&history(), &finished(Some(TS)), "do it").state, TurnState::Completed);
}

#[test]
fn the_prompt_must_sit_inside_the_window_after_the_return() {
    let at = |ts: &str| judge(&history(), &finished(Some(ts)), "do it");
    // Control and both edges that are admitted: 1 ms before the Return, exactly 3 s after it.
    assert_eq!(at("2026-12-08T09:59:59.999Z").state, TurnState::Completed);
    assert_eq!(at("2026-12-08T10:00:03.000Z").state, TurnState::Completed);
    // One millisecond outside either edge, and a prompt that carries no time at all.
    let v = at("2026-12-08T09:59:59.998Z");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_before_return")));
    let v = at("2026-12-08T10:00:03.001Z");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_after_window")));
    let v = judge(&history(), &finished(None), "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_time_missing")));
}

#[test]
fn the_same_records_swap_owner_by_the_receipt_time_alone() {
    // Another input opened this turn 40 s before the supervisor's Return: the receipt cannot own it.
    let other_first = WaitEvidence { return_at_ms: RETURN_MS + 40_000, ..ev() };
    let v = judge_with(&history(), &finished(Some(TS)), "do it", Some(other_first));
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_before_return")));
    let ours = WaitEvidence { return_at_ms: RETURN_MS - 50, ..ev() };
    assert_eq!(judge_with(&history(), &finished(Some(TS)), "do it", Some(ours)).state, TurnState::Completed);
}

#[test]
fn a_prompt_typed_while_a_stop_hook_is_still_keeping_the_turn_going_is_refused() {
    // R0 answered, a Stop hook blocked it with feedback, and the turn is going on: no close yet.
    let continuing = [prompt("P0", None, "first"), asst("A0", "P0"), sum("S0", "A0"), feedback("F0", "A0"), asst("A0b", "F0")];
    let new = [prompt("R", Some("A0b"), "do it"), asst("A1", "R"), dur("D1", "A1")];
    let v = judge(&continuing, &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("typed_during_stop_feedback")));
    // Control: the same turn really closed before the request was typed.
    let closed = [continuing.to_vec(), vec![dur("D0", "A0b")]].concat();
    assert_eq!(judge(&closed, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), dur("D1", "A1")], "do it").state, TurnState::Completed);
    // A stale feedback (its turn was left behind by another prompt) does not veto a later request.
    let stale = [continuing.to_vec(), vec![prompt("P1", Some("A0b"), "later"), asst("A2", "P1"), dur("D2", "A2")]].concat();
    assert_eq!(judge(&stale, &[prompt("R", Some("D2"), "do it"), asst("A1", "R"), dur("D1", "A1")], "do it").state, TurnState::Completed);
}

#[test]
fn a_queued_line_of_the_same_text_beside_the_prompt_leaves_it_unconfirmed() {
    let mut q = rec("attachment", "Q1", Some("A1"));
    q["attachment"] = json!({"type": "queued_command", "prompt": "do it", "commandMode": "prompt"});
    let new = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), line(q), dur("D1", "A1")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("queued_same_text")));
}

#[test]
fn a_receipt_set_after_the_records_were_read_judges_the_same() {
    let whole = [history().concat(), finished(Some(TS)).concat()].concat();
    let mut t = ClaudeTurn::new("do it");
    t.feed(&whole.as_bytes()[..history().concat().len()]);
    t.submit();
    t.feed(&whole.as_bytes()[history().concat().len()..]);
    assert_eq!(t.verdict().reason, Some("no_wait_evidence"));
    t.set_evidence(ev());
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Completed, Some("closed")));
}
