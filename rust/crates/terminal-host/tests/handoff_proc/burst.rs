//! The two checks of the real use pattern, on this host as it is used (rules of the host in
//! `common::hostload`): `perf_paced_submit` (one send every 10 s must be taken in the first time, every
//! time) and `burst_progress` (four real writers released at the same instant, same and distinct keys,
//! new requests and requests already on disk). Neither retries a Busy: it is an answer, and what it
//! tells the sender (not taken, snapshot unchanged) is asserted.
use super::*;
use serde_json::{json, Value};
use std::time::{SystemTime, UNIX_EPOCH};

fn wall_us() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_micros() as u64
}

// ---- paced ----

struct Paced {
    lat: Vec<u64>,
    late: Vec<u64>,
    busy: u64,
}

/// `count` sends, one per `every`, alternating the shared key and five rotating ones; each send is ONE try.
fn paced(count: u64, every: Duration) -> Paced {
    let t = tally();
    Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() }).create("g").unwrap();
    // The time each durable step starts and ends at, so a slow send says where it spent its time.
    let marks: Arc<std::sync::Mutex<Vec<(Step, bool, Instant)>>> = Arc::default();
    let m2 = marks.clone();
    let s = Store::open(&t).with_hook(Arc::new(move |st| {
        m2.lock().unwrap().push((st.step, st.after, Instant::now()));
        Ok(())
    }));
    let (start, mut p) = (Instant::now(), Paced { lat: vec![], late: vec![], busy: 0 });
    for i in 0..count {
        let due = start + every * i as u32;
        std::thread::sleep(due.saturating_duration_since(Instant::now()));
        p.late.push(due.elapsed().as_micros() as u64);
        let conv = if i % 2 == 0 { ID.to_string() } else { format!("conv-pace-{}", i / 2 % 5) };
        marks.lock().unwrap().clear();
        let t0 = Instant::now();
        let r = s.transact(NOW, Intake::Accept, |snap| snap.submit(switch(&format!("pace-{i:03}"), NOW + i, &conv, None), NOW));
        p.lat.push(t0.elapsed().as_micros() as u64);
        if p.lat[i as usize] >= 100_000 {
            let m = marks.lock().unwrap();
            let at = |step: Step, after: bool| m.iter().find(|x| x.0 == step && x.1 == after).map(|x| x.2.duration_since(t0).as_micros() as u64);
            let tm = s.last_timing();
            println!(
                "SLOW send {i}: total={}us lock_wait={}us (tries {}) lock_held={}us | at_us from the call: lock_taken={:?} write1_start={:?} write2_end={:?} syncfile_end={:?} rename_end={:?} syncdir_end={:?}",
                p.lat[i as usize], tm.wait_us, tm.lock_attempts, tm.hold_us, at(Step::Lock, true), at(Step::Write1, false), at(Step::Write2, true), at(Step::SyncFile, true), at(Step::Rename, true), at(Step::SyncDir, true)
            );
        }
        match r {
            Ok(_) => {}
            Err(Error::Busy) => p.busy += 1,
            Err(e) => panic!("send {i}: {e:?}"),
        }
        println!("PACED send {i}/{count} key={conv} latency_us={} schedule_offset_us={} busy_so_far={}", p.lat[i as usize], p.late[i as usize], p.busy);
    }
    p
}

#[test]
fn a_paced_sender_is_taken_in_every_time_on_the_first_try() {
    let p = paced(6, Duration::from_millis(50));
    assert_eq!((p.lat.len(), p.busy), (6, 0));
}

/// 60 sends over 10 minutes, one every 10 s, the shared key and rotating keys in turn, each one try:
/// 60 of 60 taken in on the first try, zero Busy, and the 57th smallest latency (the p95 of 60) under 100 ms.
/// `cargo test --release --locked -p tally_terminal_host --test handoff_proc -- --ignored --nocapture --test-threads=1 perf_paced_submit`
#[test]
#[ignore = "controlled run: 10 minutes, Release, this host as it is used, run alone"]
fn perf_paced_submit() {
    if cfg!(debug_assertions) {
        panic!("the performance acceptance is a Release run (cargo test --release --locked)");
    }
    let sampler = Sampler::start();
    let before = before_the_run(&sampler);
    host_facts(&std::env::temp_dir());
    let run_from = Instant::now();
    let p = paced(60, Duration::from_secs(10));
    let (mut lat, mut late) = (p.lat.clone(), p.late.clone());
    let (p50, p95, p99, max) = (pct(&mut lat, 0.5), pct(&mut lat, 0.95), pct(&mut lat, 0.99), *lat.last().unwrap());
    println!("PACED sends=60 taken_first_try={} busy={} p50_us={p50} p95_us={p95} (57th) p99_us={p99} max_us={max} schedule_offset_us median={} max={}", 60 - p.busy, p.busy, pct(&mut late, 0.5), *late.last().unwrap());
    assert_eq!(p.busy, 0, "every send must be taken in the first time");
    assert!(p95 < 100_000, "the 57th of 60 latencies is {p95} us: not under 100 ms");
    judge(sampler, &before, run_from, &[]);
}

// ---- burst ----

fn outcome<R>(r: &Result<R, Error>) -> String {
    match r {
        Ok(_) => "ok".into(),
        Err(Error::Busy) => "busy".into(),
        Err(e) => format!("error {e:?}"),
    }
}

fn revision(s: &Store) -> u64 {
    s.read().map_or(0, |x| x.header.revision)
}

/// A file the other side waits for appears whole or not at all (a half-written one would be read as empty).
fn publish(f: &Path, text: &str) {
    let tmp = f.with_extension("tmp");
    std::fs::write(&tmp, text).unwrap();
    std::fs::rename(&tmp, f).unwrap();
}

fn wait_for(f: &Path) {
    let t0 = Instant::now();
    while !f.exists() {
        assert!(t0.elapsed() < Duration::from_secs(120), "{} never appeared", f.display());
        std::thread::yield_now();
    }
}

/// One writer of one wave: (A) one try to take in a new request, (B) tries at 0, 2, 4 and 6 s to advance
/// the request that is already on disk (stopping at the first that works). Times are wall clock in
/// microseconds, the same clock in every writer.
pub fn child(t: &Path, out: &Path) {
    let num = |k: &str| std::env::var(k).unwrap().parse::<u64>().unwrap();
    let (n, w) = (num("HANDOFF_N"), num("HANDOFF_W"));
    let same = std::env::var("HANDOFF_KEYS").unwrap() == "same";
    let s = Store::open(t);
    std::fs::write(out.join(format!("ready-{w}-{n}")), "").unwrap();
    wait_for(&out.join(format!("goA-{w}")));
    let conv = if same { ID.to_string() } else { format!("burst-new-{n}") };
    let rev_before = revision(&s);
    let t0 = wall_us();
    let r = s.transact(NOW, Intake::Accept, |snap| snap.submit(switch(&format!("new-{w}-{n}"), NOW + w, &conv, None), NOW));
    let a = json!({ "t0": t0, "t1": wall_us(), "outcome": outcome(&r), "revBefore": rev_before, "revAfter": revision(&s) });
    publish(&out.join(format!("a-{w}-{n}.json")), &a.to_string());
    wait_for(&out.join(format!("goB-{w}")));
    let (b0, owner, rev_before) = (Instant::now(), me(), revision(&s));
    let mut tries = vec![];
    for tick in 0..4u64 {
        std::thread::sleep((b0 + Duration::from_secs(2 * tick)).saturating_duration_since(Instant::now()));
        let att = NewAttempt { id: format!("batt-{w}-{n}"), request_id: format!("pend-{w}-{n}"), key: key(&format!("burst-pend-{w}-{n}")), source_account: None, target_account: "B".into(), window: None, exec_generation: 1, owner: owner.clone(), retry_of: None };
        let t0 = wall_us();
        let r = s.transact(NOW, Intake::Accept, |snap| snap.prepare(att, &|_| true, NOW));
        tries.push(json!({ "t0": t0, "t1": wall_us(), "outcome": outcome(&r) }));
        if !matches!(r, Err(Error::Busy)) {
            break;
        }
    }
    let b = json!({ "tries": tries, "revBefore": rev_before, "revAfter": revision(&s) });
    publish(&out.join(format!("b-{w}-{n}.json")), &b.to_string());
}

/// One try of one writer: (writer, start, end, outcome).
type Try = (u64, u64, u64, String);

fn read_json(f: &Path) -> Value {
    serde_json::from_slice(&std::fs::read(f).unwrap_or_else(|e| panic!("{}: {e}", f.display()))).unwrap()
}

fn tries_of(v: &Value, writer: u64) -> Vec<Try> {
    let one = |x: &Value| (writer, x["t0"].as_u64().unwrap(), x["t1"].as_u64().unwrap(), x["outcome"].as_str().unwrap().to_string());
    match v.get("tries") {
        Some(list) => list.as_array().unwrap().iter().map(one).collect(),
        None => vec![one(v)],
    }
}

/// How many OTHER writers' successful tries ended inside `[from, to]`.
fn others_ok(all: &[Try], me: u64, from: u64, to: u64) -> usize {
    all.iter().filter(|t| t.0 != me && t.3 == "ok" && t.2 >= from && t.2 <= to).count()
}

/// `waves` waves, one per `period`, alternating the shared key and one key per writer. Returns the
/// conditions that block the acceptance (each is also printed with the numbers behind it).
fn burst(waves: u64, period: Duration) -> Vec<String> {
    let t = tally();
    let out = t.parent().unwrap().join("out");
    std::fs::create_dir_all(&out).unwrap();
    let s = Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() });
    s.create("g").unwrap();
    let first = Instant::now();
    let (mut busy_waves, mut overtaken_waves) = ([0u32; 2], [0u32; 2]);
    let mut blockers = vec![];
    for w in 0..waves {
        std::thread::sleep((first + period * w as u32).saturating_duration_since(Instant::now()));
        let (kind, ki) = if w % 2 == 0 { ("same", 0) } else { ("distinct", 1) };
        for n in 0..4 {
            s.transact(NOW, Intake::Accept, |snap| snap.submit(switch(&format!("pend-{w}-{n}"), NOW + w, &format!("burst-pend-{w}-{n}"), None), NOW)).unwrap();
        }
        let rev0 = revision(&s);
        let mut kids: Vec<Child> = (0..4u32).map(|n| spawn("burst", &t, &[("HANDOFF_N", n.to_string()), ("HANDOFF_W", w.to_string()), ("HANDOFF_KEYS", kind.into()), ("HANDOFF_OUT", out.display().to_string())])).collect();
        (0..4).for_each(|n| wait_for(&out.join(format!("ready-{w}-{n}"))));
        std::fs::write(out.join(format!("goA-{w}")), "").unwrap();
        (0..4).for_each(|n| wait_for(&out.join(format!("a-{w}-{n}.json"))));
        let a: Vec<Value> = (0..4).map(|n| read_json(&out.join(format!("a-{w}-{n}.json")))).collect();
        // A refused (Busy) new request says so and leaves no trace; a taken one is on disk; one revision per taken one.
        let snap = s.read().unwrap();
        for (n, v) in a.iter().enumerate() {
            let known = snap.requests.contains_key(&format!("new-{w}-{n}"));
            match v["outcome"].as_str().unwrap() {
                "ok" => assert!(known, "wave {w} writer {n}: reported taken in but is not on disk"),
                "busy" => assert!(!known, "wave {w} writer {n}: reported Busy but the request is on disk"),
                other => panic!("wave {w} writer {n}: {other}"),
            }
        }
        let taken = a.iter().filter(|v| v["outcome"] == "ok").count() as u64;
        assert_eq!(snap.header.revision, rev0 + taken, "wave {w}: one revision per request taken in, none for a Busy");
        std::fs::write(out.join(format!("goB-{w}")), "").unwrap();
        for k in &mut kids {
            assert!(k.wait().unwrap().success(), "wave {w}: a writer failed");
        }
        let b: Vec<Value> = (0..4).map(|n| read_json(&out.join(format!("b-{w}-{n}.json")))).collect();
        let by_writer: Vec<Vec<Try>> = (0..4u64).map(|n| tries_of(&a[n as usize], n).into_iter().chain(tries_of(&b[n as usize], n)).collect()).collect();
        let all: Vec<Try> = by_writer.concat();
        if a.iter().any(|v| v["outcome"] == "busy") {
            busy_waves[ki] += 1;
        }
        let mut overtaken = false;
        for n in 0..4u64 {
            let tb = tries_of(&b[n as usize], n);
            let first_ok = tb.iter().find(|t| t.3 == "ok");
            let progress_s = first_ok.map(|t| (t.2 - tb[0].1) as f64 / 1e6);
            let busy_b = tb.iter().filter(|t| t.3 == "busy").count();
            let waited_to = first_ok.map_or(tb.last().unwrap().2, |t| t.2);
            let others = others_ok(&all, n, tb[0].1, waited_to);
            println!(
                "BURST wave={w} {kind} writer={n} A={} {:.1}ms rev {}->{} | B first_progress={} busy_tries={busy_b} others_ok_while_waiting={others} rev {}->{}",
                a[n as usize]["outcome"].as_str().unwrap(),
                (by_writer[n as usize][0].2 - by_writer[n as usize][0].1) as f64 / 1000.0,
                a[n as usize]["revBefore"],
                a[n as usize]["revAfter"],
                progress_s.map_or("NONE".into(), |s| format!("{s:.3}s")),
                b[n as usize]["revBefore"],
                b[n as usize]["revAfter"],
            );
            if tb.iter().any(|t| t.3 != "ok" && t.3 != "busy") {
                panic!("wave {w} writer {n}: {:?}", tb);
            }
            if tb.len() >= 3 && tb[..3].iter().all(|t| t.3 == "busy") && others_ok(&all, n, tb[0].1, tb[2].2) >= 3 {
                blockers.push(format!("wave {w} writer {n}: three Busy in a row while {} others got through (fairness fix needed)", others_ok(&all, n, tb[0].1, tb[2].2)));
            }
            if progress_s.is_none_or(|s| s > 6.0) {
                blockers.push(format!("wave {w} writer {n}: a request on disk that could advance made no progress within 6 s ({progress_s:?})"));
            }
            // Overtaken and expired: a Busy try while a writer that started later committed inside it.
            overtaken |= by_writer[n as usize].iter().filter(|t| t.3 == "busy").any(|x| all.iter().any(|y| y.0 != n && y.3 == "ok" && y.1 > x.1 && y.2 <= x.2));
        }
        overtaken_waves[ki] += u32::from(overtaken);
    }
    for (ki, kind) in ["same", "distinct"].iter().enumerate() {
        if busy_waves[ki] >= 2 {
            blockers.push(format!("{} of the {kind} waves had a new request answered Busy (limit: fewer than 2)", busy_waves[ki]));
        }
        if overtaken_waves[ki] >= 2 {
            blockers.push(format!("in {} of the {kind} waves a waiting writer was overtaken by a later one and expired", overtaken_waves[ki]));
        }
    }
    println!("BURST summary: waves={waves} busy_waves same/distinct={:?} overtaken_waves same/distinct={:?} blockers={}", busy_waves, overtaken_waves, blockers.len());
    blockers
}

#[test]
fn a_burst_of_four_writers_is_recorded_wave_by_wave() {
    burst(2, Duration::from_secs(1));
}

/// 20 waves, one per minute (the shared key and one key per writer in turn): four real writers are
/// released together; each wave first sends a NEW request (one try) and then advances a request that is
/// ALREADY ON DISK (tries at 0, 2, 4, 6 s). The blocking conditions are in the plan (package 2, second
/// fix round, section 4); any of them fails the test, after every number is printed.
/// `cargo test --release --locked -p tally_terminal_host --test handoff_proc -- --ignored --nocapture --test-threads=1 burst_progress`
#[test]
#[ignore = "controlled run: 20 minutes, Release, this host as it is used, run alone"]
fn burst_progress() {
    if cfg!(debug_assertions) {
        panic!("the acceptance is a Release run (cargo test --release --locked)");
    }
    let sampler = Sampler::start();
    let before = before_the_run(&sampler);
    host_facts(&std::env::temp_dir());
    let run_from = Instant::now();
    let blockers = burst(20, Duration::from_secs(60));
    println!("BURST blockers: {blockers:#?}");
    judge(sampler, &before, run_from, &[]);
    assert!(blockers.is_empty(), "blocking conditions: {blockers:#?}");
}
