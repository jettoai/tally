//! The snapshot with REAL processes: SIGKILL at every step of the write, a supervisor killed between
//! X and Y, many processes writing the same and different keys, and successors racing for one dead
//! owner's request. A child is this test binary run again (`child_entry`), never a thread.
//!
//! Two kinds of race test. The DAILY ones (default 40 operations per process, `HANDOFF_RACE_OPS`) check
//! correctness only: zero loss, zero duplicate, zero cross-key. The CONTROLLED ones are `#[ignore]` and run
//! on their own: `perf_normal_load_*` (Release, this host as it is used, p95 under 100 ms as a hard assertion) and
//! `matrix_*` (the six 1/4/16 x same/distinct cells at 1,000 operations with a time limit, progress
//! every 100 and per-process wait statistics), `perf_paced_submit` (60 sends, one per 10 s) and `burst_progress`
//! (four writers released together, 20 waves, one per minute); the last two live in `handoff_proc/burst.rs`.
mod common;
use common::hostload::{before_the_run, bounded, host_facts, idle_from_iostat, Sampler, Window};
use common::scratch;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::os::unix::io::AsRawFd;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tally_terminal_host::handoff::store::Step;
use tally_terminal_host::handoff::*;
use tally_terminal_host::proc_tty::start_text;
use tally_terminal_host::recovery::Proc;
use tally_terminal_host::restart_request::Kind;

const NOW: u64 = 1_800_000_000_000;
const ID: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";

fn me() -> Proc {
    let pid = std::process::id();
    Proc { pid, start: start_text(pid).expect("this process has a start") }
}
fn really_alive(p: &Proc) -> bool {
    start_text(p.pid).as_deref() == Some(p.start.as_str())
}
fn key(conv: &str) -> ConvKey {
    ConvKey::new("claude", "/work/a", conv)
}
fn switch(id: &str, epoch: u64, conv: &str, owner: Option<Proc>) -> NewRequest {
    NewRequest { id: id.into(), source: "shell".into(), scope: Scope::Conversation { key: key(conv) }, kind: Kind::Switch, target: "B".into(), source_epoch_ms: epoch, owner }
}
fn tally() -> PathBuf {
    scratch("handoff-proc").join(".tally")
}
fn temp_files(s: &Store) -> usize {
    std::fs::read_dir(s.dir()).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().starts_with(".handoff-tmp-")).count()
}

fn spawn(mode: &str, tally: &Path, env: &[(&str, String)]) -> Child {
    let mut c = Command::new(std::env::current_exe().unwrap());
    c.args(["--exact", "child_entry", "--nocapture", "--test-threads=1"]).env("HANDOFF_CHILD", mode).env("HANDOFF_TALLY", tally).stdout(Stdio::null());
    for (k, v) in env {
        c.env(k, v);
    }
    c.spawn().unwrap()
}

fn step_name(s: &str) -> Step {
    match s {
        "Lock" => Step::Lock,
        "Write1" => Step::Write1,
        "Write2" => Step::Write2,
        "SyncFile" => Step::SyncFile,
        "Rename" => Step::Rename,
        "SyncDir" => Step::SyncDir,
        other => panic!("{other}"),
    }
}

fn store_with_kill(t: &Path) -> Store {
    let at = std::env::var("HANDOFF_KILL_AT").ok().map(|v| {
        let (step, when) = v.split_once(':').unwrap();
        (step_name(step), when == "after")
    });
    let s = Store::open(t);
    match at {
        // SAFETY: SIGKILL to the calling thread: `kill(getpid())` is delivered later and lets the test thread race on to exit(0).
        Some((step, after)) => s.with_hook(Arc::new(move |st| {
            if st.step == step && st.after == after {
                unsafe { libc::raise(libc::SIGKILL) };
            }
            Ok(())
        })),
        None => s,
    }
}

fn pct(v: &mut [u64], p: f64) -> u64 {
    v.sort_unstable();
    v[((v.len() as f64 * p).ceil() as usize).saturating_sub(1).min(v.len() - 1)]
}

/// What a child process does; the parent test reads the files it leaves.
#[test]
fn child_entry() {
    let Ok(mode) = std::env::var("HANDOFF_CHILD") else { return };
    let t = PathBuf::from(std::env::var("HANDOFF_TALLY").unwrap());
    let out = std::env::var("HANDOFF_OUT").map(PathBuf::from).unwrap_or_default();
    match mode.as_str() {
        "kill_submit" => {
            let s = store_with_kill(&t);
            s.transact(NOW, Intake::Accept, |snap| snap.submit(switch("victim", NOW, ID, None), NOW)).unwrap();
        }
        "kill_create" => {
            store_with_kill(&t).create("g").unwrap();
        }
        "supervisor" => {
            // Prepare a move X to B, go as far as HANDOFF_PHASE, and die there.
            let phase: u32 = std::env::var("HANDOFF_PHASE").unwrap().parse().unwrap();
            let s = Store::open(&t);
            let owner = me();
            s.transact(NOW, Intake::Accept, |snap| snap.submit(switch("r1", NOW, ID, Some(owner.clone())), NOW)).unwrap();
            let att = NewAttempt { id: "att".into(), request_id: "r1".into(), key: key(ID), source_account: Some("A".into()), target_account: "B".into(), window: None, exec_generation: 1, owner: owner.clone(), retry_of: None };
            s.transact(NOW, Intake::Accept, |snap| snap.prepare(att, &really_alive, NOW)).unwrap();
            if phase >= 1 {
                s.transact(NOW, Intake::Finish, |snap| snap.start("att", 1, NOW).map(|_| ())).unwrap();
            }
            if phase >= 2 {
                s.transact(NOW, Intake::Finish, |snap| snap.running("att", owner.clone(), 1, NOW)).unwrap();
            }
            // SAFETY: SIGKILL to this process.
            unsafe { libc::raise(libc::SIGKILL) };
        }
        "race" => race_child(&t, &out),
        "hold_lock" => hold_lock(&t, &out),
        "successor" => successor_child(&t, &out),
        "burst" => burst::child(&t, &out),
        other => panic!("{other}"),
    }
    std::process::exit(0);
}

/// Takes the store's lock and keeps it for `HANDOFF_HOLD_MS` (0: until it is killed).
fn hold_lock(t: &Path, out: &Path) {
    let ms: u64 = std::env::var("HANDOFF_HOLD_MS").unwrap().parse().unwrap();
    let f = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).open(t.join("handoff").join("handoff.lock")).unwrap();
    // SAFETY: flock on a descriptor this function owns.
    assert_eq!(unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX) }, 0);
    std::fs::write(out.join("locked"), "").unwrap();
    if ms == 0 {
        loop {
            std::thread::sleep(Duration::from_secs(60));
        }
    }
    std::thread::sleep(Duration::from_millis(ms));
}

/// What one writer process saw of the lock and of its own progress.
#[derive(Default)]
struct Acc {
    lat: Vec<u64>,
    wait: Vec<u64>,
    hold: Vec<u64>,
    busy: u64,
    busy_run: u64,
    max_busy_run: u64,
    busy_us: u64,
    done: u64,
    longest_gap_us: u64,
}

/// The conversation key of operation `i` of writer `n`: one shared key, or (distinct) a new key of its own
/// every 100 operations, so a writer works on `ops / 100` keys and each key's first request is a whole hand-off.
fn distinct_key(same: bool, n: u32, i: u64) -> String {
    if same { ID.to_string() } else { format!("conv-p{n}-k{}", i / 100) }
}

fn race_child(t: &Path, out: &Path) {
    let n: u32 = std::env::var("HANDOFF_N").unwrap().parse().unwrap();
    let ops: u64 = std::env::var("HANDOFF_OPS").unwrap().parse().unwrap();
    let cell_secs: u64 = std::env::var("HANDOFF_CELL_SECS").ok().and_then(|v| v.parse().ok()).unwrap_or(1800);
    let same = std::env::var("HANDOFF_KEYS").unwrap() == "same";
    let every: u64 = std::env::var("HANDOFF_RACE_PROGRESS").ok().and_then(|v| v.parse().ok()).unwrap_or(0);
    let s = Store::open(t);
    let owner = me();
    let start = Instant::now();
    let deadline = start + Duration::from_secs(cell_secs);
    let mut acc = Acc::default();
    let mut last_progress = start;
    let write = |acc: &Acc, stalled: bool| {
        let stats = serde_json::json!({ "lat": acc.lat, "wait": acc.wait, "hold": acc.hold, "busy": acc.busy, "maxBusyRun": acc.max_busy_run, "busyUs": acc.busy_us, "done": acc.done, "longestGapUs": acc.longest_gap_us, "stalled": stalled });
        std::fs::write(out.join(format!("stats-{n}.json")), stats.to_string()).unwrap();
    };
    let mut retry = |acc: &mut Acc, f: &dyn Fn(&Store) -> Result<(), Error>| {
        let t0 = Instant::now();
        loop {
            let a0 = Instant::now();
            match f(&s) {
                Ok(()) => break,
                Err(Error::Busy) => {
                    // The store gave up at its own deadline and changed nothing; this is the caller's retry, bounded by the cell.
                    acc.busy += 1;
                    acc.busy_run += 1;
                    acc.max_busy_run = acc.max_busy_run.max(acc.busy_run);
                    acc.busy_us += a0.elapsed().as_micros() as u64;
                    if Instant::now() > deadline {
                        write(acc, true);
                        eprintln!("STALLED p{n} done={} busy={}", acc.done, acc.busy);
                        std::process::exit(3);
                    }
                }
                Err(e) => panic!("{e:?}"),
            }
        }
        acc.busy_run = 0;
        let tm = s.last_timing();
        acc.lat.push(t0.elapsed().as_micros() as u64);
        acc.wait.push(tm.wait_us);
        acc.hold.push(tm.hold_us);
        acc.done += 1;
        acc.longest_gap_us = acc.longest_gap_us.max(last_progress.elapsed().as_micros() as u64);
        last_progress = Instant::now();
    };
    for i in 0..ops {
        let id = format!("p{n}-{i:05}");
        let conv = distinct_key(same, n, i);
        if every > 0 && i % every == 0 {
            eprintln!("PROGRESS p{n} op={i}/{ops} t={:.0}s busy={}", start.elapsed().as_secs_f64(), acc.busy);
        }
        retry(&mut acc, &|s| s.transact(NOW, Intake::Accept, |snap| snap.submit(switch(&id, NOW + i, &conv, None), NOW)).map(|_| ()));
        if !same && i % 100 == 0 {
            let att = format!("att-p{n}-{i:05}");
            let a = NewAttempt { id: att.clone(), request_id: id.clone(), key: key(&conv), source_account: None, target_account: "B".into(), window: None, exec_generation: 1, owner: owner.clone(), retry_of: None };
            let ev = Arrival { account: "B".into(), conversation: conv.clone(), cwd: "/work/a".into(), child: owner.clone(), child_generation: 1_000 + i, exec_generation: 1, identity_uuid: None, identity_email: None, model_confirmed: false };
            retry(&mut acc, &|s| s.transact(NOW, Intake::Accept, |snap| snap.prepare(a.clone(), &|_| true, NOW)));
            retry(&mut acc, &|s| s.transact(NOW, Intake::Finish, |snap| snap.start(&att, 1, NOW).map(|_| ())));
            retry(&mut acc, &|s| s.transact(NOW, Intake::Finish, |snap| snap.running(&att, owner.clone(), 1, NOW)));
            retry(&mut acc, &|s| s.transact(NOW, Intake::Finish, |snap| snap.arrive(&att, &ev, NOW).map(|_| ())));
        }
    }
    write(&acc, false);
}

fn successor_child(t: &Path, out: &Path) {
    let n: u32 = std::env::var("HANDOFF_N").unwrap().parse().unwrap();
    let go = out.join("go");
    while !go.exists() {
        std::thread::yield_now();
    }
    let s = Store::open(t);
    let owner = me();
    let verdict = (|| -> Result<String, Error> {
        s.transact(NOW, Intake::Accept, |snap| snap.claim_orphan("r1", &owner, &really_alive, NOW))?;
        let a = NewAttempt { id: format!("att-{n}"), request_id: "r1".into(), key: key(ID), source_account: Some("A".into()), target_account: "B".into(), window: None, exec_generation: 1, owner: owner.clone(), retry_of: None };
        s.transact(NOW, Intake::Accept, |snap| snap.prepare(a, &really_alive, NOW))?;
        s.transact(NOW, Intake::Finish, |snap| snap.start(&format!("att-{n}"), 1, NOW).map(|_| ()))?;
        s.transact(NOW, Intake::Finish, |snap| snap.running(&format!("att-{n}"), owner.clone(), 1, NOW))?;
        let ev = Arrival { account: "B".into(), conversation: ID.into(), cwd: "/work/a".into(), child: owner.clone(), child_generation: 5_000 + u64::from(n), exec_generation: 1, identity_uuid: None, identity_email: None, model_confirmed: false };
        let r = s.transact(NOW, Intake::Finish, |snap| snap.arrive(&format!("att-{n}"), &ev, NOW))?;
        Ok(format!("{r:?}"))
    })();
    let line = match verdict {
        Ok(v) => v,
        Err(Error::Busy) => "Busy".into(),
        Err(e) => format!("Refused {e:?}"),
    };
    std::fs::write(out.join(format!("verdict-{n}")), line).unwrap();
}

#[test]
fn a_kill_at_every_step_of_the_write_leaves_a_whole_old_or_whole_new_version() {
    let combos: Vec<(&str, &str)> = ["Lock", "Write1", "Write2", "SyncFile", "Rename", "SyncDir"].iter().flat_map(|s| [(*s, "before"), (*s, "after")]).collect();
    let mut seen_new = 0;
    for (step, when) in &combos {
        let t = tally();
        let s = Store::open(&t);
        Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() }).create("g").unwrap();
        s.transact(NOW, Intake::Accept, |snap| snap.submit(switch("r0", NOW, ID, None), NOW)).unwrap();
        let before = s.read().unwrap();
        let status = spawn("kill_submit", &t, &[("HANDOFF_KILL_AT", format!("{step}:{when}"))]).wait().unwrap();
        assert_eq!(status.signal(), Some(libc::SIGKILL), "{step}:{when}: the child must die by the kill, not finish");
        let after = s.read().unwrap_or_else(|e| panic!("{step}:{when}: not a whole snapshot: {e:?}"));
        let renamed = (*step == "Rename" && *when == "after") || *step == "SyncDir";
        if renamed {
            seen_new += 1;
            assert_eq!(after.header.revision, before.header.revision + 1, "{step}:{when}");
            assert!(after.requests.contains_key("victim"));
        } else {
            assert_eq!(after, before, "{step}:{when}: only the whole previous version is visible");
        }
        let torn = matches!((*step, *when), ("Write1", _) | ("Write2", _) | ("SyncFile", _) | ("Rename", "before"));
        assert_eq!(temp_files(&s) > 0, torn, "{step}:{when}: a temp file is left exactly while the write was in flight");
        // The lock died with the process: the next writer is not blocked and sweeps the temp file.
        s.transact(NOW, Intake::Accept, |snap| snap.submit(switch("next", NOW + 1, ID, None), NOW)).unwrap();
        assert_eq!(s.last_lock_attempts(), 1, "{step}:{when}: the dead holder's lock was free at the first try");
        assert_eq!(temp_files(&s), 0);
    }
    assert_eq!(seen_new, 3, "Rename:after, SyncDir:before, SyncDir:after");
}

#[test]
fn a_kill_while_creating_leaves_nothing_or_a_whole_store_and_creating_again_works() {
    for step in ["Lock", "Write1", "Write2", "SyncFile", "Rename", "SyncDir"] {
        for when in ["before", "after"] {
            let t = tally();
            let status = spawn("kill_create", &t, &[("HANDOFF_KILL_AT", format!("{step}:{when}"))]).wait().unwrap();
            assert_eq!(status.signal(), Some(libc::SIGKILL), "{step}:{when}");
            let s = Store::open(&t);
            match s.read() {
                Ok(_) | Err(Error::Missing) => {}
                Err(e) => panic!("{step}:{when}: a half-made store: {e:?}"),
            }
            let first = s.create("g2").unwrap();
            let again = s.create("g3").unwrap();
            assert!(!again, "{step}:{when}: the second enabling finds a whole store");
            let g = s.read().unwrap().header.home_generation;
            assert_eq!(g, if first { "g2" } else { "g" }, "{step}:{when}");
        }
    }
}

/// X is pinned to A; a supervisor moves it to B and is killed in phase 0 (prepared), 1 (starting) or
/// 2 (running). Whole previous pin visible in all three; only a never-started move may be taken over.
#[test]
fn a_supervisor_killed_between_x_and_y_leaves_the_pin_and_a_findable_attempt() {
    for phase in 0..=2u32 {
        let t = tally();
        let s = Store::open(&t);
        Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() }).create("g").unwrap();
        s.transact(NOW, Intake::Finish, |snap| {
            snap.set_pin(&key(ID), "A", Some("u-a".into()), None, NOW)?;
            Ok(())
        })
        .unwrap();
        let pinned = s.read().unwrap().conversation(&key(ID)).unwrap().pin.clone().unwrap();
        let status = spawn("supervisor", &t, &[("HANDOFF_PHASE", phase.to_string())]).wait().unwrap();
        assert_eq!(status.signal(), Some(libc::SIGKILL));
        let snap = s.read().unwrap();
        assert_eq!(snap.conversation(&key(ID)).unwrap().pin.as_ref(), Some(&pinned), "phase {phase}: the pin is whole");
        let want = [Phase::Prepared, Phase::Starting, Phase::Running][phase as usize].clone();
        assert_eq!(snap.attempts["att"].phase, want, "phase {phase}: the unfinished attempt is on disk for whoever comes next");
        // Whoever comes next, with real liveness: the owner is a corpse.
        let settled = s.transact(NOW, Intake::Finish, |snap| Ok(snap.recover(&really_alive, NOW))).unwrap();
        assert_eq!(settled, vec!["att".to_string()]);
        let snap = s.read().unwrap();
        let me = me();
        let a = NewAttempt { id: "att2".into(), request_id: "r1".into(), key: key(ID), source_account: Some("A".into()), target_account: "B".into(), window: None, exec_generation: 1, owner: me.clone(), retry_of: None };
        let claimed = s.transact(NOW, Intake::Accept, |snap| snap.claim_orphan("r1", &me, &really_alive, NOW));
        if phase == 0 {
            assert_eq!(snap.attempts["att"].phase, Phase::Interrupted { why: Why::OwnerDied });
            claimed.unwrap();
            s.transact(NOW, Intake::Accept, |snap| snap.prepare(a, &really_alive, NOW)).unwrap();
            s.transact(NOW, Intake::Finish, |snap| snap.start("att2", 1, NOW).map(|_| ())).unwrap();
            s.transact(NOW, Intake::Finish, |snap| snap.running("att2", me.clone(), 1, NOW)).unwrap();
            let ev = Arrival { account: "B".into(), conversation: ID.into(), cwd: "/work/a".into(), child: me.clone(), child_generation: 9, exec_generation: 1, identity_uuid: None, identity_email: None, model_confirmed: false };
            assert_eq!(s.transact(NOW, Intake::Finish, |snap| snap.arrive("att2", &ev, NOW)), Ok(Arrived::Committed));
            assert_eq!(s.read().unwrap().conversation(&key(ID)).unwrap().pin.as_ref().unwrap().account, "B");
        } else {
            assert_eq!(snap.attempts["att"].phase, Phase::Interrupted { why: Why::OutcomeUnknown });
            assert_eq!(claimed, Err(Error::Refused(Refusal::NotPending)), "phase {phase}: a child may be running; nobody starts it again");
            assert_eq!(s.read().unwrap().conversation(&key(ID)).unwrap().pin.as_ref(), Some(&pinned));
        }
    }
}

struct Race {
    line: String,
    p95_us: u64,
}

/// One cell: `procs` real writer processes, `ops` requests each, same or distinct conversation keys.
/// Past `limit_secs` the children (these handles only) are killed and the test fails with each one's
/// progress; the children stop retrying at the same limit and say so.
fn race(procs: u32, keys: &str, ops: u64, progress: u64, limit_secs: u64) -> Race {
    let t = tally();
    let out = t.parent().unwrap().join("out");
    std::fs::create_dir_all(&out).unwrap();
    let s = Store::open(&t);
    Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() }).create("g").unwrap();
    let started = Instant::now();
    let mut kids: Vec<Child> = (0..procs)
        .map(|n| {
            spawn(
                "race",
                &t,
                &[("HANDOFF_N", n.to_string()), ("HANDOFF_OPS", ops.to_string()), ("HANDOFF_KEYS", keys.into()), ("HANDOFF_OUT", out.display().to_string()), ("HANDOFF_RACE_PROGRESS", progress.to_string()), ("HANDOFF_CELL_SECS", limit_secs.to_string())],
            )
        })
        .collect();
    while kids.iter_mut().any(|k| k.try_wait().unwrap().is_none()) {
        if started.elapsed().as_secs() > limit_secs + 30 {
            for k in &mut kids {
                let _ = k.kill();
                let _ = k.wait();
            }
            panic!("TIMEOUT after {limit_secs}s: procs={procs} keys={keys} ops/proc={ops}");
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    let statuses: Vec<_> = kids.iter_mut().map(|k| k.wait().unwrap()).collect();
    let wall = started.elapsed();
    // The 30 extra seconds above only collect what is left; a cell that ran past its own limit failed.
    assert!(wall.as_secs_f64() <= limit_secs as f64, "TIMEOUT: the cell took {:.1}s against its limit of {limit_secs}s: procs={procs} keys={keys} ops/proc={ops}", wall.as_secs_f64());
    let snap = s.read().unwrap();
    let lifecycles = (0..ops).filter(|i| i % 100 == 0).count() as u64;
    let distinct = keys == "distinct";
    let key_count = if distinct { u64::from(procs) * lifecycles } else { 1 };
    let per_proc_txns = ops + if distinct { 4 * lifecycles } else { 0 };
    // Per-process wait statistics first: a stalled or failed writer is reported with its numbers.
    let (mut lat, mut wait, mut hold) = (vec![], vec![], vec![]);
    let (mut busy, mut worst_run, mut worst_gap_us) = (0u64, 0u64, 0u64);
    let mut procs_line = vec![];
    for n in 0..procs {
        let Ok(raw) = std::fs::read(out.join(format!("stats-{n}.json"))) else { panic!("p{n} left no statistics (exit {:?})", statuses[n as usize]) };
        let v: serde_json::Value = serde_json::from_slice(&raw).unwrap();
        let col = |k: &str| v[k].as_array().unwrap().iter().map(|x| x.as_u64().unwrap()).collect::<Vec<_>>();
        let (done, b, run, busy_us, gap) = (v["done"].as_u64().unwrap(), v["busy"].as_u64().unwrap(), v["maxBusyRun"].as_u64().unwrap(), v["busyUs"].as_u64().unwrap(), v["longestGapUs"].as_u64().unwrap());
        let waited_us = col("wait").iter().sum::<u64>() + busy_us;
        procs_line.push(format!("PROC p{n} done={done}/{per_proc_txns} busy={b} max_consecutive_busy={run} wait_total={:.1}s longest_no_progress={:.2}s stalled={}", waited_us as f64 / 1e6, gap as f64 / 1e6, v["stalled"]));
        assert!(!v["stalled"].as_bool().unwrap() && done == per_proc_txns, "p{n} did not finish: {}", procs_line.last().unwrap());
        lat.extend(col("lat"));
        wait.extend(col("wait"));
        hold.extend(col("hold"));
        busy += b;
        worst_run = worst_run.max(run);
        worst_gap_us = worst_gap_us.max(gap);
    }
    assert!(statuses.iter().all(|s| s.success()), "a writer process failed: {statuses:?}");
    // Zero loss, zero duplicate: every request is either a body or evidence, each with its own seq.
    let mut seqs: Vec<u64> = snap.requests.values().map(|r| r.seq).chain(snap.dedup.seen.values().map(|x| x.seq)).collect();
    let seen_ids: std::collections::BTreeSet<&String> = snap.requests.keys().chain(snap.dedup.seen.keys()).collect();
    let total = (u64::from(procs) * ops) as usize;
    assert_eq!(seen_ids.len(), total, "every request id is known exactly once");
    for n in 0..procs {
        for i in 0..ops {
            let id = format!("p{n}-{i:05}");
            assert!(seen_ids.contains(&id), "{id} was lost");
            // Zero cross-key contamination: its scope is its own writer's key.
            let conv = distinct_key(!distinct, n, i);
            let want = scope_kind(&Scope::Conversation { key: key(&conv) }, Kind::Switch);
            let got = snap.requests.get(&id).map(|r| scope_kind(&r.scope, r.kind)).or_else(|| snap.dedup.seen.get(&id).map(|s| s.scope_kind.clone())).unwrap();
            assert_eq!(got, want, "{id} landed under another key");
        }
    }
    seqs.sort_unstable();
    seqs.dedup();
    assert!(seqs.len() >= total, "sequence numbers are unique");
    assert_eq!(snap.header.revision, u64::from(procs) * per_proc_txns, "one revision per committed transaction: none lost, none repeated");
    let pending: Vec<&Request> = snap.requests.values().filter(|r| r.state == ReqState::Pending).collect();
    assert_eq!(pending.len() as u64, key_count, "one newest pending request per key, everything older superseded");
    let scopes: std::collections::BTreeSet<String> = snap.requests.values().map(|r| scope_kind(&r.scope, r.kind)).chain(snap.dedup.seen.values().map(|x| x.scope_kind.clone())).collect();
    assert_eq!(scopes.len() as u64, key_count, "the requests landed under exactly {key_count} different scopes");
    if distinct {
        for n in 0..procs {
            for k in 0..lifecycles {
                let pin = snap.conversation(&key(&format!("conv-p{n}-k{k}"))).and_then(|c| c.pin.clone()).unwrap_or_else(|| panic!("p{n} key {k} lost its pin"));
                assert_eq!(pin.revision, 1, "p{n} key {k}: its one arrival took effect once");
            }
        }
    }
    let ms = |us: u64| us as f64 / 1000.0;
    let (p50, p95, p99) = (pct(&mut lat.clone(), 0.5), pct(&mut lat.clone(), 0.95), pct(&mut lat.clone(), 0.99));
    let line = format!(
        "RACE procs={procs} keys={keys} ops/proc={ops} txns={} wall={:.1}s revision={} file={}B p50={:.1}ms p95={:.1}ms p99={:.1}ms wait_p95={:.1}ms hold_p95={:.1}ms busy_retries={busy} max_consecutive_busy={worst_run} longest_no_progress={:.2}s",
        lat.len(),
        wall.as_secs_f64(),
        snap.header.revision,
        std::fs::metadata(s.file()).unwrap().len(),
        ms(p50),
        ms(p95),
        ms(p99),
        ms(pct(&mut wait.clone(), 0.95)),
        ms(pct(&mut hold, 0.95)),
        worst_gap_us as f64 / 1e6,
    );
    for l in &procs_line {
        println!("{l}");
    }
    println!("{line}");
    Race { line, p95_us: p95 }
}

/// A cell that finishes past its own limit fails, even when every writer finished: the 30 seconds after
/// the limit are for collecting what is left, not for more work.
#[test]
#[should_panic(expected = "TIMEOUT: the cell took")]
fn a_cell_that_finishes_past_its_limit_fails() {
    race(1, "same", 40, 0, 0);
}

/// The reading of the CPU idle share: from the end of the last `iostat` line (any number of disk columns), and a
/// command that does not finish in time gives no reading at all, never a zero (a `top` that hung for 20 minutes).
#[test]
fn the_idle_share_is_read_from_the_end_of_the_last_iostat_line_and_a_hung_command_gives_no_reading() {
    let one_disk = "          disk0       cpu    load average\n    KB/t  tps  MB/s  us sy id   1m   5m   15m\n   15.14 6830 100.95  35 19 46  283.99 284.48 277.84\n   53.45  185  9.68  16 84  0  283.99 284.48 277.84\n";
    assert_eq!(idle_from_iostat(one_disk), Some(0.0));
    assert_eq!(idle_from_iostat(&one_disk.replace("16 84  0", "16 20 64")), Some(64.0));
    let three_disks = "   15.14 6830 100.95  4.17 0 0.00  33.61 0 0.00  35 19 46  1.50 2.50 3.50\n";
    assert_eq!(idle_from_iostat(three_disks), Some(46.0));
    assert_eq!(idle_from_iostat("   1.0 2.0\n"), None);
    assert_eq!(idle_from_iostat(""), None);
    let t0 = Instant::now();
    assert_eq!(bounded("sleep", &["30"], 1), None, "a command still running at the limit is no reading");
    assert!(t0.elapsed() < Duration::from_secs(5), "{:?}", t0.elapsed());
    assert_eq!(bounded("false", &[], 5), None, "a failing command is no reading");
    assert_eq!(bounded("echo", &["x"], 5).as_deref(), Some("x\n"));
}

/// The host rule of the controlled runs (`common::hostload`), with values written out here.
#[test]
fn the_host_is_busy_by_load_per_core_or_by_idle_and_a_window_needs_coverage_and_busy_samples() {
    let cores = common::hostload::cores();
    let at = Instant::now();
    let busy = |load: f64, idle: f64| common::hostload::Sample { at, load, idle }.busy();
    assert!(busy(cores, 90.0) && busy(0.1, 30.0) && !busy(cores - 0.1, 30.1), "load per core >= 1, or idle <= 30%");
    let w = |valid, busy| Window { valid, expected: 10, busy, median_load: 0.0, max_load: 0.0, extreme: 0.0, min_idle: 0.0 };
    assert!(w(9, 0.5).unrepresentative("w", true).is_empty());
    assert_eq!(w(8, 0.9).unrepresentative("w", true).len(), 1, "80% coverage is short of 90%");
    assert_eq!(w(10, 0.49).unrepresentative("w", true).len(), 1, "49% busy is short of half");
    assert_eq!(w(0, 0.0).unrepresentative("w", true).len(), 2, "no sample at all is not a calm host, it is no evidence");
}

fn daily_ops() -> u64 {
    std::env::var("HANDOFF_RACE_OPS").ok().and_then(|v| v.parse().ok()).unwrap_or(40)
}

// ---- daily: correctness only, small, safe to run anywhere ----

#[test]
fn one_process_same_key_and_distinct_keys() {
    race(1, "same", daily_ops(), 0, 300);
    race(1, "distinct", daily_ops(), 0, 300);
}

#[test]
fn four_processes_same_key_and_distinct_keys() {
    race(4, "same", daily_ops(), 0, 900);
    race(4, "distinct", daily_ops(), 0, 900);
}

#[test]
fn sixteen_processes_same_key_and_distinct_keys() {
    race(16, "same", daily_ops(), 0, 3600);
    race(16, "distinct", daily_ops(), 0, 3600);
}

// ---- the lock, with real processes ----

fn lock_holder(t: &Path, out: &Path, hold_ms: u64) -> Child {
    let _ = std::fs::remove_file(out.join("locked"));
    let k = spawn("hold_lock", t, &[("HANDOFF_HOLD_MS", hold_ms.to_string()), ("HANDOFF_OUT", out.display().to_string())]);
    let t0 = Instant::now();
    while !out.join("locked").exists() {
        assert!(t0.elapsed() < Duration::from_secs(20), "the holder never took the lock");
        std::thread::yield_now();
    }
    k
}

fn store_for_locks() -> (PathBuf, PathBuf, Store) {
    let t = tally();
    let out = t.parent().unwrap().join("out");
    std::fs::create_dir_all(&out).unwrap();
    let s = Store::open(&t);
    Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() }).create("g").unwrap();
    (t, out, s)
}

#[test]
fn a_lock_held_past_the_deadline_gives_busy_changes_nothing_and_recovers_when_it_is_let_go() {
    let (t, out, s) = store_for_locks();
    let mut holder = lock_holder(&t, &out, 900);
    let before = std::fs::read(s.file()).unwrap();
    let waiter = Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_millis(250), ..Limits::default() });
    let t0 = Instant::now();
    assert_eq!(waiter.transact(NOW, Intake::Accept, |snap| snap.submit(switch("r1", NOW, ID, None), NOW)), Err(Error::Busy));
    let took = t0.elapsed();
    assert!(took >= Duration::from_millis(250) && took < Duration::from_millis(450), "Busy comes at the deadline, not much after: {took:?}");
    assert_eq!(std::fs::read(s.file()).unwrap(), before, "Busy changes nothing");
    // Lower bound pinned without the clock by `backoff_tests` in src/handoff/store.rs; a long sleep only lowers the count.
    assert!(waiter.last_lock_attempts() >= 2 && waiter.last_lock_attempts() <= 80, "{} tries", waiter.last_lock_attempts());
    assert!(holder.wait().unwrap().success());
    waiter.transact(NOW, Intake::Accept, |snap| snap.submit(switch("r1", NOW, ID, None), NOW)).unwrap();
    assert_eq!(waiter.last_lock_attempts(), 1, "the same request goes through once the holder is gone, at the first try");
    assert!(s.read().unwrap().requests.contains_key("r1"));
}

#[test]
fn a_holder_that_dies_holding_the_lock_does_not_wedge_the_store() {
    let (t, out, s) = store_for_locks();
    let mut holder = lock_holder(&t, &out, 0);
    let waiter = Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_millis(100), ..Limits::default() });
    assert_eq!(waiter.transact(NOW, Intake::Accept, |snap| snap.submit(switch("r1", NOW, ID, None), NOW)), Err(Error::Busy));
    holder.kill().unwrap();
    holder.wait().unwrap();
    s.transact(NOW, Intake::Accept, |snap| snap.submit(switch("r1", NOW, ID, None), NOW)).unwrap();
    assert_eq!(s.last_lock_attempts(), 1, "the kernel released the lock with the process, so the first try got it");
}

#[test]
fn writers_that_found_the_lock_held_all_get_through_after_it_is_let_go() {
    let (t, out, s) = store_for_locks();
    let mut holder = lock_holder(&t, &out, 600);
    let mut kids: Vec<Child> = (0..4).map(|n| spawn("race", &t, &[("HANDOFF_N", n.to_string()), ("HANDOFF_OPS", "10".into()), ("HANDOFF_KEYS", "same".into()), ("HANDOFF_OUT", out.display().to_string()), ("HANDOFF_CELL_SECS", "60".into())])).collect();
    for k in &mut kids {
        assert!(k.wait().unwrap().success());
    }
    assert!(holder.wait().unwrap().success());
    let snap = s.read().unwrap();
    assert_eq!(snap.header.revision, 40, "every writer's ten requests were committed once");
    let known: std::collections::BTreeSet<&String> = snap.requests.keys().chain(snap.dedup.seen.keys()).collect();
    assert_eq!(known.len(), 40, "forty distinct request ids, each body or evidence");
}

// ---- controlled: Release, this machine as it is used (see each test) ----

/// The representativeness of a controlled run (rules in `common::hostload`), judged after the run's own
/// assertions: the 60 s before it and the run itself must each be sampled (>= 90%) and mostly busy, and
/// every round needs at least 3 samples. `HANDOFF_PERF_ALLOW_QUIET=1` lets a run on a quiet host finish
/// labelled REPRESENTATIVE=false (a diagnostic, never the acceptance).
fn judge(sampler: Sampler, before: &Window, run_from: Instant, thin_rounds: &[String]) {
    let during = sampler.window("during the run", run_from, Instant::now());
    let mut why = before.unrepresentative("before the run", true);
    why.extend(during.unrepresentative("during the run", true));
    why.extend(thin_rounds.iter().map(|r| format!("{r}: fewer than 3 valid samples")));
    sampler.finish();
    println!("REPRESENTATIVE={} {why:?}", why.is_empty());
    assert!(why.is_empty() || std::env::var("HANDOFF_PERF_ALLOW_QUIET").is_ok(), "the run is not representative of a busy host: {why:?}");
}

/// Normal load: one writer, 1,000 requests, same key and distinct keys (a new key every 100, ten keys, the
/// first request of each a whole hand-off: 1,040 transactions), three rounds each, on this machine as it is
/// used. Every round must hold p95 under 100 ms measured in microseconds (from the call to the confirmed
/// commit, lock waits and retries included), and the host samples must show a busy host (see `judge`).
/// `cargo test --release --locked -p tally_terminal_host --test handoff_proc -- --ignored --nocapture --test-threads=1 perf_normal_load`
#[test]
#[ignore = "controlled run: Release, this host as it is used, run alone"]
fn perf_normal_load_p95_under_100ms_in_release() {
    if cfg!(debug_assertions) {
        panic!("the performance acceptance is a Release run (cargo test --release --locked)");
    }
    let sampler = Sampler::start();
    let before = before_the_run(&sampler);
    host_facts(&std::env::temp_dir());
    let (run_from, mut worst, mut thin) = (Instant::now(), 0, vec![]);
    for round in 1..=3 {
        for keys in ["same", "distinct"] {
            // A round lasts about 15 s: a reading at its start and one at its end, besides the 5 s ticks, make the 3 it needs.
            let t0 = Instant::now();
            sampler.sample_now();
            let r = race(1, keys, 1000, 250, 300);
            sampler.sample_now();
            let w = sampler.window(&format!("round {round} {keys}"), t0, Instant::now());
            println!("ROUND {round} {keys} p95_us={}", r.p95_us);
            if w.valid < 3 {
                thin.push(format!("round {round} {keys}"));
            }
            worst = worst.max(r.p95_us);
            assert!(r.p95_us < 100_000, "round {round} {keys}: p95 {} us is not under 100 ms: {}", r.p95_us, r.line);
        }
    }
    println!("PERF worst p95 over six rounds = {worst} us");
    judge(sampler, &before, run_from, &thin);
}

#[path = "handoff_proc/burst.rs"]
mod burst;

/// Diagnostic only, never part of the result: one writer against a snapshot that already holds about 4 MiB.
#[test]
#[ignore = "controlled run: diagnostic"]
fn diag_single_writer_against_a_snapshot_near_4_mib() {
    let t = tally();
    let s = Store::open(&t);
    Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() }).create("g").unwrap();
    let mut snap = s.read().unwrap();
    let mut i = 0u64;
    while serde_json::to_vec(&snap).unwrap().len() < (4 << 20) - 64 * 1024 {
        let id = format!("fill-{i:07}");
        let seq = snap.header.next_seq;
        snap.header.next_seq += 1;
        let r = Request { id: id.clone(), seq, source: "shell".into(), scope: Scope::Conversation { key: key(ID) }, kind: Kind::Switch, target: "B".into(), source_epoch_ms: NOW - 1_000 + i % 7, submitted_ms: NOW, owner: None, claimant: None, state: ReqState::Applied { attempt: format!("att-{i}") } };
        snap.dedup.seen.insert(id.clone(), Seen { seq, state: SeenState::Served, scope_kind: scope_kind(&r.scope, r.kind), source_epoch_ms: r.source_epoch_ms, ms: NOW });
        snap.requests.insert(id, r);
        i += 1;
    }
    std::fs::write(s.file(), serde_json::to_vec(&snap).unwrap()).unwrap();
    let before = std::fs::metadata(s.file()).unwrap().len();
    let mut lat = vec![];
    for j in 0..200u64 {
        let t0 = Instant::now();
        s.transact(NOW, Intake::Accept, |snap| snap.submit(switch(&format!("diag-{j:04}"), NOW + j, ID, None), NOW)).unwrap();
        lat.push(t0.elapsed().as_micros() as u64);
    }
    let after = std::fs::metadata(s.file()).unwrap().len();
    host_facts(&std::env::temp_dir());
    println!("DIAG near-4MiB single writer: file {before}B -> {after}B, 200 transactions p50={:.1}ms p95={:.1}ms max={:.1}ms (not a result, not asserted)", pct(&mut lat.clone(), 0.5) as f64 / 1000.0, pct(&mut lat.clone(), 0.95) as f64 / 1000.0, *lat.iter().max().unwrap() as f64 / 1000.0);
}

/// One cell of the matrix: 1,000 requests per process, a time limit per cell (300 / 900 / 3,600 s for
/// 1 / 4 / 16 processes), progress every 100, the per-process wait statistics, and the correctness checks.
fn matrix_cell(procs: u32, keys: &str) {
    let limit = match procs {
        1 => 300,
        4 => 900,
        _ => 3600,
    };
    host_facts(&std::env::temp_dir());
    race(procs, keys, 1000, 100, limit);
}

macro_rules! cells {
    ($($name:ident: $procs:expr, $keys:expr;)*) => {
        $(
            #[test]
            #[ignore = "controlled run: one cell of the six-cell matrix"]
            fn $name() {
                matrix_cell($procs, $keys);
            }
        )*
    };
}

cells! {
    matrix_1_same: 1, "same";
    matrix_1_distinct: 1, "distinct";
    matrix_4_same: 4, "same";
    matrix_4_distinct: 4, "distinct";
    matrix_16_same: 16, "same";
    matrix_16_distinct: 16, "distinct";
}

#[test]
fn sixteen_successors_race_for_one_dead_owners_request_and_exactly_one_wins() {
    let t = tally();
    let out = t.parent().unwrap().join("out");
    std::fs::create_dir_all(&out).unwrap();
    let s = Store::open(&t);
    Store::open(&t).with_limits(Limits { lock_deadline: Duration::from_secs(20), ..Limits::default() }).create("g").unwrap();
    let mut corpse = Command::new("/usr/bin/true").spawn().unwrap();
    let dead = Proc { pid: corpse.id(), start: "gone".into() };
    corpse.wait().unwrap();
    s.transact(NOW, Intake::Accept, |snap| {
        snap.set_pin(&key(ID), "A", None, None, NOW)?;
        snap.submit(switch("r1", NOW, ID, Some(dead.clone())), NOW)
    })
    .unwrap();
    let kids: Vec<Child> = (0..16).map(|n| spawn("successor", &t, &[("HANDOFF_N", n.to_string()), ("HANDOFF_OUT", out.display().to_string())])).collect();
    std::fs::write(out.join("go"), "").unwrap();
    for mut k in kids {
        assert!(k.wait().unwrap().success());
    }
    let verdicts: Vec<String> = (0..16).map(|n| std::fs::read_to_string(out.join(format!("verdict-{n}"))).unwrap()).collect();
    assert_eq!(verdicts.iter().filter(|v| *v == "Committed").count(), 1, "{verdicts:?}");
    assert!(verdicts.iter().filter(|v| *v != "Committed").all(|v| v.starts_with("Refused") || v == "Busy"), "{verdicts:?}");
    let snap = s.read().unwrap();
    let pin = snap.conversation(&key(ID)).unwrap().pin.clone().unwrap();
    assert_eq!((pin.account.as_str(), pin.revision), ("B", 2), "A's pin moved once");
    assert_eq!(snap.attempts.len(), 1, "one attempt exists");
    assert!(matches!(snap.requests["r1"].state, ReqState::Applied { .. }));
}
