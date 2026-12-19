//! The first prompt of a fresh Codex window (#33): who may be given one, the gate the supervisor asks twice, the
//! slot it waits in, and what a stale or interrupted write leaves. The expected values are written out here.
mod common;
use common::scratch;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::AtomicI64;
use std::sync::Arc;
use tally_session_send::monitoring::{Monitor, NO_CONVERSATION_YET};
use tally_session_send::permit::{Clock, End, Op, Sink, WritePermit, WriteState};
use tally_session_send::preflight::{first_prompt_admission, first_prompt_launch, first_prompt_open, line_admission, FirstPrompt, FirstPromptFacts};
use tally_session_send::registry::{self, Reading};
use tally_session_send::request::{self, Stale};
use tally_session_send::result::ErrorKind;
use tally_session_send::store::{answer_names, claim, enqueue_vacant, Kind, Vacancy};

const SUP: i32 = 100;
const CHILD: i32 = 200;

fn starts() -> HashMap<i32, i64> {
    HashMap::from([(SUP, 5_000), (CHILD, 6_000)])
}

/// A fresh Codex window as its supervisor registers it: live child, live presence, no tty, no binding.
fn fresh(dir: &Path, ready: bool) {
    let m = serde_json::json!({
        "provider": "codex", "supervisorPID": SUP, "supervisorStart": 5_000, "childPID": CHILD, "childStart": 6_000,
        "nonce": "n", "home": "/h", "firstPromptReady": ready,
    });
    std::fs::write(dir.join("100.monitoring"), m.to_string()).unwrap();
    std::fs::write(dir.join("100"), "monitoring:5000").unwrap();
}

fn with<T>(dir: &Path, table: &HashMap<i32, i64>, f: impl FnOnce(&Monitor) -> T) -> T {
    let start = |pid: i32| table.get(&pid).copied();
    f(&Monitor::new(dir, &start))
}

fn admit(dir: &Path, text: &str, explicit: bool) -> FirstPrompt {
    with(dir, &starts(), |m| first_prompt_admission(m, "100", text, explicit))
}

fn is_not(a: FirstPrompt) -> bool {
    matches!(a, FirstPrompt::Not)
}

fn refusal(a: FirstPrompt) -> String {
    match a {
        FirstPrompt::Refused(r) => {
            assert_eq!((r.kind, r.exit_code), (ErrorKind::TargetUnavailable, 3));
            r.message
        }
        other => panic!("not refused: {other:?}"),
    }
}

#[test]
fn a_ready_unbound_window_takes_one_line_through_an_explicit_target_and_nothing_else_does() {
    let d = scratch("fp-admit");
    fresh(&d, true);
    assert!(matches!(admit(&d, "Hello", true), FirstPrompt::Admit));
    assert!(is_not(admit(&d, "Hello", false)), "--project, --session and the caller's own window never qualify");
    // The window's own word is what counts: a build that predates the field, or a supervisor that says no.
    fresh(&d, false);
    assert!(is_not(admit(&d, "Hello", true)));
    let old = serde_json::json!({"provider": "codex", "supervisorPID": SUP, "supervisorStart": 5_000, "childPID": CHILD, "childStart": 6_000, "nonce": "n", "home": "/h"});
    std::fs::write(d.join("100.monitoring"), old.to_string()).unwrap();
    assert!(is_not(admit(&d, "Hello", true)));
}

#[test]
fn a_bound_window_or_one_whose_process_moved_is_not_a_first_prompt_window() {
    let d = scratch("fp-bound");
    fresh(&d, true);
    // Any entry at the binding's name counts, including a link that points nowhere.
    std::os::unix::fs::symlink(d.join("nowhere"), d.join("100.codex-binding")).unwrap();
    assert!(is_not(admit(&d, "Hello", true)), "a dangling binding is still a binding");
    std::fs::remove_file(d.join("100.codex-binding")).unwrap();
    std::fs::write(d.join("100.codex-binding"), "{}").unwrap();
    assert!(is_not(admit(&d, "Hello", true)));
    std::fs::remove_file(d.join("100.codex-binding")).unwrap();
    assert!(matches!(admit(&d, "Hello", true), FirstPrompt::Admit));
    // A reused child pid, a reused supervisor pid and a presence of another generation.
    let mut moved = starts();
    moved.insert(CHILD, 6_001);
    assert!(is_not(with(&d, &moved, |m| first_prompt_admission(m, "100", "Hello", true))));
    let mut moved = starts();
    moved.insert(SUP, 5_001);
    assert!(is_not(with(&d, &moved, |m| first_prompt_admission(m, "100", "Hello", true))));
    std::fs::write(d.join("100"), "monitoring:4999").unwrap();
    assert!(is_not(admit(&d, "Hello", true)));
}

#[test]
fn a_window_that_takes_direct_lines_is_left_to_the_ordinary_path() {
    let d = scratch("fp-direct");
    fresh(&d, true);
    let mut m: serde_json::Value = serde_json::from_slice(&std::fs::read(d.join("100.monitoring")).unwrap()).unwrap();
    m["inputTTY"] = "/dev/ttys001".into();
    std::fs::write(d.join("100.monitoring"), m.to_string()).unwrap();
    assert!(is_not(admit(&d, "Hello", true)));
    // And an unmarked (Claude) session is nobody's first prompt.
    let c = scratch("fp-claude");
    assert!(is_not(admit(&c, "Hello", true)));
}

#[test]
fn only_one_nonempty_plain_line_is_admitted_and_the_refusal_says_which_rule() {
    let d = scratch("fp-text");
    fresh(&d, true);
    assert!(refusal(admit(&d, "two\nlines", true)).contains("one line"));
    for slash in ["/clear", "  /model", "!ls"] {
        assert!(refusal(admit(&d, slash, true)).contains("not a slash command, shell command"), "{slash:?}");
    }
    for empty in ["", "   ", "\u{200B}"] {
        assert!(refusal(admit(&d, empty, true)).contains("nonempty prompt"), "{empty:?}");
    }
    assert!(refusal(admit(&d, "a\u{1b}b", true)).contains("control characters"));
}

#[test]
fn the_ordinary_admission_still_refuses_a_window_with_no_conversation_even_when_it_is_ready() {
    let d = scratch("fp-ordinary");
    fresh(&d, true);
    let said = with(&d, &starts(), |m| line_admission(m, "100", "Hello", false, &|| false)).unwrap_err();
    assert_eq!(said.message, NO_CONVERSATION_YET);
    let actions = with(&d, &starts(), |m| m.supported_actions("100", &|| false));
    assert_eq!(actions, vec!["first_prompt"], "a ready window offers the first prompt and nothing else");
    fresh(&d, false);
    assert!(with(&d, &starts(), |m| m.supported_actions("100", &|| false)).is_empty());
}

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|w| w.to_string()).collect()
}

#[test]
fn only_a_launch_that_opens_an_empty_conversation_is_fresh() {
    for fresh in [&[][..], &["-m", "gpt-x"], &["-c", "model_reasoning_effort=high", "--no-alt-screen"], &["-C", "/work"]] {
        assert!(first_prompt_launch(&args(fresh)), "{fresh:?}");
    }
    for not in [
        &["resume", "0199aaaa-bbbb-cccc-dddd-eeeeffff0001"][..],
        &["resume", "--last"],
        &["fork", "0199aaaa-bbbb-cccc-dddd-eeeeffff0001"],
        &["write the tests"],
        &["--", "write the tests"],
        &["-i", "a.png"],
        &["--bogus"],
        &["-p"],
        &["--remote", "ws://x"],
    ] {
        assert!(!first_prompt_launch(&args(not)), "{not:?}");
    }
}

fn good() -> FirstPromptFacts {
    FirstPromptFacts {
        launch_fresh: true, idle_ready: true, fresh_idle: true, osc_at_boundary: true, composer_drawn: true,
        human_input_seen: false, input_pending: false, outer_input_waiting: false, can_send: true, terminal_owned: true,
        unbound: true, relaunch_planned: false, spent: false, picker_up: false,
    }
}

#[test]
fn the_gate_closes_on_each_piece_of_evidence_and_the_look_before_the_return_asks_all_but_the_screen() {
    assert!(first_prompt_open(&good(), false) && first_prompt_open(&good(), true));
    let each: [(&str, fn(&mut FirstPromptFacts), bool); 14] = [
        ("an initial prompt or resume", |f| f.launch_fresh = false, true),
        ("not idle-ready", |f| f.idle_ready = false, false),
        ("not the first idle of a fresh launch, or a dialog is open", |f| f.fresh_idle = false, true),
        ("a report half read", |f| f.osc_at_boundary = false, true),
        ("no composer placeholder on screen", |f| f.composer_drawn = false, false),
        ("a person typed", |f| f.human_input_seen = true, true),
        ("a key half read", |f| f.input_pending = true, true),
        ("a key waiting at the outer terminal", |f| f.outer_input_waiting = true, true),
        ("bracketed paste off or the relay closed", |f| f.can_send = false, true),
        ("the child no longer owns the terminal", |f| f.terminal_owned = false, true),
        ("a conversation is bound", |f| f.unbound = false, true),
        ("the window is about to be replaced", |f| f.relaunch_planned = true, true),
        ("a first prompt was already written", |f| f.spent = true, true),
        ("a menu is drawn over the composer", |f| f.picker_up = true, true),
    ];
    for (why, close, asked_at_return) in each {
        let mut f = good();
        close(&mut f);
        assert!(!first_prompt_open(&f, false), "{why}: the first look");
        assert_eq!(!first_prompt_open(&f, true), asked_at_return, "{why}: the look before the Return");
    }
}

#[test]
fn a_reused_supervisor_or_child_pid_is_stale_whichever_start_time_moved() {
    let (state, counter) = (scratch("fp-pin-state"), scratch("fp-pin-counter"));
    let reading = Reading {
        supervisor_pid: 100, supervisor_start: "5000".into(), provider: "codex".into(), checkout: Some("/work/tally".into()),
        phase: "starting".into(), child_pid: Some(200), child_start: Some("6000".into()), conversation_id: None,
    };
    registry::publish(&state, &counter, &reading).unwrap();
    let pin = request::pin(&state, 100, "5000", 1_000, 60_000).unwrap();
    assert_eq!(request::verify(&state, &pin, 2_000, Some("5000"), Some("6000")), Ok(()));
    // The pids are the pinned ones and the kernel start times are not: at the claim and again before the write.
    assert_eq!(request::verify(&state, &pin, 2_000, Some("5001"), Some("6000")), Err(Stale::WindowGone));
    assert_eq!(request::verify(&state, &pin, 2_000, Some("5000"), Some("6001")), Err(Stale::ChildReplaced));
    assert_eq!(request::verify(&state, &pin, 2_000, Some("5000"), None), Err(Stale::ChildReplaced));
    let mut forged = pin.clone();
    forged.child_start = Some("6001".into());
    assert_eq!(request::verify(&state, &forged, 2_000, Some("5000"), Some("6001")), Err(Stale::Moved("child process")));
    assert_eq!(request::verify(&state, &pin, 61_000, Some("5000"), Some("6000")), Err(Stale::Expired));
    assert_eq!(ErrorKind::StaleTarget.exit_code(), 4);
}

fn first(id: &str, epoch: i64) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"text\":\"Hello\",\"pin\":{{\"requestId\":\"{id}\"}}}}").into_bytes()
}

#[test]
fn the_first_prompt_has_a_slot_an_older_supervisor_never_reads_and_shares_the_address_with_every_other_line() {
    let d = scratch("fp-slot");
    assert_eq!(Kind::FirstPrompt.slot_name("100"), "100.first-v1");
    assert_eq!(answer_names(Kind::FirstPrompt, "100", "R1"), vec!["R1.exact-result".to_string()]);
    let clock = Clock::fake(Arc::new(AtomicI64::new(1_000_000)));
    let put = |kind, bytes: &[u8]| enqueue_vacant(&d, kind, "100", bytes, 1_000_000, 900.0, 150.0, &clock);
    put(Kind::FirstPrompt, &first("R1", 1_000_000)).unwrap();
    assert!(!d.join("100").exists() && !d.join("100.exact-v1").exists(), "the v1 wire is untouched");
    assert!(matches!(put(Kind::FirstPrompt, &first("R2", 1_000_001)), Err(Vacancy::Occupied(..))), "a second first prompt");
    assert!(matches!(put(Kind::Exact, &first("R3", 1_000_002)), Err(Vacancy::Occupied(..))), "a pinned line behind it");
    assert!(matches!(put(Kind::Plain, b"{\"epoch\":1000003,\"text\":\"p\"}"), Err(Vacancy::Occupied(..))), "a plain line behind it");
    let claimed = claim(&d, Kind::FirstPrompt, "100").unwrap();
    assert_eq!(claimed.request_id(), "R1");
    assert!(claim(&d, Kind::Exact, "100").is_none() && claim(&d, Kind::Plain, "100").is_none());
}

struct Pty {
    log: RefCell<Vec<u8>>,
    writes: Cell<u32>,
    /// What `bound` answers once the first write has gone out.
    after_first: bool,
}

impl Sink for Pty {
    fn bound(&self, _written: u64) -> bool {
        self.writes.get() == 0 || self.after_first
    }
    fn write(&self, bytes: &[u8]) -> Result<u64, i32> {
        self.writes.set(self.writes.get() + 1);
        self.log.borrow_mut().extend_from_slice(bytes);
        Ok(bytes.len() as u64)
    }
    fn wait_writable(&self, _max_ms: i64) -> bool {
        true
    }
}

#[test]
fn a_gate_that_closes_between_the_paste_and_the_return_leaves_the_paste_and_no_return() {
    let paste = b"\x1b[200~Hello\x1b[201~".as_slice();
    for (after_first, ends, state, log) in [
        (true, End::Complete, WriteState::Whole, [paste, b"\r"].concat()),
        (false, End::Unbound, WriteState::Partial, paste.to_vec()),
    ] {
        let permit = WritePermit::in_process(&Clock::scripted(Arc::new(AtomicI64::new(1_000)), 0), 10_000);
        let pty = Pty { log: RefCell::default(), writes: Cell::new(0), after_first };
        let pasted = permit.write(Op::Paste, paste, &pty);
        assert_eq!((pasted.end, pasted.bytes), (End::Complete, paste.len() as u64));
        let returned = permit.write(Op::Return, b"\r", &pty);
        assert_eq!(returned.end, ends);
        assert_eq!(permit.state(), state);
        assert_eq!(*pty.log.borrow(), log, "the Return is written only while the window is still bound");
        assert_eq!(permit.bytes_out(), log.len() as u64);
    }
}


#[test]
fn a_first_prompt_that_starts_with_a_list_number_is_refused_and_the_rest_is_admitted() {
    let d = scratch("fp-numbered");
    fresh(&d, true);
    // Refused, whatever the number looks like and whatever follows it (`1.5x` is refused on purpose: the rule only reads the start).
    for numbered in [
        "1. fix the tests", "12. x", "１. 修正測試", "  1. x", "1. Document the Update available message",
        "1. Add credits to the documentation", "1.5x faster please", "①. x", "1.",
    ] {
        let said = refusal(admit(&d, numbered, true));
        assert!(said.contains("list number") && said.contains("Nothing was queued."), "{numbered:?}: {said}");
    }
    // Admitted: no leading number, no ASCII dot right after the number, or a number only later in the line.
    for plain in ["Hello", "1 fix", "v1. x", "2026 plan", "use python 3.12", "修正測試.", "Explain 2. Fix", "① 修正", "１．修正", "1。修正"] {
        assert!(matches!(admit(&d, plain, true), FirstPrompt::Admit), "{plain:?}");
    }
    // The older rules keep their own words.
    assert!(refusal(admit(&d, "1.\n2. x", true)).contains("one line"));
}
