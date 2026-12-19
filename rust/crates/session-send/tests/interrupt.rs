//! `tally interrupt`: the request file, the supervisor's last look (`prepare`), and the verdict a run
//! reaches from the window's own transcript. Expected values are literals. The two things that must
//! never happen: `stopped` for a write that left no interrupt record after the cursor, and `stopped`
//! credited to the asked-for turn when only a successor's interrupt exists.
mod common;
use common::scratch;
use serde_json::{json, Value};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tally_session_send::interrupt::{
    parse_args, parse_request, prepare, prepare_codex, request_bytes, result_name, slot_name, Begin, Dispatch, Prepared, Report, Run,
};
use tally_session_send::request::Pin;
use tally_session_send::result::ErrorKind;

fn pin() -> Pin {
    Pin {
        request_id: "req-1".into(),
        address: "t7".into(),
        provider: "claude".into(),
        supervisor_pid: 100,
        supervisor_start: "A".into(),
        child_pid: Some(5),
        child_start: Some("s5".into()),
        conversation_id: Some("sess-1".into()),
        binding_id: "b1".into(),
        deadline_ms: 9_999_999,
    }
}

fn line(v: Value) -> String {
    format!("{v}\n")
}

fn rec(ty: &str, uuid: &str, parent: Option<&str>) -> Value {
    json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": "sess-1"})
}

fn prompt(uuid: &str) -> String {
    let mut v = rec("user", uuid, None);
    v["message"] = json!({"role": "user", "content": "do the long thing"});
    line(v)
}

fn asst(uuid: &str, parent: &str) -> String {
    let mut v = rec("assistant", uuid, Some(parent));
    v["message"] = json!({"role": "assistant", "content": [{"type": "text", "text": "ok"}]});
    line(v)
}

fn dur(uuid: &str, parent: &str) -> String {
    let mut v = rec("system", uuid, Some(parent));
    v["subtype"] = json!("turn_duration");
    line(v)
}

fn marker(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent));
    v["message"] = json!({"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]});
    v["rowSource"] = json!("harness");
    v["interruptedMessageId"] = json!("msg-gone");
    line(v)
}

fn running_a() -> String {
    prompt("A") + &asst("a1", "A")
}

/// A transcript file holding `before`, a dispatch for the turn `prepare` named, and a run over it.
struct Fixture {
    path: PathBuf,
    run: Run,
}

fn start(before: &str, timeout: Duration) -> Fixture {
    let path = scratch("record").join("sess-1.jsonl");
    std::fs::write(&path, before).unwrap();
    let Prepared::Go { turn_id, cursor } = prepare(before.as_bytes(), None) else { panic!("A must be running") };
    let dispatch = Dispatch::sent("req-1", &turn_id, cursor);
    let Begin::Running(run) = Run::begin_for(&dispatch, None, Some(&path), timeout) else { panic!("must run") };
    Fixture { path, run: *run }
}

fn append(path: &Path, text: &str) {
    std::fs::OpenOptions::new().append(true).open(path).unwrap().write_all(text.as_bytes()).unwrap();
}

const LONG: Duration = Duration::from_secs(60);
const NOW: Duration = Duration::ZERO;

#[test]
fn the_request_round_trips_and_only_a_well_formed_one_is_read() {
    let bytes = request_bytes(&pin(), Some("A"), 10, 1_000);
    let r = parse_request(&bytes).unwrap();
    assert_eq!((r.request_id.as_str(), r.expect_turn.as_deref(), r.timeout_seconds, r.epoch), ("req-1", Some("A"), 10, 1_000));
    assert_eq!(r.pin, pin());
    let v: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!((v["version"].as_u64(), v["epoch"].as_i64(), v["expectTurn"].as_str()), (Some(1), Some(1_000), Some("A")));
    for timeout in [0, 61] {
        assert_eq!(parse_request(&request_bytes(&pin(), None, timeout, 1)), None, "timeout {timeout}");
    }
    let mut other = v.clone();
    other["requestId"] = json!("req-2");
    assert_eq!(parse_request(other.to_string().as_bytes()), None);
    other = v.clone();
    other["version"] = json!(2);
    assert_eq!(parse_request(other.to_string().as_bytes()), None);
    assert_eq!((slot_name(100).as_str(), result_name("req-1").as_str()), ("100.interrupt-v1", "req-1.interrupt-result"));
}

#[test]
fn prepare_names_the_one_open_turn_and_refuses_everything_else() {
    let before = running_a();
    assert_eq!(prepare(before.as_bytes(), None), Prepared::Go { turn_id: "A".into(), cursor: before.len() as u64 });
    assert_eq!(prepare(before.as_bytes(), Some("A")), Prepared::Go { turn_id: "A".into(), cursor: before.len() as u64 });
    assert_eq!(
        prepare(before.as_bytes(), Some("B")),
        Prepared::Refuse { state: "stale_target", reason: "expect_turn_mismatch", turn_id: Some("A".into()) }
    );
    let idle = running_a() + &dur("a2", "a1");
    assert_eq!(prepare(idle.as_bytes(), None), Prepared::Refuse { state: "not_running", reason: "no_open_turn", turn_id: None });
    assert_eq!(
        prepare(idle.as_bytes(), Some("A")),
        Prepared::Refuse { state: "stale_target", reason: "expect_turn_not_running", turn_id: None }
    );
    let two = running_a() + &prompt("B") + &asst("b1", "B");
    assert_eq!(
        prepare(two.as_bytes(), None),
        Prepared::Refuse { state: "unsupported_state", reason: "ambiguous_open_turns", turn_id: None }
    );
}

#[test]
fn an_interrupt_marker_after_the_cursor_is_stopped_and_names_the_turn() {
    let mut f = start(&running_a(), LONG);
    assert_eq!(f.run.poll(true), None);
    append(&f.path, &marker("m1", "a1"));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.exit, r.dispatched, r.session_alive), ("stopped", 0, Some(true), Some(true)));
    assert_eq!((r.requested_turn_id.as_deref(), r.reason.as_deref()), (Some("A"), None));
    let e = r.evidence.as_ref().unwrap();
    assert_eq!((e.kind, e.turn_id.as_str(), e.record_offset), ("interrupt", "A", running_a().len() as u64));
    let json: Value = serde_json::from_str(&r.to_json()).unwrap();
    assert_eq!(json["state"], "stopped");
    assert_eq!(json["requestedTurnId"], "A");
    assert_eq!(json["evidence"]["turnId"], "A");
    assert_eq!(json["dispatched"], true);
    assert_eq!((json["activeTurnId"].as_str(), json["activeTurnRunning"].as_bool()), (Some("A"), Some(false)));
    assert!(json.get("exit").is_none());
}

#[test]
fn a_write_with_no_interrupt_record_after_the_cursor_is_never_stopped() {
    // Nothing written at all: unconfirmed, exit 124.
    let mut f = start(&running_a(), NOW);
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.reason.as_deref(), r.exit, r.dispatched), ("unconfirmed", Some("no_new_records"), 124, Some(true)));
    assert!(r.evidence.is_none());
    // The turn kept writing: still running, exit 124, no evidence of a stop.
    let mut f = start(&running_a(), NOW);
    append(&f.path, &asst("a2", "a1"));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.exit, r.active_turn_running), ("still_running", 124, Some(true)));
    assert!(r.evidence.is_none());
}

#[test]
fn only_a_successors_interrupt_is_stopped_with_the_successor_named_and_a_kept_as_requested() {
    let mut f = start(&running_a(), LONG);
    append(&f.path, &(dur("a2", "a1") + &prompt("B") + &asst("b1", "B") + &marker("m1", "b1")));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.reason.as_deref(), r.exit), ("stopped", Some("successor_interrupted"), 0));
    assert_eq!(r.requested_turn_id.as_deref(), Some("A"));
    assert_eq!(r.evidence.as_ref().unwrap().turn_id, "B");
    assert_eq!((r.active_turn_id.as_deref(), r.active_turn_running), (Some("B"), Some(false)));
}

#[test]
fn an_interrupt_from_before_the_cursor_is_not_this_requests() {
    let older = prompt("Z") + &asst("z1", "Z") + &marker("zm", "z1");
    let mut f = start(&(older + &running_a()), NOW);
    let r = f.run.poll(true).unwrap();
    assert_eq!(r.state, "unconfirmed");
    assert!(r.evidence.is_none());
}

/// One assistant record of about 1 MiB, a finished turn's bulk.
fn bulk(uuid: &str, parent: &str) -> String {
    let mut v = rec("assistant", uuid, Some(parent));
    v["message"] = json!({"role": "assistant", "content": [{"type": "text", "text": "x".repeat(1 << 20)}]});
    line(v)
}

#[test]
fn a_history_longer_than_one_read_finds_the_turn_on_the_first_poll() {
    let mut history = prompt("Z") + &asst("z1", "Z");
    for i in 0..9 {
        history += &bulk(&format!("zb{i}"), "z1");
    }
    history += &dur("z2", "z1");
    let before = history + &running_a();
    assert!(before.len() > 9 << 20, "the history must be past the 8 MiB read cap");
    let mut f = start(&before, LONG);
    append(&f.path, &marker("m1", "a1"));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.reason.as_deref()), ("stopped", None));
    let e = r.evidence.as_ref().unwrap();
    assert_eq!((e.turn_id.as_str(), e.record_offset), ("A", before.len() as u64));
}

#[test]
fn an_unreadable_record_does_not_end_the_watch_before_the_deadline() {
    let mut f = start(&running_a(), LONG);
    append(&f.path, "not json\n");
    assert_eq!(f.run.poll(true), None);
    append(&f.path, &marker("m1", "a1"));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.exit), ("stopped", 0));
    assert_eq!(r.evidence.as_ref().unwrap().turn_id, "A");
}

#[test]
fn a_turn_that_ended_by_itself_is_already_finished_at_the_deadline_not_before() {
    let mut f = start(&running_a(), LONG);
    append(&f.path, &dur("a2", "a1"));
    assert_eq!(f.run.poll(true), None, "a later successor interrupt could still land");
    let mut f = start(&running_a(), NOW);
    append(&f.path, &dur("a2", "a1"));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.exit, r.dispatched, r.active_turn_running), ("already_finished", 0, Some(true), Some(false)));
}

#[test]
fn a_shortened_or_replaced_record_is_unconfirmed_exit_3() {
    let mut f = start(&(running_a() + &asst("a2", "a1")), LONG);
    std::fs::write(&f.path, running_a()).unwrap();
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.reason.as_deref(), r.exit), ("unconfirmed", Some("source_truncated"), 3));
    let mut f = start(&running_a(), LONG);
    // Renamed over while the old file still exists, so the newcomer cannot reuse its inode.
    let newcomer = f.path.with_extension("new");
    std::fs::write(&newcomer, running_a() + &marker("m1", "a1")).unwrap();
    std::fs::rename(&newcomer, &f.path).unwrap();
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.reason.as_deref()), ("unconfirmed", Some("source_replaced")));
    assert!(r.evidence.is_none());
}

#[test]
fn a_window_that_went_away_is_session_ended_and_keeps_evidence_it_already_has() {
    let mut f = start(&running_a(), LONG);
    let r = f.run.poll(false).unwrap();
    assert_eq!((r.state, r.exit, r.session_alive), ("session_ended", 3, Some(false)));
    let mut f = start(&running_a(), LONG);
    append(&f.path, &marker("m1", "a1"));
    let r = f.run.poll(false).unwrap();
    assert_eq!((r.state, r.session_alive), ("session_ended", Some(false)));
    assert_eq!(r.evidence.as_ref().unwrap().turn_id, "A");
}

#[test]
fn a_refusal_from_the_supervisor_is_reported_as_it_is_with_nothing_written() {
    for (state, exit) in [("not_running", 0), ("stale_target", 4), ("unsupported_state", 3), ("already_finished", 0)] {
        let d = Dispatch::refused("req-1", state, "why", Some("A"));
        let Begin::Done(r) = Run::begin_for(&d, None, None, LONG) else { panic!("{state}") };
        assert_eq!((r.state, r.exit, r.dispatched, r.reason.as_deref()), (state, exit, Some(false), Some("why")));
        assert_eq!(r.requested_turn_id.as_deref(), Some("A"));
    }
    // A state this build does not know is never taken as a success.
    let d = Dispatch::refused("req-1", "stopped", "x", None);
    let Begin::Done(r) = Run::begin_for(&d, None, None, LONG) else { panic!() };
    assert_eq!(r.state, "unconfirmed");
    // The dispatch itself round-trips as a file.
    assert_eq!(Dispatch::parse(&d.to_bytes()), Some(d));
}

#[test]
fn no_answer_and_errors_have_their_own_documents() {
    let r = Report::no_answer("req-1", None);
    assert_eq!((r.state, r.exit, r.dispatched), ("unconfirmed", 124, None));
    assert_eq!(Report::error(ErrorKind::Usage, "--target is required".into(), None).sentence(), "unsupported_state: --target is required");
    for (kind, state, exit) in [
        (ErrorKind::Usage, "unsupported_state", 2),
        (ErrorKind::AmbiguousTarget, "stale_target", 8),
        (ErrorKind::NotFound, "stale_target", 3),
        (ErrorKind::StaleTarget, "stale_target", 4),
    ] {
        let r = Report::error(kind, "m".into(), None);
        assert_eq!((r.state, r.exit, r.dispatched), (state, exit, Some(false)), "{kind:?}");
        assert_eq!(r.error.as_ref().unwrap().kind, kind.as_str());
    }
    let json: Value = serde_json::from_str(&Report::refused("r", None, "unsupported_state", "provider_not_supported_yet").to_json()).unwrap();
    assert_eq!((json["state"].as_str(), json["reason"].as_str(), json["dispatched"].as_bool()), (Some("unsupported_state"), Some("provider_not_supported_yet"), Some(false)));
}

#[test]
fn a_dispatch_with_no_turn_or_cursor_is_an_unanswered_one() {
    let d = Dispatch { version: 1, request_id: "req-1".into(), state: None, reason: None, requested_turn_id: None, cursor: None, thread: None };
    let Begin::Done(r) = Run::begin_for(&d, None, None, LONG) else { panic!() };
    assert_eq!((r.state, r.dispatched), ("unconfirmed", None));
}

fn args(line: &str) -> Result<tally_session_send::interrupt::Args, String> {
    parse_args(&line.split_whitespace().map(str::to_string).collect::<Vec<_>>())
}

#[test]
fn the_command_line_is_one_window_and_nothing_else() {
    let a = args("--target t7 --json").unwrap();
    assert_eq!((a.target.as_str(), a.expect_turn, a.timeout_secs, a.json), ("t7", None, 10, true));
    let a = args("--timeout 60 --expect-turn A --target t12").unwrap();
    assert_eq!((a.target.as_str(), a.expect_turn.as_deref(), a.timeout_secs, a.json), ("t12", Some("A"), 60, false));
    for bad in [
        "", "--json", "--target", "--target 7", "--target t7 --target t8", "--target t7 --timeout 0", "--target t7 --timeout 61",
        "--target t7 --timeout 1.5", "--target t7 --timeout", "--target t7 --expect-turn", "--target t7 --json --json",
        "--target t7 --key escape", "--target t7 extra", "--target t7 --timeout 5 --timeout 6",
    ] {
        assert!(args(bad).is_err(), "{bad:?} must be refused");
    }
}

// ---- Codex: same slot, answer and report; the rollout judge is chosen by the thread the answer names ----

const THREAD: &str = "th-1";

fn cx(p: Value) -> String {
    line(json!({"type": "event_msg", "payload": p}))
}

fn cx_head() -> String {
    line(json!({"type": "session_meta", "payload": {"id": THREAD, "cli_version": "0.174.0", "source": "cli"}}))
}

fn cx_started(turn: &str) -> String {
    cx(json!({"type": "task_started", "turn_id": turn, "root_turn_id": turn}))
}

fn cx_user(turn: &str) -> String {
    cx(json!({"type": "item_completed", "thread_id": THREAD, "turn_id": turn, "item": {"type": "UserMessage"}}))
}

fn cx_end(kind: &str, turn: &str, reason: Option<&str>) -> String {
    cx(json!({"type": kind, "turn_id": turn, "root_turn_id": turn, "reason": reason}))
}

fn cx_running() -> String {
    cx_head() + &cx_started("A") + &cx_user("A")
}

fn start_codex(before: &str, timeout: Duration) -> Fixture {
    let path = scratch("rollout").join("rollout-th-1.jsonl");
    std::fs::write(&path, before).unwrap();
    let Prepared::Go { turn_id, cursor } = prepare_codex(before.as_bytes(), None, THREAD) else { panic!("A must be running") };
    let dispatch = Dispatch::sent("req-1", &turn_id, cursor).with_thread(THREAD);
    let Begin::Running(run) = Run::begin_for(&dispatch, None, Some(&path), timeout) else { panic!("must run") };
    Fixture { path, run: *run }
}

#[test]
fn the_answer_names_the_thread_and_an_older_answer_without_one_still_reads() {
    let sent = Dispatch::sent("r", "A", 7).with_thread("th-1");
    assert_eq!(Dispatch::parse(&sent.to_bytes()).unwrap().thread.as_deref(), Some("th-1"));
    let old = br#"{"version":1,"requestId":"r","state":null,"reason":null,"requestedTurnId":"A","cursor":7}"#;
    assert_eq!(Dispatch::parse(old).unwrap().thread, None);
}

#[test]
fn prepare_codex_names_the_one_open_turn_and_refuses_the_rest() {
    let before = cx_running();
    assert_eq!(prepare_codex(before.as_bytes(), Some("A"), THREAD), Prepared::Go { turn_id: "A".into(), cursor: before.len() as u64 });
    assert_eq!(
        prepare_codex(before.as_bytes(), Some("B"), THREAD),
        Prepared::Refuse { state: "stale_target", reason: "expect_turn_mismatch", turn_id: Some("A".into()) }
    );
    let idle = before.clone() + &cx_end("task_complete", "A", None);
    assert_eq!(prepare_codex(idle.as_bytes(), None, THREAD), Prepared::Refuse { state: "not_running", reason: "no_open_turn", turn_id: None });
    assert_eq!(
        prepare_codex(before.as_bytes(), None, "th-other"),
        Prepared::Refuse { state: "unsupported_state", reason: "thread_mismatch", turn_id: None }
    );
    let old_build = before.replace("0.174.0", "0.173.0");
    assert_eq!(
        prepare_codex(old_build.as_bytes(), None, THREAD),
        Prepared::Refuse { state: "unsupported_state", reason: "codex_version_unverified", turn_id: None }
    );
}

#[test]
fn a_codex_abort_after_the_cursor_is_stopped_and_names_the_turn() {
    let mut f = start_codex(&cx_running(), LONG);
    assert_eq!(f.run.poll(true), None);
    append(&f.path, &cx_end("turn_aborted", "A", Some("interrupted")));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.exit, r.dispatched, r.session_alive), ("stopped", 0, Some(true), Some(true)));
    assert_eq!(r.requested_turn_id.as_deref(), Some("A"));
    let e = r.evidence.as_ref().unwrap();
    assert_eq!((e.turn_id.as_str(), e.record_offset), ("A", cx_running().len() as u64));
}

#[test]
fn a_codex_write_with_no_matching_abort_is_never_stopped() {
    let wrong_ends = [
        cx_end("turn_aborted", "A", Some("replaced")),
        cx_end("turn_aborted", "B", Some("interrupted")),
        cx(json!({"type": "turn_aborted", "root_turn_id": "A", "reason": "interrupted"})),
    ];
    for after in wrong_ends {
        let mut f = start_codex(&cx_running(), NOW);
        append(&f.path, &after);
        let r = f.run.poll(true).unwrap();
        assert_ne!(r.state, "stopped", "{after}");
        assert!(r.evidence.is_none());
    }
    // Nothing written: unconfirmed, 124.
    let mut f = start_codex(&cx_running(), NOW);
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.reason.as_deref(), r.exit), ("unconfirmed", Some("no_new_records"), 124));
}

#[test]
fn a_codex_natural_finish_is_already_finished_at_the_deadline() {
    let mut f = start_codex(&cx_running(), NOW);
    append(&f.path, &cx_end("task_complete", "A", None));
    let r = f.run.poll(true).unwrap();
    assert_eq!((r.state, r.exit, r.dispatched), ("already_finished", 0, Some(true)));
    assert!(r.evidence.is_none());
}

#[test]
fn an_answer_without_a_thread_never_judges_a_rollout_as_a_transcript() {
    // A Claude-shaped dispatch over a Codex rollout finds none of its turn ids: not stopped.
    let before = cx_running();
    let path = scratch("rollout2").join("rollout-th-1.jsonl");
    std::fs::write(&path, &before).unwrap();
    let Begin::Running(mut run) = Run::begin_for(&Dispatch::sent("req-1", "A", before.len() as u64), None, Some(&path), NOW) else { panic!() };
    append(&path, &cx_end("turn_aborted", "A", Some("interrupted")));
    let r = run.poll(true).unwrap();
    assert_eq!(r.state, "unconfirmed");
    assert!(r.evidence.is_none());
}
