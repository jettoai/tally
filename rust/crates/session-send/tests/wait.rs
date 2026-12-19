//! `--wait`: the file around the turn judge (history first, cursor, appended bytes, one deadline) and
//! the document it ends in. The verdict rules themselves are claude-state's (tests/claude_turn.rs,
//! codex_turn.rs); every case here asserts the JSON a caller reads, and each expected value is a literal.
mod common;
use serde_json::{json, Value};
use std::io::Write;
use std::path::Path;
use std::time::Duration;
use tally_session_send::request::Pin;
use tally_session_send::permit::WriteState;
use tally_session_send::result::{receipt, sent, waited, Completion, Written};
use tally_session_send::wait::{End, OpenError, Poll, Receipt, Wait};

const SESSION: &str = "sess-1";
const THREAD: &str = "thread-1";
const LONG: Duration = Duration::from_secs(60);

fn line(v: Value) -> String {
    format!("{v}\n")
}

fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as i64
}

/// `ms` since the epoch as the `...Z` form the providers write (days from civil, Howard Hinnant).
fn iso(ms: i64) -> String {
    let (days, rem) = (ms.div_euclid(86_400_000), ms.rem_euclid(86_400_000));
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}.{:03}Z", rem / 3_600_000, rem / 60_000 % 60, rem / 1000 % 60, rem % 1000)
}

/// Records are stamped a moment AHEAD of when they are made: a test attaches its receipt right after
/// open and builds some records before that, and a prompt must never read as written before the Return.
fn stamp() -> String {
    iso(now_ms() + 100)
}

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

/// The receipt a supervisor writes for `pin`, Return at this instant.
fn receipt_for(provider: &str, turn: Option<&str>) -> Receipt {
    let released_by = if provider == "claude" { "claudeQuietComposer" } else { "codexObserverIdle" };
    Receipt { version: 1, request_id: "req-1".into(), child_pid: 200, child_start: "c".into(), released_by: released_by.into(), return_at_ms: now_ms(), turn_id: turn.map(Into::into) }
}

/// `open`, then the receipt the Return would leave: the way the CLI runs a typed wait.
fn open_with_receipt(provider: &str, path: &Path, text: &str, turn: Option<&str>) -> Wait {
    let mut w = open(provider, path, text);
    w.attach(&pin(provider), receipt_for(provider, turn)).unwrap();
    w
}

// ---- Claude records -------------------------------------------------------------------------

fn rec(ty: &str, uuid: &str, parent: Option<&str>) -> Value {
    json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": SESSION, "timestamp": stamp()})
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

fn system(subtype: &str, uuid: &str, parent: &str) -> String {
    let mut v = rec("system", uuid, Some(parent));
    v["subtype"] = json!(subtype);
    line(v)
}

fn feedback(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent));
    v["isMeta"] = json!(true);
    v["message"] = json!({"role": "user", "content": "Stop hook feedback:\nkeep going"});
    line(v)
}

fn sub(uuid: &str, parent: &str, subtype: &str) -> String {
    let mut v = rec("system", uuid, Some(parent));
    v["subtype"] = json!(subtype);
    v["isSidechain"] = json!(true);
    line(v)
}

/// A close whose parent chain cannot be followed.
fn orphan_close(uuid: &str) -> String {
    let mut v = rec("system", uuid, None);
    v["subtype"] = json!("turn_duration");
    line(v)
}

fn interrupt(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent));
    v["message"] = json!({"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]});
    line(v)
}

fn without_newline(s: String) -> String {
    s.trim_end_matches('\n').to_string()
}

/// A finished earlier turn: P0 -> A0 -> S0 -> D0.
fn claude_history() -> String {
    [prompt("P0", None, "first"), asst("A0", "P0"), system("stop_hook_summary", "S0", "A0"), system("turn_duration", "D0", "S0")].concat()
}

// ---- Codex records --------------------------------------------------------------------------

fn event(payload: Value) -> String {
    line(json!({"timestamp": stamp(), "type": "event_msg", "payload": payload}))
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

fn legacy_user(text: &str) -> String {
    event(json!({"type": "user_message", "message": text}))
}

fn codex_history() -> String {
    [meta(), started("S0"), user("S0", "first"), complete("S0")].concat()
}

// ---- helpers --------------------------------------------------------------------------------

fn file_with(tag: &str, body: &str) -> std::path::PathBuf {
    let path = common::scratch(tag).join("record.jsonl");
    std::fs::write(&path, body).unwrap();
    path
}

fn append(path: &Path, body: &str) {
    let mut f = std::fs::OpenOptions::new().append(true).open(path).unwrap();
    f.write_all(body.as_bytes()).unwrap();
}

fn open(provider: &str, path: &Path, text: &str) -> Wait {
    Wait::open(provider, path, text, LONG).unwrap()
}

fn open_timed(provider: &str, path: &Path, text: &str, timeout: Duration, turn: Option<&str>) -> Wait {
    let mut w = Wait::open(provider, path, text, timeout).unwrap();
    w.attach(&pin(provider), receipt_for(provider, turn)).unwrap();
    w
}

fn done(p: Poll) -> Completion {
    match p {
        Poll::Done(c) => c,
        Poll::Pending => panic!("expected the wait to have ended"),
    }
}

/// The document a caller reads: the transport a typed Return leaves, and the completion as given.
fn doc(provider: &str, c: Completion) -> Value {
    let r = receipt(provider, false);
    serde_json::from_str(&waited(None, "type", "submitted", Written::Known(WriteState::Whole), r, c).to_json()).unwrap()
}

fn assert_pending(w: &mut Wait) {
    assert!(matches!(w.poll(), Poll::Pending));
}

// ---- the cases ------------------------------------------------------------------------------

#[test]
fn a_normal_claude_turn_completes_with_the_prompts_uuid_and_the_documents_receipt_stays_unconfirmed() {
    let path = file_with("normal", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    assert_pending(&mut w);
    append(&path, &prompt("R", Some("D0"), "do it"));
    assert_pending(&mut w);
    append(&path, &[asst("A1", "R"), system("stop_hook_summary", "S1", "A1"), system("turn_duration", "D1", "S1")].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 0);
    let d = doc("claude", c);
    assert_eq!(d["completion"]["state"], "completed");
    assert_eq!(d["completion"]["turnId"], "R");
    assert_eq!(d["completion"]["cursor"], claude_history().len().to_string());
    assert_eq!(d["completion"]["evidence"][0]["kind"], "prompt");
    assert_eq!(d["completion"]["evidence"][3]["kind"], "close");
    assert!(d["completion"]["elapsedMs"].is_u64());
    assert_eq!(d["completion"]["reason"], "closed");
    assert_eq!((d["receipt"]["state"].as_str(), d["transport"]["state"].as_str()), (Some("unconfirmed"), Some("submitted")));
}

#[test]
fn the_previous_turn_just_finished_and_its_close_lands_after_the_cursor_stays_pending() {
    // The history ends with the previous turn's answer and Stop; its close is written after the cursor.
    let old = [prompt("P0", None, "first"), asst("A0", "P0"), system("stop_hook_summary", "S0", "A0")].concat();
    let path = file_with("old-close", &old);
    let mut w = open_timed("claude", &path, "do it", Duration::from_millis(60), None);
    append(&path, &system("turn_duration", "D0", "S0"));
    assert_pending(&mut w);
    append(&path, &prompt("R", Some("D0"), "do it"));
    assert_pending(&mut w);
    // Only the deadline ends it now, and it says the turn had started and never closed.
    std::thread::sleep(Duration::from_millis(80));
    let d = doc("claude", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("timed_out"), Some("no_turn_duration")));
    assert_eq!(d["completion"]["turnId"], "R");
}

#[test]
fn two_prompts_with_the_same_text_after_the_cursor_are_ambiguous_but_one_after_an_old_one_is_not() {
    let old = [claude_history(), prompt("OLD", Some("D0"), "do it"), asst("AO", "OLD"), system("turn_duration", "DO", "AO")].concat();
    let path = file_with("same-text", &old);
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[prompt("R1", Some("DO"), "do it"), asst("A1", "R1"), system("turn_duration", "D1", "A1")].concat());
    // The second one is in the same read as the close of the first: the snapshot counts both.
    append(&path, &prompt("R2", Some("D1"), "do it"));
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("unconfirmed"), Some("same_text_twice")));
    // Control: the old prompt before the cursor and ours after it are one prompt of the text after the cursor.
    let path = file_with("same-text-ctl", &old);
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[prompt("R1", Some("DO"), "do it"), asst("A1", "R1"), system("turn_duration", "D1", "A1")].concat());
    assert_eq!(doc("claude", done(w.poll()))["completion"]["turnId"], "R1");
}

#[test]
fn the_answer_is_sealed_at_the_snapshot_a_later_second_prompt_does_not_change_it() {
    let path = file_with("sealed", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
    let first = done(w.poll());
    assert_eq!(first.exit_code(), 0);
    append(&path, &prompt("R2", Some("D1"), "do it"));
    let again = done(w.poll());
    assert_eq!((again.state, again.exit_code()), (first.state, 0));
}

#[test]
fn a_second_prompt_of_the_text_beyond_one_read_cap_after_the_held_end_still_counts() {
    // The close is in the first 8 MiB a poll reads; the second prompt of the same text sits 9 MiB later.
    // Reading only to the cap would answer `completed`; the held end is read on to the file's length.
    let filler_line = line(json!({"type": "response_item", "payload": {"type": "message", "pad": "x".repeat(4000)}}));
    let filler: String = filler_line.repeat((9 << 20) / filler_line.len());
    let path = file_with("beyond-cap", &codex_history());
    let mut w = open_with_receipt("codex", &path, "go", Some("T"));
    let first = [started("T"), user("T", "go"), complete("T")].concat();
    let second = [started("T2"), user("T2", "go")].concat();
    append(&path, &[first.clone(), filler.clone(), second].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    assert_eq!(doc("codex", c)["completion"]["reason"], "same_text_twice");
    // Control: the same bytes without the second prompt complete.
    let path = file_with("beyond-cap-ctl", &codex_history());
    let mut w = open_with_receipt("codex", &path, "go", Some("T"));
    let first = [started("T"), user("T", "go"), complete("T")].concat();
    append(&path, &[first, filler].concat());
    let c = done(w.poll());
    assert_eq!((c.exit_code(), c.reason), (0, Some("task_complete")));
}

#[test]
fn a_wait_that_was_never_given_a_receipt_ends_unconfirmed_whatever_the_record_says() {
    // The core counterexample on both providers: one prompt of the text and a traceable, complete end.
    let path = file_with("no-receipt-claude", &claude_history());
    let mut w = open("claude", &path, "do it");
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("unconfirmed"), Some("no_wait_evidence")));
    let path = file_with("no-receipt-codex", &codex_history());
    let mut w = open("codex", &path, "do it");
    append(&path, &[started("T"), user("T", "do it"), complete("T")].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    assert_eq!(doc("codex", c)["completion"]["reason"], "no_wait_evidence");
    // And at the deadline, with nothing written at all.
    let path = file_with("no-receipt-deadline", &claude_history());
    let mut w = Wait::open("claude", &path, "do it", Duration::ZERO).unwrap();
    let c = done(w.poll());
    assert_eq!((c.exit_code(), c.reason), (1, Some("no_wait_evidence")));
}

#[test]
fn a_receipt_for_another_request_or_window_or_build_is_refused_and_leaves_the_wait_unconfirmed() {
    let path = file_with("receipt-refused", &claude_history());
    let mut w = open("claude", &path, "do it");
    let good = || receipt_for("claude", None);
    let cases: [(&str, Receipt); 7] = [
        ("receipt_not_for_this_request", Receipt { request_id: "req-other".into(), ..good() }),
        ("receipt_not_for_this_request", Receipt { child_pid: 201, ..good() }),
        ("receipt_not_for_this_request", Receipt { child_start: "c2".into(), ..good() }),
        ("receipt_version", Receipt { version: 2, ..good() }),
        ("receipt_release_unknown", Receipt { released_by: "codexObserverIdle".into(), ..good() }),
        ("receipt_time_outside_wait", Receipt { return_at_ms: now_ms() - 60_000, ..good() }),
        ("receipt_time_outside_wait", Receipt { return_at_ms: now_ms() + 60_000, ..good() }),
    ];
    for (why, r) in cases {
        assert_eq!(w.attach(&pin("claude"), r), Err(why), "{why}");
    }
    // A Codex receipt names the turn it confirmed, or it is no receipt.
    let cpath = file_with("receipt-refused-codex", &codex_history());
    let mut c = open("codex", &cpath, "do it");
    assert_eq!(c.attach(&pin("codex"), receipt_for("codex", None)), Err("receipt_turn_missing"));
    // Nothing was attached, so a complete turn still ends unconfirmed.
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
    assert_eq!(doc("claude", done(w.poll()))["completion"]["reason"], "no_wait_evidence");
}

/// A Claude prompt stamped `ms` since the epoch instead of now.
fn prompt_at(uuid: &str, parent: Option<&str>, text: &str, ms: i64) -> String {
    let mut v = rec("user", uuid, parent);
    v["message"] = json!({"role": "user", "content": text});
    v["timestamp"] = json!(iso(ms));
    line(v)
}

#[test]
fn a_prompt_written_before_the_return_or_long_after_it_is_not_this_requests() {
    // Same records, same close; only where the prompt sits against the Return moves. Control first.
    for (offset_ms, state, reason) in [(50i64, "completed", "closed"), (-5_000, "unconfirmed", "prompt_before_return"), (5_000, "unconfirmed", "prompt_after_window")] {
        let path = file_with("window", &claude_history());
        let mut w = open("claude", &path, "do it");
        let r = receipt_for("claude", None);
        let at = r.return_at_ms + offset_ms;
        w.attach(&pin("claude"), r).unwrap();
        append(&path, &[prompt_at("R", Some("D0"), "do it", at), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
        let c = done(w.poll());
        assert_eq!(c.exit_code(), i32::from(state != "completed"), "offset {offset_ms}");
        let d = doc("claude", c);
        assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some(state), Some(reason)), "offset {offset_ms}");
    }
}

/// A Codex UserMessage stamped `ms` since the epoch instead of now.
fn user_at(turn: &str, text: &str, ms: i64) -> String {
    line(json!({"timestamp": iso(ms), "type": "event_msg", "payload": {"type": "item_completed", "thread_id": THREAD, "turn_id": turn,
        "item": {"type": "UserMessage", "id": "i1", "content": [{"type": "text", "text": text, "text_elements": []}]}}}))
}

#[test]
fn a_claude_return_bound_read_before_its_syscall_owns_a_prompt_stamped_one_ms_later() {
    // The lower bound T is read before the Return's syscall (permit.rs), so the prompt it produces is
    // stamped T+1. A bound read after the syscall returned (T+100) would call that prompt "before the Return".
    for (bound_ms, state, reason) in [(0i64, "completed", "closed"), (100, "unconfirmed", "prompt_before_return")] {
        let path = file_with("r1-claude", &claude_history());
        let mut w = open("claude", &path, "do it");
        let mut r = receipt_for("claude", None);
        let t = r.return_at_ms;
        r.return_at_ms = t + bound_ms;
        w.attach(&pin("claude"), r).unwrap();
        append(&path, &[prompt_at("R", Some("D0"), "do it", t + 1), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
        let c = done(w.poll());
        assert_eq!(c.exit_code(), i32::from(state != "completed"), "bound +{bound_ms}");
        let d = doc("claude", c);
        assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some(state), Some(reason)), "bound +{bound_ms}");
    }
}

#[test]
fn a_codex_return_bound_read_before_its_syscall_owns_a_user_message_stamped_one_ms_later() {
    for (bound_ms, state, reason) in [(0i64, "completed", "task_complete"), (100, "unconfirmed", "prompt_before_return")] {
        let path = file_with("r1-codex", &codex_history());
        let mut w = open("codex", &path, "do it");
        let mut r = receipt_for("codex", Some("NEW"));
        let t = r.return_at_ms;
        r.return_at_ms = t + bound_ms;
        w.attach(&pin("codex"), r).unwrap();
        append(&path, &[started("NEW"), user_at("NEW", "do it", t + 1), complete("NEW")].concat());
        let c = done(w.poll());
        assert_eq!(c.exit_code(), i32::from(state != "completed"), "bound +{bound_ms}");
        let d = doc("codex", c);
        assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some(state), Some(reason)), "bound +{bound_ms}");
        assert_eq!(d["completion"]["turnId"], "NEW");
    }
}

#[test]
fn a_turn_that_starts_and_ends_between_two_polls_is_still_this_requests() {
    let path = file_with("one-tick", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
    let d = doc("claude", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str()), (Some("completed"), Some("R")));
}

#[test]
fn a_stop_hook_that_asks_for_more_work_keeps_the_wait_pending_until_the_turn_really_ends() {
    let path = file_with("stop-hook", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("stop_hook_summary", "S1", "A1")].concat());
    assert_pending(&mut w);
    append(&path, &[feedback("F", "S1"), asst("A2", "F"), system("stop_hook_summary", "S2", "A2")].concat());
    assert_pending(&mut w);
    append(&path, &system("turn_duration", "D1", "S2"));
    let d = doc("claude", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str()), (Some("completed"), Some("R")));
}

#[test]
fn a_subagents_stop_and_close_do_not_complete_the_main_turn() {
    let path = file_with("subagent", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), sub("SS", "A1", "stop_hook_summary"), sub("SD", "SS", "turn_duration")].concat());
    assert_pending(&mut w);
}

#[test]
fn another_turns_close_with_an_unattributable_parent_ends_unconfirmed_at_the_deadline_not_completed() {
    // A second root opens after ours, so a close with no parent may belong to either: a later close
    // that can be traced to ours may still settle it, so only the deadline ends the wait.
    let path = file_with("switch", &claude_history());
    let mut w = open_timed("claude", &path, "do it", Duration::from_millis(60), None);
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), prompt("R2", None, "other"), orphan_close("DX")].concat());
    assert_pending(&mut w);
    std::thread::sleep(Duration::from_millis(80));
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("unconfirmed"), Some("close_unattributed")));
}

#[test]
fn a_user_interrupt_ends_the_wait_as_interrupted_with_exit_one() {
    let path = file_with("interrupt", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    let mut marker = rec("user", "M", Some("R"));
    marker["message"] = json!({"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]});
    append(&path, &[prompt("R", Some("D0"), "do it"), line(marker), system("turn_duration", "D1", "M")].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    assert_eq!(doc("claude", c)["completion"]["state"], "interrupted");
}

#[test]
fn a_normal_codex_turn_completes_with_its_turn_id() {
    let path = file_with("codex", &codex_history());
    let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
    append(&path, &[started("T"), user("T", "do it")].concat());
    assert_pending(&mut w);
    append(&path, &complete("T"));
    let d = doc("codex", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str()), (Some("completed"), Some("T")));
}

#[test]
fn a_codex_turn_ending_after_the_cursor_that_is_not_ours_stays_pending() {
    let old = [meta(), started("S0")].concat();
    let path = file_with("codex-old", &old);
    let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
    append(&path, &[complete("S0"), started("T"), user("T", "do it")].concat());
    assert_pending(&mut w);
}

#[test]
fn a_codex_line_steered_into_a_running_turn_is_unconfirmed_with_a_reason() {
    let old = [meta(), started("S"), user("S", "first")].concat();
    let path = file_with("steer", &old);
    let mut w = open_with_receipt("codex", &path, "steer me", Some("S"));
    append(&path, &[user("S", "steer me"), complete("S")].concat());
    let d = doc("codex", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("unconfirmed"), Some("steer")));
    assert_eq!(d["completion"]["turnId"], "S");
}

#[test]
fn the_deadline_ends_a_wait_whose_prompt_never_showed_up_with_a_reason() {
    let path = file_with("no-prompt", &claude_history());
    let mut w = open_timed("claude", &path, "do it", Duration::ZERO, None);
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 124);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("timed_out"), Some("prompt_not_seen")));
    assert!(d["completion"]["turnId"].is_null());
}

#[test]
fn a_codex_turn_still_running_at_the_deadline_says_so() {
    let path = file_with("codex-deadline", &codex_history());
    let mut w = open_timed("codex", &path, "do it", Duration::from_millis(30), Some("T"));
    append(&path, &[started("T"), user("T", "do it")].concat());
    std::thread::sleep(Duration::from_millis(40));
    let d = doc("codex", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("timed_out"), Some("turn_running")));
}

#[test]
fn a_line_withdrawn_before_it_was_typed_is_timed_out_not_typed_with_exit_124() {
    let path = file_with("withdrawn", &claude_history());
    let w = open("claude", &path, "do it");
    let c = w.end(End::NotTyped);
    assert_eq!(c.exit_code(), 124);
    let d: Value = serde_json::from_str(&waited(None, "type", "withdrawn", Written::Known(WriteState::Nothing), tally_session_send::result::Receipt { state: "none", evidence: None }, c).to_json()).unwrap();
    assert_eq!((d["transport"]["state"].as_str(), d["receipt"]["state"].as_str()), (Some("withdrawn"), Some("none")));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("timed_out"), Some("not_typed")));
}

#[test]
fn a_window_that_closed_while_waiting_is_invalidated_and_exits_one() {
    let path = file_with("closed", &claude_history());
    let c = open("claude", &path, "do it").end(End::WindowClosed);
    assert_eq!(c.exit_code(), 1);
    assert_eq!(doc("claude", c)["completion"]["reason"], "window_closed");
}

#[test]
fn a_replaced_a_shortened_and_a_vanished_record_are_invalidated() {
    let path = file_with("replaced", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    let other = path.with_file_name("other.jsonl");
    std::fs::write(&other, claude_history()).unwrap();
    std::fs::rename(&other, &path).unwrap();
    let d = doc("claude", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("invalidated"), Some("source_replaced")));

    let path = file_with("short", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    std::fs::OpenOptions::new().write(true).open(&path).unwrap().set_len(10).unwrap();
    assert_eq!(doc("claude", done(w.poll()))["completion"]["reason"], "source_truncated");

    let path = file_with("gone", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    std::fs::remove_file(&path).unwrap();
    assert_eq!(doc("claude", done(w.poll()))["completion"]["reason"], "source_gone");
}

#[test]
fn a_clear_after_the_cursor_invalidates_the_wait() {
    let path = file_with("clear", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    let mut clear = rec("system", "C", Some("D0"));
    clear["subtype"] = json!("local_command");
    clear["commandRun"] = json!({"command": "clear", "args": ""});
    append(&path, &line(clear));
    let d = doc("claude", done(w.poll()));
    assert_eq!(d["completion"]["state"], "invalidated");
}

#[test]
fn a_history_larger_than_one_read_chunk_is_fed_whole() {
    // 3,000 finished turns, about 2 MiB, then ours: the previous turns must all sit before the cursor.
    let mut body = String::new();
    let mut parent: Option<String> = None;
    for i in 0..3000 {
        let (p, a, d) = (format!("p{i}"), format!("a{i}"), format!("d{i}"));
        body += &prompt(&p, parent.as_deref(), &format!("turn {i} {}", "x".repeat(300)));
        body += &asst(&a, &p);
        body += &system("turn_duration", &d, &a);
        parent = Some(d);
    }
    assert!(body.len() > 2 << 20);
    let path = file_with("big", &body);
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[prompt("R", parent.as_deref(), "do it"), asst("AR", "R"), system("turn_duration", "DR", "AR")].concat());
    let d = doc("claude", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str()), (Some("completed"), Some("R")));
    assert_eq!(d["completion"]["cursor"], body.len().to_string());
}

#[test]
fn an_unknown_provider_and_an_unreadable_record_are_refused_at_open() {
    let path = file_with("refuse", "");
    assert_eq!(Wait::open("gemini", &path, "x", LONG).err(), Some(OpenError::UnknownProvider));
    assert!(matches!(Wait::open("claude", &path.with_file_name("nope.jsonl"), "x", LONG).err(), Some(OpenError::Unreadable(_))));
}

#[test]
fn a_send_that_did_not_wait_serialises_its_completion_exactly_as_before() {
    let d = sent(None, "type", "submitted", receipt("claude", false)).to_json();
    assert!(d.contains(r#""completion":{"state":"not_requested","turnId":null,"cursor":null},"error":null}"#), "{d}");
    // And the new fields are a waited send's alone.
    let w = waited(None, "type", "submitted", Written::Known(WriteState::Whole), receipt("claude", false), Completion::not_requested()).to_json();
    assert!(w.contains(r#""completion":{"state":"not_requested","turnId":null,"cursor":null},"error":null}"#), "{w}");
}

#[test]
fn a_half_written_last_line_is_history_and_the_cursor_is_its_line_end() {
    // The previous turn's close is half on disk when the wait opens; its second half lands after.
    let close = system("turn_duration", "D0", "S0");
    let (head, tail) = close.split_at(close.len() / 2);
    let old = [prompt("P0", None, "first"), asst("A0", "P0"), system("stop_hook_summary", "S0", "A0")].concat();
    let path = file_with("half-line", &format!("{old}{head}"));
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, tail);
    assert_pending(&mut w);
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
    let d = doc("claude", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str()), (Some("completed"), Some("R")));
    // The record that straddles the length at open is history: the cursor is its line end.
    assert_eq!(d["completion"]["cursor"], (old.len() + close.len()).to_string());
}

#[test]
fn an_invalidated_wait_is_final_whatever_is_written_afterwards() {
    let path = file_with("final", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    let mut clear = rec("system", "C", Some("D0"));
    clear["subtype"] = json!("local_command");
    clear["commandRun"] = json!({"command": "clear", "args": ""});
    append(&path, &line(clear));
    assert_eq!(doc("claude", done(w.poll()))["completion"]["state"], "invalidated");
    append(&path, &[prompt("R", Some("C"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
    let d = doc("claude", done(w.poll()));
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("invalidated"), Some("conversation_cleared")));
}

#[test]
fn feeding_stops_inside_one_poll_at_the_first_chunk_that_ends_the_wait() {
    // A clear, then 3 MiB of later turns in the same poll: the end is final at the chunk holding the clear.
    let path = file_with("stop-feeding", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    let mut clear = rec("system", "C", Some("D0"));
    clear["subtype"] = json!("local_command");
    clear["commandRun"] = json!({"command": "clear", "args": ""});
    let mut body = line(clear);
    body += &"x".repeat(3 << 20);
    body += "\n";
    body += &[prompt("R", Some("C"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat();
    append(&path, &body);
    let d = doc("claude", done(w.poll()));
    assert_eq!(d["completion"]["state"], "invalidated");
}

// ---- the six reviewed findings, each with its control (the same scenario without the defect) ------

#[test]
fn a_same_text_prompt_half_written_at_open_is_history_not_this_request() {
    // Control (`half` false): the same old prompt fully written before open is history too.
    for half in [true, false] {
        let old_prompt = prompt("OLD", Some("D0"), "do it");
        let history = claude_history() + &if half { without_newline(old_prompt.clone()) } else { old_prompt.clone() };
        let path = file_with("c1-claude", &history);
        let mut w = open_with_receipt("claude", &path, "do it", None);
        append(&path, &[if half { "\n".to_string() } else { String::new() }, asst("AO", "OLD"), system("turn_duration", "DO", "AO")].concat());
        assert_pending(&mut w);
        append(&path, &[prompt("R", Some("DO"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat());
        let d = doc("claude", done(w.poll()));
        assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str()), (Some("completed"), Some("R")), "half {half}");
        assert_eq!(d["completion"]["cursor"], (claude_history().len() + old_prompt.len()).to_string(), "half {half}");
    }
}

#[test]
fn a_codex_task_started_half_written_at_open_is_history_so_the_line_is_a_steer() {
    for half in [true, false] {
        let started_old = started("OLD");
        let history = meta() + &if half { without_newline(started_old) } else { started_old };
        let path = file_with("c1-codex", &history);
        let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
        append(&path, &[if half { "\n".to_string() } else { String::new() }, user("OLD", "do it"), complete("OLD")].concat());
        let c = done(w.poll());
        assert_eq!(c.exit_code(), 1, "half {half}");
        let d = doc("codex", c);
        assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("unconfirmed"), Some("steer")), "half {half}");
        assert_eq!(d["completion"]["turnId"], "OLD", "half {half}");
    }
}

#[test]
fn a_close_written_after_the_deadline_is_still_read_as_completed() {
    // Kept on purpose: the bytes are read before the deadline decides, so a close that is on disk when
    // the poll reads it completes the wait even though it was written after the deadline.
    let path = file_with("c2-after", &(meta() + &started("S0") + &complete("S0")));
    let mut w = open_timed("codex", &path, "do it", Duration::from_millis(300), Some("T"));
    append(&path, &[started("T"), user("T", "do it")].concat());
    assert_pending(&mut w);
    std::thread::sleep(Duration::from_millis(500));
    append(&path, &complete("T"));
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 0);
    assert_eq!(doc("codex", c)["completion"]["state"], "completed");
}

#[test]
fn a_close_written_before_the_deadline_behind_more_than_one_read_cap_completes() {
    let filler_line = line(json!({"type": "response_item", "payload": {"type": "message", "pad": "x".repeat(4000)}}));
    let filler: String = filler_line.repeat((9 << 20) / filler_line.len());
    let path = file_with("c2-cap", &(meta() + &started("S0") + &complete("S0")));
    let mut w = open_timed("codex", &path, "do it", Duration::from_millis(1500), Some("T"));
    append(&path, &[started("T"), user("T", "do it"), filler.clone(), complete("T")].concat());
    // The premise: everything, the close included, was on disk before the deadline.
    assert!(w.remaining() > Duration::ZERO);
    std::thread::sleep(Duration::from_millis(1700));
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 0);
    let d = doc("codex", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str()), (Some("completed"), Some("T")));

    // Control: the same bytes polled twice before the deadline.
    let path = file_with("c2-cap-ctl", &(meta() + &started("S0") + &complete("S0")));
    let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
    append(&path, &[started("T"), user("T", "do it"), filler, complete("T")].concat());
    assert_pending(&mut w);
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 0);
    assert_eq!(doc("codex", c)["completion"]["turnId"], "T");
}

#[test]
fn an_unattributed_close_is_not_final_and_a_later_traceable_close_completes_it() {
    let first = [prompt("R", Some("D0"), "do it"), asst("A1", "R"), prompt("X", None, "other"), orphan_close("DX")].concat();
    let second = system("turn_duration", "D1", "A1");
    let path = file_with("c3-claude", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &first);
    assert_pending(&mut w);
    append(&path, &second);
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 0);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["turnId"].as_str(), d["completion"]["reason"].as_str()), (Some("completed"), Some("R"), Some("closed")));

    // Control: the same bytes in one poll.
    let path = file_with("c3-claude-ctl", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &[first, second].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 0);
    assert_eq!(doc("claude", c)["completion"]["turnId"], "R");
}

#[test]
fn a_codex_legacy_message_is_never_a_completion_however_the_bytes_are_cut() {
    let first = [started("T"), legacy_user("do it")].concat();
    let second = [user("T", "do it"), complete("T")].concat();
    let history = meta() + &started("S0") + &complete("S0");
    // Read in two polls, the legacy line alone ends the wait at once (nothing later can make it
    // attributable); read in one, the modern line beside it makes two. Both are exit 1.
    let path = file_with("c3-codex", &history);
    let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
    append(&path, &first);
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    assert_eq!(doc("codex", c)["completion"]["reason"], "no_turn_id");
    append(&path, &second);
    assert_eq!(done(w.poll()).exit_code(), 1);
    let path = file_with("c3-codex-one", &history);
    let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
    append(&path, &[first, second].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    assert_eq!(doc("codex", c)["completion"]["reason"], "same_text_twice");
    // Control: the modern record alone completes.
    let path = file_with("c3-codex-ctl", &history);
    let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
    append(&path, &[started("T"), user("T", "do it"), complete("T")].concat());
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 0);
    assert_eq!(doc("codex", c)["completion"]["turnId"], "T");
}

#[test]
fn a_late_unowned_close_after_an_interrupted_turn_is_not_this_requests() {
    let history = [claude_history(), prompt("OLD", Some("D0"), "old"), asst("AO", "OLD"), interrupt("M", "AO")].concat();
    let mine = |late_parent: Option<&str>| {
        let late = match late_parent {
            Some(p) => system("turn_duration", "LATE_OLD", p),
            None => orphan_close("LATE_OLD"),
        };
        [prompt("R", Some("M"), "do it"), asst("A1", "R"), late].concat()
    };
    let path = file_with("c4", &history);
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &mine(None));
    assert_pending(&mut w);

    // The deadline ends it as unconfirmed, never completed.
    let path = file_with("c4-deadline", &history);
    let mut w = open_timed("claude", &path, "do it", Duration::from_millis(60), None);
    append(&path, &mine(None));
    std::thread::sleep(Duration::from_millis(80));
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("unconfirmed"), Some("close_unattributed")));

    // Control: the same close, traced to the interrupt marker, is the old turn's and leaves ours running.
    let path = file_with("c4-ctl", &history);
    let mut w = open_with_receipt("claude", &path, "do it", None);
    append(&path, &mine(Some("M")));
    assert_pending(&mut w);
}

#[test]
fn a_record_rewritten_in_place_between_polls_is_invalidated() {
    let history = claude_history();
    let path = file_with("i6", &history);
    let inode_before = std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(&path).unwrap());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    assert_pending(&mut w);
    {
        // Same file, truncated and grown past where it was read, with the history blanked out.
        let mut f = std::fs::OpenOptions::new().write(true).truncate(true).open(&path).unwrap();
        f.write_all(" ".repeat(history.len() - 1).as_bytes()).unwrap();
        f.write_all(b"\n").unwrap();
        f.write_all([prompt("R", Some("D0"), "do it"), asst("A1", "R"), system("turn_duration", "D1", "A1")].concat().as_bytes()).unwrap();
    }
    assert_eq!(std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(&path).unwrap()), inode_before, "the premise is one inode");
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("invalidated"), Some("source_rewritten")));
}

/// A record whose text is `n` bytes of filler, so that what came before it falls out of the last 4 KiB.
fn filler(n: usize) -> String {
    event(json!({"type": "agent_message", "message": "x".repeat(n)}))
}

#[test]
fn a_claude_prompt_rewritten_in_place_inside_the_window_after_the_cursor_is_invalidated() {
    // R's prompt is rewritten to the same length, the last 4 KiB is left as it was, then R's close lands.
    let path = file_with("i6-claude-window", &claude_history());
    let mut w = open_with_receipt("claude", &path, "do it", None);
    let pad = |u: &str, p: &str| {
        let mut v = rec("assistant", u, Some(p));
        v["message"] = json!({"role": "assistant", "stop_reason": "end_turn", "content": [{"type": "text", "text": "y".repeat(5000)}]});
        line(v)
    };
    append(&path, &[prompt("R", Some("D0"), "do it"), asst("A1", "R"), pad("A2", "A1")].concat());
    assert_pending(&mut w);
    let body = std::fs::read_to_string(&path).unwrap().replacen("\"do it\"", "\"other\"", 1);
    std::fs::write(&path, body).unwrap();
    append(&path, &system("turn_duration", "D1", "A2"));
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    let d = doc("claude", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("invalidated"), Some("source_rewritten")));
}

#[test]
fn a_codex_prompt_rewritten_in_place_inside_the_window_after_the_cursor_is_invalidated() {
    let path = file_with("i6-codex-window", &codex_history());
    let mut w = open_with_receipt("codex", &path, "do it", Some("T"));
    append(&path, &[started("T"), user("T", "do it"), filler(5000)].concat());
    assert_pending(&mut w);
    let body = std::fs::read_to_string(&path).unwrap().replacen("\"text\":\"do it\"", "\"text\":\"other\"", 1);
    std::fs::write(&path, body).unwrap();
    append(&path, &complete("T"));
    let c = done(w.poll());
    assert_eq!(c.exit_code(), 1);
    let d = doc("codex", c);
    assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some("invalidated"), Some("source_rewritten")));
}

#[test]
fn a_manual_prompt_of_the_same_text_one_tick_before_the_return_bound_is_never_completion_evidence() {
    // R0b: the Return bound is B; somebody typed the same text just before it, the real line's prompt is at
    // B+1. What each fixture alone proves, and what both together are, under the judge's existing rules
    // (the judge allows RETURN_SLACK_MS = 1 for millisecond stamps, so "before" starts at B-2).
    let cases: [(&str, Vec<i64>, &str, &str); 4] = [
        ("only a manual prompt at B-2", vec![-2], "unconfirmed", "prompt_before_return"),
        ("only the real prompt at B+1", vec![1], "completed", "closed"),
        ("the slack boundary: a prompt at B-1 is still the line's", vec![-1], "completed", "closed"),
        ("a manual prompt at B-2 and the real one at B+1", vec![-2, 1], "unconfirmed", "same_text_twice"),
    ];
    for (label, offsets, state, reason) in cases {
        let path = file_with("r0b", &claude_history());
        let mut w = open("claude", &path, "do it");
        let r = receipt_for("claude", None);
        let bound = r.return_at_ms;
        w.attach(&pin("claude"), r).unwrap();
        let mut parent = "D0".to_string();
        for (i, offset) in offsets.iter().enumerate() {
            let id = format!("P{i}");
            append(&path, &prompt_at(&id, Some(&parent), "do it", bound + offset));
            parent = id;
        }
        append(&path, &[asst("A1", &parent), system("turn_duration", "D1", "A1")].concat());
        let d = doc("claude", done(w.poll()));
        assert_eq!((d["completion"]["state"].as_str(), d["completion"]["reason"].as_str()), (Some(state), Some(reason)), "{label}");
    }
}
