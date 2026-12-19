//! `notify::Notifier`: which spool events become a notification, once, and when it is taken back.
//! Seconds in these tests are offsets from 09:52:50 on 2026-12-12 (epoch 1_797_069_170 s).

mod common;

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI64, Ordering::SeqCst};
use tally_session_send::notify::{Action, Notifier};

const T0_MS: i64 = 1_797_069_170_000;
const HOLD: i64 = 30_000;

fn ms(sec: i64) -> i64 {
    T0_MS + sec * 1000
}

fn stamp(sec: i64) -> String {
    let t = 9 * 3600 + 52 * 60 + 50 + sec;
    format!("2026-12-12T{:02}:{:02}:{:02}Z", t / 3600, t / 60 % 60, t % 60)
}

/// One spool line. `dialog` is (id, kind, confidence, since); None for `session.ended`.
fn line(kind: &str, session: &str, dialog: Option<(&str, &str, &str, i64)>, at: i64) -> String {
    let request = dialog.map_or(String::new(), |(id, k, c, since)| {
        format!(r#","request":{{"id":"{id}","kind":"{k}","confidence":"{c}","since":"{}"}}"#, stamp(since))
    });
    format!(
        r#"{{"v":1,"provider":"claude","kind":"{kind}","at":"{}","session":{{"key":"{session}","project":"voice","directory":"/work/voice","childPid":4242}}{request}}}"#,
        stamp(at)
    )
}

fn confirmed(kind: &str, id: &str, session: &str, since: i64, at: i64) -> String {
    line(kind, session, Some((id, "permission", "confirmed", since)), at)
}

fn append(path: &Path, text: &str) {
    let mut f = std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap();
    f.write_all(text.as_bytes()).unwrap();
}

fn spool(tag: &str) -> PathBuf {
    let p = common::scratch(tag).join("spool.jsonl");
    std::fs::write(&p, "").unwrap();
    p
}

fn posts(a: &[Action]) -> Vec<&str> {
    a.iter().filter_map(|x| if let Action::Post { id, .. } = x { Some(id.as_str()) } else { None }).collect()
}

fn withdraws(a: &[Action]) -> Vec<&str> {
    a.iter().filter_map(|x| if let Action::Withdraw { id } = x { Some(id.as_str()) } else { None }).collect()
}

#[test]
fn same_request_posts_once_and_withdraws_once() {
    let p = spool("once");
    let mut n = Notifier::new(ms(0));
    n.poll(&p, ms(0), HOLD).unwrap();
    for i in 0..3 {
        append(&p, &(confirmed("wait.opened", "a1", "s1", 0, i) + "\n"));
    }
    assert!(posts(&n.poll(&p, ms(10), HOLD).unwrap()).is_empty(), "before the hold");
    let got = n.poll(&p, ms(31), HOLD).unwrap();
    assert_eq!(posts(&got), ["a1"]);
    assert!(n.poll(&p, ms(40), HOLD).unwrap().is_empty(), "no second post");
    append(&p, &(line("wait.resolved", "s1", Some(("a1", "permission", "confirmed", 0)), 50) + "\n"));
    assert_eq!(withdraws(&n.poll(&p, ms(51), HOLD).unwrap()), ["a1"]);
    append(&p, &(confirmed("wait.opened", "a1", "s1", 0, 20) + "\n"));
    assert!(n.poll(&p, ms(90), HOLD).unwrap().is_empty(), "a replayed opened must not bring it back");
}

#[test]
fn suspected_and_unknown_never_post() {
    let p = spool("suspect");
    let mut n = Notifier::new(ms(0));
    n.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &(line("wait.opened", "s1", Some(("u1", "unknown", "suspected", 0)), 0) + "\n"));
    append(&p, &(line("wait.opened", "s1", Some(("u2", "permission", "suspected", 0)), 0) + "\n"));
    append(&p, &(line("wait.opened", "s1", Some(("u3", "unknown", "unknown", 0)), 0) + "\n"));
    // A confirmed request of a kind that is neither a permission nor a question (idle prompt, login) stays quiet.
    append(&p, &(line("wait.opened", "s1", Some(("u4", "unknown", "confirmed", 0)), 0) + "\n"));
    assert!(n.poll(&p, ms(600), HOLD).unwrap().is_empty());
}

#[test]
fn upgrade_to_confirmed_posts() {
    let p = spool("upgrade");
    let mut n = Notifier::new(ms(0));
    n.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &(line("wait.opened", "s1", Some(("g1", "permission", "suspected", 0)), 0) + "\n"));
    assert!(n.poll(&p, ms(60), HOLD).unwrap().is_empty());
    append(&p, &(confirmed("wait.updated", "g1", "s1", 0, 61) + "\n"));
    assert_eq!(posts(&n.poll(&p, ms(62), HOLD).unwrap()), ["g1"]);
    // And back below confirmed: the notification goes.
    append(&p, &(line("wait.updated", "s1", Some(("g1", "permission", "suspected", 0)), 70) + "\n"));
    assert_eq!(withdraws(&n.poll(&p, ms(71), HOLD).unwrap()), ["g1"]);
}

#[test]
fn two_dialogs_in_one_window_post_twice() {
    let p = spool("two");
    let mut n = Notifier::new(ms(0));
    n.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &(confirmed("wait.opened", "d1", "s1", 0, 0) + "\n"));
    append(&p, &(confirmed("wait.opened", "d2", "s1", 5, 5) + "\n"));
    assert_eq!(posts(&n.poll(&p, ms(40), HOLD).unwrap()), ["d1", "d2"]);
}

#[test]
fn session_end_withdraws_everything_of_that_session() {
    let p = spool("end");
    let mut n = Notifier::new(ms(0));
    n.poll(&p, ms(0), HOLD).unwrap();
    for (id, s) in [("e1", "s1"), ("e2", "s1"), ("e3", "s2")] {
        append(&p, &(confirmed("wait.opened", id, s, 0, 0) + "\n"));
    }
    assert_eq!(posts(&n.poll(&p, ms(40), HOLD).unwrap()).len(), 3);
    append(&p, &(line("session.ended", "s1", None, 50) + "\n"));
    assert_eq!(withdraws(&n.poll(&p, ms(51), HOLD).unwrap()), ["e1", "e2"]);
    append(&p, &(line("wait.resolved", "s2", Some(("e3", "permission", "confirmed", 0)), 60) + "\n"));
    assert_eq!(withdraws(&n.poll(&p, ms(61), HOLD).unwrap()), ["e3"]);
}

#[test]
fn hold_filters_short_dialogs() {
    let p = spool("hold");
    let mut n = Notifier::new(ms(0));
    n.poll(&p, ms(0), HOLD).unwrap();
    // 24 seconds (measured 06:10:13 to 06:10:38): answered before the hold, in the same poll as its opening.
    append(&p, &(confirmed("wait.opened", "h24", "s1", 0, 0) + "\n"));
    append(&p, &(line("wait.resolved", "s1", Some(("h24", "permission", "confirmed", 0)), 24) + "\n"));
    assert!(n.poll(&p, ms(25), HOLD).unwrap().is_empty());
    // 81 seconds (01:36:49 to 01:38:10): stood past the hold.
    append(&p, &(confirmed("wait.opened", "h81", "s1", 100, 100) + "\n"));
    assert!(n.poll(&p, ms(124), HOLD).unwrap().is_empty());
    assert_eq!(posts(&n.poll(&p, ms(131), HOLD).unwrap()), ["h81"]);
    // With no hold at all the same short dialog would have posted: the filter is the hold, nothing else.
    append(&p, &(confirmed("wait.opened", "h0", "s1", 200, 200) + "\n"));
    assert_eq!(posts(&n.poll(&p, ms(200), 0).unwrap()), ["h0"]);
}

#[test]
fn rotation_and_half_lines() {
    let p = spool("rotate");
    let mut n = Notifier::new(ms(100));
    n.poll(&p, ms(100), HOLD).unwrap();
    // A line cut in half waits for its newline, then counts once.
    let whole = confirmed("wait.opened", "r1", "s1", 100, 100);
    let (head, tail) = whole.split_at(40);
    append(&p, head);
    assert!(n.poll(&p, ms(200), HOLD).unwrap().is_empty());
    append(&p, &format!("{tail}\n"));
    assert_eq!(posts(&n.poll(&p, ms(200), HOLD).unwrap()), ["r1"]);
    // Rotation: a new file (new inode) holding an event from before this notifier started and one after.
    let fresh = p.with_file_name("spool.new");
    std::fs::write(&fresh, confirmed("wait.opened", "old", "s9", 5, 5) + "\n" + &confirmed("wait.opened", "new", "s9", 150, 150) + "\n").unwrap();
    std::fs::rename(&fresh, &p).unwrap();
    assert_eq!(posts(&n.poll(&p, ms(300), HOLD).unwrap()), ["new"]);
}

#[test]
fn restart_rebuilds_open_dialogs_from_the_tail() {
    let p = spool("restart");
    append(&p, &(confirmed("wait.opened", "k1", "s1", 0, 0) + "\n"));
    append(&p, &(confirmed("wait.opened", "k2", "s1", 0, 0) + "\n"));
    append(&p, &(line("wait.resolved", "s1", Some(("k2", "permission", "confirmed", 0)), 20) + "\n"));
    let mut n = Notifier::new(ms(500));
    let first = n.poll(&p, ms(500), HOLD).unwrap();
    assert_eq!(posts(&first), ["k1"], "the one still open is announced again, the resolved one is not");
    append(&p, &(line("wait.resolved", "s1", Some(("k1", "permission", "confirmed", 0)), 510) + "\n"));
    assert_eq!(withdraws(&n.poll(&p, ms(511), HOLD).unwrap()), ["k1"]);
}

#[test]
fn login_and_done_never_post() {
    let p = spool("login");
    let mut n = Notifier::new(ms(0));
    n.poll(&p, ms(0), HOLD).unwrap();
    let auth = r#"{"v":1,"provider":"claude","kind":"wait.opened","at":"2026-12-12T09:52:50Z","session":{"key":"s1"},"request":{"id":"x1","kind":"unknown","confidence":"suspected","since":"2026-12-12T09:52:50Z","noticeType":"auth_success"}}"#;
    append(&p, &format!("{auth}\n"));
    append(&p, &(line("session.ended", "s1", None, 5) + "\n"));
    append(&p, "not json at all\n");
    assert!(n.poll(&p, ms(600), HOLD).unwrap().is_empty());
    assert_eq!(n.skipped, 1);
}

#[test]
fn cross_provider_and_cross_session_events_cannot_clear_a_wait() {
    let path = spool("binding");
    let mut n = Notifier::new(ms(0));
    append(&path, &(confirmed("wait.opened", "dialog", "s1", 0, 0) + "\n"));
    append(&path, &(confirmed("wait.resolved", "dialog", "s1", 0, 1).replace("claude", "codex") + "\n"));
    append(&path, &(confirmed("wait.resolved", "dialog", "s2", 0, 2) + "\n"));
    append(&path, &(line("session.ended", "s1", None, 3).replace("claude", "other") + "\n"));
    append(&path, &(line("wait.updated", "s1", Some(("dialog", "question", "confirmed", 0)), 4) + "\n"));
    let ready = n.poll(&path, ms(31), HOLD).unwrap();
    assert!(matches!(&ready[..], [Action::Post { kind, .. }] if kind == "question"));
    append(&path, &(confirmed("wait.resolved", "dialog", "s1", 0, 32) + "\n"));
    assert_eq!(withdraws(&n.poll(&path, ms(32), HOLD).unwrap()), ["dialog"]);
}

#[test]
fn only_registered_providers_can_report_a_confirmed_wait() {
    for provider in ["claude", "codex", "future", ""] {
        let path = spool("adapter");
        let mut n = Notifier::new(ms(0));
        let event = |kind: &str| confirmed(kind, "test", "session", 0, 0)
            .replace("\"provider\":\"claude\"", &format!("\"provider\":\"{provider}\"")) + "\n";
        append(&path, &event("wait.opened"));
        let ready = matches!(provider, "claude" | "codex");
        assert_eq!(posts(&n.poll(&path, ms(31), HOLD).unwrap()).len(), usize::from(ready));
        append(&path, &event("wait.resolved"));
        assert_eq!(withdraws(&n.poll(&path, ms(32), HOLD).unwrap()).len(), usize::from(ready));
    }
}

#[test]
fn a_real_spool_line_posts() {
    // Verbatim from ~/.tally/events/spool.jsonl (seq 80970), key order and all.
    let real = r#"{"v":1,"request":{"kind":"permission","confidence":"confirmed","id":"c17c36a4fc3f3651","since":"2026-12-12T09:52:50.511Z","noticeType":"permission_prompt"},"provider":"claude","seq":80970,"session":{"project":"voice","supervisorStartedAt":1797045163882797,"transcriptSessionId":"d2376dd4-180c-4f16-9584-9906de897a2b","directory":"\/Users\/albertliu\/workspace\/jetto\/voice","key":"claude:8357:1797045163882797","childPid":8378,"account":"claude:.claude4","supervisorPid":8357},"at":"2026-12-12T09:52:50.596Z","idempotencyKey":"ae403ac959e0bad3","kind":"wait.opened"}"#;
    let p = spool("real");
    append(&p, &format!("{real}\n"));
    let mut n = Notifier::new(ms(0));
    let got = n.poll(&p, T0_MS + 511 + 30_000, HOLD).unwrap();
    assert_eq!(
        got,
        [Action::Post {
            id: "c17c36a4fc3f3651".into(),
            kind: "permission".into(),
            project: Some("voice".into()),
            directory: Some("/Users/albertliu/workspace/jetto/voice".into()),
            child_pid: Some(8378),
        }]
    );
    assert!(Notifier::new(ms(0)).poll(&p, T0_MS + 511 + 29_999, HOLD).unwrap().is_empty(), "one millisecond short of the hold");
}

// A request whose supervisor is gone can not be waiting for anyone. The spool line names the supervisor
// (pid 4242, started at 1000 us); each test owns one probe so they do not share a clock.
static START_GONE: AtomicI64 = AtomicI64::new(1000);
static START_DIES: AtomicI64 = AtomicI64::new(1000);
static START_REUSED: AtomicI64 = AtomicI64::new(1000);
const NO_PROCESS: i64 = -1;

fn probe(cell: &AtomicI64) -> Option<i64> {
    Some(cell.load(SeqCst)).filter(|s| *s != NO_PROCESS)
}

/// A confirmed line that carries its supervisor, as the spool writes it.
fn supervised(kind: &str, id: &str, at: i64) -> String {
    confirmed(kind, id, "s1", 0, at).replace(r#""childPid":4242}"#, r#""childPid":4242,"supervisorPid":4242,"supervisorStartedAt":1000}"#) + "\n"
}

#[test]
fn a_dead_supervisor_never_posts() {
    START_GONE.store(NO_PROCESS, SeqCst);
    let p = spool("gone");
    let mut n = Notifier::new(ms(0)).with_start(|pid| (pid == 4242).then(|| probe(&START_GONE)).flatten());
    n.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &supervised("wait.opened", "g1", 0));
    let got = n.poll(&p, ms(31), HOLD).unwrap();
    assert!(posts(&got).is_empty(), "never a post");
    assert_eq!(withdraws(&got), ["g1"], "one withdraw, in case an earlier instance already posted it");
    assert_eq!(n.poll(&p, ms(90), HOLD).unwrap(), vec![], "and a replayed opened does not bring it back");
}

static START_RESTART: AtomicI64 = AtomicI64::new(1000);

#[test]
fn a_restarted_notifier_withdraws_what_the_earlier_one_posted() {
    START_RESTART.store(1000, SeqCst);
    let p = spool("restartdead");
    let mut a = Notifier::new(ms(0)).with_start(|pid| (pid == 4242).then(|| probe(&START_RESTART)).flatten());
    a.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &supervised("wait.opened", "x1", 0));
    assert_eq!(posts(&a.poll(&p, ms(31), HOLD).unwrap()), ["x1"]);
    // The app restarts while the supervisor is gone: the new instance rebuilds x1 from the spool, never having posted it.
    START_RESTART.store(NO_PROCESS, SeqCst);
    let mut b = Notifier::new(ms(40)).with_start(|pid| (pid == 4242).then(|| probe(&START_RESTART)).flatten());
    let got = b.poll(&p, ms(41), HOLD).unwrap();
    assert!(posts(&got).is_empty());
    assert_eq!(withdraws(&got), ["x1"]);
    assert_eq!(b.poll(&p, ms(50), HOLD).unwrap(), vec![]);
}

#[test]
fn a_supervisor_that_dies_after_the_post_takes_it_back() {
    START_DIES.store(1000, SeqCst);
    let p = spool("dies");
    let mut n = Notifier::new(ms(0)).with_start(|pid| (pid == 4242).then(|| probe(&START_DIES)).flatten());
    n.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &supervised("wait.opened", "d1", 0));
    assert_eq!(posts(&n.poll(&p, ms(31), HOLD).unwrap()), ["d1"]);
    START_DIES.store(NO_PROCESS, SeqCst);
    assert_eq!(withdraws(&n.poll(&p, ms(33), HOLD).unwrap()), ["d1"]);
    assert_eq!(n.poll(&p, ms(40), HOLD).unwrap(), vec![], "once");
}

#[test]
fn a_reused_pid_with_another_start_time_takes_it_back() {
    START_REUSED.store(1000, SeqCst);
    let p = spool("reused");
    let mut n = Notifier::new(ms(0)).with_start(|pid| (pid == 4242).then(|| probe(&START_REUSED)).flatten());
    n.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &supervised("wait.opened", "r1", 0));
    assert_eq!(posts(&n.poll(&p, ms(31), HOLD).unwrap()), ["r1"]);
    START_REUSED.store(2000, SeqCst);
    assert_eq!(withdraws(&n.poll(&p, ms(33), HOLD).unwrap()), ["r1"]);
}

#[test]
fn a_line_without_supervisor_fields_is_taken_as_alive() {
    let p = spool("nofields");
    let mut n = Notifier::new(ms(0)).with_start(|_| None);
    n.poll(&p, ms(0), HOLD).unwrap();
    append(&p, &(confirmed("wait.opened", "f1", "s1", 0, 0) + "\n"));
    assert_eq!(posts(&n.poll(&p, ms(31), HOLD).unwrap()), ["f1"]);
}
