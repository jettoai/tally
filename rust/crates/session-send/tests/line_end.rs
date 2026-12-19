use serde_json::Value;
use tally_session_send::line_end::LineEnd;
use tally_session_send::permit::WriteState;
use tally_session_send::result::{Completion, ErrorKind, Written};

fn doc(end: &LineEnd) -> Value {
    serde_json::from_str(&end.document(None, "type", "claude", false).to_json()).unwrap()
}

fn answered(outcome: &str, written: Option<&str>, flag: Option<bool>, ok: bool, message: &str) -> LineEnd {
    LineEnd::Answered { outcome: outcome.into(), written: written.map(Into::into), may_have_written: flag, ok, message: message.into() }
}

/// (state, written, error kind or null, receipt state) of a document.
fn shape(v: &Value) -> (String, String, Value, String) {
    (
        v["transport"]["state"].as_str().unwrap().into(),
        v["transport"]["written"].as_str().unwrap().into(),
        v["error"]["kind"].clone(),
        v["receipt"]["state"].as_str().unwrap().into(),
    )
}

#[test]
fn an_ending_nobody_recorded_reads_unknown_never_nothing() {
    for (end, state) in [(LineEnd::Unrecorded { exit_code: 3 }, "unconfirmed"), (LineEnd::LeftQueued, "queued")] {
        let (s, written, _, _) = shape(&doc(&end));
        assert_eq!((s.as_str(), written.as_str()), (state, "unknown"), "{end:?}");
    }
    let v = doc(&LineEnd::Unrecorded { exit_code: 3 });
    assert_eq!(v["error"]["kind"], "target_unavailable");
    assert!(v["error"]["message"].as_str().unwrap().contains("exit code 3"));
    assert_eq!(v["receipt"]["state"], "unconfirmed");
    assert!(doc(&LineEnd::LeftQueued)["error"].is_null());
}

#[test]
fn only_a_refusal_or_a_withdrawal_that_confirmed_nothing_reads_nothing() {
    let v = doc(&LineEnd::Refused { kind: ErrorKind::DialogOpen, message: "a dialog".into() });
    assert_eq!(shape(&v), ("not_sent".into(), "nothing".into(), "dialog_open".into(), "none".into()));
    assert_eq!(v["error"]["message"], "a dialog");
    let v = doc(&LineEnd::Withdrawn { message: "taken back".into() });
    assert_eq!(shape(&v), ("not_sent".into(), "nothing".into(), "target_busy".into(), "none".into()));
    for (end, kind) in [(LineEnd::SupervisorExited { message: "gone".into() }, "stale_target"), (LineEnd::TakenWithoutAnswer { message: "silent".into() }, "target_unavailable")] {
        assert_eq!(end.written(), Written::Unknown, "{end:?}");
        let v = doc(&end);
        assert_eq!((v["transport"]["state"].as_str(), v["error"]["kind"].as_str()), (Some("unconfirmed"), Some(kind)), "{end:?}");
        assert_eq!(v["error"]["message"], if kind == "stale_target" { "gone" } else { "silent" });
    }
}

#[test]
fn the_error_message_is_the_sentence_of_this_ending_and_the_kind_comes_from_the_outcome() {
    // S5: nothing else a run printed (a version notice, an earlier warning) can reach `error.message`.
    for (outcome, kind) in [
        ("refused-dialog", "dialog_open"),
        ("stale-target", "stale_target"),
        ("refused-model-no-tmux", "unsupported_transport"),
        ("refused-too-long", "target_unavailable"),
        ("unconfirmed-input", "target_unavailable"),
    ] {
        let v = doc(&answered(outcome, None, None, false, "exactly this sentence"));
        assert_eq!(v["error"]["kind"], kind, "{outcome}");
        assert_eq!(v["error"]["message"], "exactly this sentence", "{outcome}");
    }
    let v = doc(&answered("refused-dialog", None, None, false, "s"));
    assert_eq!((v["transport"]["state"].as_str(), v["transport"]["written"].as_str()), (Some("not_sent"), Some("nothing")));
}

#[test]
fn a_supervisor_answer_keeps_its_written_and_its_state() {
    let v = doc(&answered("submitted", Some("whole"), None, true, "sent"));
    assert_eq!(shape(&v), ("submitted".into(), "whole".into(), Value::Null, "unconfirmed".into()));
    let v = doc(&answered("failed-tty", None, Some(true), false, "tty refused"));
    assert_eq!(shape(&v), ("failed-tty".into(), "partial".into(), "target_unavailable".into(), "unconfirmed".into()));
    // Delivered with nothing typed (a window closed by moving): the state is the supervisor's word, `written` stays unsaid.
    let v = doc(&answered("moved-account", None, None, true, "moved"));
    assert_eq!(shape(&v), ("moved-account".into(), "unknown".into(), Value::Null, "unconfirmed".into()));
    // An answer from a supervisor that predates `written` and flagged a possible write is never `nothing`.
    assert_eq!(answered("refused-dialog", None, Some(true), false, "s").written(), Written::Unknown);
}

#[test]
fn a_transport_that_reports_itself_is_told_by_what_it_wrote() {
    let wrote = |state: &str, written| LineEnd::Wrote { state: state.into(), written };
    let failed = |written| LineEnd::WroteThenFailed { state: "unconfirmed-input".into(), written, kind: ErrorKind::TargetUnavailable, message: "delivery unknown".into() };
    let whole = Written::Known(WriteState::Whole);
    let nothing = Written::Known(WriteState::Nothing);
    assert_eq!(shape(&doc(&wrote("written-unconfirmed", whole))).1, "whole");
    // A dry run wrote nothing and says so, in its own state, with no receipt to have.
    assert_eq!(shape(&doc(&wrote("dry-run", nothing))), ("dry-run".into(), "nothing".into(), Value::Null, "none".into()));
    assert_eq!(shape(&doc(&failed(Written::Known(WriteState::Partial)))), ("unconfirmed-input".into(), "partial".into(), "target_unavailable".into(), "unconfirmed".into()));
    assert_eq!(shape(&doc(&failed(nothing))), ("not_sent".into(), "nothing".into(), "target_unavailable".into(), "none".into()));
    // `Unknown` is always `unconfirmed`, whatever state the transport reached.
    assert_eq!(shape(&doc(&failed(Written::Unknown))).0, "unconfirmed");
}

#[test]
fn a_line_whose_time_ran_out_reads_withdrawn_only_with_nothing_written() {
    let expired = |written: Option<&str>| answered("refused-expired", written, None, false, "expired");
    assert!(LineEnd::Withdrawn { message: String::new() }.expired());
    assert!(expired(None).expired() && answered("refused-not-reporting", None, None, false, "").expired());
    assert!(!answered("submitted", None, None, true, "").expired() && !LineEnd::LeftQueued.expired());
    let timed_out = || Completion { state: "timed_out", ..Completion::not_requested() };
    let waited = |end: &LineEnd| serde_json::from_str::<Value>(&end.waited_document(None, "type", "claude", false, timed_out()).to_json()).unwrap();
    assert_eq!(shape(&waited(&LineEnd::Withdrawn { message: String::new() })), ("withdrawn".into(), "nothing".into(), Value::Null, "none".into()));
    assert_eq!(shape(&waited(&expired(None))), ("withdrawn".into(), "nothing".into(), Value::Null, "none".into()));
    // A contradictory answer (expired, yet says it wrote part): never both "partly typed" and "withdrawn".
    assert_eq!(shape(&waited(&expired(Some("partial")))), ("unconfirmed".into(), "partial".into(), Value::Null, "unconfirmed".into()));
    let done = Completion { state: "completed", ..Completion::not_requested() };
    let v: Value = serde_json::from_str(&answered("submitted", Some("whole"), None, true, "").waited_document(None, "type", "claude", false, done).to_json()).unwrap();
    assert_eq!(shape(&v), ("submitted".into(), "whole".into(), Value::Null, "unconfirmed".into()));
}

#[test]
fn a_line_refused_before_a_write_ends_a_waiting_send_with_its_kinds_own_exit_code() {
    let refused = |kind| LineEnd::Refused { kind, message: "no".into() };
    assert_eq!(refused(ErrorKind::DialogOpen).refusal_exit_code(), Some(6));
    assert_eq!(refused(ErrorKind::Usage).refusal_exit_code(), Some(2));
    assert_eq!(refused(ErrorKind::TargetBusy).refusal_exit_code(), Some(3));
    assert_eq!(answered("refused-dialog", None, None, false, "").refusal_exit_code(), Some(6));
    assert_eq!(answered("stale-target", None, None, false, "").refusal_exit_code(), Some(4));
    // Anything that may have written, delivered, or never said how keeps the code the queueing returned.
    for end in [
        answered("failed-tty", None, Some(true), false, ""),
        answered("submitted", Some("whole"), None, true, ""),
        answered("refused-dialog", None, Some(true), false, ""),
        LineEnd::SupervisorExited { message: String::new() },
        LineEnd::Unrecorded { exit_code: 5 },
    ] {
        assert_eq!(end.refusal_exit_code(), None, "{end:?}");
    }
}

// MARK: - project_line_end: sentences, streams and exit codes, literal from the wording the CLI had before it moved here

use tally_session_send::line_end::{answered_exit_code, delivery_outcome, named_window_refusal_exit, native_prompt_seen, project_line_end, LineIn};

fn line(outcome: &str, detail: Option<&str>, written: Option<&str>, flag: Option<bool>) -> LineIn {
    LineIn::Answered { outcome: outcome.into(), detail: detail.map(Into::into), written: written.map(Into::into), may_have_written: flag }
}

#[test]
fn every_outcome_keeps_its_sentence_stream_and_exit_code() {
    // (outcome, sentence for session "7", exit code, on stdout)
    let table = [
        ("submitted", "sent to session 7", 0, true),
        ("unconfirmed-input", "unconfirmed: inspect session 7 before retrying", 3, false),
        ("refused-unsafe-input", "refused: cannot verify the Codex composer is empty", 3, false),
        ("refused-too-long", "refused: too long", 3, false),
        ("refused-not-reporting", "refused: session 7 never reported what it was doing, so nothing was typed into it", 3, false),
        ("refused-expired", "refused: session 7 never reached a moment this could be typed at", 3, false),
        ("failed-tty", "failed: the session's terminal refused the write", 3, false),
        ("refused-dialog", "refused: a dialog may be standing in front of session 7's composer, so nothing was typed", 6, false),
        ("moved-account", "window closed by moving session 7", 0, true),
        ("reopened-provider", "window closed by reopening session 7", 0, true),
        ("refused-reopen-held", "refused: session 7 was left as it was", 3, false),
        ("model-set", "model set for session 7 only", 0, true),
        ("refused-model-missing", "refused: the /model menu of session 7 has no such entry; nothing was changed", 3, false),
        ("refused-model-screen", "refused: could not read or drive the /model menu of session 7", 3, false),
        ("refused-model-no-tmux", "refused: session 7 runs outside tmux, so its /model menu cannot be read or driven; nothing was typed", 7, false),
        ("model-saved-default", "failed: the /model menu saved the pick as the default for new sessions; check settings.json", 1, false),
        ("stale-target", "stale: the window at session 7 is not the one this line was addressed to, so nothing was typed and it was not sent anywhere else", 4, false),
        ("injected", "the supervisor answered \"injected\"", 3, false),
    ];
    for (outcome, sentence, code, stdout) in table {
        // Settled `written` (an answer that says it wrote nothing, or the whole line) adds nothing to the sentence.
        let v = project_line_end(line(outcome, None, Some("nothing"), None), "7");
        assert_eq!((v.sentence.as_str(), v.exit_code, v.to_stdout), (sentence, code, stdout), "{outcome}");
        let with_detail = project_line_end(line(outcome, Some("why"), Some("nothing"), None), "7");
        assert_eq!(with_detail.sentence, format!("{sentence} (why)"), "{outcome}");
        assert_eq!(delivery_outcome(outcome), stdout, "{outcome}");
        assert_eq!(answered_exit_code(outcome), code, "{outcome}");
    }
}

#[test]
fn a_line_that_may_have_been_typed_says_so_after_its_sentence_and_the_ending_carries_the_old_flag() {
    let v = project_line_end(line("failed-tty", None, None, Some(true)), "7");
    assert_eq!(v.sentence, "failed: the session's terminal refused the write; part of the line was typed before the terminal refused the rest: inspect session 7 before retrying");
    let v = project_line_end(line("refused-model-screen", None, Some("partial"), None), "7");
    assert!(v.sentence.ends_with("; part of /model or a menu key may be left in the composer: inspect session 7 before retrying"), "{}", v.sentence);
    // An outcome nobody knows, with no `written`, may have been typed: never `nothing`.
    let v = project_line_end(line("injected", None, None, None), "7");
    assert_eq!(v.sentence, "the supervisor answered \"injected\"; the line may have been typed: inspect session 7 before retrying");
    assert_eq!(v.written, Written::Unknown);
    // A delivery and `unconfirmed-input` never get the addition, whatever `written` says.
    assert_eq!(project_line_end(line("unconfirmed-input", None, Some("partial"), None), "7").sentence, "unconfirmed: inspect session 7 before retrying");
    assert_eq!(project_line_end(line("submitted", None, Some("whole"), None), "7").sentence, "sent to session 7");
    // The ending the document reads keeps the raw fields and says `ok` from the exit code.
    let v = project_line_end(line("failed-tty", None, None, Some(true)), "7");
    assert_eq!(v.end, answered("failed-tty", None, Some(true), false, &v.sentence));
    assert_eq!(v.written, Written::Known(WriteState::Partial));
}

#[test]
fn the_endings_without_an_answer_keep_their_codes_and_say_unknown_unless_withdrawn() {
    let v = project_line_end(LineIn::SupervisorExited { why: "gone".into() }, "7");
    assert_eq!((v.sentence.as_str(), v.exit_code, v.to_stdout, v.written), ("gone", 4, false, Written::Unknown));
    assert_eq!(v.end, LineEnd::SupervisorExited { message: "gone".into() });
    let v = project_line_end(LineIn::TakenWithoutAnswer { waited: 9 }, "7");
    assert_eq!(v.sentence, "unconfirmed: the line for session 7 was taken by its supervisor but no answer arrived within 9s; read ~/.tally/logs/input.log before retrying");
    assert_eq!((v.exit_code, v.written), (3, Written::Unknown));
    let v = project_line_end(LineIn::Withdrawn { message: "taken back".into() }, "7");
    assert_eq!((v.sentence.as_str(), v.exit_code, v.to_stdout, v.written), ("taken back", 5, false, Written::Known(WriteState::Nothing)));
}

#[test]
fn a_window_refusal_exits_3_except_the_two_answers_the_resolver_adds() {
    for (kind, code) in [(ErrorKind::StaleTarget, 4), (ErrorKind::UnsupportedTransport, 3), (ErrorKind::NotFound, 3), (ErrorKind::DialogOpen, 3), (ErrorKind::AmbiguousTarget, 3)] {
        assert_eq!(named_window_refusal_exit(kind), code, "{kind:?}");
    }
    assert!(native_prompt_seen(Some("submitted")) && !native_prompt_seen(Some("moved-account")) && !native_prompt_seen(None));
}
