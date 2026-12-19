//! Idle sleep verdict: the frozen truth table, exact age boundaries, and every evidence item removed
//! one at a time from every positive window. The expected values are the survey's own classes and
//! hand-written reasons, never recomputed by the code under test.
use claude_state::*;

const NOW: &str = "2026-12-07T13:00:00Z"; // 21:00 Taipei, the survey's frozen clock
const HOUR: f64 = 3600.0;

fn at(ts: &str) -> f64 {
    parse_timestamp(ts).unwrap()
}

fn window(now: f64) -> WindowFacts {
    WindowFacts {
        observed_at: now - 1.0,
        child_pid: 4242,
        proc_start: Some("1700000000000000".into()),
        conversation_id: Some("sid-1".into()),
        window_generation: 3,
        conversation_generation: 3,
        foreground: Foreground::Idle,
        background: Background::None,
        background_count: Some(0),
        card: Card::IdleReady,
        waiting_on_person: false,
        dialog_possible: false,
    }
}

/// A window that is idle in every way the survey did not record (SYNTHETIC gate inputs), last talked to at `last`.
fn all_clear(last: f64) -> IdleSleepInput {
    let now = at(NOW);
    IdleSleepInput {
        now,
        policy: Policy { enabled: true, line_hours: 12.0, main_hours: 24.0, exclude_pm: true },
        window_class: WindowClass::Line,
        pm_window: Gate::Clear,
        child_pid: Some(4242),
        child_start: Some("1700000000000000".into()),
        session_id: Some("sid-1".into()),
        identity: Gate::Clear,
        conversation_at: Some(last),
        transcript_readable: true,
        transcript_quiet: true,
        transcript_modified_at: Some(last),
        window: Some(window(now)),
        descendants: Gate::Clear,
        keyboard: Gate::Clear,
        draft: Gate::Clear,
        pending_action: Gate::Clear,
    }
}

fn table() -> Vec<(String, f64, String)> {
    let text = std::fs::read_to_string(format!("{}/tests/fixtures/idle_sleep/truth_table.tsv", env!("CARGO_MANIFEST_DIR"))).unwrap();
    text.lines()
        .filter(|l| !l.starts_with('#') && !l.starts_with("label\t"))
        .map(|l| {
            let c: Vec<&str> = l.split('\t').collect();
            (c[0].to_string(), at(c[1]), c[2].to_string())
        })
        .collect()
}

fn positives() -> Vec<(String, f64)> {
    table().into_iter().filter(|(_, _, e)| e == "sleep" || e == "observe-sleep").map(|(l, t, _)| (l, t)).collect()
}

#[test]
fn truth_table_20_sleep_11_stay() {
    let rows = table();
    let (mut sleep, mut stay) = (0, 0);
    for (label, last, expected) in &rows {
        let v = evaluate_idle_sleep(&all_clear(*last));
        match expected.as_str() {
            "sleep" => {
                sleep += 1;
                assert!(v.is_eligible(), "{label}: {v:?}");
            }
            "stay" => {
                stay += 1;
                assert_eq!(v, Verdict::Refused(Reason::AgeBelowThreshold), "{label}");
            }
            _ => {}
        }
    }
    assert_eq!((sleep, stay), (20, 11));
}

#[test]
fn the_three_observation_rows() {
    let rows = table();
    let get = |l: &str| rows.iter().find(|(label, ..)| label == l).unwrap().1;
    // p08-line14: 04:22 to 21:00 is over 12 hours, so a full gate set sleeps it...
    assert!(evaluate_idle_sleep(&all_clear(get("p08-line14"))).is_eligible());
    // ...and without that evidence it does not (the survey asked for "another full set of gates").
    let mut i = all_clear(get("p08-line14"));
    i.keyboard = Gate::Unknown;
    assert_eq!(evaluate_idle_sleep(&i), Verdict::Deferred(Reason::Keyboard));
    // p08-line16 (09:05, 11h55m) and p06-line12 (10:29) are under the 12 hour bar.
    for label in ["p08-line16", "p06-line12"] {
        assert_eq!(evaluate_idle_sleep(&all_clear(get(label))), Verdict::Refused(Reason::AgeBelowThreshold), "{label}");
    }
}

#[test]
fn exact_age_boundaries() {
    let now = at(NOW);
    // Minute-level clock: 12h00m sleeps, 11h59m does not (line); 24h00m / 23h59m (main).
    assert!(evaluate_idle_sleep(&all_clear(now - 12.0 * HOUR)).is_eligible());
    assert_eq!(evaluate_idle_sleep(&all_clear(now - 12.0 * HOUR + 60.0)), Verdict::Refused(Reason::AgeBelowThreshold));
    let main = |age: f64| IdleSleepInput { window_class: WindowClass::Main, ..all_clear(now - age) };
    assert!(evaluate_idle_sleep(&main(24.0 * HOUR)).is_eligible());
    assert_eq!(evaluate_idle_sleep(&main(24.0 * HOUR - 60.0)), Verdict::Refused(Reason::AgeBelowThreshold));
    // A main window with 13 hours of age is below ITS bar even though a line would sleep.
    assert_eq!(evaluate_idle_sleep(&main(13.0 * HOUR)), Verdict::Refused(Reason::AgeBelowThreshold));
}

type Removal = (&'static str, fn(&mut IdleSleepInput), Verdict);

fn removals() -> Vec<Removal> {
    use Verdict::{Deferred as D, Refused as R};
    vec![
        ("policy disabled", |i| i.policy.enabled = false, R(Reason::Disabled)),
        ("is the PM window", |i| i.pm_window = Gate::Blocked, R(Reason::PmWindow)),
        ("PM status unknown", |i| i.pm_window = Gate::Unknown, D(Reason::PmWindow)),
        ("class unresolved", |i| i.window_class = WindowClass::Unresolved, D(Reason::WindowClass)),
        ("no child pid", |i| i.child_pid = None, D(Reason::Identity)),
        ("no child start", |i| i.child_start = None, D(Reason::Identity)),
        ("no session id", |i| i.session_id = None, D(Reason::Identity)),
        ("identity unverified", |i| i.identity = Gate::Unknown, D(Reason::Identity)),
        ("identity mismatch", |i| i.identity = Gate::Blocked, R(Reason::Identity)),
        ("no conversation instant", |i| i.conversation_at = None, D(Reason::ConversationClock)),
        ("conversation in the future", |i| i.conversation_at = Some(i.now + 1.0), D(Reason::ClockInFuture)),
        ("conversation just now", |i| i.conversation_at = Some(i.now - 60.0), R(Reason::AgeBelowThreshold)),
        ("transcript unreadable", |i| i.transcript_readable = false, D(Reason::TranscriptUnreadable)),
        ("transcript not quiet", |i| i.transcript_quiet = false, R(Reason::NotQuiet)),
        ("no window verdict", |i| i.window = None, D(Reason::NoWindowVerdict)),
        ("verdict too old", |i| i.window.as_mut().unwrap().observed_at = i.now - VERDICT_MAX_AGE - 1.0, D(Reason::StaleWindowVerdict)),
        ("verdict of another child", |i| i.window.as_mut().unwrap().child_pid = 1, D(Reason::VerdictOfAnotherWindow)),
        ("verdict of another start", |i| i.window.as_mut().unwrap().proc_start = Some("1".into()), D(Reason::VerdictOfAnotherWindow)),
        ("verdict without a start", |i| i.window.as_mut().unwrap().proc_start = None, D(Reason::VerdictOfAnotherWindow)),
        ("verdict of another conversation", |i| i.window.as_mut().unwrap().conversation_id = Some("sid-2".into()), D(Reason::VerdictOfAnotherWindow)),
        ("foreground running", |i| i.window.as_mut().unwrap().foreground = Foreground::Running, R(Reason::ForegroundRunning)),
        ("foreground unknown", |i| i.window.as_mut().unwrap().foreground = Foreground::Unknown, D(Reason::ForegroundUnknown)),
        ("background present", |i| i.window.as_mut().unwrap().background = Background::Present, R(Reason::BackgroundPresent)),
        ("background unknown", |i| i.window.as_mut().unwrap().background = Background::Unknown, D(Reason::BackgroundUnknown)),
        ("background zero without a number", |i| i.window.as_mut().unwrap().background_count = None, D(Reason::BackgroundUnknown)),
        ("background zero with another number", |i| i.window.as_mut().unwrap().background_count = Some(2), D(Reason::BackgroundUnknown)),
        ("waiting on a person", |i| i.window.as_mut().unwrap().waiting_on_person = true, R(Reason::WaitingOnPerson)),
        ("dialog possible", |i| i.window.as_mut().unwrap().dialog_possible = true, D(Reason::DialogPossible)),
        ("card not idle", |i| i.window.as_mut().unwrap().card = Card::LoginFailed, D(Reason::CardNotIdle)),
        ("descendants busy", |i| i.descendants = Gate::Blocked, R(Reason::Descendants)),
        ("descendants unknown", |i| i.descendants = Gate::Unknown, D(Reason::Descendants)),
        ("key pressed lately", |i| i.keyboard = Gate::Blocked, R(Reason::Keyboard)),
        ("keyboard unknown", |i| i.keyboard = Gate::Unknown, D(Reason::Keyboard)),
        ("draft present", |i| i.draft = Gate::Blocked, R(Reason::Draft)),
        ("draft unknown", |i| i.draft = Gate::Unknown, D(Reason::Draft)),
        ("action pending", |i| i.pending_action = Gate::Blocked, R(Reason::PendingAction)),
        ("pending unknown", |i| i.pending_action = Gate::Unknown, D(Reason::PendingAction)),
    ]
}

/// Taking away any one item of evidence, from any of the 21 windows that sleep, turns the verdict into a refusal.
#[test]
fn removing_any_one_evidence_item_flips_every_positive() {
    let positives = positives();
    assert_eq!(positives.len(), 21, "the 20 sleepers and p08-line14 with a full gate set");
    let mut cases = 0;
    for (label, last) in &positives {
        assert!(evaluate_idle_sleep(&all_clear(*last)).is_eligible(), "{label} must sleep before anything is removed");
        for (what, remove, expected) in removals() {
            let mut input = all_clear(*last);
            remove(&mut input);
            assert_eq!(evaluate_idle_sleep(&input), expected, "{label}: {what}");
            cases += 1;
        }
    }
    assert_eq!(cases, 21 * removals().len());
}

/// The file's modification time is not an input to any gate: injections move it without a conversation.
#[test]
fn transcript_modification_time_never_stands_for_the_conversation() {
    let now = at(NOW);
    let old = now - 40.0 * HOUR;
    // Touched a minute ago (a resume, a model switch) but nobody has talked for 40 hours: it sleeps.
    let mut touched = all_clear(old);
    touched.transcript_modified_at = Some(now - 60.0);
    assert!(evaluate_idle_sleep(&touched).is_eligible());
    // Untouched for 40 hours but somebody talked a minute ago: it stays.
    let mut untouched = all_clear(now - 60.0);
    untouched.transcript_modified_at = Some(old);
    assert_eq!(evaluate_idle_sleep(&untouched), Verdict::Refused(Reason::AgeBelowThreshold));
}

/// "No roll call yet" reads as unknown, never as zero.
#[test]
fn no_roll_call_is_not_zero() {
    let old = at(NOW) - 40.0 * HOUR;
    for (background, count) in [(Background::Unknown, None), (Background::None, None), (Background::Unknown, Some(0))] {
        let mut i = all_clear(old);
        let w = i.window.as_mut().unwrap();
        (w.background, w.background_count) = (background, count);
        assert_eq!(evaluate_idle_sleep(&i), Verdict::Deferred(Reason::BackgroundUnknown), "{background:?} {count:?}");
    }
}

/// The PM exclusion is a policy: with it off, a PM window is judged like any other, and an unknown
/// answer to "is this the PM window" only defers while the exclusion is on.
#[test]
fn the_pm_exclusion_follows_the_policy() {
    let old = at(NOW) - 40.0 * HOUR;
    let mut i = all_clear(old);
    i.pm_window = Gate::Blocked;
    i.policy.exclude_pm = false;
    assert!(evaluate_idle_sleep(&i).is_eligible());
    i.pm_window = Gate::Unknown;
    assert!(evaluate_idle_sleep(&i).is_eligible());
    i.policy.exclude_pm = true;
    assert_eq!(evaluate_idle_sleep(&i), Verdict::Deferred(Reason::PmWindow));
}

#[test]
fn the_token_names_the_window_and_changes_with_it() {
    let old = at(NOW) - 40.0 * HOUR;
    let Verdict::Eligible(a) = evaluate_idle_sleep(&all_clear(old)) else { panic!("sleeps") };
    assert_eq!((a.child_pid, a.child_start.as_str(), a.session_id.as_str()), (4242, "1700000000000000", "sid-1"));
    let mut next = all_clear(old);
    next.window.as_mut().unwrap().conversation_generation = 4;
    let Verdict::Eligible(b) = evaluate_idle_sleep(&next) else { panic!("sleeps") };
    assert_ne!(a, b, "a conversation generation that moved is another token");
    assert_eq!(a, match evaluate_idle_sleep(&all_clear(old)) { Verdict::Eligible(t) => t, _ => panic!() });
}

#[test]
fn reason_codes_are_distinct_and_stable() {
    let all = [
        Reason::Disabled, Reason::PmWindow, Reason::WindowClass, Reason::Identity, Reason::ConversationClock,
        Reason::ClockInFuture, Reason::AgeBelowThreshold, Reason::TranscriptUnreadable, Reason::NotQuiet,
        Reason::NoWindowVerdict, Reason::StaleWindowVerdict, Reason::VerdictOfAnotherWindow,
        Reason::ForegroundRunning, Reason::ForegroundUnknown, Reason::BackgroundPresent, Reason::BackgroundUnknown,
        Reason::WaitingOnPerson, Reason::DialogPossible, Reason::CardNotIdle, Reason::Descendants, Reason::Keyboard,
        Reason::Draft, Reason::PendingAction,
    ];
    let codes: std::collections::BTreeSet<&str> = all.iter().map(|r| r.code()).collect();
    assert_eq!(codes.len(), all.len());
    assert_eq!(Reason::AgeBelowThreshold.code(), "age_below_threshold");
}
