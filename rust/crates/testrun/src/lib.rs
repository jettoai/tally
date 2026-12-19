//! Runs every `tests/run-*-tests.sh` at once and prints one table (`tests/run-all-tests.sh` is a
//! shim that builds and execs the `tally-testrun` binary of this crate).
//!
//! The output text is a contract: a private checkout parses the opening line, the table rows and
//! the summary line (`running N suites, J at a time`, `  <suite> PASS|FAIL <n>s`, `N suites, F
//! failed, Ss wall clock`), and a remote runner's watchdog reads the heartbeat lines. Change the
//! words and those readers break; tests/run-testrun-tests.sh pins every one of them.
//!
//! The suites are independent by construction: each one compiles its own binary into its own
//! mktemp directory and touches no shared port, server or output file, so the only thing that was
//! ever serialising them is the loop that called them. Measured 2026-11-18 on a remote worker (the
//! 90 suites of tests/ at 4 at a time), a run takes 1581s to 1795s, which is the slowest suite
//! (ctxrust, 1102s to 1370s) plus the queue behind it rather than the sum of them. Change the
//! width with TALLY_TEST_JOBS.
//!
//! LONGEST FIRST. The queue is ordered by the duration each suite had on its last run (a small
//! tab-separated file outside the work tree, see `durations_path`), so the slowest suites start
//! first instead of last. Replaying the measured durations gives 1581s -> 1369s and 1795s -> 1648s.
//! No file, an unreadable one, or a suite with no entry falls back to name order, and a suite with
//! no entry goes first because an unknown duration must not be assumed short. The table is still
//! printed in name order; only the order of starting changes.
//!
//! WHY THE DEFAULT IS FOUR AND NOT EIGHT, which is faster. The floor is the longest suite either
//! way: two of them are 39s to 70s on their own (worktree, supervisor) and every other one
//! finishes inside 20s. What eight buys is about 18s of the wall clock, and what it cost when this
//! default was chosen was a suite that failed for reasons that had nothing to do with the code. The
//! completion suite drives a real zsh through a pty, and until 2026-09-07 it decided the shell had
//! finished answering when it had been silent for half a second; a machine running eight swift
//! compilations produces half-second silences on its own. Measured 2026-08-18, same tree,
//! alternating: eight at a time failed 3 runs of 8, always the same probe (`tally claude -w
//! <Tab>`, the one that forks the stub); four at a time failed 0 of 10; the suite on its own
//! passed every time, including with eight spinning CPU hogs beside it. So the contention that
//! reached it was the compiles rather than the load average. That suite now waits for a marker the
//! shell prints once its completion has returned (tests/completion/drive.zsh, `pty_await`), takes
//! about 13s in this table and 10s on its own, and its driver has passed 25 runs beside twelve
//! swift compilations, so the reason for four no longer holds. Eight has not been re-measured
//! since, which is why the default still stands.
//!
//! EVERY SUITE'S EXIT STATUS IS THE VERDICT. A suite that was killed by a signal counts as failed
//! (code 128 plus the signal), and so does one whose result never arrived (a worker thread that
//! panicked before reporting): what neither can be is mistaken for the suite having passed.
//!
//! Output goes to one log per suite so nothing interleaves, and the log of anything that failed is
//! printed in full under the table, which is where a failure is read from.
//!
//! THE SHIM'S OWN NAME MATCHES THE PATTERN IT EXPANDS, so `run-all-tests.sh` is filtered out of
//! the list and the recursion is refused as well (`TALLY_TEST_ALL`). Unfiltered, the first run of
//! the shell version of this was a fork bomb: it ran itself as its 35th suite, and each copy ran
//! itself again, 151 suite processes and 481 swift jobs deep before it was killed. One guard would
//! have been enough; there are two because the cost of the miss is the machine and the cost of the
//! guard is a line.
//!
//! Known gap: a SIGINT to the runner leaves its temp directory behind, because there is no signal
//! handler (std has none, and a crate for it is not worth the cost). The children share the
//! process group and stop on their own.

use std::cmp::Reverse;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// The runner's own file name; it matches the pattern and must never run itself.
pub const SELF_NAME: &str = "run-all-tests.sh";
pub const DEFAULT_DIRS: &str = "tests overlay/tests";
pub const DEFAULT_JOBS: usize = 4;

pub struct Outcome {
    pub suite: String,
    pub rc: i32,
    pub secs: u64,
    pub note: String,
}

/// `tests/run-x-tests.sh` -> `run-x-tests`.
pub fn suite_name(path: &str) -> String {
    let base = path.rsplit('/').next().unwrap_or(path);
    base.strip_suffix(".sh").unwrap_or(base).to_string()
}

/// TALLY_TEST_DIRS, with unset and empty both meaning the default.
pub fn dirs_or_default(env: Option<&str>) -> String {
    match env {
        Some(v) if !v.is_empty() => v.to_string(),
        _ => DEFAULT_DIRS.to_string(),
    }
}

/// TALLY_TEST_JOBS, with unset and empty both meaning the default. Anything that is not a
/// positive integer is an error: a mistyped value must not quietly turn into some other speed.
pub fn parse_jobs(env: Option<&str>) -> Result<usize, String> {
    match env {
        Some(v) if !v.is_empty() => match v.parse::<usize>() {
            Ok(n) if n > 0 => Ok(n),
            _ => Err(format!("TALLY_TEST_JOBS must be a positive integer, got: {v}")),
        },
        _ => Ok(DEFAULT_JOBS),
    }
}

/// Every `run-*-tests.sh` file in each directory of `dirs` (relative to `root`, whitespace
/// separated, in the order given), sorted by name within a directory, without the runner itself.
/// A directory that does not exist contributes nothing.
pub fn collect(root: &Path, dirs: &str) -> Vec<String> {
    let mut suites = Vec::new();
    for dir in dirs.split_whitespace() {
        let mut names: Vec<String> = fs::read_dir(root.join(dir))
            .into_iter()
            .flatten()
            .flatten()
            .filter(|e| e.path().is_file())
            .filter_map(|e| e.file_name().into_string().ok())
            .filter(|n| n.starts_with("run-") && n.ends_with("-tests.sh") && n != SELF_NAME)
            .collect();
        names.sort();
        suites.extend(names.into_iter().map(|n| format!("{dir}/{n}")));
    }
    suites
}

/// Last measured seconds per suite path (`tests/run-x-tests.sh`).
pub type Durations = HashMap<String, u64>;

/// `$XDG_CACHE_HOME/tally-testrun/durations.tsv`, else `$HOME/.cache/...`. It lives outside the
/// work tree on purpose: a remote worker's slot runs `git clean -ffdx` before every job.
pub fn durations_path(xdg: Option<&str>, home: Option<&str>) -> Option<PathBuf> {
    let base = match (xdg, home) {
        (Some(x), _) if !x.is_empty() => PathBuf::from(x),
        (_, Some(h)) if !h.is_empty() => Path::new(h).join(".cache"),
        _ => return None,
    };
    Some(base.join("tally-testrun").join("durations.tsv"))
}

/// One `<secs>\t<suite path>` per line; a malformed line is skipped, so a damaged file only costs
/// the entries it damaged.
pub fn parse_durations(text: &str) -> Durations {
    text.lines()
        .filter_map(|l| {
            let (secs, path) = l.split_once('\t')?;
            Some((path.to_string(), secs.parse::<u64>().ok()?))
        })
        .collect()
}

/// Unreadable or missing means no history.
pub fn load_durations(path: &Path) -> Durations {
    fs::read_to_string(path).map(|t| parse_durations(&t)).unwrap_or_default()
}

/// The order to start `suites` in, as indices into it: suites with no entry first (in the given
/// order), then the rest by recorded seconds, longest first, ties in the given order.
pub fn queue_order(suites: &[String], known: &Durations) -> Vec<usize> {
    let mut order: Vec<usize> = (0..suites.len()).collect();
    // None sorts before Some, and Reverse puts the longest first; the sort is stable.
    order.sort_by_key(|&i| known.get(&suites[i]).copied().map(Reverse));
    order
}

/// Merges the suites that passed into the file (a failed one may have stopped early, so its time
/// says nothing about how long it takes) and replaces it atomically; other entries stay, because
/// the public and the private half of a run write the same file.
pub fn save_durations(path: &Path, suites: &[String], outcomes: &[Outcome]) -> io::Result<()> {
    let mut all = load_durations(path);
    for (rel, o) in suites.iter().zip(outcomes) {
        if passed(o) {
            all.insert(rel.clone(), o.secs);
        }
    }
    let mut rows: Vec<_> = all.iter().collect();
    rows.sort();
    let text: String = rows.iter().map(|(p, s)| format!("{s}\t{p}\n")).collect();
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension(format!("tmp{}", std::process::id()));
    fs::write(&tmp, text)?;
    fs::rename(&tmp, path)
}

pub fn passed(o: &Outcome) -> bool {
    o.rc == 0
}

pub fn table_line(o: &Outcome) -> String {
    if passed(o) {
        format!("  {:<32} PASS {:>4}s", o.suite, o.secs)
    } else {
        format!("  {:<32} FAIL {:>4}s ({})", o.suite, o.secs, o.note)
    }
}

/// One progress line per finished suite: a remote runner's watchdog stops a job that prints
/// nothing for 20 minutes, and the run is silent between the header and the table otherwise. The
/// table is the verdict, this line is only a heartbeat.
pub fn heartbeat(clock: &str, o: &Outcome, done: usize, total: usize) -> String {
    let verdict = if passed(o) { "PASS" } else { "FAIL" };
    format!("[{clock}] done {} {verdict} {}s ({done}/{total})", o.suite, o.secs)
}

#[repr(C)]
struct Tm {
    sec: i32,
    min: i32,
    hour: i32,
    mday: i32,
    mon: i32,
    year: i32,
    wday: i32,
    yday: i32,
    isdst: i32,
    gmtoff: i64,
    zone: *const u8,
}

extern "C" {
    fn localtime_r(t: *const i64, out: *mut Tm) -> *mut Tm;
}

/// Local `HH:MM:SS` (libc `localtime_r`; std has no local time zone).
pub fn clock_now() -> String {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs()) as i64;
    let mut tm = Tm { sec: 0, min: 0, hour: 0, mday: 0, mon: 0, year: 0, wday: 0, yday: 0, isdst: 0, gmtoff: 0, zone: std::ptr::null() };
    // SAFETY: `tm` matches the C `struct tm` layout of macOS and glibc on 64-bit targets and
    // outlives the call; localtime_r only writes into it.
    let ok = unsafe { !localtime_r(&secs, &mut tm).is_null() };
    if ok { format!("{:02}:{:02}:{:02}", tm.hour, tm.min, tm.sec) } else { "--:--:--".to_string() }
}

fn run_one(rel: &str, work: &Path) -> Outcome {
    let suite = suite_name(rel);
    let began = Instant::now();
    let log = work.join(format!("{suite}.log"));
    let (rc, note) = match File::create(&log).and_then(|out| {
        let err = out.try_clone()?;
        Command::new(rel)
            .env("TALLY_TEST_ALL", "1")
            // Each suite's mktemp and NSTemporaryDirectory land in this run's own directory, which
            // `Scratch` removes on every exit path, so a run leaves nothing in the shared temp dir.
            // The trailing slash is macOS's own TMPDIR shape, and a suite asserts on it.
            .env("TMPDIR", work.join(""))
            .stdin(Stdio::null())
            .stdout(out)
            .stderr(err)
            .status()
    }) {
        Ok(status) => match (status.code(), status.signal()) {
            (Some(c), _) => (c, format!("exit {c}")),
            (None, Some(s)) => (128 + s, format!("killed by signal {s}")),
            (None, None) => (1, "no exit status".to_string()),
        },
        Err(e) => {
            // The shell reported a suite it could not start as exit 126 with the reason in the log.
            let _ = fs::write(&log, format!("could not start {rel}: {e}\n"));
            (126, "exit 126".to_string())
        }
    };
    Outcome { suite, rc, secs: began.elapsed().as_secs(), note }
}

/// Runs `suites` (paths as `collect` returned them, from the current directory), `jobs` at a
/// time, starting them in `order` (indices into `suites`, see `queue_order`), one log per suite in
/// `work`, one heartbeat line each as it finishes. Returns the outcomes in `suites` order and
/// whether every worker thread ended normally. A suite whose result never arrived comes back as a
/// failure.
pub fn run_all(suites: &[String], order: &[usize], jobs: usize, work: &Path) -> (Vec<Outcome>, bool) {
    let next = AtomicUsize::new(0);
    let done = AtomicUsize::new(0);
    let slots: Mutex<Vec<Option<Outcome>>> = Mutex::new((0..suites.len()).map(|_| None).collect());
    let clean = std::thread::scope(|s| {
        let workers: Vec<_> = (0..jobs.min(suites.len()).max(1))
            .map(|_| {
                s.spawn(|| loop {
                    let Some(&i) = order.get(next.fetch_add(1, Ordering::SeqCst)) else { break };
                    let Some(rel) = suites.get(i) else { break };
                    let o = run_one(rel, work);
                    let n = done.fetch_add(1, Ordering::SeqCst) + 1;
                    println!("{}", heartbeat(&clock_now(), &o, n, suites.len()));
                    if let Ok(mut g) = slots.lock() {
                        g[i] = Some(o);
                    }
                })
            })
            .collect();
        workers.into_iter().all(|w| w.join().is_ok())
    });
    let slots = slots.into_inner().unwrap_or_else(|p| p.into_inner());
    let outcomes = slots
        .into_iter()
        .zip(suites)
        .map(|(o, rel)| {
            o.unwrap_or_else(|| Outcome { suite: suite_name(rel), rc: 1, secs: 0, note: "no result".to_string() })
        })
        .collect();
    (outcomes, clean)
}

/// The table, the log of every failed suite in full, and the summary line. Returns how many failed.
pub fn write_report(out: &mut impl Write, outcomes: &[Outcome], work: &Path, elapsed: u64) -> io::Result<usize> {
    let failed: Vec<&Outcome> = outcomes.iter().filter(|o| !passed(o)).collect();
    for o in outcomes {
        writeln!(out, "{}", table_line(o))?;
    }
    for o in &failed {
        writeln!(out)?;
        writeln!(out, "----- {} -----", o.suite)?;
        match fs::read(work.join(format!("{}.log", o.suite))) {
            Ok(bytes) => out.write_all(&bytes)?,
            Err(_) => writeln!(out, "(no log was written)")?,
        }
    }
    writeln!(out)?;
    writeln!(out, "{} suites, {} failed, {}s wall clock", outcomes.len(), failed.len(), elapsed)?;
    Ok(failed.len())
}

/// A fresh scratch directory that removes itself when dropped.
pub struct Scratch(pub PathBuf);

// The clock can tie within one process (macOS ticks in microseconds), so the sequence makes names unique.
static SCRATCH_SEQ: AtomicU64 = AtomicU64::new(0);

impl Scratch {
    pub fn new() -> io::Result<Scratch> {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos());
        let seq = SCRATCH_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("tally-testrun.{}.{nanos}.{seq}", std::process::id()));
        fs::create_dir_all(&dir)?;
        Ok(Scratch(dir))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn script(dir: &Path, name: &str, body: &str) -> String {
        let p = dir.join(name);
        fs::write(&p, format!("#!/bin/bash\n{body}\n")).unwrap();
        fs::set_permissions(&p, fs::Permissions::from_mode(0o755)).unwrap();
        p.to_string_lossy().into_owned()
    }

    #[test]
    fn names_and_defaults() {
        assert_eq!(suite_name("tests/run-a-tests.sh"), "run-a-tests");
        assert_eq!(dirs_or_default(None), "tests overlay/tests");
        assert_eq!(dirs_or_default(Some("")), "tests overlay/tests");
        assert_eq!(dirs_or_default(Some("x y")), "x y");
        assert_eq!(parse_jobs(None), Ok(4));
        assert_eq!(parse_jobs(Some("")), Ok(4));
        assert_eq!(parse_jobs(Some("1")), Ok(1));
        assert!(parse_jobs(Some("x")).is_err());
        assert!(parse_jobs(Some("0")).is_err());
        assert!(parse_jobs(Some("-2")).is_err());
    }

    #[test]
    fn scratch_dirs_differ_within_one_process() {
        let (a, b) = (Scratch::new().unwrap(), Scratch::new().unwrap());
        assert_ne!(a.0, b.0);
        let burst: Vec<Scratch> = std::thread::scope(|s| {
            let hs: Vec<_> = (0..8).map(|_| s.spawn(|| (0..25).map(|_| Scratch::new().unwrap()).collect::<Vec<_>>())).collect();
            hs.into_iter().flat_map(|h| h.join().unwrap()).collect()
        });
        let mut paths: Vec<&PathBuf> = burst.iter().map(|s| &s.0).collect();
        paths.sort();
        paths.dedup();
        assert_eq!(paths.len(), burst.len());
    }

    #[test]
    fn rows_match_the_shell_printf() {
        let ok = Outcome { suite: "run-a-tests".into(), rc: 0, secs: 7, note: "exit 0".into() };
        let bad = Outcome { suite: "run-b-tests".into(), rc: 3, secs: 12345, note: "exit 3".into() };
        assert_eq!(table_line(&ok), format!("  {:<32} PASS    7s", "run-a-tests"));
        assert_eq!(table_line(&bad), format!("  {:<32} FAIL 12345s (exit 3)", "run-b-tests"));
        assert_eq!(heartbeat("09:05:01", &bad, 2, 9), "[09:05:01] done run-b-tests FAIL 12345s (2/9)");
    }

    #[test]
    fn collect_filters_sorts_and_skips_missing_dirs() {
        let s = Scratch::new().unwrap();
        let t = s.0.join("tests");
        fs::create_dir_all(&t).unwrap();
        for n in ["run-b-tests.sh", "run-a-tests.sh", "run-all-tests.sh", "run-x.sh", "notes.sh"] {
            fs::write(t.join(n), "").unwrap();
        }
        fs::create_dir(t.join("run-dir-tests.sh")).unwrap();
        let got = collect(&s.0, "tests overlay/tests");
        assert_eq!(got, ["tests/run-a-tests.sh", "tests/run-b-tests.sh"]);
    }

    fn names(v: &[&str]) -> Vec<String> {
        v.iter().map(|n| format!("tests/{n}")).collect()
    }

    #[test]
    fn queue_is_longest_first_and_falls_back_to_the_given_order() {
        let suites = names(&["a", "b", "c", "d"]);
        let known = parse_durations("5\ttests/a\n900\ttests/b\n5\ttests/c\n");
        // d has no entry and goes first; b is longest; a and c tie and keep their order.
        assert_eq!(queue_order(&suites, &known), [3, 1, 0, 2]);
        // No history, a damaged file, or a file with nothing usable in it: the given order.
        assert_eq!(queue_order(&suites, &Durations::new()), [0, 1, 2, 3]);
        assert_eq!(queue_order(&suites, &parse_durations("garbage\n\t\nx\ttests/a\n-3\ttests/b")), [0, 1, 2, 3]);
        let s = Scratch::new().unwrap();
        assert!(load_durations(&s.0.join("missing.tsv")).is_empty());
        fs::write(s.0.join("bin.tsv"), [0xff, 0xfe, 0x00]).unwrap();
        assert_eq!(queue_order(&suites, &load_durations(&s.0.join("bin.tsv"))), [0, 1, 2, 3]);
    }

    #[test]
    fn run_all_starts_in_the_given_order_but_reports_in_suite_order() {
        let s = Scratch::new().unwrap();
        let work = Scratch::new().unwrap();
        let log = s.0.join("started");
        let body = |n: &str| format!("echo {n} >> {}", log.display());
        let suites = vec![script(&s.0, "run-a-tests.sh", &body("a")), script(&s.0, "run-b-tests.sh", &body("b"))];
        let (o, _) = run_all(&suites, &[1, 0], 1, &work.0);
        assert_eq!(fs::read_to_string(&log).unwrap(), "b\na\n");
        assert_eq!([o[0].suite.as_str(), o[1].suite.as_str()], ["run-a-tests", "run-b-tests"]);
    }

    #[test]
    fn suites_get_the_run_directory_as_tmpdir_and_it_is_removed_with_it() {
        let s = Scratch::new().unwrap();
        let seen = s.0.join("seen");
        let body = format!("echo \"$TMPDIR\" > {}; mkdir \"$TMPDIR/leftover\"; exit 3", seen.display());
        let suites = vec![script(&s.0, "run-t-tests.sh", &body)];
        let work = Scratch::new().unwrap();
        let path = work.0.clone();
        let (o, _) = run_all(&suites, &[0], 1, &work.0);
        assert_eq!(o[0].rc, 3);
        assert_eq!(fs::read_to_string(&seen).unwrap().trim(), format!("{}/", path.display()));
        assert!(path.join("leftover").is_dir());
        drop(work);
        assert!(!path.exists());
    }

    #[test]
    fn durations_file_round_trips_keeps_other_entries_and_skips_failures() {
        let s = Scratch::new().unwrap();
        let file = durations_path(Some(s.0.to_str().unwrap()), None).unwrap();
        assert_eq!(file, s.0.join("tally-testrun/durations.tsv"));
        assert_eq!(durations_path(Some(""), Some("/h")), Some(PathBuf::from("/h/.cache/tally-testrun/durations.tsv")));
        assert_eq!(durations_path(None, None), None);
        let mk = |suite: &str, rc, secs| Outcome { suite: suite.into(), rc, secs, note: String::new() };
        save_durations(&file, &names(&["a", "b"]), &[mk("a", 0, 7), mk("b", 0, 9)]).unwrap();
        save_durations(&file, &names(&["b", "c"]), &[mk("b", 1, 1), mk("c", 0, 3)]).unwrap();
        let got = load_durations(&file);
        assert_eq!(got.len(), 3);
        assert_eq!((got["tests/a"], got["tests/b"], got["tests/c"]), (7, 9, 3));
        // A file where the cache directory should be: the write fails (even as root), loudly, no panic.
        fs::write(s.0.join("blocker"), "").unwrap();
        assert!(save_durations(&s.0.join("blocker/durations.tsv"), &names(&["a"]), &[mk("a", 0, 1)]).is_err());
    }

    #[test]
    fn run_all_reads_exit_codes_and_signals() {
        let s = Scratch::new().unwrap();
        let work = Scratch::new().unwrap();
        let suites = vec![
            script(&s.0, "run-ok-tests.sh", "echo fine"),
            script(&s.0, "run-bad-tests.sh", "echo boom; exit 3"),
            script(&s.0, "run-kill-tests.sh", "kill -9 $$"),
            s.0.join("run-missing-tests.sh").to_string_lossy().into_owned(),
        ];
        let order: Vec<usize> = (0..suites.len()).collect();
        let (o, clean) = run_all(&suites, &order, 2, &work.0);
        assert!(clean);
        let got: Vec<_> = o.iter().map(|x| (x.suite.as_str(), x.rc, x.note.as_str())).collect();
        assert_eq!(
            got,
            [
                ("run-ok-tests", 0, "exit 0"),
                ("run-bad-tests", 3, "exit 3"),
                ("run-kill-tests", 137, "killed by signal 9"),
                ("run-missing-tests", 126, "exit 126"),
            ]
        );
        let mut buf = Vec::new();
        assert_eq!(write_report(&mut buf, &o, &work.0, 5).unwrap(), 3);
        let text = String::from_utf8(buf).unwrap();
        assert!(text.contains("----- run-bad-tests -----\nboom\n"));
        assert!(text.ends_with("\n4 suites, 3 failed, 5s wall clock\n"));
    }
}
