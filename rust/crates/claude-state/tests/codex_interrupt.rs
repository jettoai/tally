//! Codex Esc-stop evidence (src/codex/interrupt.rs). Two de-identified real Codex 0.174.0 rollouts
//! (fixtures/interrupt/codex-0.174-*.jsonl: ids made up, key sets and order the real ones) drive the
//! positive cases; the counter-examples are built from the same record shapes. Every expected value is a
//! literal (turn and thread ids come from the fixtures, offsets are byte lengths of what was fed).
use claude_state::codex::interrupt::{active_turn, Watch};
use claude_state::interrupt::{Active, Outcome};
use serde_json::{json, Value};

const THREAD: &str = "th-1";
const A: &str = "turn-a";
const B: &str = "turn-b";

fn line(v: Value) -> String {
    format!("{v}\n")
}

fn meta_with(id: &str, version: &str, source: Value) -> String {
    line(json!({"type": "session_meta", "payload": {"id": id, "cli_version": version, "source": source}}))
}

fn meta() -> String {
    meta_with(THREAD, "0.174.0", json!("cli"))
}

fn event(p: Value) -> String {
    line(json!({"type": "event_msg", "payload": p}))
}

fn started(turn: &str) -> String {
    event(json!({"type": "task_started", "turn_id": turn, "root_turn_id": turn}))
}

fn user_in(turn: &str, thread: &str) -> String {
    event(json!({"type": "item_completed", "thread_id": thread, "turn_id": turn, "item": {"type": "UserMessage", "id": "m", "content": []}}))
}

fn user(turn: &str) -> String {
    user_in(turn, THREAD)
}

fn work(turn: &str) -> String {
    event(json!({"type": "item_completed", "thread_id": THREAD, "turn_id": turn, "item": {"type": "CommandExecution", "id": "c"}}))
}

fn aborted(turn: &str, reason: &str) -> String {
    event(json!({"type": "turn_aborted", "turn_id": turn, "root_turn_id": turn, "reason": reason}))
}

fn interrupted(turn: &str) -> String {
    aborted(turn, "interrupted")
}

fn complete(turn: &str) -> String {
    event(json!({"type": "task_complete", "turn_id": turn, "root_turn_id": turn}))
}

fn failed(turn: &str) -> String {
    event(json!({"type": "task_complete", "turn_id": turn, "root_turn_id": turn, "error": {"message": "boom"}}))
}

/// A turn that is running: head, start, the prompt that proves it foreground, one piece of work.
fn running_a() -> String {
    meta() + &started(A) + &user(A) + &work(A)
}

fn running(before: &str) -> usize {
    let Active::Running { turn_id, cursor } = active_turn(before.as_bytes(), THREAD) else { panic!("A must be running") };
    assert_eq!((turn_id.as_str(), cursor), (A, before.len()));
    cursor
}

/// What a watch says after the key, given what was on disk before it and what was written after.
fn watch(before: &str, after: &str) -> Outcome {
    let cursor = running(before);
    let mut w = Watch::new(A, cursor, THREAD);
    w.feed(before.as_bytes());
    w.feed(after.as_bytes());
    w.outcome()
}

fn stopped(id: &str, successor: bool, offset: usize) -> Outcome {
    Outcome::Stopped { turn_id: id.into(), offset, successor }
}

fn not_stopped(o: &Outcome) {
    assert!(!matches!(o, Outcome::Stopped { .. }), "must not be stopped: {o:?}");
}

#[test]
fn the_thread_id_matches_whatever_its_letter_case() {
    let before = running_a();
    assert!(matches!(active_turn(before.as_bytes(), "TH-1"), Active::Running { .. }));
}

#[test]
fn a_started_turn_with_its_prompt_is_the_running_one() {
    let before = running_a();
    running(&before);
}

#[test]
fn an_interrupted_abort_of_the_same_turn_after_the_cursor_is_stopped() {
    let before = running_a();
    assert_eq!(watch(&before, &interrupted(A)), stopped(A, false, before.len()));
}

#[test]
fn active_turn_is_idle_unknown_or_one_turn() {
    let closed = running_a() + &complete(A);
    assert_eq!(active_turn(closed.as_bytes(), THREAD), Active::Idle);
    assert_eq!(active_turn((running_a() + &interrupted(A)).as_bytes(), THREAD), Active::Idle);
    assert_eq!(active_turn(meta().as_bytes(), THREAD), Active::Idle);
    let torn = running_a() + "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_com";
    assert_eq!(active_turn(torn.as_bytes(), THREAD), Active::Unknown("partial_record_at_tail"));
    assert_eq!(active_turn(b"", THREAD), Active::Unknown("session_meta_missing"));
}

#[test]
fn real_rollout_interrupted_by_the_person_stops_the_open_turn() {
    let (before, abort) = real("codex-0.174-interrupted.jsonl");
    let Active::Running { turn_id, cursor } = active_turn(before.as_bytes(), REAL_THREAD) else { panic!("not running") };
    assert_eq!((turn_id.as_str(), cursor), (REAL_TURN, before.len()));
    let mut w = Watch::new(&turn_id, cursor, REAL_THREAD);
    w.feed(before.as_bytes());
    assert_eq!(w.outcome(), Outcome::Open { new_records: false });
    w.feed(abort.as_bytes());
    assert_eq!(w.outcome(), stopped(REAL_TURN, false, before.len()));
    // The same bytes judged against another thread are nobody's.
    assert_eq!(active_turn(before.as_bytes(), "other-thread"), Active::Unknown("thread_mismatch"));
}

#[test]
fn real_rollout_finished_by_itself_is_finished_not_stopped() {
    let (before, done) = real("codex-0.174-completed.jsonl");
    let Active::Running { turn_id, cursor } = active_turn(before.as_bytes(), REAL_THREAD) else { panic!("not running") };
    let mut w = Watch::new(&turn_id, cursor, REAL_THREAD);
    w.feed(before.as_bytes());
    w.feed(done.as_bytes());
    assert_eq!(w.outcome(), Outcome::Finished { turn_id: REAL_TURN.into(), offset: before.len() });
}

const REAL_THREAD: &str = "de1d0001-0000-4000-8000-000000000002";
const REAL_TURN: &str = "de1d0003-0000-4000-8000-000000000004";

/// A real rollout split before its last record, which is the turn's end.
fn real(name: &str) -> (String, String) {
    let all = std::fs::read_to_string(format!("{}/tests/fixtures/interrupt/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap();
    let cut = all[..all.len() - 1].rfind('\n').unwrap() + 1;
    (all[..cut].to_string(), all[cut..].to_string())
}

// ---- counter-examples: none of these may be `Stopped` ----

#[test]
fn a_write_that_leaves_no_abort_is_never_stopped() {
    assert_eq!(watch(&running_a(), ""), Outcome::Open { new_records: false });
    assert_eq!(watch(&running_a(), &work(A)), Outcome::Open { new_records: true });
}

#[test]
fn an_abort_without_a_turn_id_or_with_only_a_root_turn_id_is_nobodys() {
    let no_id = event(json!({"type": "turn_aborted", "reason": "interrupted"}));
    let root_only = event(json!({"type": "turn_aborted", "root_turn_id": A, "reason": "interrupted"}));
    for after in [no_id, root_only] {
        assert_eq!(watch(&running_a(), &after), Outcome::Open { new_records: true });
    }
}

#[test]
fn a_start_with_only_a_root_turn_id_is_not_a_turn() {
    let only_root = meta() + &event(json!({"type": "task_started", "root_turn_id": A})) + &user(A);
    assert_eq!(active_turn(only_root.as_bytes(), THREAD), Active::Idle);
}

#[test]
fn a_sub_agents_turn_is_neither_the_window_s_turn_nor_its_successor() {
    let child_start = event(json!({"type": "task_started", "turn_id": "child", "root_turn_id": A}));
    let child_abort = event(json!({"type": "turn_aborted", "turn_id": "child", "root_turn_id": A, "reason": "interrupted"}));
    // A child turn open next to A does not make A ambiguous or hand the abort to anybody.
    let before = running_a() + &child_start;
    assert_eq!(watch(&before, &child_abort), Outcome::Open { new_records: true });
    // A rollout that is itself a sub-agent's (its `source` is an object) is never driven.
    let sub = meta_with(THREAD, "0.174.0", json!({"subagent": {"thread_spawn": {}}})) + &started(A) + &user(A);
    assert_eq!(active_turn(sub.as_bytes(), THREAD), Active::Unknown("subagent_rollout"));
}

#[test]
fn two_open_root_turns_are_not_named() {
    let two = running_a() + &started(B) + &user(B);
    assert_eq!(active_turn(two.as_bytes(), THREAD), Active::Unknown("ambiguous_open_turns"));
}

#[test]
fn an_older_turn_that_never_closed_is_not_named_even_when_the_latest_is_closed() {
    let stale = meta() + &started("old") + &user("old") + &started(A) + &user(A) + &complete(A);
    assert_eq!(active_turn(stale.as_bytes(), THREAD), Active::Unknown("ambiguous_open_turns"));
}

#[test]
fn another_turns_interrupt_after_the_cursor_is_not_a_successors_when_it_began_before_it() {
    // The cursor is handed in directly here, so Z (open before it) is not A's successor.
    let before = meta() + &started("old") + &user("old") + &started(A) + &user(A);
    let mut w = Watch::new(A, before.len(), THREAD);
    w.feed(before.as_bytes());
    w.feed(interrupted("old").as_bytes());
    assert_eq!(w.outcome(), Outcome::Open { new_records: true });
}

#[test]
fn a_turn_without_its_prompt_proof_is_not_named() {
    let legacy = meta() + &started(A) + &event(json!({"type": "user_message", "message": "hi"}));
    assert_eq!(active_turn(legacy.as_bytes(), THREAD), Active::Unknown("user_message_missing"));
    let no_prompt = meta() + &started(A) + &work(A);
    assert_eq!(active_turn(no_prompt.as_bytes(), THREAD), Active::Unknown("user_message_missing"));
    let other_thread = meta() + &started(A) + &user_in(A, "th-other");
    assert_eq!(active_turn(other_thread.as_bytes(), THREAD), Active::Unknown("user_message_missing"));
    let no_thread = meta() + &started(A) + &event(json!({"type": "item_completed", "turn_id": A, "item": {"type": "UserMessage"}}));
    assert_eq!(active_turn(no_thread.as_bytes(), THREAD), Active::Unknown("user_message_missing"));
}

#[test]
fn another_abort_reason_is_never_stopped() {
    for reason in ["replaced", "review_ended", "", "Interrupted"] {
        let o = watch(&running_a(), &aborted(A, reason));
        not_stopped(&o);
        assert_eq!(o, Outcome::Unconfirmed("turn_ended_but_not_interrupted"), "{reason:?}");
    }
    let no_reason = event(json!({"type": "turn_aborted", "turn_id": A, "root_turn_id": A}));
    assert_eq!(watch(&running_a(), &no_reason), Outcome::Unconfirmed("turn_ended_but_not_interrupted"));
}

#[test]
fn a_failed_completion_is_not_a_finish_and_not_a_stop() {
    assert_eq!(watch(&running_a(), &failed(A)), Outcome::Unconfirmed("turn_ended_but_not_interrupted"));
}

#[test]
fn opposite_ends_of_the_same_turn_are_unconfirmed_in_either_order() {
    assert_eq!(watch(&running_a(), &(complete(A) + &interrupted(A))), Outcome::Unconfirmed("conflicting_end"));
    assert_eq!(watch(&running_a(), &(interrupted(A) + &complete(A))), Outcome::Unconfirmed("conflicting_end"));
    // The same end twice is one end.
    assert_eq!(watch(&running_a(), &(interrupted(A) + &interrupted(A))), stopped(A, false, running_a().len()));
}

#[test]
fn an_abort_from_before_the_cursor_is_not_this_keys() {
    // An older turn's interrupt sits before the cursor while A runs: nothing new, nothing stopped.
    let before = meta() + &started("old") + &user("old") + &interrupted("old") + &started(A) + &user(A);
    assert_eq!(watch(&before, ""), Outcome::Open { new_records: false });
    // Asking for a turn whose end is already behind the cursor is not answered with that old end.
    let ended = running_a() + &interrupted(A);
    let mut w = Watch::new(A, ended.len(), THREAD);
    w.feed(ended.as_bytes());
    assert_eq!(w.outcome(), Outcome::Unconfirmed("requested_turn_ended_before_cursor"));
}

#[test]
fn another_thread_or_an_unverified_build_is_refused_before_and_after_the_key() {
    for (head, why) in [
        (meta_with("th-other", "0.174.0", json!("cli")), "thread_mismatch"),
        (meta_with(THREAD, "0.173.9", json!("cli")), "codex_version_unverified"),
        (meta_with(THREAD, "0.175.0", json!("cli")), "codex_version_unverified"),
        (meta_with(THREAD, "0.1740", json!("cli")), "codex_version_unverified"),
    ] {
        let before = head + &started(A) + &user(A);
        assert_eq!(active_turn(before.as_bytes(), THREAD), Active::Unknown(why));
        let mut w = Watch::new(A, before.len(), THREAD);
        w.feed(before.as_bytes());
        w.feed(interrupted(A).as_bytes());
        assert_eq!(w.outcome(), Outcome::Unconfirmed(why));
    }
    // A second head naming another conversation (a fork spliced in) takes the file back.
    let spliced = running_a() + &meta_with("th-other", "0.174.0", json!("cli"));
    assert_eq!(active_turn(spliced.as_bytes(), THREAD), Active::Unknown("session_replaced"));
}

#[test]
fn only_a_successors_interrupt_is_reported_as_the_successor() {
    let after = complete(A) + &started(B) + &user(B) + &interrupted(B);
    let o = watch(&running_a(), &after);
    let Outcome::Stopped { turn_id, successor, offset } = o else { panic!("{o:?}") };
    assert_eq!((turn_id.as_str(), successor), (B, true));
    assert_eq!(offset, running_a().len() + complete(A).len() + started(B).len() + user(B).len());
    // A stop of a turn that never started in this file is nobody's; A's own end stands.
    assert_eq!(watch(&running_a(), &(complete(A) + &interrupted(B))), Outcome::Finished { turn_id: A.into(), offset: running_a().len() });
}

#[test]
fn a_natural_completion_is_finished() {
    assert_eq!(watch(&running_a(), &complete(A)), Outcome::Finished { turn_id: A.into(), offset: running_a().len() });
}

#[test]
fn an_unreadable_record_blocks_a_no_stop_answer_but_not_a_stop() {
    assert_eq!(watch(&running_a(), "not json event_msg\n"), Outcome::Unconfirmed("unreadable_record"));
    let after = "not json event_msg\n".to_string() + &interrupted(A);
    assert_eq!(watch(&running_a(), &after), stopped(A, false, running_a().len() + "not json event_msg\n".len()));
}

#[test]
fn the_answer_does_not_depend_on_how_the_bytes_were_cut() {
    let before = running_a();
    let mut w = Watch::new(A, before.len(), THREAD);
    for b in before.bytes().chain(interrupted(A).bytes()) {
        w.feed(&[b]);
    }
    assert_eq!(w.outcome(), stopped(A, false, before.len()));
}

#[test]
fn a_turn_the_file_never_had_is_unconfirmed() {
    let mut w = Watch::new("nope", 10, THREAD);
    w.feed(running_a().as_bytes());
    assert_eq!(w.outcome(), Outcome::Unconfirmed("requested_turn_not_in_record"));
}
