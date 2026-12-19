mod common;
use claude_state::*;
use common::*;

fn idle() -> Registry {
    registry(100, "idle", None, -50.0)
}

fn conv_a_notice(kind: &str, at: f64) -> Notice {
    notice(kind, at, stamp(100, Some("conv-a")))
}

#[test]
fn soft_idle_prompt_never_waits_on_a_person() {
    // A quiet transcript is not an input at all; the notice alone must not turn into a wait.
    let snap = evaluate(&base(Some(idle()), Some(conv_a_notice("idle_prompt", -5000.0))));
    assert_eq!((snap.card, snap.waiting_on_person, snap.dialog_possible), (Card::IdleReady, false, false));
}

#[test]
fn two_windows_in_one_directory_do_not_share_evidence() {
    // Window 100 has an open permission dialog. Window 200 (same config home) must not inherit it,
    // neither through the notice slot nor through the other child's registry file.
    let reg_a = registry(100, "waiting", Some("permission prompt"), -3.0);
    let n_a = conv_a_notice("permission_prompt", -2.0);
    let mut b = base(Some(reg_a.clone()), Some(n_a.clone()));
    b.identity = identity(200, Some("conv-b"));
    let snap = evaluate(&b);
    assert_eq!((snap.waiting_on_person, snap.dialog_possible), (false, false));
    assert_eq!(snap.card, Card::Unknown, "a registry of another pid says nothing");
    let own = evaluate(&base(Some(reg_a), Some(n_a)));
    assert!(own.waiting_on_person);
}

#[test]
fn clear_changes_generation_and_old_frame_does_not_follow() {
    let mut tracker = Tracker::default();
    let old = stamp(100, Some("conv-a"));
    let first = tracker.observe(&base(Some(idle()), Some(notice("permission_prompt", -5.0, old.clone()))));
    assert_eq!((first.window_generation, first.conversation_generation, first.revision), (1, 1, 1));
    assert!(first.dialog_possible, "same conversation: the unconfirmed frame is still possible");

    // /clear: same child, new conversation. The notice written for conv-a is not carried over.
    let mut next = base(Some(idle()), Some(notice("permission_prompt", -5.0, old)));
    next.identity = identity(100, Some("conv-b"));
    let after = tracker.observe(&next);
    assert_eq!((after.window_generation, after.conversation_generation), (1, 2));
    assert!(!after.dialog_possible && !after.waiting_on_person);
    assert_eq!(after.card, Card::IdleReady);
    assert_eq!(after.revision, 2);
}

#[test]
fn same_pid_with_new_process_start_is_a_new_window() {
    let mut tracker = Tracker::default();
    tracker.observe(&base(Some(idle()), None));
    let mut reused = base(Some(idle()), None);
    reused.identity.stamp.proc_start = Some("start-2".into());
    let snap = tracker.observe(&reused);
    assert_eq!((snap.window_generation, snap.conversation_generation), (2, 2));
}

#[test]
fn revision_moves_only_when_the_verdict_moves() {
    let mut tracker = Tracker::default();
    let a = tracker.observe(&base(Some(idle()), None));
    let mut later = base(Some(idle()), None);
    later.now = 5.0;
    later.registry.as_mut().unwrap().observed_at = 5.0;
    let b = tracker.observe(&later);
    assert_eq!(a.revision, b.revision);
    let c = tracker.observe(&base(Some(registry(100, "busy", None, -1.0)), None));
    assert_eq!(c.revision, b.revision + 1);
    assert_eq!(c.card, Card::Running);
}

#[test]
fn short_frame_closed_within_one_sample_is_not_a_dialog() {
    // Notice at -10, registry went back to idle at -5: the dialog opened and closed in between.
    let snap = evaluate(&base(Some(registry(100, "idle", None, -5.0)), Some(conv_a_notice("permission_prompt", -10.0))));
    assert_eq!((snap.waiting_on_person, snap.dialog_possible, snap.card), (false, false, Card::IdleReady));
}

#[test]
fn unconfirmed_hard_notice_is_possible_but_never_a_person_wait() {
    // Registry idle since long before the notice: nothing confirms it, nothing closes it.
    let snap = evaluate(&base(Some(registry(100, "idle", None, -90.0)), Some(conv_a_notice("permission_prompt", -10.0))));
    assert_eq!((snap.waiting_on_person, snap.dialog_possible, snap.card), (false, true, Card::Unknown));
    assert_eq!(snap.composer.value, Composer::Unavailable);
}

#[test]
fn unknown_values_stay_unknown() {
    let weird = evaluate(&base(Some(registry(100, "frobnicating", None, -1.0)), None));
    assert_eq!((weird.card, weird.waiting_on_person, weird.composer.value), (Card::Unknown, false, Composer::Unknown));

    let frame = evaluate(&base(Some(registry(100, "waiting", Some("brand new frame"), -1.0)), None));
    assert_eq!((frame.card, frame.waiting_on_person, frame.dialog_possible), (Card::Unknown, false, true));
    assert_eq!(frame.intervention.value, Some(Intervention { frame: Frame::Unknown, confirmed: true }));

    let mut old = registry(100, "waiting", Some("permission prompt"), -1.0);
    old.version = Some("2.1.200".into());
    assert!(!evaluate(&base(Some(old), None)).waiting_on_person, "unverified build");

    let menu = evaluate(&base(Some(registry(100, "waiting", Some("dialog open"), -1.0)), None));
    assert_eq!((menu.waiting_on_person, menu.dialog_possible), (false, true));

    let unknown_notice = evaluate(&base(Some(idle()), Some(conv_a_notice("some_future_type", -1.0))));
    assert_eq!((unknown_notice.card, unknown_notice.dialog_possible), (Card::IdleReady, false));
}

#[test]
fn half_written_or_incomplete_registry_cannot_speak() {
    assert!(parse_registry(r#"{"pid":100,"status":"idl"#, 0.0).is_none());
    assert!(parse_registry(r#"{"pid":100}"#, 0.0).is_none());
    assert!(parse_registry(r#"{"status":"idle"}"#, 0.0).is_none());
    assert!(parse_registry("[]", 0.0).is_none());
    let ok = parse_registry(
        r#"{"pid":100,"status":"waiting","waitingFor":"input needed","statusUpdatedAt":1500,"version":"2.1.337"}"#,
        7.0,
    )
    .unwrap();
    assert_eq!((ok.status_updated_at, ok.observed_at), (Some(1.5), 7.0));
    let snap = evaluate(&base(None, None));
    assert_eq!((snap.card, snap.waiting_on_person), (Card::Unknown, false));
}

#[test]
fn expired_evidence_reads_unknown() {
    let mut stale = base(Some(registry(100, "waiting", Some("permission prompt"), -100.0)), None);
    stale.now = 100.0; // the reading is 100 s old
    let snap = evaluate(&stale);
    assert_eq!((snap.card, snap.waiting_on_person, snap.foreground.value), (Card::Unknown, false, Foreground::Unknown));

    // A notice 100 s old, registry idle since long before it: past the TTL it no longer marks a dialog.
    let old_notice = base(Some(registry(100, "idle", None, -900.0)), Some(conv_a_notice("permission_prompt", -100.0)));
    assert!(!evaluate(&old_notice).dialog_possible);
}

#[test]
fn login_is_its_own_axis() {
    let me = stamp(100, Some("conv-a"));
    let failed = |i: &mut Inputs, at: f64, account: &str| i.logins.push(login(LoginKind::Failed, at, account, me.clone()));
    let ok = |i: &mut Inputs, at: f64, account: &str| i.logins.push(login(LoginKind::Succeeded, at, account, me.clone()));

    let mut i = base(Some(idle()), None);
    failed(&mut i, -30.0, "acct-1");
    assert_eq!(evaluate(&i).card, Card::LoginFailed);
    // The registry going busy does not clear it.
    i.registry = Some(registry(100, "busy", None, -1.0));
    assert_eq!(evaluate(&i).card, Card::LoginFailed);

    ok(&mut i, -40.0, "acct-1"); // older success
    assert_eq!(evaluate(&i).card, Card::LoginFailed);
    ok(&mut i, -20.0, "acct-2"); // other account
    assert_eq!(evaluate(&i).card, Card::LoginFailed);
    ok(&mut i, -10.0, "acct-1"); // newer, same scope
    assert_eq!(evaluate(&i).card, Card::Running);
    failed(&mut i, -5.0, "acct-1"); // fails again later
    assert!(matches!(evaluate(&i).login.value, Login::Failed { first_at, last_at, .. } if first_at == -5.0 && last_at == -5.0));

    // A failure recorded for a previous conversation does not carry over.
    let mut other = base(Some(idle()), None);
    other.logins.push(login(LoginKind::Failed, -3.0, "acct-1", stamp(100, Some("conv-old"))));
    assert_eq!(evaluate(&other).card, Card::IdleReady);

    // An auth_success notice for the window's own account clears too.
    let mut n = base(Some(idle()), Some(conv_a_notice("auth_success", -1.0)));
    n.logins.push(login(LoginKind::Failed, -9.0, "/home/.claude8", me));
    assert_eq!(evaluate(&n).card, Card::IdleReady);
}

#[test]
fn snapshot_serializes_with_schema_version() {
    let v = serde_json::to_value(evaluate(&base(Some(idle()), None))).unwrap();
    assert_eq!(v["schema_version"], 1);
    assert_eq!(v["card"], "IdleReady");
}

/// Critical 1 (claude-state review): a new child that has not bound its transcript yet (conversation
/// id unknown) must not borrow the id of the child it replaced, or the first id it learns reads as a
/// conversation switch and the generation moves twice.
#[test]
fn a_new_child_does_not_borrow_the_old_childs_conversation() {
    let gens = |t: &Tracker, pid: u32, conv: Option<&str>| t.generations_for(&common::stamp(pid, conv));
    let mut tracker = Tracker::default();
    tracker.observe(&Inputs { identity: common::identity(100, Some("conv-a")), ..common::base(None, None) });
    // Child 200 starts with no id, then learns "conv-b".
    tracker.observe(&Inputs { identity: common::identity(200, None), ..common::base(None, None) });
    assert_eq!(gens(&tracker, 200, Some("conv-b")), (2, 2), "learning an id is not a switch");
    // The same child losing sight of its id for a tick keeps it (the control).
    tracker.observe(&Inputs { identity: common::identity(200, Some("conv-b")), ..common::base(None, None) });
    tracker.observe(&Inputs { identity: common::identity(200, None), ..common::base(None, None) });
    assert_eq!(gens(&tracker, 200, Some("conv-c")), (2, 3), "the same child keeps its own id and a real switch counts");
    // A new child resuming the OLD conversation is not a switch either.
    assert_eq!(gens(&tracker, 300, Some("conv-b")), (3, 3));
}
