//! `reason_code`: one fixed string per branch of the two judges. Expected values are literals, and
//! every row names the evidence that has to make the call.
mod common;
use claude_state::codex::{ChildStamp, Observation, Window};
use claude_state::*;
use common::*;

fn code(r: Option<Registry>, n: Option<Notice>) -> (Card, &'static str) {
    let s = evaluate(&base(r, n));
    (s.card, s.reason_code)
}

#[test]
fn claude_a_dialog_names_the_evidence_that_confirmed_it() {
    let waiting = |label: &str| Some(registry(100, "waiting", Some(label), -3.0));
    assert_eq!(code(waiting("permission prompt"), None), (Card::Permission, "registry_permission_confirmed"));
    assert_eq!(code(waiting("input needed"), None), (Card::Question, "registry_question_confirmed"));
    assert_eq!(code(waiting("dialog open"), None), (Card::Unknown, "registry_local_menu"));
    assert_eq!(code(waiting("something new"), None), (Card::Unknown, "registry_dialog_unlabelled"));
    let mut q = base(Some(registry(100, "idle", None, -50.0)), None);
    q.open_question = Some(-5.0);
    assert_eq!(evaluate(&q).reason_code, "transcript_question");
    let hard = notice("permission_prompt", -5.0, stamp(100, Some("conv-a")));
    assert_eq!(code(Some(registry(100, "idle", None, -50.0)), Some(hard)), (Card::Unknown, "notice_unconfirmed"));
}

#[test]
fn claude_without_a_dialog_the_card_names_its_source() {
    assert_eq!(code(Some(registry(100, "busy", None, -3.0)), None), (Card::Running, "registry_busy"));
    assert_eq!(code(Some(registry(100, "idle", None, -3.0)), None), (Card::IdleReady, "registry_idle"));
    // `shell` lights the background axis, so it never reaches the unknown-foreground branch.
    assert_eq!(code(Some(registry(100, "shell", None, -3.0)), None), (Card::RunningWithBackground, "background_present"));
    assert_eq!(code(Some(registry(100, "bogus", None, -3.0)), None), (Card::Unknown, "registry_status_unrecognized"));
    let mut bg = base(Some(registry(100, "idle", None, -3.0)), None);
    bg.background = Some(Report { presence: Presence::Present, count: Some(1), tasks: vec![], as_of: 0.0 });
    assert_eq!(evaluate(&bg).reason_code, "background_present");
    let failed = login(LoginKind::Failed, -5.0, "/home/.claude8", stamp(100, Some("conv-a")));
    let mut l = base(Some(registry(100, "idle", None, -3.0)), None);
    l.logins = vec![failed];
    assert_eq!((evaluate(&l).card, evaluate(&l).reason_code), (Card::LoginFailed, "login_failed"));
}

#[test]
fn claude_a_missing_or_old_reading_says_which() {
    assert_eq!(code(None, None), (Card::Unknown, "evidence_unavailable"));
    let mut old = registry(100, "idle", None, -300.0);
    old.observed_at = -100.0;
    assert_eq!(code(Some(old), None), (Card::Unknown, "evidence_stale"));
    // A reading written for another child says nothing about this one.
    assert_eq!(code(Some(registry(200, "idle", None, -3.0)), None), (Card::Unknown, "evidence_stale"));
}

const IDLE: &[u8] = b"\x1b]7501;state=idle:app=codex\x1b\\";
const WORKING: &[u8] = b"\x1b]7501;state=working:app=codex\x1b\\";
const DONE: &[u8] = b"\x1b]7501;state=done:app=codex\x1b\\";
const TRUST: &[u8] = b"\x1b]7501;state=blocked:app=codex:kind=permission:id=startup/trust\x1b\\";
const UPDATE: &[u8] = b"\x1b]7501;state=blocked:app=codex:kind=question:id=startup/update\x1b\\";
const AUTH: &[u8] = b"\x1b]7501;state=blocked:app=codex:kind=auth\x1b\\";
const START_A: &str = r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}"#;
const DONE_A: &str = r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"a"}}"#;
const SPAWN: &str = r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"c"}}"#;

fn child() -> ChildStamp {
    ChildStamp { pid: 1, start: Some("1".into()) }
}

fn obs(caught_up: bool, hook: bool) -> Observation {
    Observation { child: child(), fresh_launch: true, rollout_caught_up: caught_up, permission_hook_pending: hook }
}

fn codex(output: &[&[u8]], rollout: &[&str], caught_up: bool, hook: bool) -> (Card, &'static str) {
    let mut w = Window::default();
    for o in output {
        w.feed_output(&child(), o);
    }
    if !rollout.is_empty() {
        w.feed_rollout(&child(), (rollout.join("\n") + "\n").as_bytes());
    }
    let v = w.observe(&obs(caught_up, hook));
    (v.card, v.reason_code)
}

#[test]
fn codex_each_branch_has_its_own_code() {
    assert_eq!(codex(&[TRUST], &[], false, false), (Card::Permission, "osc_permission"));
    assert_eq!(codex(&[UPDATE], &[], false, false), (Card::Question, "osc_question"));
    assert_eq!(codex(&[AUTH], &[], false, false), (Card::Question, "osc_auth"));
    assert_eq!(codex(&[WORKING], &[], false, false), (Card::Running, "osc_working"));
    assert_eq!(codex(&[IDLE], &[START_A], true, false), (Card::Running, "rollout_open_turn"));
    assert_eq!(codex(&[IDLE], &[], false, false), (Card::IdleReady, "osc_fresh_idle"));
    assert_eq!(codex(&[WORKING, DONE], &[START_A, DONE_A], true, false), (Card::IdleReady, "rollout_turn_ended"));
    assert_eq!(codex(&[WORKING, DONE], &[START_A, SPAWN, DONE_A], true, false), (Card::Unknown, "background_unknown"));
    assert_eq!(codex(&[IDLE], &[], false, true), (Card::Unknown, "permission_hook_pending"));
    assert_eq!(codex(&[], &[], false, false), (Card::Unknown, "evidence_unavailable"));
    let mut half = Window::default();
    half.feed_rollout(&child(), b"{\"timestamp\"");
    assert_eq!(half.observe(&obs(true, false)).reason_code, "rollout_incomplete");
}
