mod common;
use common::scratch;
use tally_session_send::monitoring::Monitor;
use tally_session_send::preflight::{
    answer_life, busy_refusal, codex_prompt_problem, expired, length_problem, line_admission, occupant, Occupant,
};
use tally_session_send::result::ErrorKind;

#[test]
fn the_length_limit_is_in_utf8_bytes_and_inclusive() {
    assert!(length_problem(&"a".repeat(199), 200).is_none());
    assert!(length_problem(&"a".repeat(200), 200).is_none());
    let over = length_problem(&"a".repeat(201), 200).unwrap();
    assert!(over.starts_with("that is 201 bytes of UTF-8 and the limit is 200; nothing was queued."));
    // 67 three-byte characters are 201 bytes although only 67 characters long.
    assert!(length_problem(&"中".repeat(67), 200).is_some());
    assert!(length_problem(&"中".repeat(66), 200).is_none());
}

#[test]
fn codex_prompt_rules() {
    for ok in ["hello", "two\nlines", "tab\there", "  padded  ", "a/b", "x!"] {
        assert_eq!(codex_prompt_problem(ok), None, "{ok:?}");
    }
    for bad in ["", "   ", "\n", "/clear", "  /model", "!ls", "\t!ls", "\u{a0}/x"] {
        assert!(codex_prompt_problem(bad).unwrap().starts_with("Codex direct send requires a nonempty prompt"), "{bad:?}");
    }
    for bad in ["a\rb", "a\u{1b}b", "a\u{7f}b", "a\0b", "a\u{8}b"] {
        assert!(codex_prompt_problem(bad).unwrap().contains("terminal control characters"), "{bad:?}");
    }
}

/// Every scalar Foundation's `trimmingCharacters(in: .whitespacesAndNewlines)` strips, measured on this
/// machine with a Swift loop over all scalars (the run is in the package report), as inclusive ranges.
const FOUNDATION_TRIMS: [(u32, u32); 10] = [
    (0x0009, 0x000D),
    (0x0020, 0x0020),
    (0x0085, 0x0085),
    (0x00A0, 0x00A0),
    (0x1680, 0x1680),
    (0x2000, 0x200B),
    (0x2028, 0x2029),
    (0x202F, 0x202F),
    (0x205F, 0x205F),
    (0x3000, 0x3000),
];

#[test]
fn the_trim_set_is_the_one_foundation_strips() {
    // Foundation's set is authoritative: a scalar in it must read as empty here, one outside it must not.
    let in_foundation = |c: u32| FOUNDATION_TRIMS.iter().any(|(lo, hi)| (*lo..=*hi).contains(&c));
    for c in (0..=0x10FFFFu32).filter_map(char::from_u32) {
        let ours = codex_prompt_problem(&c.to_string()).is_some_and(|p| p.starts_with("Codex direct send requires"));
        // Control characters refuse with the other sentence, and a lone `/` or `!` is a command, not blank.
        if (c as u32) < 32 && !in_foundation(c as u32) || c as u32 == 127 || c == '/' || c == '!' {
            continue;
        }
        assert_eq!(ours, in_foundation(c as u32), "U+{:04X}", c as u32);
    }
}

fn marked_legacy(name: &str) -> std::path::PathBuf {
    let d = scratch(name);
    std::fs::write(d.join("100"), "monitoring:5000").unwrap();
    d
}

#[test]
fn admission_asks_capability_before_the_prompt_and_skips_the_prompt_for_a_clear() {
    let start = |pid: i32| match pid {
        100 => Some(5_000),
        200 => Some(6_000),
        _ => None,
    };
    let d = marked_legacy("admission-legacy");
    let m = Monitor::new(&d, &start);
    // A legacy registration is refused for what it is, even when the prompt is also bad.
    let r = line_admission(&m, "100", "/clear", false, &|| true).unwrap_err();
    assert!(r.message.contains("no verified conversation yet"));

    let claude = scratch("admission-claude");
    let m = Monitor::new(&claude, &start);
    // Claude takes any line here (its own rules live in the supervisor).
    assert!(line_admission(&m, "100", "/clear", false, &|| true).is_ok());
    assert!(line_admission(&m, "100", "", false, &|| true).is_ok());
}

#[test]
fn a_direct_ready_codex_window_is_judged_on_its_prompt_unless_the_line_is_a_clear() {
    let start = |pid: i32| match pid {
        100 => Some(5_000),
        200 => Some(6_000),
        _ => None,
    };
    let d = scratch("admission-direct");
    std::fs::write(
        d.join("100.monitoring"),
        r#"{"provider":"codex","supervisorPID":100,"supervisorStart":5000,"childPID":200,"childStart":6000,"inputTTY":"/dev/ttys001","nonce":"n","home":"/h"}"#,
    )
    .unwrap();
    std::fs::write(d.join("100"), "monitoring:5000").unwrap();
    let m = Monitor::new(&d, &start);
    assert!(line_admission(&m, "100", "hello", false, &|| true).is_ok());
    assert!(line_admission(&m, "100", "/clear", false, &|| true).unwrap_err().message.contains("slash command"));
    assert!(line_admission(&m, "100", "a\u{1b}b", false, &|| true).unwrap_err().message.contains("control characters"));
    // A clear is a reopen, not typed text: the slash rule does not apply to it.
    assert!(line_admission(&m, "100", "/clear", true, &|| true).is_ok());
}

// ---- One send at a time at one address ----

const LIFE: f64 = 900.0;
const WAIT: f64 = 150.0;
/// A request written at 1_000_000 ms, seen from `+secs` seconds later.
const T0_MS: i64 = 1_000_000;
fn at(secs: f64) -> f64 {
    T0_MS as f64 / 1000.0 + secs
}

#[test]
fn a_request_is_live_up_to_and_including_its_life_and_dead_after() {
    assert!(!expired(T0_MS, at(LIFE), LIFE), "exactly its life old is still live (the > boundary)");
    assert!(expired(T0_MS, at(LIFE + 0.001), LIFE));
    assert!(!expired(T0_MS, at(0.0), LIFE));
    assert_eq!(occupant(Some(T0_MS), None, at(LIFE - 1.0), LIFE, WAIT), Some(Occupant::Request));
    assert_eq!(occupant(Some(T0_MS), None, at(LIFE + 1.0), LIFE, WAIT), None);
    assert_eq!(occupant(None, None, at(1.0), LIFE, WAIT), None);
}

#[test]
fn an_answer_is_live_for_its_callers_wait_not_the_requests_life() {
    // No wait named: charged the longest wait anybody makes (the legacy 150 s), which is shorter than the life.
    assert_eq!(occupant(None, Some((T0_MS, None)), at(WAIT - 1.0), LIFE, WAIT), Some(Occupant::Answer));
    assert_eq!(occupant(None, Some((T0_MS, None)), at(WAIT + 1.0), LIFE, WAIT), None);
    // A caller that named six seconds frees the address after six.
    assert_eq!(occupant(None, Some((T0_MS, Some(6))), at(5.0), LIFE, WAIT), Some(Occupant::Answer));
    assert_eq!(occupant(None, Some((T0_MS, Some(6))), at(7.0), LIFE, WAIT), None);
    assert_eq!(occupant(None, Some((T0_MS, Some(6))), at(30.0), LIFE, WAIT), None);
    assert_eq!(answer_life(Some(6), WAIT), 6.0);
    assert_eq!(answer_life(None, WAIT), WAIT);
}

#[test]
fn a_live_request_outranks_an_answer_and_an_expired_one_does_not_hide_it() {
    assert_eq!(occupant(Some(T0_MS + 1000), Some((T0_MS, None)), at(2.0), LIFE, WAIT), Some(Occupant::Request));
    // The request is a husk but the answer is still collectable: the answer is what the address holds.
    assert_eq!(occupant(Some(T0_MS), Some((T0_MS + 1_000_000, None)), at(LIFE + 10.0), LIFE, WAIT), Some(Occupant::Answer));
}

#[test]
fn the_busy_sentence_names_what_is_left_on_the_occupants_own_clock() {
    let request = busy_refusal(Occupant::Request, "9301", T0_MS, LIFE, "", at(20.0));
    assert_eq!((request.kind, request.exit_code), (ErrorKind::TargetBusy, 3));
    assert!(request.message.contains("nothing was queued for this one") && request.message.contains("880s"));
    assert!(request.message.contains("out of its own turn"));
    let answer = busy_refusal(Occupant::Answer, "9301", T0_MS, WAIT, "submitted", at(20.0));
    assert!(answer.message.contains("(submitted)") && answer.message.contains("130s"));
    assert_ne!(request.message, answer.message);
    let short = busy_refusal(Occupant::Answer, "9301", T0_MS, 6.0, "submitted", at(2.0));
    assert!(short.message.contains("in 4s") && !short.message.contains("148s"));
}

#[test]
fn a_poisoned_or_past_stamp_prints_a_clamped_number_instead_of_trapping() {
    let huge = busy_refusal(Occupant::Answer, "9930", i64::MAX, 1e30, "submitted", at(0.0));
    assert!(huge.message.contains(&format!("in {}s", i64::MAX)), "{}", huge.message);
    let past = busy_refusal(Occupant::Answer, "9930", i64::MIN, WAIT, "submitted", at(0.0));
    assert!(past.message.contains("in 0s"));
    let nan = busy_refusal(Occupant::Request, "9930", T0_MS, f64::NAN, "", at(0.0));
    assert!(nan.message.contains("in 0s"));
}

// ---- `--wait` and the supervisor's build ----

use tally_session_send::preflight::{version_refusal, wait_preflight, wait_slot_refusal, Gate, WaitFacts};

fn facts<'a>(text: &'a str) -> WaitFacts<'a> {
    WaitFacts { has_seconds: true, has_pin: true, has_window: true, text, max_bytes: 200, inside_waited_window: false, address: "t7" }
}

#[test]
fn a_wait_is_refused_in_the_order_the_cli_always_asked() {
    assert!(wait_preflight(&facts("hi")).is_ok());
    for (name, f) in [
        ("no seconds", WaitFacts { has_seconds: false, ..facts("hi") }),
        ("no pin", WaitFacts { has_pin: false, ..facts("hi") }),
        ("no window", WaitFacts { has_window: false, ..facts("hi") }),
    ] {
        let r = wait_preflight(&f).unwrap_err();
        assert_eq!((r.kind, r.exit_code), (ErrorKind::Usage, 2), "{name}");
        assert!(r.message.starts_with("--wait follows one window's own record"), "{name}");
    }
    let long = "a".repeat(201);
    let r = wait_preflight(&facts(&long)).unwrap_err();
    assert_eq!(r.kind, ErrorKind::Usage);
    assert!(r.message.starts_with("that is 201 bytes"));
    // From inside the waited window, and the line too long: the length is asked first.
    let both = WaitFacts { inside_waited_window: true, ..facts(&long) };
    assert!(wait_preflight(&both).unwrap_err().message.starts_with("that is 201 bytes"));
    let inside = wait_preflight(&WaitFacts { inside_waited_window: true, ..facts("hi") }).unwrap_err();
    assert!(inside.message.starts_with("waiting from inside window t7") && inside.message.ends_with("Nothing was queued."));
}

#[test]
fn the_wait_slot_refusals_keep_their_kind_and_code() {
    let busy = wait_slot_refusal(true, "t7");
    assert_eq!((busy.kind, busy.exit_code), (ErrorKind::TargetBusy, 3));
    assert!(busy.message.contains("another --wait is already in flight at t7"));
    let failed = wait_slot_refusal(false, "t7");
    assert_eq!((failed.kind, failed.exit_code), (ErrorKind::TargetUnavailable, 3));
    assert_eq!(failed.message, "cannot take the wait slot of t7, so nothing was queued");
}

#[test]
fn a_version_gate_refuses_an_old_or_unreported_build_and_names_it() {
    assert_eq!(version_refusal(Gate::ComposerOnly, "0.84.0", Some("0.84.0"), true, None), None);
    let old = version_refusal(Gate::ComposerOnly, "0.84.0", Some("0.83.9"), false, None).unwrap();
    assert!(old.contains("supervisor runs 0.83.9 and cannot honour --composer-only (it arrived in 0.84.0)"));
    let unknown = version_refusal(Gate::ModelPick, "0.85.93", None, false, None).unwrap();
    assert!(unknown.contains("does not report its version") && unknown.contains("(that arrived in 0.85.93)"));
    // A clear with no reopen due is never refused; one that must reopen names its target.
    assert_eq!(version_refusal(Gate::ClearReopen, "0.85.36", Some("0.1"), false, None), None);
    let reopen = version_refusal(Gate::ClearReopen, "0.85.36", Some("0.1"), false, Some("codex")).unwrap();
    assert!(reopen.contains("will not reopen this window as codex") && reopen.contains("tally reload --self"));
    assert_eq!(version_refusal(Gate::ClearReopen, "0.85.36", Some("0.85.36"), true, Some("codex")), None);
    // A caller that says "at least" for a build that reported nothing is still refused.
    assert!(version_refusal(Gate::ModelPick, "0.85.93", None, true, None).is_some());
}

#[test]
fn a_supervisor_with_no_version_stamp_is_refused_and_a_self_updating_one_gets_a_note() {
    use tally_session_send::preflight::{honourability_refusal, skew_note, Honourability::*};
    let r = honourability_refusal(TooOld).expect("too old is refused");
    assert_eq!((r.exit_code, r.message.starts_with("this session's supervisor predates `tally session send`")), (3, true));
    assert!(honourability_refusal(Honoured).is_none() && honourability_refusal(AfterSelfUpdate).is_none());
    assert!(skew_note(AfterSelfUpdate, 900).unwrap().contains("holds a queued line for 120s instead of 900s"));
    assert!(skew_note(Honoured, 900).is_none() && skew_note(TooOld, 900).is_none());
}

#[test]
fn a_model_pick_needs_claude_and_tmux() {
    use tally_session_send::preflight::{model_no_tmux_refusal, model_queue_refusal};
    assert!(model_queue_refusal("codex", "9", "0.85.93", Some("0.90.0"), true).unwrap().starts_with("a model pick is Claude-only; session 9"));
    assert!(model_queue_refusal("claude", "9", "0.85.93", Some("0.90.0"), true).is_none());
    assert!(model_queue_refusal("claude", "9", "0.85.93", Some("0.80.0"), false).unwrap().contains("cannot pick a model"));
    assert!(model_no_tmux_refusal("9", "claude", Some(false), "").unwrap().contains("runs outside tmux"));
    assert!(model_no_tmux_refusal("9", "claude", Some(false), "term-1").is_none(), "a herdr window is not tmux and not refused");
    assert!(model_no_tmux_refusal("9", "claude", None, "").is_none(), "an unknown launch record leaves the verdict to the supervisor");
    assert!(model_no_tmux_refusal("9", "codex", Some(false), "").is_none());
}

fn direct_codex(tag: &str) -> std::path::PathBuf {
    let d = scratch(tag);
    std::fs::write(
        d.join("100.monitoring"),
        r#"{"provider":"codex","supervisorPID":100,"supervisorStart":5000,"childPID":200,"childStart":6000,"inputTTY":"/dev/ttys001","nonce":"n","home":"/h"}"#,
    )
    .unwrap();
    std::fs::write(d.join("100"), "monitoring:5000").unwrap();
    d
}

fn live(pid: i32) -> Option<i64> {
    match pid {
        100 => Some(5_000),
        200 => Some(6_000),
        _ => None,
    }
}

// A Codex window that cannot reopen (no binary, nothing to launch on, an old supervisor) has no
// clear to queue: the entrance says so instead of promising a typed line that Codex refuses.
#[test]
fn a_clear_to_a_codex_window_that_cannot_reopen_is_refused_at_the_door() {
    let d = direct_codex("clear-door");
    let m = Monitor::new(&d, &live);
    let refused = line_admission(&m, "100", "/clear", true, &|| false).unwrap_err();
    assert_eq!(refused.exit_code, 3);
    assert!(refused.message.starts_with("This Codex window cannot be cleared from here"));
    assert!(refused.message.ends_with("Nothing was queued."));
    assert!(line_admission(&m, "100", "/clear", true, &|| true).is_ok());
}

// The capability column and the door are one question: `clear` is listed if and only if a clear is
// admitted. Expected from the contract (Claude always, Codex only when it can reopen), not from either function.
#[test]
fn supported_actions_lists_clear_exactly_when_the_door_admits_a_clear() {
    let cases: [(&str, std::path::PathBuf, bool, bool); 4] = [
        ("codex that can reopen", direct_codex("contract-yes"), true, true),
        ("codex that cannot reopen", direct_codex("contract-no"), false, false),
        ("codex monitoring only", marked_legacy("contract-legacy"), true, false),
        ("claude", scratch("contract-claude"), false, true),
    ];
    for (name, dir, clears, admitted) in cases {
        let m = Monitor::new(&dir, &live);
        let listed = m.supported_actions("100", &|| clears).contains(&"clear");
        let door = line_admission(&m, "100", "/clear", true, &|| clears).is_ok();
        assert_eq!(listed, admitted, "{name}: listed");
        assert_eq!(door, admitted, "{name}: admitted");
    }
}
