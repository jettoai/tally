//! The write protocol of the snapshot on a real disk (scratch directory, never `~/.tally`): what is
//! refused, what a failed step leaves behind, the order of the durable steps and the limits.
//! Crash and race behaviour with real processes is in handoff_crash.rs and handoff_race.rs.
mod common;
use common::scratch;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::AsRawFd;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tally_terminal_host::handoff::store::Step;
use tally_terminal_host::handoff::*;
use tally_terminal_host::recovery::Proc;
use tally_terminal_host::restart_request::{Kind, KEEP_MS};

const NOW: u64 = 1_800_000_000_000;
const ID: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";

fn tally() -> PathBuf {
    scratch("handoff").join(".tally")
}
/// A made store. The setup lock gets 20 s: it is not what these tests measure, and a host that stalls a
/// file system call for a quarter of a second must not fail them.
fn made(t: &std::path::Path) -> Store {
    let setup = Store::open(t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() });
    assert_eq!(setup.create("gen-1"), Ok(true));
    Store::open(t)
}
fn req(id: &str, epoch: u64) -> NewRequest {
    NewRequest { id: id.into(), source: "shell".into(), scope: Scope::Conversation { key: ConvKey::new("claude", "/work/a", ID) }, kind: Kind::Switch, target: "B".into(), source_epoch_ms: epoch, owner: None }
}
fn submit(s: &Store, id: &str, epoch: u64) -> Result<Submitted, Error> {
    s.transact(NOW, Intake::Accept, |snap| snap.submit(req(id, epoch), NOW))
}
fn bytes(s: &Store) -> Vec<u8> {
    std::fs::read(s.file()).unwrap()
}
fn temp_files(s: &Store) -> Vec<String> {
    std::fs::read_dir(s.dir()).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.starts_with(".handoff-tmp-")).collect()
}

#[test]
fn a_missing_snapshot_is_refused_and_not_made_up() {
    let t = tally();
    let s = Store::open(&t);
    assert_eq!(submit(&s, "r1", NOW), Err(Error::Missing));
    assert_eq!(s.read().err(), Some(Error::Missing));
    assert!(!s.file().exists(), "a refused operation creates nothing");
    assert_eq!(s.create("g"), Ok(true));
    assert_eq!(s.create("g2"), Ok(false), "creating again changes nothing");
    assert_eq!(s.read().unwrap().header.home_generation, "g");
}

#[test]
fn unreadable_unknown_and_corrupt_snapshots_are_each_refused_unchanged() {
    let t = tally();
    let s = made(&t);
    let good = String::from_utf8(bytes(&s)).unwrap();
    type Check = fn(&Error) -> bool;
    let cases: Vec<(&str, Vec<u8>, Check)> = vec![
        ("garbage", b"not json".to_vec(), |e| matches!(e, Error::Corrupt(_))),
        ("empty file", vec![], |e| matches!(e, Error::Corrupt(_))),
        ("unknown version", good.replace("\"schema\":1", "\"schema\":99").into_bytes(), |e| *e == Error::UnknownVersion(99)),
        ("wrong shape", br#"{"header":{"schema":1}}"#.to_vec(), |e| matches!(e, Error::Corrupt(_))),
    ];
    for (name, content, is) in cases {
        std::fs::write(s.file(), &content).unwrap();
        let err = submit(&s, "r1", NOW).unwrap_err();
        assert!(is(&err), "{name}: {err:?}");
        assert_eq!(std::fs::read(s.file()).unwrap(), content, "{name}: the refused file is left exactly as it was");
    }
    std::fs::remove_file(s.file()).unwrap();
    std::fs::create_dir(s.file()).unwrap();
    assert!(matches!(s.read(), Err(Error::Unreadable(_))), "a file that cannot be read is not 'no snapshot'");
}

#[test]
fn the_store_is_private() {
    let s = made(&tally());
    let mode = |p: &std::path::Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(s.dir()), 0o700);
    assert_eq!(mode(&s.file()), 0o600);
    assert_eq!(mode(&s.dir().join("handoff.lock")), 0o600);
}

#[test]
fn a_refusal_or_a_no_op_writes_nothing() {
    let s = made(&tally());
    submit(&s, "r1", NOW).unwrap();
    let (before, rev) = (bytes(&s), s.read().unwrap().header.revision);
    let refused = s.transact(NOW, Intake::Accept, |snap| {
        snap.submit(req("r2", NOW + 1), NOW)?;
        Err::<(), _>(Refusal::BadPhase)
    });
    assert_eq!(refused, Err(Error::Refused(Refusal::BadPhase)));
    assert_eq!(bytes(&s), before, "a half-applied change is thrown away");
    assert!(matches!(submit(&s, "r1", NOW), Ok(Submitted::Duplicate { .. })));
    assert_eq!(bytes(&s), before, "a resend is answered from the file and writes nothing");
    assert_eq!(s.read().unwrap().header.revision, rev);
    submit(&s, "r3", NOW + 5).unwrap();
    assert_eq!(s.read().unwrap().header.revision, rev + 1, "one commit, one revision");
}

#[test]
fn the_durable_steps_run_in_the_order_the_design_gives() {
    let trace: Arc<Mutex<Vec<(Step, bool)>>> = Arc::default();
    let t2 = trace.clone();
    let s = Store::open(&tally()).with_hook(Arc::new(move |st| {
        t2.lock().unwrap().push((st.step, st.after));
        Ok(())
    }));
    s.create("g").unwrap();
    trace.lock().unwrap().clear();
    submit(&s, "r1", NOW).unwrap();
    let got = trace.lock().unwrap().clone();
    let want = vec![(Step::Lock, false), (Step::Lock, true), (Step::Write1, false), (Step::Write1, true), (Step::Write2, false), (Step::Write2, true), (Step::SyncFile, false), (Step::SyncFile, true), (Step::Rename, false), (Step::Rename, true), (Step::SyncDir, false), (Step::SyncDir, true)];
    assert_eq!(got, want, "lock, write whole, fsync file, rename, fsync directory: success only after the last");
}

#[test]
fn a_full_disk_leaves_the_old_version_and_no_temp_file() {
    let fail_at = Arc::new(Mutex::new(None::<Step>));
    let f2 = fail_at.clone();
    let s = Store::open(&tally()).with_hook(Arc::new(move |st| match *f2.lock().unwrap() {
        Some(step) if step == st.step && !st.after => Err(std::io::Error::from_raw_os_error(libc::ENOSPC)),
        _ => Ok(()),
    }));
    s.create("g").unwrap();
    submit(&s, "r1", NOW).unwrap();
    let before = bytes(&s);
    for step in [Step::Write1, Step::Write2, Step::SyncFile, Step::Rename] {
        *fail_at.lock().unwrap() = Some(step);
        assert!(matches!(submit(&s, "r2", NOW + 1), Err(Error::Io(_))), "{step:?}");
        assert_eq!(bytes(&s), before, "{step:?}: the previous version is whole");
        assert!(temp_files(&s).is_empty(), "{step:?}: the half-written file is removed");
    }
    *fail_at.lock().unwrap() = None;
    assert!(matches!(submit(&s, "r2", NOW + 1), Ok(Submitted::New { .. })), "and the store works again once there is room");
}

#[test]
fn a_failed_directory_sync_is_unconfirmed_and_a_resend_or_resync_settles_it() {
    let fail = Arc::new(Mutex::new(false));
    let f2 = fail.clone();
    let s = Store::open(&tally()).with_hook(Arc::new(move |st| if *f2.lock().unwrap() && st.step == Step::SyncDir && !st.after { Err(std::io::Error::from_raw_os_error(libc::EIO)) } else { Ok(()) }));
    s.create("g").unwrap();
    *fail.lock().unwrap() = true;
    assert!(matches!(submit(&s, "r1", NOW), Err(Error::Unconfirmed(_))), "success is never reported before the directory is synced");
    *fail.lock().unwrap() = false;
    assert!(s.read().unwrap().requests.contains_key("r1"), "the replaced file is visible");
    assert!(matches!(submit(&s, "r1", NOW), Ok(Submitted::Duplicate { .. })), "the same request id finds its own earlier write");
    assert_eq!(s.resync(), Ok(s.read().unwrap().header.revision));
}

#[test]
fn a_held_lock_gives_busy_after_the_deadline_and_nothing_else() {
    let t = tally();
    let s = made(&t).with_limits(Limits { lock_deadline: Duration::from_millis(40), ..Limits::default() });
    let holder = std::fs::OpenOptions::new().write(true).open(s.dir().join("handoff.lock")).unwrap();
    // SAFETY: flock on a descriptor this test owns.
    assert_eq!(unsafe { libc::flock(holder.as_raw_fd(), libc::LOCK_EX) }, 0);
    let before = bytes(&s);
    let started = Instant::now();
    assert_eq!(submit(&s, "r1", NOW), Err(Error::Busy));
    assert!(started.elapsed() >= Duration::from_millis(40) && started.elapsed() < Duration::from_secs(2));
    assert_eq!(bytes(&s), before);
    drop(holder);
    assert!(submit(&s, "r1", NOW).is_ok(), "released by the holder closing it");
}

#[test]
fn a_dead_writers_temp_file_is_removed_under_the_lock() {
    let s = made(&tally());
    std::fs::write(s.dir().join(".handoff-tmp-4242-deadbeef"), b"half a snapshot").unwrap();
    submit(&s, "r1", NOW).unwrap();
    assert!(temp_files(&s).is_empty());
}

#[test]
fn past_the_soft_limit_finished_detail_goes_and_open_work_and_evidence_stay() {
    let s = made(&tally());
    let mut snap = s.read().unwrap();
    // 20,000 served requests: about 9 MB of finished detail, above the 8 MiB hard limit on its own.
    for i in 0..20_000u64 {
        let id = format!("served-{i:06}");
        let seq = snap.header.next_seq;
        snap.header.next_seq += 1;
        let r = Request { id: id.clone(), seq, source: "shell".into(), scope: Scope::Conversation { key: ConvKey::new("claude", "/work/a", ID) }, kind: Kind::Switch, target: "B".into(), source_epoch_ms: NOW - 1_000 + i % 7, submitted_ms: NOW, owner: None, claimant: None, state: ReqState::Applied { attempt: format!("att-{i}") } };
        snap.dedup.seen.insert(id.clone(), Seen { seq, state: SeenState::Served, scope_kind: scope_kind(&r.scope, r.kind), source_epoch_ms: r.source_epoch_ms, ms: NOW });
        snap.requests.insert(id, r);
    }
    std::fs::write(s.file(), serde_json::to_vec(&snap).unwrap()).unwrap();
    assert!(bytes(&s).len() > 8 << 20);
    assert!(matches!(submit(&s, "open-1", NOW + 10), Ok(Submitted::New { .. })));
    let after = s.read().unwrap();
    let size = bytes(&s).len();
    assert!(size <= 4 << 20, "compacted under the soft limit: {size} bytes");
    assert_eq!(after.requests["open-1"].state, ReqState::Pending, "open work is never compacted away");
    assert!(after.requests.len() < 20_001);
    assert_eq!(submit(&s, "served-000000", NOW - 1_000), Ok(Submitted::Seen(SeenState::Served)), "a compacted request is still known as served");
}

#[test]
fn evidence_is_kept_for_seven_days_and_not_longer() {
    let s = made(&tally());
    let (young, old) = (NOW - KEEP_MS + 60_000, NOW - KEEP_MS - 60_000);
    let mut snap = s.read().unwrap();
    for (id, ms) in [("young", young), ("old", old)] {
        snap.dedup.seen.insert(id.into(), Seen { seq: 0, state: SeenState::Served, scope_kind: "c:x|switch".into(), source_epoch_ms: ms, ms });
        snap.dedup.floor.insert(format!("c:{id}|switch"), ms);
    }
    std::fs::write(s.file(), serde_json::to_vec(&snap).unwrap()).unwrap();
    submit(&s, "r1", NOW).unwrap();
    let after = s.read().unwrap();
    assert!(after.dedup.seen.contains_key("young") && !after.dedup.seen.contains_key("old"));
    assert!(after.dedup.floor.contains_key("c:young|switch") && !after.dedup.floor.contains_key("c:old|switch"));
}

#[test]
fn a_lock_taken_after_the_deadline_is_released_and_answered_busy() {
    let t = tally();
    let s = made(&t);
    let before = bytes(&s);
    // No time at all: even a free lock is "too late", and it must not stay held.
    let late = Store::open(&t).with_limits(Limits { lock_deadline: Duration::ZERO, ..Limits::default() });
    assert_eq!(submit(&late, "r1", NOW), Err(Error::Busy));
    assert_eq!(bytes(&s), before, "Busy changes nothing");
    assert!(submit(&s, "r1", NOW).is_ok(), "and the lock it briefly held is free again");
}

#[test]
fn waiting_for_a_held_lock_backs_off_from_half_a_millisecond_to_a_cap_of_eight() {
    let t = tally();
    let s = made(&t).with_limits(Limits { lock_deadline: Duration::from_millis(200), ..Limits::default() });
    let holder = std::fs::OpenOptions::new().write(true).open(s.dir().join("handoff.lock")).unwrap();
    // SAFETY: flock on a descriptor this test owns.
    assert_eq!(unsafe { libc::flock(holder.as_raw_fd(), libc::LOCK_EX) }, 0);
    let started = Instant::now();
    assert_eq!(submit(&s, "r1", NOW), Err(Error::Busy));
    let took = started.elapsed();
    let tries = s.last_lock_attempts();
    // The schedule's lower bound is pinned without the clock by `backoff_tests` in src/handoff/store.rs;
    // a real sleep may run long (a loaded machine's timers), which only lowers this count. The upper bound
    // stays: a 200-microsecond poll makes hundreds.
    assert!((2..=80).contains(&tries), "{tries} lock tries in {took:?}");
    assert!(took >= Duration::from_millis(200) && took < Duration::from_millis(260), "the wait ends at the deadline, not after it: {took:?}");
}

/// Everything the snapshot may still need, counted by the same function the store uses.
fn room(s: &Store) -> (usize, usize) {
    let size = bytes(s).len();
    (size, s.read().unwrap().owed_bytes())
}

// Items carry the longest values every field may hold, so what a move really writes is close to what is reserved.
fn max_cwd() -> String {
    format!("/{}", "d".repeat(1023))
}

fn conv_of(i: usize) -> String {
    format!("{:x<128}", format!("conv-{i:05}"))
}

fn key_of(i: usize) -> ConvKey {
    ConvKey::new("claude", &max_cwd(), &conv_of(i))
}

fn move_req(i: usize) -> NewRequest {
    let mut r = req(&format!("req-{i:05}"), NOW + i as u64);
    r.scope = Scope::Conversation { key: key_of(i) };
    r.target = "b".repeat(128);
    r.source = "s".repeat(64);
    r
}

fn attempt_of(i: usize, owner: &Proc) -> NewAttempt {
    NewAttempt { id: format!("att-{i:05}"), request_id: format!("req-{i:05}"), key: key_of(i), source_account: Some("a".repeat(128)), target_account: "b".repeat(128), window: None, exec_generation: 1, owner: owner.clone(), retry_of: None }
}

fn arrival_of(i: usize, child: &Proc) -> Arrival {
    Arrival { account: "b".repeat(128), conversation: conv_of(i), cwd: max_cwd(), child: child.clone(), child_generation: 10 + i as u64, exec_generation: 1, identity_uuid: Some("u".repeat(128)), identity_email: Some("e".repeat(128)), model_confirmed: false }
}

/// Takes in largest-field requests with the real 4/8 MiB limits until the first refusal; its number.
fn fill_until_full(s: &Store) -> usize {
    let mut taken = 0;
    loop {
        match s.transact(NOW, Intake::Accept, |snap| snap.submit(move_req(taken), NOW)) {
            Ok(_) => taken += 1,
            Err(Error::Full { .. }) => return taken,
            Err(e) => panic!("{e:?}"),
        }
        assert!(taken < 5_000, "intake never stopped");
    }
}

/// An attempt costs its map entry (id, quotes, colon, comma) on top of its body: with the longest id the
/// room taken by `prepare` is exactly the room it stops owing, give or take a counter digit.
#[test]
fn a_prepare_with_the_longest_attempt_id_takes_exactly_the_room_it_stops_owing() {
    let s = made(&tally());
    submit_one(&s, 0).unwrap();
    let me = Proc { pid: 1, start: "s1".into() };
    let before = room(&s);
    let mut a = attempt_of(0, &me);
    a.id = "a".repeat(128);
    s.transact(NOW, Intake::Accept, |snap| snap.prepare(a, &|_| true, NOW)).unwrap();
    let after = room(&s);
    assert!(after.0 + after.1 <= before.0 + before.1 + 16, "size + owed went from {} to {}: the entry's own bytes were not counted", before.0 + before.1, after.0 + after.1);
}

/// Finishing is checked too (a Finish that adds state nobody reserved is refused when it would not fit),
/// and finishing is never what is refused when the document is already over: it passes when it owes no more
/// than it did, so a recovery cannot be blocked by the room it is meant to free.
#[test]
fn finishing_may_not_grow_what_is_owed_past_the_limit_and_is_not_refused_when_it_owes_no_more() {
    let s = made(&tally());
    let hard = s.limits.hard;
    let refused = fill_until_full(&s);
    let me = Proc { pid: 1, start: "s1".into() };
    s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(0, &me), &|_| true, NOW)).unwrap();
    let full_at = (0..400usize).find(|i| match s.transact(NOW, Intake::Finish, |snap| snap.set_pin(&key_of(10_000 + *i), "A", None, None, NOW)) {
        Ok(()) => false,
        Err(Error::Full { .. }) => true,
        Err(e) => panic!("{e:?}"),
    });
    assert!(full_at.is_some(), "pins nobody reserved room for were never refused");
    let (size, owed) = room(&s);
    assert!(size + owed <= hard, "{size} + {owed} owed passes {hard} after the refusal");
    // The document is made to owe more than fits (written directly, not through the store).
    let mut snap = s.read().unwrap();
    for i in refused..refused + 40 {
        snap.submit(move_req(i), NOW).unwrap();
    }
    std::fs::write(s.file(), serde_json::to_vec(&snap).unwrap()).unwrap();
    let (size, owed) = room(&s);
    assert!(size + owed > hard);
    assert!(matches!(submit_one(&s, refused + 40), Err(Error::Full { .. })));
    s.transact(NOW, Intake::Finish, |snap| snap.start("att-00000", 1, NOW).map(|_| ())).expect("finishing is not what is refused");
}

/// The reviewed counterexample, step for step: fill to the first refusal with the real constants, 12 moves
/// reach Prepared, all 12 owners die, one recovery (a Finish), read back, then an untouched request is prepared.
#[test]
fn twelve_prepared_moves_whose_owners_died_leave_room_for_the_next_unrelated_request() {
    let s = made(&tally());
    let refused = fill_until_full(&s);
    let me = Proc { pid: 1, start: "s1".into() };
    for i in 0..12 {
        s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(i, &me), &|_| true, NOW)).unwrap();
    }
    let settled = s.transact(NOW, Intake::Finish, |snap| Ok(snap.recover(&|_| false, NOW))).unwrap();
    assert_eq!(settled.len(), 12);
    let (size, owed) = room(&s);
    assert!(size + owed <= s.limits.hard, "after recovery: {size} + {owed} owed passes {}", s.limits.hard);
    s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(40, &me), &|_| true, NOW)).expect("the next unrelated request is not refused");
    assert!(refused > 200);
}

/// Owners that die at every stage turn their attempts into interrupted records that stay; recovery is a
/// Finish, so the room those records take must already have been reserved when the work was taken in.
/// A store filled to the first refusal, 16 moves taken as far as Prepared, Starting, Running and an
/// interruption, every owner dead, one recovery: size + owed stays inside the limit, an untouched
/// request still goes in, and every one of the 16 can be retried and finished.
#[test]
fn owners_that_die_at_every_stage_cannot_push_the_store_past_its_limit() {
    let s = made(&tally());
    let hard = s.limits.hard;
    let refused = fill_until_full(&s);
    let (me, child) = (Proc { pid: 1, start: "s1".into() }, Proc { pid: 2, start: "s2".into() });
    let alive = |_: &Proc| true;
    let fits = |what: &str| {
        let (size, owed) = room(&s);
        assert!(size + owed <= hard, "{what}: {size} + {owed} owed passes {hard}");
    };
    for i in 0..16 {
        s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(i, &me), &alive, NOW)).unwrap();
        if i >= 4 {
            s.transact(NOW, Intake::Finish, |snap| snap.start(&format!("att-{i:05}"), 1, NOW).map(|_| ())).unwrap();
        }
        if i >= 8 {
            s.transact(NOW, Intake::Finish, |snap| snap.running(&format!("att-{i:05}"), child.clone(), 1, NOW)).unwrap();
        }
        if i >= 12 {
            s.transact(NOW, Intake::Finish, |snap| snap.interrupt(&format!("att-{i:05}"), Why::WindowChanged, NOW)).unwrap();
        }
        fits("prepare and steps");
    }
    let dead = |p: &Proc| *p != me && *p != child;
    let settled = s.transact(NOW, Intake::Finish, |snap| Ok(snap.recover(&dead, NOW))).unwrap();
    assert_eq!(settled.len(), 12, "the 12 attempts still open are settled, the 4 already interrupted are not");
    fits("recover");
    let snap = s.read().unwrap();
    assert!((0..16).all(|i| !snap.attempts[&format!("att-{i:05}")].phase.is_open()));
    assert!((4..12).all(|i| matches!(snap.requests[&format!("req-{i:05}")].state, ReqState::Pending | ReqState::Unknown { .. })), "none of them is lost");
    // A request nobody touched goes in and is prepared: recovery did not eat its room.
    s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(40, &me), &alive, NOW)).expect("the next unrelated request is not refused");
    fits("an unrelated prepare");
    // Every interrupted move can be retried (one that may have run says which attempt it retries) and finished.
    for i in 0..16 {
        let snap = s.read().unwrap();
        let ran = !matches!(&snap.attempts[&format!("att-{i:05}")].phase, Phase::Interrupted { why } if why.never_started());
        let mut a = attempt_of(i, &me);
        a.id = format!("retry-{i:05}");
        a.retry_of = ran.then(|| format!("att-{i:05}"));
        s.transact(NOW, Intake::Accept, |snap| snap.prepare(a, &|p: &Proc| *p != child, NOW)).unwrap_or_else(|e| panic!("retry {i}: {e:?}"));
        s.transact(NOW, Intake::Finish, |snap| snap.start(&format!("retry-{i:05}"), 1, NOW).map(|_| ())).unwrap();
        s.transact(NOW, Intake::Finish, |snap| snap.running(&format!("retry-{i:05}"), child.clone(), 1, NOW)).unwrap();
        assert_eq!(s.transact(NOW, Intake::Finish, |snap| snap.arrive(&format!("retry-{i:05}"), &arrival_of(i, &child), NOW)), Ok(Arrived::Committed), "{i}");
        fits("retry and arrival");
    }
    assert!(refused > 200, "{refused} requests fit: the reservation is not absurdly large");
}

/// The 8 MiB limit, for real: a store filled with unfinished work refuses new work, every unfinished
/// move still finishes (Pending, Prepared and Running mixed), the sum of size and what is still owed
/// never passes the limit on the way, and a refused request goes through once room is back.
#[test]
fn a_store_filled_to_the_real_limit_still_finishes_everything_it_took_in() {
    let s = made(&tally());
    let hard = s.limits.hard;
    let (me, child) = (Proc { pid: 1, start: "s1".into() }, Proc { pid: 2, start: "s2".into() });
    let alive = |_: &Proc| true;
    let refused = fill_until_full(&s);
    let (size, owed) = room(&s);
    assert!(size + owed <= hard && size <= hard, "{size} + {owed} owed vs {hard}");
    println!("CAPACITY refused at request {refused}: file {size} B + {owed} B owed vs {hard} B limit");
    assert!(refused > 200, "{refused} requests fit: the reservation is not absurdly large");
    assert!(matches!(submit_one(&s, refused), Err(Error::Full { .. })), "a refused request stays refused while the room is owed");
    // Move some to Prepared and some to Running; stay inside the limit at every commit.
    // Taking a step turns owed room into real bytes and never creates new debt: size + owed does not grow
    // (a few bytes for counters that gain a digit). This is what keeps the limit true without trusting
    // the estimate: a step the reservation did not count would make the sum jump.
    let sum = std::cell::Cell::new(room(&s).0 + room(&s).1);
    let step = |what: &str, r: Result<(), Error>| {
        r.unwrap_or_else(|e| panic!("{what}: {e:?}"));
        let (size, owed) = room(&s);
        assert!(size + owed <= hard, "{what}: {size} + {owed} owed passes {hard}");
        assert!(size + owed <= sum.get() + 64, "{what}: size + owed grew from {} to {}: the step added something the reservation did not count", sum.get(), size + owed);
        // Before the arrival every step only turns owed room into real bytes: the sum stays put. A drop means
        // room was let go too early (the arrival still needs it); only the arrival releases what it did not use.
        if what != "arrive" {
            assert!(size + owed + 64 >= sum.get(), "{what}: size + owed fell from {} to {}: room was released before the work that needs it is done", sum.get(), size + owed);
        }
        sum.set(size + owed);
    };
    for i in 0..30 {
        step("prepare", s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(i, &me), &alive, NOW)));
        if i >= 10 {
            step("start", s.transact(NOW, Intake::Finish, |snap| snap.start(&format!("att-{i:05}"), 1, NOW).map(|_| ())));
            step("running", s.transact(NOW, Intake::Finish, |snap| snap.running(&format!("att-{i:05}"), child.clone(), 1, NOW)));
        }
    }
    // Finish all 30: the ones that are Prepared still need start and running, the 10 never started
    // (20..30 are Running already, 0..10 Prepared, 10..20 Running too).
    for i in 0..30 {
        if i < 10 {
            step("start", s.transact(NOW, Intake::Finish, |snap| snap.start(&format!("att-{i:05}"), 1, NOW).map(|_| ())));
            step("running", s.transact(NOW, Intake::Finish, |snap| snap.running(&format!("att-{i:05}"), child.clone(), 1, NOW)));
        }
        let mut got = None;
        step("arrive", s.transact(NOW, Intake::Finish, |snap| snap.arrive(&format!("att-{i:05}"), &arrival_of(i, &child), NOW)).map(|r| got = Some(r)));
        assert_eq!(got, Some(Arrived::Committed), "{i}");
    }
    // And a request that never got to Prepared can still go all the way (prepare is intake, the rest is not).
    let last = 40;
    step("prepare", s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(last, &me), &alive, NOW)));
    step("start", s.transact(NOW, Intake::Finish, |snap| snap.start(&format!("att-{last:05}"), 1, NOW).map(|_| ())));
    step("running", s.transact(NOW, Intake::Finish, |snap| snap.running(&format!("att-{last:05}"), child.clone(), 1, NOW)));
    assert_eq!(s.transact(NOW, Intake::Finish, |snap| snap.arrive(&format!("att-{last:05}"), &arrival_of(last, &child), NOW)), Ok(Arrived::Committed));
    // Room is back (30 finished moves are no longer owed): the refused request is taken now.
    assert!(matches!(submit_one(&s, refused), Ok(Submitted::New { .. })), "resend after room came back");
}

fn submit_one(s: &Store, i: usize) -> Result<Submitted, Error> {
    s.transact(NOW, Intake::Accept, |snap| snap.submit(move_req(i), NOW))
}

#[test]
fn a_field_longer_than_the_reservation_assumes_is_refused() {
    let s = made(&tally());
    let mut r = move_req(1);
    r.target = "x".repeat(129);
    assert_eq!(s.transact(NOW, Intake::Accept, |snap| snap.submit(r, NOW)), Err(Error::Refused(Refusal::TooLong)));
    let mut r = move_req(2);
    r.scope = Scope::Conversation { key: ConvKey::new("claude", &"d".repeat(1025), "c") };
    assert_eq!(s.transact(NOW, Intake::Accept, |snap| snap.submit(r, NOW)), Err(Error::Refused(Refusal::TooLong)));
    // A field that is short but expands when written (control characters) counts as what it takes on disk.
    let mut r = move_req(3);
    r.target = "\u{1}".repeat(30);
    assert_eq!(s.transact(NOW, Intake::Accept, |snap| snap.submit(r, NOW)), Err(Error::Refused(Refusal::TooLong)), "30 control characters are 180 bytes once escaped");
}

#[test]
fn one_open_request_owes_at_least_a_largest_attempt_and_a_largest_conversation() {
    let s = made(&tally());
    let base = s.read().unwrap().owed_bytes();
    submit(&s, "r1", NOW).unwrap();
    let owed = s.read().unwrap().owed_bytes() - base;
    // Written out here from the documented field limits, not taken from the reservation code.
    let x = |n: usize| "x".repeat(n);
    let key = ConvKey { provider: x(64), cwd: x(1024), conversation: x(128) };
    let proc = Proc { pid: u32::MAX, start: x(64) };
    let attempt = Attempt { id: x(128), seq: u64::MAX, request_id: x(128), key: key.clone(), source_account: Some(x(128)), target_account: x(128), phase: Phase::Running, window: Some(x(128)), exec_generation: u64::MAX, binding_version: u64::MAX, owner: proc.clone(), child: Some(proc), pin_version: u64::MAX, retry_of: Some(x(128)), prepared_ms: u64::MAX, updated_ms: u64::MAX };
    let pin = Pin { account: x(128), identity_uuid: Some(x(128)), identity_email: Some(x(128)), revision: u64::MAX, requests: vec![x(128); 8], updated_ms: u64::MAX };
    let conversation = Conversation { key, pin: Some(pin), pin_version: u64::MAX, last_ran: Some(LastRan { account: x(128), identity_uuid: Some(x(128)), identity_email: Some(x(128)), generation: u64::MAX, started_ms: u64::MAX }), last_ran_version: u64::MAX, suspect_pin: None, touched_ms: u64::MAX };
    let (a, c) = (serde_json::to_vec(&attempt).unwrap().len(), serde_json::to_vec(&conversation).unwrap().len());
    // Two attempts: the owner that dies leaves its attempt behind as the interrupted retry reference, and the retry writes a new one.
    assert!(owed >= 2 * a + c, "{owed} owed for one request, but two largest attempts ({a} each) and a conversation ({c}) alone are {}", 2 * a + c);
}

/// Every request a full store took in can have its owner die and be retried, all of them: the room for
/// the interrupted record that stays and for the retry's new attempt was reserved when it was taken in.
/// Smaller limits than the real ones (the same largest fields), so every request of the store is walked.
#[test]
fn every_request_a_full_store_took_in_can_lose_its_owner_and_be_retried() {
    let t = tally();
    let limits = Limits { soft: 512 << 10, hard: 1 << 20, lock_deadline: Duration::from_secs(20) };
    Store::open(&t).with_limits(limits).create("g").unwrap();
    let s = Store::open(&t).with_limits(limits);
    let taken = fill_until_full(&s);
    assert!(taken > 40, "{taken} requests fit");
    let me = Proc { pid: 1, start: "s1".into() };
    for i in 0..taken {
        s.transact(NOW, Intake::Accept, |snap| snap.prepare(attempt_of(i, &me), &|_| true, NOW)).unwrap();
    }
    s.transact(NOW, Intake::Finish, |snap| Ok(snap.recover(&|_| false, NOW))).unwrap();
    for i in 0..taken {
        let mut a = attempt_of(i, &me);
        a.id = format!("retry-{i:05}");
        s.transact(NOW, Intake::Accept, |snap| snap.prepare(a, &|_| true, NOW)).unwrap_or_else(|e| panic!("retry {i} of {taken}: {e:?}"));
        assert!(bytes(&s).len() <= s.limits.hard, "retry {i}: the file passed the limit");
    }
}

/// A writer that wakes at the deadline makes no further try. With a deadline shorter than the first
/// back-off step (250 microseconds at the least) the one sleep is cut to the time left, so the
/// try before it is the only one: exactly 1, every time. A try after waking would make it 2 (taking the
/// lock if it were free is not enough to tell: the check after taking it answers Busy as well).
#[test]
fn a_writer_that_wakes_at_the_deadline_makes_no_further_lock_try() {
    let t = tally();
    let s = made(&t).with_limits(Limits { lock_deadline: Duration::from_micros(200), ..Limits::default() });
    let holder = std::fs::OpenOptions::new().write(true).open(s.dir().join("handoff.lock")).unwrap();
    // SAFETY: flock on a descriptor this test owns.
    assert_eq!(unsafe { libc::flock(holder.as_raw_fd(), libc::LOCK_EX) }, 0);
    for i in 0..100 {
        assert_eq!(submit(&s, "r1", NOW), Err(Error::Busy), "try {i}");
        assert_eq!(s.last_lock_attempts(), 1, "try {i}: a lock try after the deadline");
    }
}
