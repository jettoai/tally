mod common;
use common::scratch;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicI64;
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};
use tally_session_send::store::{
    claim, enqueue, enqueue_with, marker_suffix, sweep_marker_from_earlier_boot, withdraw, BeginRefusal, Clock, Kind,
};

const NOW: i64 = 1_000_000;
const LIFE: i64 = 900_000;
const PID: &str = "100";

fn exact(id: &str, epoch: i64) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"text\":\"e\",\"pin\":{{\"requestId\":\"{id}\"}}}}").into_bytes()
}

fn clk(at: i64) -> (Arc<AtomicI64>, Clock) {
    let t = Arc::new(AtomicI64::new(at));
    (t.clone(), Clock::fake(t))
}

fn split(mono: i64, wall: i64) -> (Arc<AtomicI64>, Arc<AtomicI64>, Clock) {
    let (m, w) = (Arc::new(AtomicI64::new(mono)), Arc::new(AtomicI64::new(wall)));
    (m.clone(), w.clone(), Clock::fake_split(m, w))
}

fn slot_path(dir: &Path) -> PathBuf {
    dir.join(Kind::Exact.slot_name(PID))
}

fn marker(dir: &Path) -> PathBuf {
    dir.join(format!("{}{}", Kind::Exact.slot_name(PID), marker_suffix()))
}

fn set(v: &AtomicI64, to: i64) {
    v.store(to, std::sync::atomic::Ordering::SeqCst);
}

/// A marker left by `begin_write`, its claim dropped, and the marker's mtime set to `mtime_ms`.
fn left_marker(tag: &str, mtime_ms: i64) -> PathBuf {
    let dir = scratch(tag);
    let (_t, c) = clk(NOW);
    enqueue_with(&dir, Kind::Exact, PID, &exact("E", NOW), NOW, LIFE, &c).unwrap();
    let cl = claim(&dir, Kind::Exact, PID).unwrap();
    cl.begin_write(&c, NOW + LIFE).unwrap();
    drop(cl);
    let file = std::fs::File::options().write(true).open(marker(&dir)).unwrap();
    file.set_modified(UNIX_EPOCH + Duration::from_millis(u64::try_from(mtime_ms).unwrap())).unwrap();
    dir
}

#[test]
fn enqueue_with_stamps_this_boot_the_sleep_counting_clock_and_the_callers_wall_clock_and_an_unstamped_withdraw_still_takes_it_back() {
    let dir = scratch("b1");
    let (_m, _w, c) = split(7_000, 9_999);
    enqueue_with(&dir, Kind::Exact, PID, &exact("E", NOW), NOW, LIFE, &c).unwrap();
    let mut v: Value = serde_json::from_slice(&std::fs::read(slot_path(&dir)).unwrap()).unwrap();
    let boot = v.as_object_mut().unwrap().remove("boot").unwrap();
    assert_eq!(boot["session"], "test-boot");
    assert_eq!(boot["monoMs"], 7_000);
    assert_eq!(boot["wallMs"], NOW, "the caller's now, not the clock's wall reading");
    assert_eq!(v, serde_json::from_slice::<Value>(&exact("E", NOW)).unwrap());
    assert!(withdraw(&dir, Kind::Exact, PID, &exact("E", NOW)));
    assert!(!slot_path(&dir).exists());
}

#[test]
fn a_request_of_this_boot_is_judged_on_the_sleep_counting_clock_even_with_the_wall_clock_set_back() {
    let dir = scratch("b2");
    let (mono, wall, c) = split(1000, 1000);
    enqueue_with(&dir, Kind::Exact, PID, &exact("E", 1000), 1000, LIFE, &c).unwrap();
    let cl = claim(&dir, Kind::Exact, PID).unwrap();
    set(&mono, 1300);
    set(&wall, 900);
    assert_eq!(cl.begin_write_at(&c, 900, 1250).err(), Some(BeginRefusal::Expired));
    assert!(!marker(&dir).exists());
    set(&mono, 1200);
    let p = cl.begin_write_at(&c, 900, 1250).unwrap();
    assert_eq!(p.remaining_ms(), 50);
}

#[test]
fn a_request_stamped_by_an_earlier_boot_is_refused_expired_and_writes_nothing() {
    let dir = scratch("b3");
    let (_t, c1) = clk(NOW);
    let c1 = c1.with_boot(Some("B1"));
    enqueue_with(&dir, Kind::Exact, PID, &exact("E", NOW), NOW, LIFE, &c1).unwrap();
    let cl = claim(&dir, Kind::Exact, PID).unwrap();
    let c2 = c1.with_boot(Some("B2"));
    assert_eq!(cl.begin_write(&c2, NOW + LIFE).err(), Some(BeginRefusal::Expired));
    assert!(!marker(&dir).exists());
    assert!(withdraw(&dir, Kind::Exact, PID, &exact("E", NOW)), "the request was not consumed");
}

#[test]
fn a_stamped_request_is_refused_when_either_side_cannot_read_its_boot() {
    let (_t, c) = clk(NOW);
    // (a) the judging clock cannot read its boot.
    let dir = scratch("b4a");
    enqueue_with(&dir, Kind::Exact, PID, &exact("E", NOW), NOW, LIFE, &c).unwrap();
    let cl = claim(&dir, Kind::Exact, PID).unwrap();
    assert_eq!(cl.begin_write(&c.clone().with_boot(None), NOW + LIFE).err(), Some(BeginRefusal::Expired));
    assert!(!marker(&dir).exists());
    // (b) the stamp misses monoMs and wallMs.
    let dir = scratch("b4b");
    let bad = format!("{{\"epoch\":{NOW},\"pin\":{{\"requestId\":\"E\"}},\"boot\":{{\"session\":\"test-boot\"}}}}");
    enqueue(&dir, Kind::Exact, PID, bad.as_bytes(), NOW, LIFE).unwrap();
    let cl = claim(&dir, Kind::Exact, PID).unwrap();
    assert_eq!(cl.begin_write(&c, NOW + LIFE).err(), Some(BeginRefusal::Expired));
    assert!(!marker(&dir).exists());
}

#[test]
fn an_unstamped_request_from_an_older_cli_keeps_the_wall_clock_rule() {
    let dir = scratch("b5");
    let (_t, c) = clk(NOW);
    let bytes = exact("E", NOW);
    enqueue(&dir, Kind::Exact, PID, &bytes, NOW, LIFE).unwrap();
    assert_eq!(std::fs::read(slot_path(&dir)).unwrap(), bytes);
    let cl = claim(&dir, Kind::Exact, PID).unwrap();
    assert!(cl.begin_write_at(&c, NOW + 249, NOW + 250).is_ok());
    assert_eq!(cl.begin_write_at(&c, NOW + 250, NOW + 250).err(), Some(BeginRefusal::Expired));
}

#[test]
fn a_request_that_is_not_a_json_object_or_a_clock_without_a_boot_is_published_as_is() {
    let (_t, c) = clk(NOW);
    let dir = scratch("b6a");
    enqueue_with(&dir, Kind::Plain, PID, b"not json", NOW, LIFE, &c).unwrap();
    assert_eq!(std::fs::read(dir.join(Kind::Plain.slot_name(PID))).unwrap(), b"not json");
    let dir = scratch("b6b");
    let bytes = exact("E", NOW);
    enqueue_with(&dir, Kind::Exact, PID, &bytes, NOW, LIFE, &c.with_boot(None)).unwrap();
    assert_eq!(std::fs::read(slot_path(&dir)).unwrap(), bytes);
}

#[test]
fn a_marker_left_by_an_earlier_boot_is_swept_with_its_request_and_never_replayed() {
    let boot = 1_700_000_000_000;
    let dir = left_marker("b7", boot - 60_000);
    let name = Kind::Exact.slot_name(PID);
    assert!(!sweep_marker_from_earlier_boot(&dir, &name, None));
    assert!(slot_path(&dir).exists() && marker(&dir).exists());
    assert!(sweep_marker_from_earlier_boot(&dir, &name, Some(boot)));
    assert!(!slot_path(&dir).exists() && !marker(&dir).exists());
    assert!(claim(&dir, Kind::Exact, PID).is_none());
}

#[test]
fn a_marker_of_this_boot_is_left_alone() {
    let boot = 1_700_000_000_000;
    let dir = left_marker("b8", boot + 60_000);
    assert!(!sweep_marker_from_earlier_boot(&dir, &Kind::Exact.slot_name(PID), Some(boot)));
    assert!(slot_path(&dir).exists() && marker(&dir).exists());
}

#[test]
fn a_marker_of_an_earlier_boot_with_the_same_id_still_blocks_a_replay_at_claim() {
    let dir = left_marker("b9", 1_000);
    assert!(claim(&dir, Kind::Exact, PID).is_none());
    assert!(!slot_path(&dir).exists());
}
