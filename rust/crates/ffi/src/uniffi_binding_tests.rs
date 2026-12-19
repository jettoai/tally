//! A bound transcript the status line's own report contradicts must not decide the window's state.
use crate::uniffi_claudestate::*;

const START: &str = "1796648400000000"; // 2026-12-07T13:00:00Z in kernel microseconds
const BOUND: &str = "/h/projects/p/stub.jsonl";

/// A background Bash started at `at`, the shape `toolUseResult.backgroundTaskId` has in a real transcript.
fn launch(at: &str) -> String {
    format!(r#"{{"type":"user","timestamp":"{at}","uuid":"u1","toolUseResult":{{"backgroundTaskId":"b9"}}}}"#)
}

/// Child 7, registry `idle`, bound to `stub.jsonl`; `report` is the status line's `.transcript` text.
fn tick(lines: Vec<String>, report: Option<String>, question: Option<f64>) -> FfiCard {
    ClaudeWindow::default()
        .observe(FfiWindowInput {
            child_pid: 7,
            proc_start: Some(START.into()),
            conversation_id: Some("stub".into()),
            config_home: "/h".into(),
            now: 1_796_649_100.0,
            registry: Some(FfiRegistry { pid: 7, status: "idle".into(), status_updated_at: None, waiting_for: None, version: Some("2.1.337".into()) }),
            notice: None,
            login_first_failed_at: None,
            login_last_failed_at: None,
            open_question_since: question,
            hook_lines: vec![],
            transcript_lines: lines,
            subagent_lines: vec![],
            turn_lines: vec![],
            transcript_report: report,
            transcript_file: Some(BOUND.into()),
        })
        .card
}

fn report(conversation: &str, pid: u32) -> Option<String> {
    Some(format!("{conversation}\n{pid}\n{START}\n/h/projects/p/{conversation}.jsonl\n"))
}

#[test]
fn a_mismatched_report_keeps_the_bound_files_background_out() {
    assert_eq!(tick(vec![launch("2026-12-07T13:05:00.000Z")], report("real", 7), None), FfiCard::IdleReady);
}

#[test]
fn a_mismatched_report_drops_the_bound_files_open_question() {
    assert_eq!(tick(vec![], report("real", 7), Some(1_796_648_900.0)), FfiCard::IdleReady);
}

/// The guard must not over-block: the same readings with a report that agrees are counted.
#[test]
fn a_matching_report_still_counts_the_bound_files_background_and_question() {
    assert_eq!(tick(vec![launch("2026-12-07T13:05:00.000Z")], report("stub", 7), None), FfiCard::RunningWithBackground);
    assert_eq!(tick(vec![], report("stub", 7), Some(1_796_648_900.0)), FfiCard::Question);
}

/// A report about another child (an older one, after a relaunch) says nothing about this binding, and neither
/// does a missing or malformed one.
#[test]
fn a_report_for_another_child_or_a_broken_one_is_not_a_mismatch() {
    for r in [report("real", 8), None, Some("real\n".into()), Some("real\nseven\n".into())] {
        assert_eq!(tick(vec![launch("2026-12-07T13:05:00.000Z")], r.clone(), None), FfiCard::RunningWithBackground, "{r:?}");
    }
}

/// The main mechanism, already gone before this guard: a stub that stopped writing before the child was born
/// cannot hold the card on a background task, with or without the guard.
#[test]
fn a_stub_that_stopped_before_the_child_began_holds_nothing() {
    assert_eq!(tick(vec![launch("2026-12-07T12:00:00.000Z")], report("real", 7), None), FfiCard::IdleReady);
    assert_eq!(tick(vec![launch("2026-12-07T12:00:00.000Z")], None, None), FfiCard::IdleReady);
}
