mod common;
use common::scratch;
use std::path::Path;
use std::sync::atomic::AtomicI64;
use std::sync::{Arc, Barrier};
use tally_session_send::preflight::Occupant;
use tally_session_send::store::{
    answer_names, claim, clear_shared_answer, enqueue, enqueue_vacant, Clock, Kind, Vacancy,
};

const E: i64 = 1_000_000;
const LIFE: f64 = 900.0;
const WAIT: f64 = 30.0;
const PID: &str = "100";

fn clock() -> Clock {
    Clock::fake(Arc::new(AtomicI64::new(E)))
}

fn line(epoch: i64, text: &str) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"text\":\"{text}\"}}").into_bytes()
}

fn pinned(epoch: i64, id: &str) -> Vec<u8> {
    format!("{{\"epoch\":{epoch},\"text\":\"e\",\"pin\":{{\"requestId\":\"{id}\"}}}}").into_bytes()
}

fn vacant(dir: &Path, kind: Kind, bytes: &[u8], now: i64) -> Result<(), Vacancy> {
    enqueue_vacant(dir, kind, PID, bytes, now, LIFE, WAIT, &clock())
}

fn slot(dir: &Path, kind: Kind) -> Option<Vec<u8>> {
    std::fs::read(dir.join(kind.slot_name(PID))).ok()
}

fn answer(dir: &Path, json: &str) {
    std::fs::write(dir.join(&answer_names(Kind::Plain, PID, "")[0]), json).unwrap();
}

fn answer_exists(dir: &Path) -> bool {
    dir.join(&answer_names(Kind::Plain, PID, "")[0]).exists()
}

fn occupant(r: Result<(), Vacancy>) -> Option<Occupant> {
    match r {
        Err(Vacancy::Occupied(who, refusal)) => {
            assert_eq!(refusal.exit_code, 3, "the busy refusal is the existing one");
            Some(who)
        }
        Ok(()) => None,
        Err(Vacancy::Failed(e)) => panic!("{e:?}"),
    }
}

#[test]
fn a_request_exactly_its_life_old_still_occupies_and_one_ms_older_does_not() {
    let dir = scratch("t41");
    enqueue(&dir, Kind::Plain, PID, &line(E, "first"), E, 900_000).unwrap();
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 900_000, "x"), E + 900_000)), Some(Occupant::Request));
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 900_001, "x"), E + 900_001)), None);
    assert!(String::from_utf8(slot(&dir, Kind::Plain).unwrap()).unwrap().contains("\"x\""));
}

#[test]
fn an_answer_occupies_for_its_callers_own_wait_and_the_default_when_it_named_none() {
    let dir = scratch("t42");
    answer(&dir, &format!("{{\"epoch\":{E},\"outcome\":\"submitted\",\"waitSeconds\":9}}"));
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 9000, "x"), E + 9000)), Some(Occupant::Answer));
    assert!(answer_exists(&dir), "an answer that occupies is not removed on the way to the refusal");
    assert!(slot(&dir, Kind::Plain).is_none(), "nothing is written for a refused sender");
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 9001, "x"), E + 9001)), None);
    // An answer an older build wrote names no wait: the default is its life.
    let dir = scratch("t42b");
    answer(&dir, &format!("{{\"epoch\":{E},\"outcome\":\"submitted\"}}"));
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 30_000, "x"), E + 30_000)), Some(Occupant::Answer));
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 30_001, "x"), E + 30_001)), None);
}

#[test]
fn a_live_plain_request_behind_an_expired_exact_husk_still_occupies() {
    let dir = scratch("t43");
    enqueue(&dir, Kind::Exact, PID, &pinned(E - 1_000_000, "old"), E, 900_000).unwrap();
    let live = line(E, "live");
    enqueue(&dir, Kind::Plain, PID, &live, E, 900_000).unwrap();
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 1, "second"), E + 1)), Some(Occupant::Request));
    assert_eq!(slot(&dir, Kind::Plain), Some(live), "the live line is byte for byte what it was");
    // And the other way round: a live pinned request refuses a plain one.
    let dir = scratch("t43b");
    enqueue(&dir, Kind::Exact, PID, &pinned(E, "live"), E, 900_000).unwrap();
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E + 1, "second"), E + 1)), Some(Occupant::Request));
}

#[test]
fn a_husk_answer_is_removed_and_the_request_published_in_one_step() {
    let dir = scratch("t44");
    answer(&dir, &format!("{{\"epoch\":{},\"outcome\":\"submitted\",\"waitSeconds\":6}}", E - 100_000));
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(E, "new"), E)), None);
    assert!(!answer_exists(&dir));
    assert!(slot(&dir, Kind::Plain).is_some());
}

#[test]
fn a_writing_request_occupies_even_past_its_life() {
    let dir = scratch("t45");
    let clk = clock();
    enqueue_vacant(&dir, Kind::Exact, PID, &pinned(E, "w"), E, LIFE, WAIT, &clk).unwrap();
    let c = claim(&dir, Kind::Exact, PID).unwrap();
    c.begin_write(&clk, E + 900_000).unwrap();
    let late = E + 5_000_000;
    assert_eq!(occupant(vacant(&dir, Kind::Plain, &line(late, "x"), late)), Some(Occupant::Request));
    assert_eq!(occupant(vacant(&dir, Kind::Exact, &pinned(late, "y"), late)), Some(Occupant::Request));
}

#[test]
fn the_published_request_is_boot_stamped_like_enqueue_with() {
    let dir = scratch("t47");
    vacant(&dir, Kind::Plain, &line(E, "p"), E).unwrap();
    let v: serde_json::Value = serde_json::from_slice(&slot(&dir, Kind::Plain).unwrap()).unwrap();
    assert_eq!(v["boot"]["session"], "test-boot");
    assert_eq!(v["boot"]["wallMs"], E);
}

#[test]
fn two_plain_senders_racing_publish_exactly_one() {
    for round in 0..200 {
        let dir = Arc::new(scratch("t46"));
        let gate = Arc::new(Barrier::new(2));
        let wins: Vec<bool> = (0..2)
            .map(|i| {
                let (dir, gate) = (dir.clone(), gate.clone());
                std::thread::spawn(move || {
                    gate.wait();
                    occupant(vacant(&dir, Kind::Plain, &line(E, &format!("s{i}")), E)).is_none()
                })
            })
            .collect::<Vec<_>>()
            .into_iter()
            .map(|h| h.join().unwrap())
            .collect();
        assert_eq!(wins.iter().filter(|w| **w).count(), 1, "round {round}");
        let _ = std::fs::remove_dir_all(&*dir);
    }
}

/// Child half of `two_processes_racing_publish_exactly_one`: does nothing unless the parent started it.
#[test]
fn race_child() {
    let (Ok(dir), Ok(who)) = (std::env::var("OCC_RACE_DIR"), std::env::var("OCC_RACE_WHO")) else { return };
    let dir = Path::new(&dir);
    let t = std::time::Instant::now();
    while !dir.join("go").exists() && t.elapsed().as_secs() < 20 {}
    let won = occupant(vacant(dir, Kind::Plain, &line(E, &who), E)).is_none();
    std::fs::write(dir.join(format!("result-{who}")), if won { "won" } else { "busy" }).unwrap();
}

#[test]
fn two_processes_racing_publish_exactly_one() {
    let exe = std::env::current_exe().unwrap();
    for round in 0..20 {
        let dir = scratch("t46p");
        let kids: Vec<_> = ["a", "b"]
            .iter()
            .map(|who| {
                std::process::Command::new(&exe)
                    .args(["--exact", "race_child", "--test-threads=1"])
                    .env("OCC_RACE_DIR", &dir)
                    .env("OCC_RACE_WHO", who)
                    .stdout(std::process::Stdio::null())
                    .spawn()
                    .unwrap()
            })
            .collect();
        std::thread::sleep(std::time::Duration::from_millis(200));
        std::fs::write(dir.join("go"), "").unwrap();
        for mut k in kids {
            assert!(k.wait().unwrap().success());
        }
        let read = |w: &str| std::fs::read_to_string(dir.join(format!("result-{w}"))).unwrap();
        let mut got = [read("a"), read("b")];
        got.sort();
        assert_eq!(got, ["busy".to_string(), "won".to_string()], "round {round}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[test]
fn a_late_caller_clears_only_the_answer_of_its_own_request() {
    let dir = scratch("t48");
    answer(&dir, &format!("{{\"epoch\":{},\"outcome\":\"submitted\"}}", E + 5));
    assert!(!clear_shared_answer(&dir, PID, E), "an older request's caller does not delete a later answer");
    assert!(answer_exists(&dir));
    assert!(clear_shared_answer(&dir, PID, E + 5));
    assert!(!answer_exists(&dir));
}

#[test]
fn a_report_that_cannot_write_its_answer_still_never_replays() {
    let dir = scratch("t4c1");
    let clk = clock();
    vacant(&dir, Kind::Plain, &line(E, "once"), E).unwrap();
    let c = claim(&dir, Kind::Plain, PID).unwrap();
    c.begin_write(&clk, E + 900_000).unwrap();
    // The answer's own name is a directory, so the write of it fails.
    std::fs::create_dir(dir.join(&answer_names(Kind::Plain, PID, "")[0])).unwrap();
    assert!(c.report(b"{\"outcome\":\"submitted\"}", true).is_err());
    assert!(claim(&dir, Kind::Plain, PID).is_none(), "a restarted supervisor finds nothing to type again");
    assert!(slot(&dir, Kind::Plain).is_none());
    assert!(!dir.join(format!("{PID}.writing")).exists());
}
