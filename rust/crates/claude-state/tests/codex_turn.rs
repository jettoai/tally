//! Codex request-to-turn evidence: X1..X7 of the enumeration, plus the chunking, sealing and receipt
//! rules. Records follow the shapes in Codex 0.174.0 rollouts; expected values are literals.
use claude_state::codex::{judge_codex_turn, CodexTurn};
use claude_state::{TurnState, TurnVerdict, WaitEvidence};
use serde_json::{json, Value};

const THREAD: &str = "thread-1";
/// Every record is stamped TS unless a test says otherwise; the receipt's Return is RETURN_MS (the same instant).
const TS: &str = "2026-12-08T10:00:00.000Z";
const RETURN_MS: i64 = 1_796_724_000_000;

fn ev(turn: &str) -> WaitEvidence {
    WaitEvidence { released_by: "codexObserverIdle".into(), return_at_ms: RETURN_MS, turn_id: Some(turn.into()) }
}

fn line(v: Value) -> String {
    format!("{v}\n")
}

fn event(payload: Value) -> String {
    event_at(TS, payload)
}

fn event_at(ts: &str, payload: Value) -> String {
    line(json!({"timestamp": ts, "type": "event_msg", "payload": payload}))
}

fn meta() -> String {
    line(json!({"type": "session_meta", "payload": {"id": THREAD}}))
}

fn started(turn: &str) -> String {
    event(json!({"type": "task_started", "turn_id": turn, "root_turn_id": turn}))
}

fn user(turn: &str, text: &str) -> String {
    event(json!({"type": "item_completed", "thread_id": THREAD, "turn_id": turn, "item": {"type": "UserMessage", "id": "i1",
        "content": [{"type": "text", "text": text, "text_elements": []}]}}))
}

fn complete(turn: &str) -> String {
    event(json!({"type": "task_complete", "turn_id": turn, "root_turn_id": turn, "last_agent_message": "done"}))
}

fn aborted(turn: &str) -> String {
    event(json!({"type": "turn_aborted", "turn_id": turn, "root_turn_id": turn, "reason": "interrupted"}))
}

/// The receipt names turn "T", the turn almost every case below binds to.
fn judge(old: &[String], new: &[String], text: &str) -> TurnVerdict {
    judge_with(old, new, text, Some(ev("T")))
}

fn judge_with(old: &[String], new: &[String], text: &str, evidence: Option<WaitEvidence>) -> TurnVerdict {
    let (old, new) = (old.concat(), new.concat());
    judge_codex_turn(format!("{old}{new}").as_bytes(), old.len(), text, evidence)
}

/// A streamed turn that was handed the receipt for turn "T", as `Wait` does once the line is typed.
fn streamed(old: &str) -> CodexTurn {
    let mut t = CodexTurn::new("do it");
    t.feed(old.as_bytes());
    t.submit();
    t.set_evidence(ev("T"));
    t
}

/// The UserMessage of turn `turn` stamped `ts`.
fn user_at(ts: &str, turn: &str, text: &str) -> String {
    event_at(ts, json!({"type": "item_completed", "thread_id": THREAD, "turn_id": turn, "item": {"type": "UserMessage", "id": "i1",
        "content": [{"type": "text", "text": text, "text_elements": []}]}}))
}

/// Turn S0 finished before the cursor.
fn history() -> Vec<String> {
    vec![meta(), started("S0"), user("S0", "first"), complete("S0")]
}

fn kinds(v: &TurnVerdict) -> Vec<&'static str> {
    v.evidence.iter().map(|e| e.kind).collect()
}

#[test]
fn x1_normal_turn_completes_with_its_own_id() {
    let new = [started("T"), user("T", "do it"), complete("T")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Completed, Some("T")));
    assert_eq!(kinds(&v), ["user_message", "task_started", "task_complete"]);
}

#[test]
fn x1_the_user_message_may_be_written_before_the_start_record() {
    let new = [user("T", "do it"), started("T"), complete("T")];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Completed);
}

#[test]
fn x1_while_running_the_turn_is_pending_and_before_the_message_nothing_is_attributed() {
    let v = judge(&history(), &[started("T"), user("T", "do it")], "do it");
    assert_eq!((v.state, v.turn_id.as_deref(), v.reason), (TurnState::Pending, Some("T"), Some("turn_running")));
    let v = judge(&history(), &[started("T")], "do it");
    assert_eq!((v.state, v.turn_id, v.reason), (TurnState::Pending, None, Some("prompt_not_seen")));
}

#[test]
fn x2_a_task_complete_carrying_an_error_is_failed() {
    let err = event(json!({"type": "task_complete", "turn_id": "T", "root_turn_id": "T", "error": {"message": "out of credits"}}));
    let v = judge(&history(), &[started("T"), user("T", "do it"), err], "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Failed, Some("T")));
}

#[test]
fn x3_turn_aborted_is_interrupted() {
    let v = judge(&history(), &[started("T"), user("T", "do it"), aborted("T")], "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Interrupted, Some("T")));
}

#[test]
fn x4_an_older_turns_end_written_after_the_cursor_is_not_this_requests() {
    // S0 is still open at the cursor, ends after it, and only then does the new turn start.
    let old = vec![meta(), started("S0")];
    let new = [complete("S0"), started("T"), user("T", "do it")];
    let v = judge(&old, &new, "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Pending, Some("T")));
    // Same with the old turn's end landing between the new turn's start and its message.
    let v = judge(&old, &[started("T"), complete("S0"), user("T", "do it")], "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Pending, Some("T")));
}

#[test]
fn x5_a_message_typed_into_a_running_turn_is_received_but_never_confirmed() {
    let old = vec![meta(), started("S"), user("S", "first")];
    let v = judge(&old, &[user("S", "steer me"), complete("S")], "steer me");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("steer"), Some("S")));
}

#[test]
fn x6_a_legacy_message_without_a_turn_id_is_unconfirmed() {
    let legacy = event(json!({"type": "user_message", "message": "do it"}));
    let v = judge(&history(), &[legacy.clone(), started("T"), complete("T")], "do it");
    assert_eq!((v.state, v.reason, v.turn_id), (TurnState::Unconfirmed, Some("no_turn_id"), None));
    // An item that names no turn is the same thing.
    let nameless = event(json!({"type": "item_completed", "thread_id": THREAD, "item": {"type": "UserMessage",
        "content": [{"type": "text", "text": "do it"}]}}));
    assert_eq!(judge(&history(), &[nameless], "do it").reason, Some("no_turn_id"));
    // A turn-bound message beside a legacy record of the same text is two prompts of the text: nothing
    // proves they are one, so it is ambiguous (the legacy form is never attributable).
    let v = judge(&history(), &[legacy, started("T"), user("T", "do it"), complete("T")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("same_text_twice")));
}

#[test]
fn x7_a_replaced_or_truncated_rollout_is_invalidated() {
    let file = history().concat();
    let v = judge_codex_turn(file.as_bytes(), file.len() + 1, "x", None);
    assert_eq!((v.state, v.reason), (TurnState::Invalidated, Some("cursor_beyond_record")));
    let v = judge_codex_turn(file.as_bytes(), 3, "x", None);
    assert_eq!(v.reason, Some("cursor_not_on_record_boundary"));
    let v = judge(&history(), &[meta(), started("T"), user("T", "do it")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Invalidated, Some("session_replaced")));
    let mut t = CodexTurn::new("do it");
    t.submit();
    t.invalidate("file_replaced");
    assert_eq!(t.verdict().state, TurnState::Invalidated);
}

#[test]
fn a_finished_request_is_not_taken_back_by_what_follows_but_an_unsealed_one_is_by_a_replaced_file() {
    let new = [started("T"), user("T", "do it"), complete("T"), meta()];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Completed);
    let done = [started("T"), user("T", "do it"), complete("T")].concat();
    // A held end is only a candidate: a file the caller saw replaced before it sealed takes it back.
    let mut t = streamed(&history().concat());
    t.feed(done.as_bytes());
    assert_eq!((t.verdict().state, t.candidate(), t.settled()), (TurnState::Completed, true, false));
    t.invalidate("file_replaced");
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Invalidated, Some("file_replaced")));
    // Sealed, it keeps itself.
    let mut t = streamed(&history().concat());
    t.feed(done.as_bytes());
    t.seal();
    t.invalidate("file_replaced");
    assert_eq!((t.verdict().state, t.candidate(), t.settled()), (TurnState::Completed, false, true));
}

#[test]
fn the_end_of_another_turn_is_not_this_requests_even_when_it_names_this_one_as_root() {
    let other = event(json!({"type": "task_complete", "turn_id": "C", "root_turn_id": "T"}));
    let new = [started("T"), user("T", "do it"), other];
    assert_eq!(judge(&history(), &new, "do it").state, TurnState::Pending);
}

#[test]
fn a_turn_whose_root_is_a_parent_threads_turn_still_completes_by_its_own_id() {
    // An agent's own rollout: its turns name the parent thread's turn as root.
    let child_start = event(json!({"type": "task_started", "turn_id": "T", "root_turn_id": "P"}));
    let child_end = event(json!({"type": "task_complete", "turn_id": "T", "root_turn_id": "P"}));
    let v = judge(&history(), &[child_start, user("T", "do it"), child_end], "do it");
    assert_eq!((v.state, v.turn_id.as_deref()), (TurnState::Completed, Some("T")));
}

#[test]
fn a_message_from_another_thread_is_not_this_request() {
    let foreign = event(json!({"type": "item_completed", "thread_id": "thread-2", "turn_id": "C", "item": {"type": "UserMessage",
        "content": [{"type": "text", "text": "do it"}]}}));
    let v = judge(&history(), &[foreign], "do it");
    assert_eq!((v.state, v.turn_id), (TurnState::Pending, None));
}

#[test]
fn an_end_with_no_start_after_the_cursor_is_unconfirmed() {
    let v = judge(&history(), &[user("T", "do it"), complete("T")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("turn_start_missing")));
}

#[test]
fn a_turn_that_ended_before_the_cursor_cannot_be_this_request() {
    let v = judge(&history(), &[user("S0", "do it")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("turn_not_new")));
}

#[test]
fn the_same_text_twice_is_ambiguous_after_the_first_ended_and_before_it() {
    let first = [started("T"), user("T", "go"), complete("T")];
    // Control: one prompt of the text, ended, with the receipt of its turn: completed.
    assert_eq!(judge(&history(), &first, "go").state, TurnState::Completed);
    let second = [started("T2"), user("T2", "go")];
    let v = judge(&history(), &[first.to_vec(), second.to_vec()].concat(), "go");
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("same_text_twice"), Some("T")));
    let v = judge(&history(), &[started("T"), user("T", "go"), started("T2"), user("T2", "go"), complete("T2")], "go");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("same_text_twice")));
    // A second prompt that lands in a later chunk, after the end was already held, still counts.
    let mut t = CodexTurn::new("go");
    t.feed(history().concat().as_bytes());
    t.submit();
    t.set_evidence(ev("T"));
    t.feed(first.concat().as_bytes());
    assert_eq!(t.verdict().state, TurnState::Completed);
    t.feed(second.concat().as_bytes());
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Unconfirmed, Some("same_text_twice")));
}

#[test]
fn a_line_that_cannot_be_read_blocks_a_completion() {
    let bad = "{\"type\":\"event_msg\" broken\n".to_string();
    let v = judge(&history(), &[started("T"), user("T", "do it"), bad, complete("T")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("unreadable_record")));
}

#[test]
fn any_chunking_reads_the_same() {
    let old = history().concat();
    let new = [started("T"), user("T", "do it"), complete("T")].concat();
    let expect = judge_codex_turn(format!("{old}{new}").as_bytes(), old.len(), "do it", Some(ev("T")));
    assert_eq!(expect.state, TurnState::Completed);
    for size in [1, 5, 64, 4096] {
        let mut t = streamed(&old);
        for chunk in new.as_bytes().chunks(size) {
            t.feed(chunk);
        }
        assert_eq!(t.verdict(), expect, "chunk {size}");
    }
}

// ---- closing review: a failed request stays failed, a streamed submit mid-line is refused the way the
// one-shot form refuses it. Expected values are literals.

/// (state, reason, turn id) after each of `steps` is fed to a turn that was submitted after `old`.
fn stepwise(old: &[String], steps: &[String], text: &str) -> Vec<(TurnState, Option<&'static str>, Option<String>)> {
    let mut t = CodexTurn::new(text);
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
fn session_meta_then_matching_turn_stays_invalidated() {
    let steps = [meta(), started("T"), user("T", "do it"), complete("T")];
    let got = stepwise(&history(), &steps, "do it");
    assert_eq!(got, vec![(TurnState::Invalidated, Some("session_replaced"), None); 4]);
}

#[test]
fn file_replacement_then_matching_turn_stays_invalidated() {
    let mut t = CodexTurn::new("do it");
    t.feed(history().concat().as_bytes());
    t.submit();
    t.invalidate("file_replaced");
    t.feed([started("T"), user("T", "do it"), complete("T")].concat().as_bytes());
    let v = t.verdict();
    assert_eq!((v.state, v.reason, v.turn_id), (TurnState::Invalidated, Some("file_replaced"), None));
}

/// A request bound to T, then invalidated: the end that follows is not read.
#[test]
fn invalidated_verdict_is_frozen() {
    let agent = event(json!({"type": "agent_message", "message": "hi"}));
    for (i, record) in [agent, complete("T"), aborted("T")].iter().enumerate() {
        let mut t = CodexTurn::new("do it");
        t.feed(history().concat().as_bytes());
        t.submit();
        t.feed([started("T"), user("T", "do it")].concat().as_bytes());
        t.invalidate("file_replaced");
        t.invalidate("second_reason");
        t.feed(record.as_bytes());
        let v = t.verdict();
        assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Invalidated, Some("file_replaced"), Some("T")), "record {i}");
        assert_eq!(kinds(&v), ["user_message", "task_started"], "record {i}");
    }
}

#[test]
fn a_sealed_completion_is_frozen_after_invalidation() {
    let mut t = streamed(&history().concat());
    t.feed([started("T"), user("T", "do it"), complete("T")].concat().as_bytes());
    t.seal();
    let before = t.verdict();
    t.invalidate("file_replaced");
    t.feed([meta(), aborted("T")].concat().as_bytes());
    assert_eq!((before.state, before.reason), (TurnState::Completed, Some("task_complete")));
    assert_eq!(t.verdict(), before);
}

/// The cursor lands inside OLD's line, which is written whole a moment later.
fn cut_inside(old_turn: &[String], last: usize) -> (Vec<u8>, Vec<u8>) {
    let whole = old_turn.concat().into_bytes();
    let cut = whole.len() - last;
    (whole[..cut].to_vec(), whole[cut..].to_vec())
}

#[test]
fn submit_inside_old_task_started_refuses_cursor() {
    let h = [history(), vec![started("OLD")]].concat();
    let (head, tail) = cut_inside(&h, 5);
    let mut t = CodexTurn::new("do it");
    t.feed(&head);
    t.submit();
    t.feed(&tail);
    t.feed([user("OLD", "do it"), complete("OLD")].concat().as_bytes());
    let v = t.verdict();
    assert_eq!((v.state, v.reason, v.turn_id, v.evidence.len()), (TurnState::Invalidated, Some("cursor_not_on_record_boundary"), None, 0));
    // One line later the same text reaches a turn that was already running: a steer, never a completion.
    let mut t = CodexTurn::new("do it");
    t.feed(h.concat().as_bytes());
    t.submit();
    t.feed([user("OLD", "do it"), complete("OLD")].concat().as_bytes());
    let v = t.verdict();
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("steer"), Some("OLD")));
}

#[test]
fn submit_inside_old_user_message_refuses_cursor() {
    let h = [history(), vec![started("OLD"), user("OLD", "do it")]].concat();
    let (head, tail) = cut_inside(&h, 5);
    let mut t = CodexTurn::new("do it");
    t.feed(&head);
    t.submit();
    t.feed(&tail);
    t.feed(complete("OLD").as_bytes());
    let v = t.verdict();
    assert_eq!((v.state, v.reason, v.turn_id), (TurnState::Invalidated, Some("cursor_not_on_record_boundary"), None));
}

#[test]
fn cursor_positions_match_one_shot() {
    let old = history().concat();
    let new = [started("T"), user("T", "do it"), complete("T")].concat();
    let whole = format!("{old}{new}");
    for (cursor, state, reason) in [
        // Everything is after the cursor, history's own session_meta included.
        (0, TurnState::Invalidated, Some("session_replaced")),
        (old.len(), TurnState::Completed, Some("task_complete")),
        (old.len() - 1, TurnState::Invalidated, Some("cursor_not_on_record_boundary")),
    ] {
        let one_shot = judge_codex_turn(whole.as_bytes(), cursor, "do it", Some(ev("T")));
        let mut t = CodexTurn::new("do it");
        t.set_evidence(ev("T"));
        t.feed(&whole.as_bytes()[..cursor]);
        t.submit();
        t.feed(&whole.as_bytes()[cursor..]);
        assert_eq!((one_shot.state, one_shot.reason), (state, reason), "one-shot at {cursor}");
        assert_eq!(t.verdict(), one_shot, "streamed at {cursor}");
    }
}

#[test]
fn a_steer_stays_a_steer_whatever_follows_and_a_legacy_line_is_settled_unconfirmed() {
    let old = [meta(), started("S"), user("S", "first")].concat();
    let record = [user("S", "steer me"), meta(), complete("S")];
    // Fed whole or one record at a time, the steer is the same verdict, and it is settled at once.
    let mut piecewise = CodexTurn::new("steer me");
    piecewise.feed(old.as_bytes());
    piecewise.submit();
    for r in &record {
        piecewise.feed(r.as_bytes());
        piecewise.invalidate("source_replaced");
    }
    let v = piecewise.verdict();
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("steer"), Some("S")));
    assert!(piecewise.settled());
    let whole = judge_codex_turn(format!("{old}{}", record.concat()).as_bytes(), old.len(), "steer me", None);
    assert_eq!(whole, v);

    let mut t = CodexTurn::new("do it");
    t.feed(history().concat().as_bytes());
    t.submit();
    t.feed([started("T"), event(json!({"type": "user_message", "message": "do it"}))].concat().as_bytes());
    // Nothing a later record can add makes a legacy line attributable (a modern one beside it is two).
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Unconfirmed, Some("no_turn_id")));
    assert!(t.settled());
}

// ---- the supervisor's receipt: who typed it. Pairs share the records and swap only the receipt or the clock.

fn turn_done(ts: &str) -> Vec<String> {
    vec![started("T"), user_at(ts, "T", "do it"), complete("T")]
}

#[test]
fn without_a_receipt_a_complete_single_prompt_turn_is_never_completed() {
    // The core counterexample: one prompt of the text, a started and ended turn, no receipt.
    let v = judge_with(&history(), &turn_done(TS), "do it", None);
    assert_eq!((v.state, v.reason, v.turn_id.as_deref()), (TurnState::Unconfirmed, Some("no_wait_evidence"), Some("T")));
    assert_eq!(judge(&history(), &turn_done(TS), "do it").state, TurnState::Completed);
}

#[test]
fn the_receipt_must_name_the_turn_the_prompt_started() {
    let other = judge_with(&history(), &turn_done(TS), "do it", Some(ev("T-other")));
    assert_eq!((other.state, other.reason), (TurnState::Unconfirmed, Some("turn_id_mismatch")));
    let none = WaitEvidence { turn_id: None, ..ev("T") };
    assert_eq!(judge_with(&history(), &turn_done(TS), "do it", Some(none)).reason, Some("turn_id_mismatch"));
}

#[test]
fn the_prompt_must_sit_inside_the_window_after_the_return() {
    let at = |ts: &str| judge(&history(), &turn_done(ts), "do it");
    assert_eq!(at("2026-12-08T09:59:59.999Z").state, TurnState::Completed);
    assert_eq!(at("2026-12-08T10:00:03.000Z").state, TurnState::Completed);
    let v = at("2026-12-08T09:59:59.998Z");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_before_return")));
    let v = at("2026-12-08T10:00:03.001Z");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_after_window")));
    let nameless = event_at(TS, json!({"type": "item_completed", "thread_id": THREAD, "turn_id": "T", "item": {"type": "UserMessage",
        "content": [{"type": "text", "text": "do it"}]}}));
    let untimed = line(serde_json::from_str::<Value>(nameless.trim()).map(|mut v| { v.as_object_mut().unwrap().remove("timestamp"); v }).unwrap());
    let v = judge(&history(), &[started("T"), untimed, complete("T")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_time_missing")));
}

#[test]
fn the_same_records_swap_owner_by_the_receipt_time_alone() {
    let other_first = WaitEvidence { return_at_ms: RETURN_MS + 40_000, ..ev("T") };
    let v = judge_with(&history(), &turn_done(TS), "do it", Some(other_first));
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("prompt_before_return")));
    let ours = WaitEvidence { return_at_ms: RETURN_MS - 50, ..ev("T") };
    assert_eq!(judge_with(&history(), &turn_done(TS), "do it", Some(ours)).state, TurnState::Completed);
}

#[test]
fn a_steer_or_a_legacy_confirmation_is_never_completed_even_with_a_receipt() {
    // Steer: the text reached the turn that was already running (S, open at the cursor).
    let old = vec![meta(), started("S"), user("S", "first")];
    let steer = judge_with(&old, &[user("S", "do it"), complete("S")], "do it", Some(ev("S")));
    assert_eq!((steer.state, steer.reason), (TurnState::Unconfirmed, Some("steer")));
    // Legacy: a user_message with no turn id, then a turn that started and ended.
    let legacy = event(json!({"type": "user_message", "message": "do it"}));
    let v = judge(&history(), &[legacy, started("T"), complete("T")], "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("no_turn_id")));
    // Control: the modern record of a new turn with the same receipt.
    assert_eq!(judge(&history(), &turn_done(TS), "do it").state, TurnState::Completed);
}

#[test]
fn two_ends_of_the_turn_that_disagree_are_not_an_answer() {
    let new = [started("T"), user("T", "do it"), complete("T"), aborted("T")];
    let v = judge(&history(), &new, "do it");
    assert_eq!((v.state, v.reason), (TurnState::Unconfirmed, Some("conflicting_end")));
}

#[test]
fn a_receipt_set_after_the_records_were_read_judges_the_same() {
    let old = history().concat();
    let mut t = CodexTurn::new("do it");
    t.feed(old.as_bytes());
    t.submit();
    t.feed(turn_done(TS).concat().as_bytes());
    assert_eq!(t.verdict().reason, Some("no_wait_evidence"));
    t.set_evidence(ev("T"));
    assert_eq!((t.verdict().state, t.verdict().reason), (TurnState::Completed, Some("task_complete")));
}
