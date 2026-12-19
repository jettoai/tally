//! Background roster: real de-identified transcript lines (tests/fixtures/background) drive the
//! start/end cases; hook payload shapes are authored (no hook payload is recorded on disk).
mod common;
use claude_state::*;
use serde_json::json;

const GEN: u64 = 1;

fn fixture(name: &str) -> Vec<Event> {
    let path = format!("{}/tests/fixtures/background/{name}.jsonl", env!("CARGO_MANIFEST_DIR"));
    let text = std::fs::read_to_string(path).unwrap();
    text.lines().flat_map(transcript_events).collect()
}

fn feed(roster: &mut Roster, events: &[Event]) {
    for e in events {
        roster.observe(GEN, e);
    }
}

fn ids(r: &Report) -> Vec<&str> {
    r.tasks.iter().map(|t| t.key.id.as_str()).collect()
}

fn at(ts: &str) -> f64 {
    parse_timestamp(ts).unwrap()
}

fn census(at: f64, tasks: &[(Class, Option<&str>)]) -> Event {
    Event::Census { at, tasks: tasks.iter().map(|(c, i)| CensusTask { class: *c, id: i.map(str::to_string) }).collect() }
}

fn start(ns: Ns, id: &str, class: Class, at: f64) -> Event {
    Event::Start { ns, id: id.into(), class, at, expires_at: None, source: Source::Hook, origin: Origin::default() }
}

fn end(ns: Ns, id: &str, at: f64) -> Event {
    Event::End { ns, id: id.into(), at, reason: EndReason::Completed, source: Source::Transcript }
}

#[test]
fn timestamp_parses_to_epoch_seconds() {
    // 2026-12-07 is 20794 days after the epoch (python: (date(2026,12,7) - date(1970,1,1)).days).
    assert_eq!(parse_timestamp("2026-12-07T00:00:00.000Z"), Some(20794.0 * 86400.0));
    assert_eq!(parse_timestamp("1970-01-01T00:00:01.500Z"), Some(1.5));
    assert_eq!(parse_timestamp("not a time"), None);
}

#[test]
fn real_lines_parse_to_the_expected_events() {
    let ev = fixture("two-overlapping-bash");
    assert_eq!(ev.len(), 4);
    assert!(matches!(&ev[0], Event::Start { ns: Ns::Task, class: Class::Shell, id, .. } if id == "bptlp6lc6"));
    assert!(matches!(&ev[2], Event::End { id, reason: EndReason::Completed, .. } if id == "b25e4zxua"));
    // Monitor: the start carries the timeout; a Monitor event without status is not an end.
    let ev = fixture("monitor-stream-ended");
    assert_eq!(ev.len(), 2, "start + stream ended; the status-less Monitor event holds nothing");
    assert!(matches!(&ev[0], Event::Start { class: Class::Monitor, expires_at: Some(_), .. }));
    // Orphan notice: both ids end, the `__orphan_summary__:shell` sentinel does not.
    let ev = fixture("monitor-killed-then-orphan-stopped");
    assert_eq!(ev.iter().filter(|e| matches!(e, Event::End { reason: EndReason::Interrupted, .. })).count(), 2);
    assert!(!ev.iter().any(|e| matches!(e, Event::End { id, .. } if id.contains(':'))));
    // "waiting on its own background work" is not an end; only the final "finished" is.
    let ev = fixture("agent-waiting-then-finished");
    assert_eq!(ev.iter().filter(|e| matches!(e, Event::End { .. })).count(), 1);
}

#[test]
fn overlapping_bash_each_end_strikes_only_its_own_id() {
    let ev = fixture("two-overlapping-bash");
    let mut roster = Roster::default();
    feed(&mut roster, &ev[..2]);
    assert_eq!(ids(&roster.report(GEN, at("2026-12-07T07:01:00Z"))).len(), 2);
    // b25e4zxua (the later start) ends first.
    roster.observe(GEN, &ev[2]);
    let r = roster.report(GEN, at("2026-12-07T07:01:20Z"));
    assert_eq!(ids(&r), ["bptlp6lc6"]);
    assert_eq!(r.presence, Presence::Present);
    roster.observe(GEN, &ev[3]);
    let r = roster.report(GEN, at("2026-12-07T07:02:00Z"));
    assert!(r.tasks.is_empty());
    // Edges alone never prove zero.
    assert_eq!((r.presence, r.count), (Presence::Unknown, None));
}

#[test]
fn monitor_ended_killed_failed_and_orphaned() {
    let mut roster = Roster::default();
    let ev = fixture("monitor-stream-ended");
    roster.observe(GEN, &ev[0]);
    assert_eq!(ids(&roster.report(GEN, 0.0)), ["bp0ht8zf0"]);
    roster.observe(GEN, &ev[1]);
    assert!(roster.report(GEN, 0.0).tasks.is_empty());
    // A script that exits at once: its end line is written before its start line (real file order).
    let ev = fixture("monitor-script-failed");
    assert!(matches!(ev[0], Event::End { .. }) && matches!(ev[1], Event::Start { .. }));
    let mut roster = Roster::default();
    roster.observe(GEN, &census(0.0, &[]));
    roster.observe(GEN, &ev[0]);
    assert_eq!(roster.report(GEN, 1.0).count, None, "an end with no start is unreconciled");
    roster.observe(GEN, &ev[1]);
    let r = roster.report(GEN, 1.0);
    assert_eq!((r.tasks.len(), r.count), (0, Some(0)), "the late start neither revives it nor leaves a gap");
    let mut roster = Roster::default();
    feed(&mut roster, &fixture("monitor-killed-then-orphan-stopped"));
    assert!(roster.report(GEN, at("2026-12-07T09:01:00Z")).tasks.is_empty());
}

#[test]
fn monitor_with_no_end_event_turns_unknown_at_its_timeout() {
    let ev = fixture("monitor-never-ended");
    let Event::Start { at: started, .. } = ev[0] else { panic!("first line is the start") };
    let mut roster = Roster::default();
    feed(&mut roster, &ev);
    let live = roster.report(GEN, started + 60.0);
    assert_eq!((live.presence, live.tasks[0].expired), (Presence::Present, false));
    let past = roster.report(GEN, started + 1800.0 + 5.0);
    assert!(past.tasks[0].expired);
    assert_eq!((past.presence, past.count), (Presence::Unknown, None));
}

#[test]
fn subagent_ends_but_its_bash_stays_alive() {
    let mut roster = Roster::default();
    roster.observe(GEN, &start(Ns::Agent, "a1", Class::Subagent, 10.0));
    roster.observe(GEN, &start(Ns::Task, "b1", Class::Shell, 11.0));
    roster.observe(GEN, &end(Ns::Agent, "a1", 20.0));
    let r = roster.report(GEN, 21.0);
    assert_eq!(ids(&r), ["b1"]);
    assert_eq!(r.presence, Presence::Present);
}

#[test]
fn same_id_started_again_is_a_new_activation() {
    let mut roster = Roster::default();
    roster.observe(GEN, &start(Ns::Agent, "a1", Class::Subagent, 10.0));
    roster.observe(GEN, &end(Ns::Agent, "a1", 20.0));
    assert!(roster.report(GEN, 21.0).tasks.is_empty());
    roster.observe(GEN, &start(Ns::Agent, "a1", Class::Subagent, 30.0));
    let r = roster.report(GEN, 31.0);
    assert_eq!((ids(&r), r.tasks[0].activation), (vec!["a1"], 2));
    roster.observe(GEN, &end(Ns::Agent, "a1", 40.0));
    assert!(roster.report(GEN, 41.0).tasks.is_empty());
}

#[test]
fn roll_call_proves_zero_and_corrects_a_lost_end() {
    let mut roster = Roster::default();
    roster.observe(GEN, &start(Ns::Task, "b1", Class::Shell, 10.0));
    roster.observe(GEN, &start(Ns::Task, "b2", Class::Shell, 11.0));
    // The end of b1 was never seen; the turn-end roll call names only b2.
    roster.observe(GEN, &census(20.0, &[(Class::Shell, Some("b2"))]));
    let r = roster.report(GEN, 21.0);
    assert_eq!((ids(&r), r.count), (vec!["b2"], Some(1)));
    roster.observe(GEN, &census(30.0, &[]));
    let r = roster.report(GEN, 31.0);
    assert_eq!((r.presence, r.count), (Presence::None, Some(0)));
}

#[test]
fn a_start_after_the_roll_call_counts_and_one_before_it_does_not() {
    let mut roster = Roster::default();
    roster.observe(GEN, &census(20.0, &[]));
    roster.observe(GEN, &start(Ns::Task, "b9", Class::Shell, 25.0));
    assert_eq!(roster.report(GEN, 26.0).count, Some(1));
    // A start stamped before the roll call that arrives late and is not named by it is already over.
    roster.observe(GEN, &start(Ns::Task, "b8", Class::Shell, 15.0));
    assert_eq!(ids(&roster.report(GEN, 26.0)), ["b9"]);
}

#[test]
fn end_for_a_task_never_seen_sends_the_count_back_to_unknown_until_it_is_matched_or_a_roll_call_lands() {
    let mut roster = Roster::default();
    roster.observe(GEN, &census(20.0, &[]));
    roster.observe(GEN, &end(Ns::Agent, "ghost", 25.0));
    let r = roster.report(GEN, 26.0);
    assert_eq!((r.presence, r.count), (Presence::Unknown, None));
    roster.observe(GEN, &census(30.0, &[]));
    assert_eq!(roster.report(GEN, 31.0).count, Some(0));
}

#[test]
fn count_only_roll_call_gives_a_number_and_an_unmatched_end_breaks_it() {
    let mut roster = Roster::default();
    roster.observe(GEN, &start(Ns::Task, "b1", Class::Shell, 10.0));
    roster.observe(GEN, &census(20.0, &[(Class::Shell, None), (Class::Monitor, None)]));
    let r = roster.report(GEN, 21.0);
    assert_eq!((r.presence, r.count, r.tasks.len()), (Presence::Present, Some(2), 0));
    roster.observe(GEN, &start(Ns::Task, "b3", Class::Shell, 25.0));
    assert_eq!(roster.report(GEN, 26.0).count, Some(3));
    // b1 was retired by the roll call; its end now could belong to either unnamed task.
    roster.observe(GEN, &end(Ns::Task, "b1", 27.0));
    let r = roster.report(GEN, 28.0);
    assert_eq!((r.presence, r.count), (Presence::Present, None), "b3 is still named and alive");
}

#[test]
fn older_generation_events_never_enter_a_newer_one() {
    let mut roster = Roster::default();
    roster.observe(1, &start(Ns::Task, "b1", Class::Shell, 10.0));
    roster.observe(2, &census(20.0, &[]));
    assert_eq!(roster.report(2, 21.0).count, Some(0), "the old generation's task did not carry over");
    roster.observe(1, &start(Ns::Task, "b2", Class::Shell, 22.0));
    assert!(roster.report(2, 23.0).tasks.is_empty(), "a late event of the old generation is dropped");
    assert_eq!(roster.report(1, 23.0).presence, Presence::Unknown, "and the old generation is no longer asked");
}

#[test]
fn hook_payloads_missing_or_half_a_roll_call_are_not_a_census() {
    let stop = |extra: serde_json::Value| {
        let mut p = json!({"hook_event_name": "Stop"});
        p.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        hook_events(&p, 10.0)
    };
    // No list at all is not an empty list.
    assert!(stop(json!({})).is_empty());
    // A list holding an entry that is not an object is half a roster.
    assert!(stop(json!({"background_tasks": [{"type": "shell", "id": "b1"}, "x"]})).is_empty());
    // A list is a census; an entry with no id still counts.
    let ev = stop(json!({"background_tasks": [{"type": "shell", "id": "b1"}, {"type": "monitor"}]}));
    assert_eq!(ev, vec![census(10.0, &[(Class::Shell, Some("b1")), (Class::Monitor, None)])]);
    // A subagent's own stop carries a list scoped to it: only its edge counts.
    let ev = hook_events(&json!({"hook_event_name": "SubagentStop", "agent_id": "a1", "background_tasks": []}), 10.0);
    assert_eq!(ev, vec![Event::End { ns: Ns::Agent, id: "a1".into(), at: 10.0, reason: EndReason::Completed, source: Source::Hook }]);
}

#[test]
fn registry_shell_is_presence_only_and_never_adds_to_the_roster_count() {
    let shell = common::registry(100, "shell", None, -50.0);
    let mut roster = Roster::default();
    roster.observe(GEN, &census(-10.0, &[(Class::Shell, Some("b1")), (Class::Shell, Some("b2"))]));
    let mut inputs = common::base(Some(shell.clone()), None);
    inputs.background = Some(roster.report(GEN, 0.0));
    let snap = evaluate(&inputs);
    assert_eq!((snap.card, snap.background_count), (Card::RunningWithBackground, Some(2)));
    // The roll call says zero but the registry says a shell is alive: presence wins, the number is dropped.
    let mut empty = Roster::default();
    empty.observe(GEN, &census(-10.0, &[]));
    inputs.background = Some(empty.report(GEN, 0.0));
    let snap = evaluate(&inputs);
    assert_eq!((snap.background.value, snap.background_count, snap.card), (Background::Present, None, Card::RunningWithBackground));
    // shell -> busy does not clear the roster.
    let mut inputs = common::base(Some(common::registry(100, "busy", None, -1.0)), None);
    inputs.background = Some(roster.report(GEN, 0.0));
    let snap = evaluate(&inputs);
    assert_eq!((snap.background.value, snap.background_count, snap.card), (Background::Present, Some(2), Card::RunningWithBackground));
}

#[test]
fn unreadable_roster_is_unknown_not_zero() {
    let mut inputs = common::base(Some(common::registry(100, "idle", None, -5.0)), None);
    inputs.background = Some(Roster::default().report(GEN, 0.0));
    let snap = evaluate(&inputs);
    assert_eq!((snap.background.value, snap.background_count), (Background::Unknown, None));
    inputs.background = None;
    assert_eq!(evaluate(&inputs).background.value, Background::Unknown);
}

#[test]
fn full_empty_roll_call_reads_none_and_the_window_stays_ready() {
    let mut roster = Roster::default();
    roster.observe(GEN, &census(-10.0, &[]));
    let mut inputs = common::base(Some(common::registry(100, "idle", None, -5.0)), None);
    inputs.background = Some(roster.report(GEN, 0.0));
    let snap = evaluate(&inputs);
    assert_eq!((snap.background.value, snap.background_count, snap.card), (Background::None, Some(0), Card::IdleReady));
}

fn hook_end(id: &str, at: f64) -> Event {
    Event::End { ns: Ns::Agent, id: id.into(), at, reason: EndReason::Completed, source: Source::Hook }
}

/// Critical 3 (claude-state review): a resumed subagent keeps its id and writes no new start line, so
/// an end stamped before the activation began is the previous activation's, arriving late.
#[test]
fn a_late_end_of_a_previous_subagent_activation_does_not_strike_the_new_one() {
    // Review order: start, stop, start again, then the first run's end line arrives.
    let mut roster = Roster::default();
    roster.observe(GEN, &start(Ns::Agent, "a1", Class::Subagent, 10.0));
    roster.observe(GEN, &hook_end("a1", 15.0));
    roster.observe(GEN, &start(Ns::Agent, "a1", Class::Subagent, 20.0));
    roster.observe(GEN, &end(Ns::Agent, "a1", 16.0));
    let r = roster.report(GEN, 21.0);
    assert_eq!((ids(&r), r.tasks[0].activation, r.presence), (vec!["a1"], 2, Presence::Present));
}

/// The replay after a self-update: the hook log (with the roll call that names a1 again) is read in
/// full before the transcript backlog that still holds the first run's end line.
#[test]
fn replay_with_the_old_end_after_the_roll_call_keeps_a_resumed_subagent_alive() {
    let mut roster = Roster::default();
    for e in [
        start(Ns::Agent, "a1", Class::Subagent, 10.0),
        hook_end("a1", 100.0),
        census(200.0, &[(Class::Subagent, Some("a1"))]),
    ] {
        roster.observe(GEN, &e);
    }
    roster.observe(GEN, &start(Ns::Agent, "a1", Class::Subagent, 10.1));
    roster.observe(GEN, &end(Ns::Agent, "a1", 100.2));
    let r = roster.report(GEN, 201.0);
    assert_eq!((r.presence, r.count, ids(&r)), (Presence::Present, Some(1), vec!["a1"]));
    // A genuine end after the roll call still strikes it.
    roster.observe(GEN, &end(Ns::Agent, "a1", 210.0));
    assert!(roster.report(GEN, 211.0).tasks.is_empty());
}

/// The guard is for subagent ids only: a Bash or Monitor id is never reused, and its end line may be
/// stamped a moment before its start line.
#[test]
fn an_end_before_the_start_still_strikes_a_shell() {
    let mut roster = Roster::default();
    roster.observe(GEN, &start(Ns::Task, "b1", Class::Shell, 10.0));
    roster.observe(GEN, &end(Ns::Task, "b1", 9.0));
    assert!(roster.report(GEN, 11.0).tasks.is_empty());
}

/// Package D finding: every turn end is followed by the stop of an internal subagent whose start was
/// never announced. That stranger must not send a proven count back to unknown.
#[test]
fn a_hook_subagent_stop_for_a_stranger_leaves_a_proven_count_alone() {
    let mut roster = Roster::default();
    roster.observe(GEN, &census(20.0, &[(Class::Shell, Some("b1"))]));
    roster.observe(GEN, &hook_end("internal-1", 21.0));
    let r = roster.report(GEN, 22.0);
    assert_eq!((r.presence, r.count), (Presence::Present, Some(1)));
    // And a late start for that stranger does not revive it.
    roster.observe(GEN, &start(Ns::Agent, "internal-1", Class::Subagent, 20.5));
    assert_eq!(roster.report(GEN, 22.0).count, Some(1));
    // A roll call of nothing still proves zero afterwards.
    roster.observe(GEN, &census(30.0, &[]));
    assert_eq!((roster.report(GEN, 31.0).presence, roster.report(GEN, 31.0).count), (Presence::None, Some(0)));
}

/// Critical 5: an end for an id never seen may be the one unnamed task a count-only roll call counted.
#[test]
fn a_stranger_end_after_a_count_only_roll_call_is_a_gap_for_every_source() {
    for e in [end(Ns::Task, "bX", 15.0), end(Ns::Agent, "aX", 15.0), hook_end("aX", 15.0)] {
        let mut roster = Roster::default();
        roster.observe(GEN, &census(10.0, &[(Class::Shell, None)]));
        assert_eq!(roster.report(GEN, 11.0).presence, Presence::Present);
        roster.observe(GEN, &e);
        let r = roster.report(GEN, 16.0);
        assert_eq!((r.presence, r.count), (Presence::Unknown, None), "{e:?}");
    }
}
