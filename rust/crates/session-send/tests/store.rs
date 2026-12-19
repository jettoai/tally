mod common;
use common::scratch;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Barrier};
use tally_session_send::store::{
    answer_names, claim, clear_exact_answer, enqueue, read_exact_answer, withdraw, BeginRefusal, Clock, Kind, Reported,
};
use tally_session_send::Error;

const NOW: i64 = 1_000_000;
const LIFE: i64 = 900_000;
const PID: &str = "100";

fn plain(epoch: i64) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"text\":\"p\"}}").into_bytes()
}

fn exact(id: &str, epoch: i64) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"text\":\"e\",\"pin\":{{\"requestId\":\"{id}\"}}}}").into_bytes()
}

fn interrupt(id: &str, epoch: i64) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"requestId\":\"{id}\",\"pin\":{{\"requestId\":\"{id}\"}}}}").into_bytes()
}

fn make(kind: Kind, id: &str, epoch: i64) -> Vec<u8> {
    match kind {
        Kind::Plain => plain(epoch),
        Kind::Exact => exact(id, epoch),
        Kind::Interrupt => interrupt(id, epoch),
        Kind::FirstPrompt => exact(id, epoch),
    }
}

fn put(dir: &std::path::Path, kind: Kind, bytes: &[u8]) {
    enqueue(dir, kind, PID, bytes, NOW, LIFE).unwrap();
}

fn slot(dir: &std::path::Path, kind: Kind) -> Option<Vec<u8>> {
    std::fs::read(dir.join(kind.slot_name(PID))).ok()
}

fn clock(at: i64) -> (Arc<AtomicI64>, Clock) {
    let t = Arc::new(AtomicI64::new(at));
    (t.clone(), Clock::fake(t))
}

#[test]
fn a_plain_reporter_leaves_a_pinned_request_that_arrived_after_its_claim_untouched_and_it_is_written_once() {
    let dir = scratch("a3");
    let (_t, clk) = clock(NOW);
    put(&dir, Kind::Plain, &plain(NOW));
    let p = claim(&dir, Kind::Plain, PID).unwrap();
    // The barrier: E lands in the exact slot after P claimed, before P reports.
    let e = exact("E", NOW + 1);
    put(&dir, Kind::Exact, &e);
    let permit = p.begin_write(&clk, NOW + LIFE).unwrap();
    assert!(permit.check());
    assert_eq!(p.report(b"{\"outcome\":\"submitted\"}", true), Ok(Reported::Done));
    assert_eq!(slot(&dir, Kind::Exact), Some(e), "E's request is byte for byte what was published");
    assert_eq!(slot(&dir, Kind::Plain), None);
    // E is then taken exactly once.
    let claimed = claim(&dir, Kind::Exact, PID).unwrap();
    assert_eq!(claimed.request_id(), "E");
    claimed.begin_write(&clk, NOW + LIFE).unwrap();
    claimed.report(b"{\"outcome\":\"submitted\"}", true).unwrap();
    assert!(claim(&dir, Kind::Exact, PID).is_none(), "a reported request is never claimed again");
    assert_eq!(slot(&dir, Kind::Exact), None);
}

#[test]
fn a_reporter_never_deletes_the_request_that_replaced_its_own_in_the_same_slot() {
    for kind in [Kind::Exact, Kind::Interrupt] {
        let dir = scratch("a3b");
        let (_t, clk) = clock(NOW);
        put(&dir, kind, &make(kind, "E1", NOW));
        let first = claim(&dir, kind, PID).unwrap();
        // The sender gives up before any write began, and a second request takes the slot.
        assert!(withdraw(&dir, kind, PID, &make(kind, "E1", NOW)));
        let second = make(kind, "E2", NOW + 5);
        put(&dir, kind, &second);
        assert_eq!(first.begin_write(&clk, NOW + LIFE).err(), Some(BeginRefusal::Withdrawn));
        assert_eq!(first.report(b"{}", false), Ok(Reported::Lost));
        assert_eq!(slot(&dir, kind), Some(second), "{kind:?}: E2 survives E1's report");
        let answered = answer_names(kind, PID, "E1").iter().any(|n| dir.join(n).exists());
        assert!(!answered, "{kind:?}: no answer is published for a withdrawn request");
    }
}

#[test]
fn once_writing_began_the_sender_cannot_withdraw_and_a_second_sender_is_still_busy() {
    let dir = scratch("a3c");
    let (_t, clk) = clock(NOW);
    put(&dir, Kind::Exact, &exact("E", NOW));
    let c = claim(&dir, Kind::Exact, PID).unwrap();
    c.begin_write(&clk, NOW + LIFE).unwrap();
    assert!(!withdraw(&dir, Kind::Exact, PID, &exact("E", NOW)), "begin_write won: possibly written, not withdrawn");
    assert_eq!(enqueue(&dir, Kind::Exact, PID, &exact("F", NOW + 1), NOW + 1, LIFE), Err(Error::Busy));
}

#[test]
fn a_restarted_supervisor_never_replays_a_request_that_was_writing() {
    for kind in [Kind::Plain, Kind::Exact, Kind::Interrupt] {
        let dir = scratch("husk");
        let (_t, clk) = clock(NOW);
        let bytes = make(kind, "E", NOW);
        put(&dir, kind, &bytes);
        let c = claim(&dir, kind, PID).unwrap();
        c.begin_write(&clk, NOW + LIFE).unwrap();
        drop(c); // the process dies mid-write: no report
        assert!(claim(&dir, kind, PID).is_none(), "{kind:?}: the husk is not claimed again");
        assert_eq!(slot(&dir, kind), None, "{kind:?}: and it is cleaned up");
        // A request that comes later is served normally.
        put(&dir, kind, &make(kind, "F", NOW + 7));
        assert!(claim(&dir, kind, PID).is_some(), "{kind:?}: a later request in the slot is served");
    }
}

#[test]
fn a_writer_that_wrote_nothing_gives_the_permit_back_and_the_request_is_served_again() {
    let dir = scratch("abort");
    let (_t, clk) = clock(NOW);
    put(&dir, Kind::Plain, &plain(NOW));
    let c = claim(&dir, Kind::Plain, PID).unwrap();
    c.begin_write(&clk, NOW + LIFE).unwrap();
    c.abort_write();
    assert!(claim(&dir, Kind::Plain, PID).is_some(), "without the marker the request is claimed again");
    assert!(withdraw(&dir, Kind::Plain, PID, &plain(NOW)), "and its sender may still take it back");
}

#[test]
fn a_late_reporter_leaves_a_request_that_took_over_its_expired_slot() {
    // E1 began writing and then its supervisor stalled past the slot's life, so the slot is a husk and a
    // second sender replaced it: E1's late report removes nothing of E2's.
    let dir = scratch("late");
    let (_t, clk) = clock(NOW);
    put(&dir, Kind::Exact, &exact("E1", NOW));
    let first = claim(&dir, Kind::Exact, PID).unwrap();
    first.begin_write(&clk, NOW + 10 * LIFE).unwrap();
    let second = exact("E2", NOW + LIFE + 5);
    enqueue(&dir, Kind::Exact, PID, &second, NOW + LIFE + 5, LIFE).unwrap();
    assert_eq!(first.report(b"{}", true), Ok(Reported::Done));
    assert_eq!(slot(&dir, Kind::Exact), Some(second), "E2 survives the late report");
    let next = claim(&dir, Kind::Exact, PID).unwrap();
    assert_eq!(next.request_id(), "E2", "and is served as its own request");
}

#[test]
fn withdrawal_and_begin_write_never_both_win() {
    for round in 0..200 {
        let dir = scratch("race");
        let (_t, clk) = clock(NOW);
        let req = exact("E", NOW);
        put(&dir, Kind::Exact, &req);
        let c = claim(&dir, Kind::Exact, PID).unwrap();
        let go = Arc::new(Barrier::new(2));
        let (d2, r2, g2) = (dir.clone(), req.clone(), go.clone());
        let sender = std::thread::spawn(move || {
            g2.wait();
            withdraw(&d2, Kind::Exact, PID, &r2)
        });
        go.wait();
        let began = c.begin_write(&clk, NOW + LIFE).is_ok();
        let withdrawn = sender.join().unwrap();
        assert_ne!(began, withdrawn, "round {round}: exactly one of begin_write and withdrawal wins");
    }
}

#[test]
fn two_pinned_requests_are_answered_under_their_own_ids_and_a_plain_answer_leaves_both_alone() {
    let dir = scratch("a4");
    let (_t, clk) = clock(NOW);
    let answer = |n: &str| format!("{{\"outcome\":\"{n}\"}}").into_bytes();
    for (id, word) in [("A", "submitted"), ("B", "refused-expired")] {
        put(&dir, Kind::Exact, &exact(id, NOW));
        let c = claim(&dir, Kind::Exact, PID).unwrap();
        c.begin_write(&clk, NOW + LIFE).unwrap();
        c.report(&answer(word), true).unwrap();
    }
    put(&dir, Kind::Plain, &plain(NOW + 9));
    let p = claim(&dir, Kind::Plain, PID).unwrap();
    p.begin_write(&clk, NOW + LIFE).unwrap();
    p.report(&answer("plain"), true).unwrap();
    let never = |_: &[u8]| false;
    assert_eq!(read_exact_answer(&dir, PID, "A", never), Some(answer("submitted")));
    assert_eq!(read_exact_answer(&dir, PID, "B", never), Some(answer("refused-expired")));
    // The shared file belongs to the plain line now; a pinned caller of an older supervisor reads it only
    // when it is judged to be its own.
    assert_eq!(read_exact_answer(&dir, PID, "C", |b| b == answer("plain")), Some(answer("plain")));
    assert_eq!(read_exact_answer(&dir, PID, "C", never), None);
    clear_exact_answer(&dir, "A");
    assert_eq!(read_exact_answer(&dir, PID, "A", never), None);
    assert_eq!(read_exact_answer(&dir, PID, "B", never), Some(answer("refused-expired")), "clearing one leaves the other");
}

#[test]
fn a_plain_line_is_written_over_and_a_pinned_one_is_exclusive() {
    let dir = scratch("excl");
    put(&dir, Kind::Plain, &plain(NOW));
    put(&dir, Kind::Plain, &plain(NOW + 1));
    assert_eq!(slot(&dir, Kind::Plain), Some(plain(NOW + 1)));
    put(&dir, Kind::Interrupt, &interrupt("I1", NOW));
    assert_eq!(enqueue(&dir, Kind::Interrupt, PID, &interrupt("I2", NOW + 1), NOW + 1, LIFE), Err(Error::Busy));
}

#[test]
fn the_permit_expires_at_the_deadline_and_not_a_tick_before() {
    let dir = scratch("a5");
    let (t, clk) = clock(NOW);
    put(&dir, Kind::Exact, &exact("E", NOW));
    let c = claim(&dir, Kind::Exact, PID).unwrap();
    let permit = c.begin_write(&clk, NOW + 250).unwrap();
    t.store(NOW + 249, Ordering::SeqCst);
    assert!(permit.check(), "deadline-1 tick still writes");
    t.store(NOW + 250, Ordering::SeqCst);
    assert!(!permit.check(), "now == deadline is expired");
    // The same deadline asked of begin_write: expired at the deadline, granted one tick before.
    put(&dir, Kind::Plain, &plain(NOW));
    let p = claim(&dir, Kind::Plain, PID).unwrap();
    assert_eq!(p.begin_write(&clk, NOW + 250).err(), Some(BeginRefusal::Expired));
    t.store(NOW + 249, Ordering::SeqCst);
    assert!(p.begin_write(&clk, NOW + 250).is_ok());
}

#[test]
fn a_permit_asked_for_while_the_lock_was_held_past_the_deadline_is_already_expired() {
    let dir = scratch("a5c");
    let (t, clk) = clock(NOW);
    put(&dir, Kind::Exact, &exact("E", NOW));
    let c = claim(&dir, Kind::Exact, PID).unwrap();
    // The directory lock is held here while `begin_write` is asked for on another thread, and the clock
    // moves past the deadline (NOW + 100) before the lock is let go.
    let lock = std::fs::File::open(&dir).unwrap();
    lock.lock().unwrap();
    let asking = std::thread::spawn(move || c.begin_write(&clk, NOW + 100));
    std::thread::sleep(std::time::Duration::from_millis(300));
    t.store(NOW + 130, Ordering::SeqCst);
    drop(lock);
    let permit = asking.join().unwrap().unwrap();
    assert!(!permit.check(), "the wait for the lock is part of the deadline: a permit begun at NOW is dead at NOW + 130");
}

#[test]
fn a_250_ms_wait_cannot_write_at_251_ms() {
    let dir = scratch("w6");
    let (t, clk) = clock(NOW);
    put(&dir, Kind::Exact, &exact("E", NOW));
    let c = claim(&dir, Kind::Exact, PID).unwrap();
    t.store(NOW + 251, Ordering::SeqCst);
    assert_eq!(c.begin_write(&clk, NOW + 250).err(), Some(BeginRefusal::Expired));
    assert!(slot(&dir, Kind::Exact).is_some(), "nothing was consumed");
    assert!(withdraw(&dir, Kind::Exact, PID, &exact("E", NOW)), "the caller's withdrawal still wins");
}

#[test]
fn a_check_that_blocks_past_the_deadline_does_not_write_and_the_window_check_is_asked_in_between() {
    let dir = scratch("a5b");
    let (t, clk) = clock(NOW);
    put(&dir, Kind::Exact, &exact("E", NOW));
    let c = claim(&dir, Kind::Exact, PID).unwrap();
    let permit = c.begin_write(&clk, NOW + 100).unwrap();
    // Expired: the window check is not even asked.
    t.store(NOW + 100, Ordering::SeqCst);
    let mut asked = false;
    assert!(!permit.check_with(|| {
        asked = true;
        true
    }));
    assert!(!asked);
    // A window check that says no stops the write; one that blocks past the deadline does too.
    t.store(NOW + 10, Ordering::SeqCst);
    assert!(!permit.check_with(|| false));
    assert!(permit.check_with(|| true));
    assert!(!permit.check_with(|| {
        t.store(NOW + 100, Ordering::SeqCst);
        true
    }));
}
