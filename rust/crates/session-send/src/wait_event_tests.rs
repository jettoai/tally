use super::*;

const KEY: &str = "claude:7:9";
const CLOCK: &str = "2026-12-12T02:07:44.123Z";
/// The same instant in epoch milliseconds (worked out from 2026-12-12T09:52:50.596Z = 1_797_069_170_596).
const CLOCK_MS: i64 = 1_797_041_264_123;

fn notice(kind: Option<&str>, summary: Option<&str>) -> Option<Notice> {
    Some(Notice { kind: kind.map(Into::into), clock: CLOCK.into(), summary: summary.map(Into::into) })
}

fn facts(n: Option<Notice>) -> Facts {
    Facts { session_key: KEY.into(), notice: n, waiting: true, ..Facts::default() }
}

fn held(r: &Request) -> Held {
    Held { id: r.id.clone(), kind: r.kind.into(), confidence: r.confidence.into(), tool: r.tool.clone(), summary: r.summary.clone() }
}

#[test]
fn ids_and_keys_are_the_bytes_of_an_independent_sha256() {
    // Expected values come from `shasum -a 256` over the spelled-out string, first 8 bytes.
    assert_eq!(request_id(KEY, "permission", Some("permission_prompt"), CLOCK), "85e902ca4c75d087");
    assert_eq!(request_id(KEY, "unknown", Some("Update available"), "2026-12-12T02:07:44.000Z"), "dbdf2232f66169b4");
    assert_eq!(idempotency_key(Some("rid"), KEY, "wait.resolved", Some("session-ended"), None), "234b46b2b43614e1");
    assert_eq!(idempotency_key(Some("rid"), KEY, "wait.updated", None, Some(5)), "c933c7aced1a672f");
    assert_eq!(idempotency_key(None, KEY, "session.ended", None, None), "ec83f927d76b8618");
    assert_ne!(request_id(KEY, "k", None, "2026-12-12T02:07:44.123Z"), request_id(KEY, "k", None, "2026-12-12T02:07:44.124Z"));
}

#[test]
fn claude_rows_of_the_table() {
    let perm = open_request(&facts(notice(Some("permission_prompt"), Some("needs Bash")))).unwrap();
    assert_eq!((perm.kind, perm.confidence, perm.id.as_str()), ("permission", "confirmed", "85e902ca4c75d087"));
    assert_eq!(perm.summary.as_deref(), Some("needs Bash"));
    let worker = open_request(&facts(notice(Some("worker_permission_prompt"), None))).unwrap();
    assert_eq!((worker.kind, worker.confidence), ("permission", "confirmed"));
    for kind in ["elicitation_dialog", "elicitation_url_dialog", "agent_needs_input"] {
        let q = open_request(&facts(notice(Some(kind), None))).unwrap();
        assert_eq!((q.kind, q.confidence, q.tool), ("question", "confirmed", None), "{kind}");
    }
    // Soft, unknown and absent types open nothing; so does a notice nobody is waiting on.
    for kind in [Some("idle_prompt"), Some("some_future_type"), None] {
        assert_eq!(open_request(&facts(notice(kind, None))), None, "{kind:?}");
    }
    let mut idle = facts(notice(Some("permission_prompt"), None));
    idle.waiting = false;
    assert_eq!(open_request(&idle), None);
    assert_eq!(open_request(&facts(None)), None);
}

#[test]
fn a_structured_question_dialog_is_keyed_as_the_permission_it_would_be() {
    let mut f = facts(notice(Some("permission_prompt"), Some("Claude needs your permission")));
    let before = open_request(&f).unwrap();
    f.dialog_waiting_for = Some("input needed".into());
    f.ask_summary = Some("Claude is asking you a question".into());
    let after = open_request(&f).unwrap();
    assert_eq!((after.kind, after.confidence, after.tool.as_deref()), ("question", "confirmed", Some("AskUserQuestion")));
    assert_eq!(after.id, before.id, "same id, so the late registry read is a wait.updated");
    assert_eq!(after.summary.as_deref(), Some("Claude is asking you a question"));
    assert_eq!(reconcile(Some(&held(&before)), Some(&held(&after)), None), vec![Step { kind: "wait.updated", current: true, resolution: None }]);
    // Another dialog name, or another notice type, is still a permission.
    f.dialog_waiting_for = Some("dialog open".into());
    assert_eq!(open_request(&f).unwrap().kind, "permission");
}

#[test]
fn a_confirmed_dialog_is_a_permission_and_the_registry_silences_the_transcript_question() {
    let mut f = facts(notice(None, Some("said")));
    f.confirmed_dialog = true;
    f.question = Some("AskUserQuestion".into());
    f.question_clock = Some(CLOCK.into());
    let q = open_request(&f).unwrap();
    assert_eq!((q.kind, q.id.as_str()), ("question", request_id(KEY, "question", None, CLOCK).as_str()), "no registry dialog: the transcript's question is the evidence");
    f.dialog_waiting_for = Some("permission prompt".into());
    let p = open_request(&f).unwrap();
    assert_eq!((p.kind, p.notice_type.as_deref(), p.summary.as_deref()), ("permission", Some("permission_prompt"), Some("said")));
    assert_eq!(p.id, request_id(KEY, "permission", Some("permission_prompt"), CLOCK));
}

#[test]
fn a_transcript_question_outranks_the_notice() {
    let mut f = facts(notice(Some("idle_prompt"), None));
    f.question = Some("AskUserQuestion".into());
    f.question_clock = Some(CLOCK.into());
    f.question_summary = Some("Claude is asking you a question".into());
    let r = open_request(&f).unwrap();
    assert_eq!((r.kind, r.confidence, r.notice_type.as_deref()), ("question", "confirmed", None));
    assert_eq!(r.id, request_id(KEY, "question", None, CLOCK));
    // No clock, no question.
    let mut f = facts(None);
    f.question = Some("AskUserQuestion".into());
    assert_eq!(open_request(&f), None);
}

fn source(tool: Option<&str>, summary: &str) -> Source {
    Source { clock: CLOCK.into(), tool: tool.map(Into::into), summary: Some(summary.into()), ..Source::default() }
}

fn open(s: &CodexSources) -> Option<Request> {
    open_codex(KEY, s).map(|o| o.request)
}

#[test]
fn codex_sources_rank_permission_then_question_then_startup_screen() {
    let mut s = CodexSources { startup: Some((source(None, "stuck"), Some("Update available".into()))), ..CodexSources::default() };
    let u = open(&s).unwrap();
    assert_eq!((u.kind, u.confidence, u.tool.as_deref(), u.notice_type), ("unknown", "suspected", Some("startup-screen"), None));
    assert_eq!(u.id, request_id(KEY, "unknown", Some("Update available"), CLOCK));
    s.startup.as_mut().unwrap().1 = Some("Trust this folder".into());
    assert_ne!(open(&s).unwrap().id, u.id, "each screen of one launch is its own request");
    s.startup.as_mut().unwrap().1 = None;
    assert_eq!(open(&s).unwrap().id, request_id(KEY, "unknown", None, CLOCK));
    s.question = Some(source(Some("request_user_input"), "open"));
    let q = open(&s).unwrap();
    assert_eq!((q.kind, q.confidence, q.tool.as_deref()), ("question", "suspected", Some("request_user_input")));
    assert_eq!(q.id, request_id(KEY, "question", None, CLOCK));
    s.permission = Some(source(Some("shell"), "hook fired"));
    let p = open(&s).unwrap();
    assert_eq!((p.kind, p.confidence, p.tool.as_deref(), p.summary.as_deref()), ("permission", "suspected", Some("shell"), Some("hook fired")));
    assert_eq!(p.id, request_id(KEY, "permission", None, CLOCK));
    assert_eq!(open(&CodexSources::default()), None);
}

#[test]
fn a_same_millisecond_permission_wins_and_the_question_keeps_its_own_call_id() {
    let with_id = |tool: &str, id: &str| Source { id: Some(id.into()), ..source(Some(tool), "x") };
    let mut s = CodexSources { permission: Some(with_id("shell", "turn-1")), question: Some(with_id("request_user_input", "call-9")), ..CodexSources::default() };
    let first = open_codex(KEY, &s).unwrap();
    assert_eq!((first.source, first.id.as_deref(), first.request.kind), ("permission", Some("turn-1"), "permission"));
    // The permission is answered; the question that began in the same millisecond stands under its own call.
    s.permission = None;
    let then = open_codex(KEY, &s).unwrap();
    assert_eq!((then.source, then.id.as_deref(), then.request.kind), ("question", Some("call-9"), "question"));
    assert_ne!(then.request.id, first.request.id);
    s.question = None;
    s.startup = Some((with_id("", "ignored"), None));
    assert_eq!(open_codex(KEY, &s).unwrap().source, "startup");
}
#[test]
fn reconcile_four_transitions() {
    let a = held(&open_request(&facts(notice(Some("permission_prompt"), Some("x")))).unwrap());
    let mut b = a.clone();
    b.id = "other".into();
    let step = |kind, current, resolution| Step { kind, current, resolution };
    assert_eq!(reconcile(None, None, Some("answered")), vec![]);
    assert_eq!(reconcile(None, Some(&a), None), vec![step("wait.opened", true, None)]);
    assert_eq!(reconcile(Some(&a), None, Some("answered")), vec![step("wait.resolved", false, Some("answered"))]);
    assert_eq!(reconcile(Some(&a), None, Some("session-ended")), vec![step("wait.resolved", false, Some("session-ended"))]);
    assert_eq!(reconcile(Some(&a), None, None), vec![step("wait.resolved", false, Some("unknown"))], "a forgotten resolution is unknown");
    assert_eq!(reconcile(Some(&a), None, Some("nonsense")), vec![step("wait.resolved", false, Some("unknown"))]);
    assert_eq!(reconcile(Some(&a), Some(&b), None), vec![step("wait.resolved", false, Some("superseded")), step("wait.opened", true, None)]);
    assert_eq!(reconcile(Some(&a), Some(&a), None), vec![], "identical is the no-flood case");
    for change in [|h: &mut Held| h.kind = "question".into(), |h: &mut Held| h.confidence = "suspected".into(),
                   |h: &mut Held| h.tool = Some("t".into()), |h: &mut Held| h.summary = Some("y".into())] {
        let mut c = a.clone();
        change(&mut c);
        assert_eq!(reconcile(Some(&a), Some(&c), None), vec![step("wait.updated", true, None)]);
    }
}

#[test]
fn claude_close_is_answered_unless_the_window_was_replaced() {
    assert_eq!(claude_close(None, 4), "answered");
    assert_eq!(claude_close(Some(4), 4), "answered");
    assert_eq!(claude_close(Some(3), 4), "unknown");
}

#[test]
fn codex_close_matches_the_outcome_to_the_original_turn_or_call() {
    let pair = |a: &str, b: &str| Some((a.to_string(), b.to_string()));
    let question = CodexClose { standing_is_question: true, open_call_id: Some("c1".into()), ..CodexClose::default() };
    let with = |q| CodexClose { question_outcome: q, ..question.clone() };
    assert_eq!(codex_close(&with(pair("c1", "answered"))), "answered");
    assert_eq!(codex_close(&with(pair("c1", "invalidated"))), "session-ended");
    assert_eq!(codex_close(&with(pair("c1", "turn-ended"))), "unknown");
    assert_eq!(codex_close(&with(pair("c2", "answered"))), "unknown", "another call's answer is not ours");
    assert_eq!(codex_close(&with(None)), "unknown");
    let perm = CodexClose { open_turn_id: Some("t1".into()), ..CodexClose::default() };
    let with = |p| CodexClose { permission_outcome: p, ..perm.clone() };
    assert_eq!(codex_close(&with(pair("t1", "invalidated"))), "session-ended");
    assert_eq!(codex_close(&with(pair("t2", "invalidated"))), "unknown");
    assert_eq!(codex_close(&with(pair("t1", "turn-ended"))), "unknown");
    assert_eq!(codex_close(&with(pair("t1", "answered"))), "unknown", "a permission never says what the person chose");
    let startup = CodexClose { standing_tool: Some("startup-screen".into()), standing_is_question: true, question_outcome: pair("c1", "answered"), open_call_id: Some("c1".into()), ..CodexClose::default() };
    assert_eq!(codex_close(&startup), "unknown");
}

#[test]
fn every_type_agrees_across_hook_action_dialog_evidence_and_waiter() {
    use claude_state::notice::{hook_action, is_dialog, HookAction::*};
    // (type, hook action, can confirm a dialog alone, request kind the waiter opens), hand-written.
    let rows = [
        (Some("permission_prompt"), Record, true, Some("permission")),
        (Some("worker_permission_prompt"), Record, true, Some("permission")),
        (Some("idle_prompt"), Record, false, None),
        (Some("agent_needs_input"), Record, true, Some("question")),
        (Some("elicitation_dialog"), Record, true, Some("question")),
        (Some("elicitation_url_dialog"), Record, true, Some("question")),
        (Some("auth_success"), LoginRenewed, false, None),
        (Some("agent_completed"), Ignore, false, None),
        (Some("elicitation_complete"), Ignore, false, None),
        (Some("elicitation_response"), Ignore, false, None),
        (Some("some_future_type"), Record, false, None),
        (None, Record, false, None),
    ];
    for (kind, action, dialog, waiter) in rows {
        assert_eq!(hook_action(kind, None, None), action, "{kind:?}");
        assert_eq!(kind.is_some_and(is_dialog), dialog, "{kind:?}");
        assert_eq!(open_request(&facts(notice(kind, None))).map(|r| r.kind), waiter, "{kind:?}");
    }
}

// N11: Codex's own report of an approval dialog (OSC) is the one confirmed Codex source.
fn osc_approval(nonce: &str, ordinal: u32) -> Source {
    approval_source(nonce, ordinal, CLOCK_MS)
}

#[test]
fn an_osc_approval_is_confirmed_and_replaces_the_hook_guess() {
    let hook = CodexSources { permission: Some(source(Some("shell"), "hook fired")), ..CodexSources::default() };
    let guess = open(&hook).unwrap();
    assert_eq!(guess.confidence, "suspected", "without an OSC approval nothing changes");
    let both = CodexSources { approval: Some(osc_approval("n1", 1)), ..hook.clone() };
    let o = open_codex(KEY, &both).unwrap();
    assert_eq!((o.source, o.request.kind, o.request.confidence), ("approval", "permission", "confirmed"));
    assert_eq!((o.request.tool.as_deref(), o.request.summary.as_deref(), o.request.notice_type.as_deref()), (None, None, None));
    assert_eq!(o.request.id, request_id(KEY, "permission", Some("osc/n1/1"), CLOCK));
    // Same instant, another ordinal or another launch: another request. And not the hook's.
    let id = |nonce, n| open_codex(KEY, &CodexSources { approval: Some(osc_approval(nonce, n)), ..CodexSources::default() }).unwrap().request.id;
    assert!(id("n1", 2) != o.request.id && id("n2", 1) != o.request.id && o.request.id != guess.id);
    // The guess that stood is closed as superseded, then the confirmed request opens.
    let steps = reconcile(Some(&held(&guess)), Some(&held(&o.request)), None);
    let step = |kind, current, resolution| Step { kind, current, resolution };
    assert_eq!(steps, vec![step("wait.resolved", false, Some("superseded")), step("wait.opened", true, None)]);
}

fn edge(ordinal: u32, open: bool) -> claude_state::codex::Approval {
    claude_state::codex::Approval { ordinal, since_ms: CLOCK_MS, open }
}

fn approval_id(nonce: &str, ordinal: u32) -> String {
    request_id(KEY, "permission", Some(&format!("osc/{nonce}/{ordinal}")), CLOCK)
}

#[test]
fn an_approval_spells_its_wire_clock_from_milliseconds() {
    assert_eq!(approval_source("n1", 1, CLOCK_MS).clock, CLOCK);
}

#[test]
fn a_close_that_matches_nothing_standing_is_dropped() {
    assert!(approval_steps(KEY, "n1", None, &[edge(1, false)]).is_empty(), "nothing stood");
    assert!(approval_steps(KEY, "n1", Some(&approval_id("n1", 2)), &[edge(1, false)]).is_empty(), "another dialog stood");
    assert!(approval_steps(KEY, "n1", Some("a-hook-guess"), &[edge(1, false)]).is_empty(), "a hook's guess stood");
    let closed = approval_steps(KEY, "n1", Some(&approval_id("n1", 1)), &[edge(1, false)]);
    assert_eq!(closed.len(), 1);
    assert_eq!((closed[0].0.as_ref(), closed[0].1), (None, CLOCK_MS));
}

#[test]
fn two_dialogs_in_one_millisecond_are_two_requests_in_order() {
    let steps = approval_steps(KEY, "n1", None, &[edge(1, true), edge(1, false), edge(2, true)]);
    let ids: Vec<_> = steps.iter().map(|(r, _)| r.as_ref().map(|r| (r.id.clone(), r.confidence, r.clock.clone()))).collect();
    assert_eq!(
        ids,
        vec![
            Some((approval_id("n1", 1), "confirmed", CLOCK.to_string())),
            None,
            Some((approval_id("n1", 2), "confirmed", CLOCK.to_string())),
        ]
    );
    assert!(approval_id("n1", 1) != approval_id("n1", 2));
}

#[test]
fn a_hook_at_or_before_the_close_stays_dead_and_a_newer_one_opens_a_guess() {
    let hook = |at_ms| Source { at_ms: Some(at_ms), ..source(Some("shell"), "hook fired") };
    let sources = |at_ms, closed| CodexSources { permission: Some(hook(at_ms)), approval_closed_ms: closed, ..CodexSources::default() };
    assert_eq!(open(&sources(1000, Some(1000))), None, "the same instant as the close");
    assert_eq!(open(&sources(999, Some(1000))), None, "before the close");
    let newer = open(&sources(1001, Some(1000))).unwrap();
    assert_eq!((newer.kind, newer.confidence), ("permission", "suspected"));
    assert_eq!(open(&sources(1000, None)).unwrap().confidence, "suspected", "no dialog ever closed");
}

#[test]
fn a_dialog_still_open_at_the_end_is_opened_from_the_last_drain_and_then_ended_with_the_session() {
    let steps = approval_steps(KEY, "n1", None, &[edge(1, true)]);
    let opened = steps[0].0.clone().unwrap();
    let kinds: Vec<_> = reconcile(None, Some(&held(&opened)), None).into_iter().map(|s| (s.kind, s.resolution))
        .chain(reconcile(Some(&held(&opened)), None, Some("session-ended")).into_iter().map(|s| (s.kind, s.resolution)))
        .collect();
    assert_eq!(kinds, vec![("wait.opened", None), ("wait.resolved", Some("session-ended"))]);
}
