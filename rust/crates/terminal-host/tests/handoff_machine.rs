//! The hand-off state machine over a snapshot, in memory: who may act, what an arrival commits,
//! and why a request is not applied. Expected outcomes come from the design (switch-handoff-identity,
//! package 2) and from the old store's tests: `withdraw_restores_the_entire_previous_pin` and
//! `withdraw_preserves_a_later_pin_write` (core/tests/conversation_pin.rs), the last-ran late report
//! (core/tests/conversation_last_ran.rs) and the restart-request claim tests.
use tally_terminal_host::handoff::machine::Recorded;
use tally_terminal_host::handoff::*;
use tally_terminal_host::recovery::Proc;
use tally_terminal_host::restart_request::Kind;

const NOW: u64 = 1_800_000_000_000;
const ID: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";
const CLEARED: &str = "0a1b2c3d-1111-2222-3333-444455556666";

fn key() -> ConvKey {
    ConvKey::new("claude", "/work/a", ID)
}
fn p(pid: u32, start: &str) -> Proc {
    Proc { pid, start: start.into() }
}
/// Liveness is a set of exact (pid, start) pairs: a reused pid with another start is not alive.
fn alive_of(live: Vec<Proc>) -> impl Fn(&Proc) -> bool {
    move |x| live.contains(x)
}
fn switch(id: &str, epoch: u64, target: &str, owner: Option<Proc>) -> NewRequest {
    NewRequest { id: id.into(), source: "shell".into(), scope: Scope::Conversation { key: key() }, kind: Kind::Switch, target: target.into(), source_epoch_ms: epoch, owner }
}
fn attempt(id: &str, request: &str, owner: &Proc, retry_of: Option<&str>) -> NewAttempt {
    NewAttempt { id: id.into(), request_id: request.into(), key: key(), source_account: Some("A".into()), target_account: "B".into(), window: None, exec_generation: 1, owner: owner.clone(), retry_of: retry_of.map(String::from) }
}
fn arrival(account: &str, conversation: &str, child: &Proc, generation: u64) -> Arrival {
    Arrival { account: account.into(), conversation: conversation.into(), cwd: "/work/a".into(), child: child.clone(), child_generation: generation, exec_generation: 1, identity_uuid: Some("u-b".into()), identity_email: None, model_confirmed: false }
}
fn pin_a(s: &mut Snapshot) -> Pin {
    s.set_pin(&key(), "A", Some("u-a".into()), None, NOW).unwrap();
    s.conversation(&key()).unwrap().pin.clone().unwrap()
}
/// Prepared, Starting and Running, with `owner` alive.
fn running(s: &mut Snapshot, att: &str, req: &str, owner: &Proc, child: &Proc) {
    let alive = alive_of(vec![owner.clone()]);
    s.prepare(attempt(att, req, owner, None), &alive, NOW).unwrap();
    assert_eq!(s.start(att, 1, NOW).unwrap(), Started::Go);
    s.running(att, child.clone(), 1, NOW).unwrap();
}

#[test]
fn two_requests_in_the_same_millisecond_leave_exactly_the_later_one_pending() {
    let mut s = Snapshot::empty("g".into());
    assert!(matches!(s.submit(switch("r1", NOW - 5, "B", None), NOW), Ok(Submitted::New { .. })));
    assert!(matches!(s.submit(switch("r2", NOW - 5, "C", None), NOW), Ok(Submitted::New { .. })));
    assert!(matches!(s.requests["r1"].state, ReqState::Superseded { by_seq: Some(_) }), "the earlier of two same-millisecond writes loses");
    assert_eq!(s.requests["r2"].state, ReqState::Pending);
    assert_eq!(s.requests.values().filter(|r| r.state == ReqState::Pending).count(), 1);
}

#[test]
fn a_request_with_an_older_clock_that_arrives_later_does_not_win() {
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("new", NOW - 10, "B", None), NOW).unwrap();
    let late = s.submit(switch("old", NOW - 50, "C", None), NOW).unwrap();
    assert!(matches!(late, Submitted::Overtaken { .. }));
    assert_eq!(s.requests["new"].state, ReqState::Pending, "the newer request is untouched");
    assert!(!s.requests.contains_key("old"));
}

#[test]
fn an_old_request_is_not_revived_by_a_newer_one_that_was_served() {
    let (owner_a, owner_b) = (p(10, "s10"), p(20, "s20"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("a", NOW - 100, "A", Some(owner_a.clone())), NOW).unwrap();
    s.submit(switch("b", NOW - 50, "B", Some(owner_b.clone())), NOW).unwrap();
    assert!(matches!(s.requests["a"].state, ReqState::Superseded { .. }));
    let me = p(30, "s30");
    let child = p(31, "s31");
    s.claim_orphan("b", &me, &alive_of(vec![me.clone()]), NOW).unwrap();
    running(&mut s, "att-b", "b", &me, &child);
    assert_eq!(s.arrive("att-b", &arrival("B", ID, &child, 7), NOW).unwrap(), Arrived::Committed);
    // The old A comes back by every road: claim, prepare, resend.
    let alive = alive_of(vec![me.clone()]);
    assert_eq!(s.claim_orphan("a", &me, &alive, NOW), Err(Refusal::NotPending));
    assert_eq!(s.prepare(attempt_to("att-a", "a", &me, "A"), &alive, NOW), Err(Refusal::NotPending));
    assert!(matches!(s.submit(switch("a", NOW - 100, "A", Some(owner_a)), NOW), Ok(Submitted::Duplicate { .. })));
    assert_eq!(s.conversation(&key()).unwrap().pin.as_ref().unwrap().account, "B");
}

#[test]
fn a_resend_after_the_pin_was_cleared_does_not_come_back() {
    let mut s = Snapshot::empty("g".into());
    let me = p(30, "s30");
    let child = p(31, "s31");
    s.submit(switch("r1", NOW - 5, "B", None), NOW).unwrap();
    running(&mut s, "att", "r1", &me, &child);
    s.arrive("att", &arrival("B", ID, &child, 7), NOW).unwrap();
    assert!(s.clear_pin(&key(), NOW), "--auto removes the pin");
    // The body of the served request is compacted away; only the evidence is left.
    s.requests.remove("r1");
    s.requests.remove("r1");
    assert_eq!(s.submit(switch("r1", NOW - 5, "B", None), NOW), Ok(Submitted::Seen(SeenState::Served)));
    assert!(s.conversation(&key()).unwrap().pin.is_none(), "a resend must not bring the pin back");
    assert!(matches!(s.submit(switch("r0", NOW - 6, "B", None), NOW), Ok(Submitted::Overtaken { .. })), "a strictly older request of a served one is overtaken");
}

#[test]
fn the_pin_is_untouched_until_arrival_and_whole_after_every_interruption() {
    let me = p(30, "s30");
    let child = p(31, "s31");
    for stop_at in 0..4 {
        let mut s = Snapshot::empty("g".into());
        let before = pin_a(&mut s);
        s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
        let alive = alive_of(vec![me.clone()]);
        s.prepare(attempt("att", "r1", &me, None), &alive, NOW).unwrap();
        if stop_at >= 1 {
            s.start("att", 1, NOW).unwrap();
        }
        if stop_at >= 2 {
            s.running("att", child.clone(), 1, NOW).unwrap();
        }
        assert_eq!(s.conversation(&key()).unwrap().pin.as_ref(), Some(&before), "phase {stop_at}: nothing is written before the child is confirmed");
        if stop_at == 3 {
            s.interrupt("att", Why::ExitedEarly { rc: 1 }, NOW).unwrap();
        } else if stop_at < 3 {
            s.interrupt("att", Why::StartFailed, NOW).unwrap();
        }
        assert_eq!(s.conversation(&key()).unwrap().pin.as_ref(), Some(&before), "phase {stop_at}: the whole previous pin is still there");
        assert_eq!(s.requests["r1"].state, ReqState::Pending, "an interrupted move leaves the request to retry");
    }
}

#[test]
fn a_pin_written_after_the_attempt_was_prepared_survives_its_arrival() {
    let me = p(30, "s30");
    let child = p(31, "s31");
    let mut s = Snapshot::empty("g".into());
    pin_a(&mut s);
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    running(&mut s, "att", "r1", &me, &child);
    s.set_pin(&key(), "C", None, None, NOW + 1).unwrap();
    assert_eq!(s.arrive("att", &arrival("B", ID, &child, 7), NOW + 2).unwrap(), Arrived::Ran);
    let c = s.conversation(&key()).unwrap();
    assert_eq!(c.pin.as_ref().unwrap().account, "C", "the later pin write is preserved");
    assert_eq!(c.last_ran.as_ref().unwrap().account, "B", "what actually ran is still recorded");
    assert!(matches!(s.requests["r1"].state, ReqState::Superseded { by_seq: None }));
}

#[test]
fn arrival_commits_pin_last_ran_request_and_versions_in_one_step() {
    let me = p(30, "s30");
    let child = p(31, "s31");
    let mut s = Snapshot::empty("g".into());
    let before = pin_a(&mut s);
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    running(&mut s, "att", "r1", &me, &child);
    let v = s.conversation(&key()).unwrap().clone();
    assert_eq!(s.arrive("att", &arrival("B", ID, &child, 7), NOW + 9).unwrap(), Arrived::Committed);
    let c = s.conversation(&key()).unwrap();
    let pin = c.pin.as_ref().unwrap();
    assert_eq!((pin.account.as_str(), pin.revision, pin.requests.as_slice()), ("B", before.revision + 1, ["r1".to_string()].as_slice()));
    assert_eq!(c.last_ran.as_ref().map(|r| (r.account.as_str(), r.generation)), Some(("B", 7)));
    assert_eq!((c.pin_version, c.last_ran_version), (v.pin_version + 1, v.last_ran_version + 1));
    assert_eq!(s.requests["r1"].state, ReqState::Applied { attempt: "att".into() });
    assert_eq!(s.attempts["att"].phase, Phase::Arrived);
    assert_eq!(s.dedup.seen["r1"].state, SeenState::Served);
}

#[test]
fn a_late_report_from_an_older_child_does_not_replace_the_last_ran_fact() {
    let mut s = Snapshot::empty("g".into());
    assert_eq!(s.report_ran(&key(), "B", None, None, 2_000, NOW), Recorded::Written);
    assert_eq!(s.report_ran(&key(), "A", None, None, 1_000, NOW), Recorded::Stale);
    assert_eq!(s.report_ran(&key(), "B", None, None, 2_000, NOW), Recorded::Unchanged);
    let ran = s.conversation(&key()).unwrap().last_ran.clone().unwrap();
    assert_eq!((ran.account.as_str(), ran.generation), ("B", 2_000));
    assert_eq!(s.conversation(&key()).unwrap().last_ran_version, 1, "the late report changed no version");
}

#[test]
fn one_conversation_is_one_writer_even_under_another_directory() {
    let (me, other) = (p(30, "s30"), p(40, "s40"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    let elsewhere = ConvKey::new("claude", "/work/b", ID);
    s.submit(NewRequest { id: "r2".into(), source: "shell".into(), scope: Scope::Conversation { key: elsewhere.clone() }, kind: Kind::Switch, target: "C".into(), source_epoch_ms: NOW, owner: None }, NOW).unwrap();
    let alive = alive_of(vec![me.clone(), other.clone()]);
    s.prepare(attempt("att1", "r1", &me, None), &alive, NOW).unwrap();
    let mut second = attempt("att2", "r2", &other, None);
    second.key = elsewhere;
    second.target_account = "C".into();
    assert_eq!(s.prepare(second, &alive, NOW), Err(Refusal::Conflict { holder: "att1".into() }), "the same full id under another cwd is the same history");
}

#[test]
fn a_reused_pid_is_not_the_owner_and_a_prepared_attempt_of_a_dead_owner_is_settled() {
    let (dead, successor) = (p(77, "old-start"), p(30, "s30"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", Some(dead.clone())), NOW).unwrap();
    // pid 77 is alive again, but with another start time: it is somebody else.
    let alive = alive_of(vec![p(77, "new-start"), successor.clone()]);
    assert_eq!(s.prepare(attempt("att-dead", "r1", &dead, None), &alive, NOW), Err(Refusal::OwnerDead));
    s.claim_orphan("r1", &successor, &alive, NOW).unwrap();
    s.prepare(attempt("att", "r1", &successor, None), &alive, NOW).unwrap();
    assert_eq!(s.attempts["att"].phase, Phase::Prepared);
}

#[test]
fn of_two_successors_only_one_claim_is_valid() {
    let (owner, a, b) = (p(10, "s10"), p(30, "s30"), p(40, "s40"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", Some(owner.clone())), NOW).unwrap();
    let alive = alive_of(vec![a.clone(), b.clone()]);
    assert_eq!(s.claim_orphan("r1", &a, &alive, NOW), Ok(()));
    assert_eq!(s.claim_orphan("r1", &b, &alive, NOW), Err(Refusal::ClaimedByLive));
    assert_eq!(s.prepare(attempt("att-b", "r1", &b, None), &alive, NOW), Err(Refusal::NotClaimant), "the loser cannot prepare either");
    assert_eq!(s.prepare(attempt("att-a", "r1", &a, None), &alive, NOW), Ok(()));
    assert_eq!(s.claim_orphan("r1", &a, &alive, NOW), Ok(()), "the winner asking again is not a conflict");
}

#[test]
fn a_dead_claimant_is_replaced_until_a_child_may_have_started_and_never_after() {
    let (owner, a, b) = (p(10, "s10"), p(30, "s30"), p(40, "s40"));
    // Dies while only prepared: replaced.
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", Some(owner.clone())), NOW).unwrap();
    s.claim_orphan("r1", &a, &alive_of(vec![a.clone()]), NOW).unwrap();
    s.prepare(attempt("att-a", "r1", &a, None), &alive_of(vec![a.clone()]), NOW).unwrap();
    let only_b = alive_of(vec![b.clone()]);
    s.claim_orphan("r1", &b, &only_b, NOW).unwrap();
    assert_eq!(s.attempts["att-a"].phase, Phase::Interrupted { why: Why::OwnerDied });
    s.prepare(attempt("att-b", "r1", &b, None), &only_b, NOW).unwrap();
    // Dies after the child may have started: the outcome is unknown and is never redone by a successor.
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", Some(owner)), NOW).unwrap();
    s.claim_orphan("r1", &a, &alive_of(vec![a.clone()]), NOW).unwrap();
    running(&mut s, "att-a", "r1", &a, &p(31, "s31"));
    assert_eq!(s.claim_orphan("r1", &b, &only_b, NOW), Err(Refusal::NotPending));
    assert_eq!(s.attempts["att-a"].phase, Phase::Interrupted { why: Why::OutcomeUnknown });
    assert!(matches!(s.requests["r1"].state, ReqState::Unknown { .. }));
    assert_eq!(s.prepare(attempt("att-b", "r1", &b, None), &only_b, NOW), Err(Refusal::RetryOf), "no successor starts it again");
}

#[test]
fn a_request_of_a_live_owner_is_not_taken() {
    let (owner, me) = (p(10, "s10"), p(30, "s30"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", Some(owner.clone())), NOW).unwrap();
    let alive = alive_of(vec![owner, me.clone()]);
    assert_eq!(s.claim_orphan("r1", &me, &alive, NOW), Err(Refusal::OwnerAlive));
    assert_eq!(s.prepare(attempt("att", "r1", &me, None), &alive, NOW), Err(Refusal::OwnerAlive));
}

#[test]
fn a_clear_during_the_move_voids_the_plan_and_pins_nothing() {
    let (me, child) = (p(30, "s30"), p(31, "s31"));
    let mut s = Snapshot::empty("g".into());
    let before = pin_a(&mut s);
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    running(&mut s, "att", "r1", &me, &child);
    let out = s.arrive("att", &arrival("B", CLEARED, &child, 7), NOW).unwrap();
    assert_eq!(out, Arrived::Interrupted(Why::IdentityChanged { to: Some(CLEARED.into()) }));
    assert_eq!(s.conversation(&key()).unwrap().pin.as_ref(), Some(&before), "X's pin is not given to Y");
    assert_eq!(s.requests["r1"].state, ReqState::Pending, "X's request is not silently applied to Y");
    let y = s.conversation(&ConvKey::new("claude", "/work/a", CLEARED)).unwrap();
    assert!(y.pin.is_none() && y.last_ran.is_some(), "Y gets the run as a fact, never a pin");
}

#[test]
fn an_arrival_on_the_wrong_account_pins_nothing() {
    let (me, child) = (p(30, "s30"), p(31, "s31"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    running(&mut s, "att", "r1", &me, &child);
    assert_eq!(s.arrive("att", &arrival("C", ID, &child, 7), NOW).unwrap(), Arrived::Interrupted(Why::WrongAccount { got: "C".into() }));
    assert!(s.conversation(&key()).unwrap().pin.is_none());
}

#[test]
fn a_report_from_an_old_exec_generation_or_another_child_changes_nothing() {
    let (me, child) = (p(30, "s30"), p(31, "s31"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    running(&mut s, "att", "r1", &me, &child);
    let before = s.clone();
    let mut old = arrival("B", ID, &child, 7);
    old.exec_generation = 0;
    assert_eq!(s.arrive("att", &old, NOW), Err(Refusal::StaleGeneration));
    assert_eq!(s.arrive("att", &arrival("B", ID, &p(99, "s99"), 7), NOW), Err(Refusal::WrongChild));
    assert_eq!(s, before);
}

#[test]
fn a_retry_carries_the_attempt_id_and_completes_the_original_request() {
    let (me, c1, c2) = (p(30, "s30"), p(31, "s31"), p(32, "s32"));
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    running(&mut s, "att1", "r1", &me, &c1);
    s.interrupt("att1", Why::ExitedEarly { rc: 1 }, NOW).unwrap();
    let alive = alive_of(vec![me.clone()]);
    assert_eq!(s.prepare(attempt("att2", "r1", &me, None), &alive, NOW), Err(Refusal::RetryOf), "a plain recover has no right to retry a child that ran");
    assert_eq!(s.prepare(attempt("att2", "r1", &me, Some("elsewhere")), &alive, NOW), Err(Refusal::RetryOf));
    s.prepare(attempt("att2", "r1", &me, Some("att1")), &alive, NOW).unwrap();
    s.start("att2", 1, NOW).unwrap();
    s.running("att2", c2.clone(), 1, NOW).unwrap();
    assert_eq!(s.arrive("att2", &arrival("B", ID, &c2, 8), NOW).unwrap(), Arrived::Committed);
    assert_eq!(s.requests["r1"].state, ReqState::Applied { attempt: "att2".into() });
}

/// Five attempts, each interrupted after it may have run: the request holds the last interrupted one (the
/// reference the next retry must name) and the new one, never the whole chain.
#[test]
fn a_request_retried_again_and_again_keeps_one_interrupted_attempt_and_the_one_open() {
    let (me, child) = (p(40, "s40"), p(41, "s41"));
    let alive = alive_of(vec![me.clone()]);
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    running(&mut s, "att0", "r1", &me, &child);
    for n in 1..=5 {
        s.interrupt(&format!("att{}", n - 1), Why::ExitedEarly { rc: 1 }, NOW).unwrap();
        s.prepare(attempt(&format!("att{n}"), "r1", &me, Some(&format!("att{}", n - 1))), &alive, NOW).unwrap();
        let mut held: Vec<&str> = s.attempts.keys().map(String::as_str).collect();
        held.sort();
        assert_eq!(held, vec![format!("att{}", n - 1), format!("att{n}")], "after retry {n}");
        s.start(&format!("att{n}"), 1, NOW).unwrap();
        s.running(&format!("att{n}"), child.clone(), 1, NOW).unwrap();
    }
    assert_eq!(s.arrive("att5", &arrival("B", ID, &child, 9), NOW).unwrap(), Arrived::Committed);
}

#[test]
fn a_window_rebound_between_prepare_and_start_interrupts_the_start() {
    let me = p(30, "s30");
    let mut s = Snapshot::empty("g".into());
    s.bind_window("w1", me.clone(), None, 1).unwrap();
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    let mut a = attempt("att", "r1", &me, None);
    a.window = Some("w1".into());
    s.prepare(a, &alive_of(vec![me.clone()]), NOW).unwrap();
    s.bind_window("w1", p(50, "s50"), None, 1).unwrap();
    assert_eq!(s.start("att", 1, NOW).unwrap(), Started::Interrupted(Why::WindowChanged));
    assert_eq!(s.requests["r1"].state, ReqState::Pending);
}

#[test]
fn a_model_request_is_applied_only_when_the_child_shows_the_model() {
    let (me, child) = (p(30, "s30"), p(31, "s31"));
    let mut s = Snapshot::empty("g".into());
    let mut m = switch("m1", NOW, "sonnet", None);
    m.kind = Kind::Model;
    s.submit(m, NOW).unwrap();
    let mut a = attempt("att", "m1", &me, None);
    a.target_account = "A".into();
    s.prepare(a, &alive_of(vec![me.clone()]), NOW).unwrap();
    s.start("att", 1, NOW).unwrap();
    s.running("att", child.clone(), 1, NOW).unwrap();
    assert_eq!(s.arrive("att", &arrival("A", ID, &child, 7), NOW).unwrap(), Arrived::Interrupted(Why::ModelUnconfirmed));
    assert_eq!(s.requests["m1"].state, ReqState::Pending);
    assert!(s.conversation(&key()).unwrap().pin.is_none(), "a model request never writes an account pin");
}

#[test]
fn a_document_with_a_repeated_sequence_number_is_not_a_snapshot() {
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    s.submit(switch("r2", NOW + 1, "C", None), NOW).unwrap();
    assert!(s.check().is_ok());
    let seq = s.requests["r1"].seq;
    s.requests.get_mut("r2").unwrap().seq = seq;
    assert!(s.check().is_err());
}

fn windowed(s: &mut Snapshot, me: &Proc, child: &Proc) {
    s.bind_window("w1", me.clone(), None, 1).unwrap();
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    let mut a = attempt("att", "r1", me, None);
    a.window = Some("w1".into());
    s.prepare(a, &alive_of(vec![me.clone()]), NOW).unwrap();
    assert_eq!(s.start("att", 1, NOW).unwrap(), Started::Go);
    s.running("att", child.clone(), 1, NOW).unwrap();
}

#[test]
fn a_report_from_an_older_window_binding_or_generation_is_a_fact_and_never_a_completion() {
    let (me, child) = (p(30, "s30"), p(31, "s31"));
    for generation in [1, 2] {
        // The window was bound again (the supervisor was replaced, or another one took the window) after the
        // child started; the child still reports the old generation's request as served.
        let mut s = Snapshot::empty("g".into());
        let before = pin_a(&mut s);
        windowed(&mut s, &me, &child);
        s.bind_window("w1", p(50, "s50"), None, generation).unwrap();
        assert_eq!(s.arrive("att", &arrival("B", ID, &child, 7), NOW).unwrap(), Arrived::Interrupted(Why::WindowChanged), "window generation {generation}");
        assert_eq!(s.requests["r1"].state, ReqState::Pending, "never Applied: the request waits for whoever owns the window now");
        assert_eq!(s.conversation(&key()).unwrap().pin.as_ref(), Some(&before), "the pin is untouched");
        assert_eq!(s.conversation(&key()).unwrap().last_ran.as_ref().map(|r| r.account.as_str()), Some("B"), "the run is still a recorded fact");
        assert_eq!(s.attempts["att"].phase, Phase::Interrupted { why: Why::WindowChanged });
    }
    // The same report with the window untouched completes.
    let mut s = Snapshot::empty("g".into());
    windowed(&mut s, &me, &child);
    assert_eq!(s.arrive("att", &arrival("B", ID, &child, 7), NOW).unwrap(), Arrived::Committed);
}

#[test]
fn a_field_longer_than_the_document_reserves_for_is_refused_by_every_operation() {
    let (me, child) = (p(30, "s30"), p(31, "s31"));
    let long = "a".repeat(129);
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    let alive = alive_of(vec![me.clone()]);
    let mut a = attempt("att", "r1", &me, None);
    a.target_account = long.clone();
    assert_eq!(s.prepare(a, &alive, NOW), Err(Refusal::TooLong));
    assert_eq!(s.set_pin(&key(), &long, None, None, NOW), Err(Refusal::TooLong));
    assert_eq!(s.report_ran(&key(), "A", Some(long.clone()), None, 5, NOW), Recorded::TooLong);
    assert_eq!(s.bind_window("w", p(1, &"s".repeat(65)), None, 1), Err(Refusal::TooLong));
    running(&mut s, "att", "r1", &me, &child);
    let mut ev = arrival(&long, ID, &child, 7);
    assert_eq!(s.arrive("att", &ev, NOW), Err(Refusal::TooLong), "an account name past the limit");
    ev = arrival("B", ID, &child, 7);
    ev.identity_email = Some(long);
    assert_eq!(s.arrive("att", &ev, NOW), Err(Refusal::TooLong));
    assert_eq!(s.attempts["att"].phase, Phase::Running, "refused, not half done");
}

/// P2-of c214e70: the attempt must be for the account the request names, or it would pin another account.
#[test]
fn an_attempt_for_another_account_than_the_request_names_is_refused_and_leaves_everything_as_it_was() {
    let me = p(30, "s30");
    let alive = alive_of(vec![me.clone()]);
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW, "B", None), NOW).unwrap();
    let mut wrong = attempt("att", "r1", &me, None);
    wrong.target_account = "C".into();
    assert_eq!(s.prepare(wrong, &alive, NOW), Err(Refusal::TargetMismatch));
    assert!(s.attempts.is_empty(), "no attempt is created for the wrong account");
    assert_eq!(s.requests["r1"].state, ReqState::Pending, "the request still waits");
    s.prepare(attempt("att", "r1", &me, None), &alive, NOW).unwrap();
}

/// A model request names a model, not an account: its attempt's account is the one the window runs under.
#[test]
fn a_model_request_names_a_model_so_its_attempt_may_run_under_any_account() {
    let me = p(30, "s30");
    let alive = alive_of(vec![me.clone()]);
    let mut s = Snapshot::empty("g".into());
    let mut m = switch("m1", NOW, "opus", None);
    m.kind = Kind::Model;
    s.submit(m, NOW).unwrap();
    s.prepare(attempt("att", "m1", &me, None), &alive, NOW).unwrap();
}

/// P2-of c214e70: a second, different request in the same millisecond as one already served is a newer
/// request (arrival order breaks the tie, as it does between two pending ones), not an overtaken one.
#[test]
fn a_second_request_in_the_same_millisecond_after_the_first_was_served_is_not_overtaken() {
    let (me, child) = (p(30, "s30"), p(31, "s31"));
    let alive = alive_of(vec![me.clone()]);
    let mut s = Snapshot::empty("g".into());
    s.submit(switch("r1", NOW - 5, "B", None), NOW).unwrap();
    running(&mut s, "att1", "r1", &me, &child);
    assert_eq!(s.arrive("att1", &arrival("B", ID, &child, 7), NOW).unwrap(), Arrived::Committed);
    let second = s.submit(switch("r2", NOW - 5, "C", None), NOW).unwrap();
    assert!(matches!(second, Submitted::New { .. }), "got {second:?}");
    assert_eq!(s.requests["r2"].state, ReqState::Pending);
    s.prepare(attempt_to("att2", "r2", &me, "C"), &alive, NOW).unwrap();
    // Strictly older still is overtaken, and the served one's own resend is still only evidence.
    assert!(matches!(s.submit(switch("r0", NOW - 6, "A", None), NOW), Ok(Submitted::Overtaken { .. })));
    s.requests.remove("r1");
    assert_eq!(s.submit(switch("r1", NOW - 5, "B", None), NOW), Ok(Submitted::Seen(SeenState::Served)));
}

fn attempt_to(id: &str, request: &str, owner: &Proc, target: &str) -> NewAttempt {
    let mut a = attempt(id, request, owner, None);
    a.target_account = target.into();
    a
}
