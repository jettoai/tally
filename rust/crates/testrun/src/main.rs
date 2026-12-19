//! `tally-testrun --root <repo> [args...]`: see the library docs. Exit codes: 0 all passed, 1 a
//! suite failed or the run itself could not be trusted, 2 bad usage.

mod changed;

use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, ExitCode};
use std::time::Instant;

use tally_testrun::{
    collect, dirs_or_default, durations_path, load_durations, parse_jobs, queue_order, run_all, save_durations,
    write_report, Scratch,
};

fn fail(msg: &str) -> ExitCode {
    eprintln!("{msg}");
    ExitCode::from(1)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (root, rest) = match args.as_slice() {
        [flag, root, rest @ ..] if flag == "--root" => (root.clone(), rest.to_vec()),
        _ => {
            eprintln!("usage: tally-testrun --root <repo> [args passed to a private checkout's runner]");
            return ExitCode::from(2);
        }
    };
    if let Err(e) = std::env::set_current_dir(&root) {
        return fail(&format!("tally-testrun: cannot enter {root}: {e}"));
    }
    if std::env::var_os("TALLY_TEST_ALL").is_some_and(|v| !v.is_empty()) {
        return fail("run-all-tests.sh called itself: refusing to recurse");
    }
    // A private checkout can take over how the whole set is run, for instance to split it across
    // machines: when overlay/tests/run-all is executable and TALLY_TEST_DIRS is unset, hand over to
    // it with the same arguments; its exit code is this one's.
    let dirs_env = std::env::var("TALLY_TEST_DIRS").ok();
    let overlay = Path::new("overlay/tests/run-all");
    let executable = overlay.metadata().is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0);
    // `--changed [<base>] [--list]` runs here, on this checkout, and never hands over to the overlay.
    let mode = match parse_changed(&rest) {
        Ok(m) => m,
        Err(e) => {
            eprintln!("tally-testrun: {e}");
            return ExitCode::from(2);
        }
    };
    if mode.is_none() && dirs_env.as_deref().is_none_or(str::is_empty) && executable {
        let e = Command::new(overlay).args(&rest).exec();
        return fail(&format!("tally-testrun: cannot hand over to {}: {e}", overlay.display()));
    }
    let mut jobs = match parse_jobs(std::env::var("TALLY_TEST_JOBS").ok().as_deref()) {
        Ok(n) => n,
        Err(e) => return fail(&e),
    };
    let dirs = dirs_or_default(dirs_env.as_deref());
    let mut suites = collect(Path::new("."), &dirs);
    if suites.is_empty() {
        return fail(&format!("no suites matched run-*-tests.sh in: {dirs}"));
    }
    if let Some((base, list)) = mode {
        match plan_changed(&suites, base.as_deref()) {
            Err(e) => return fail(&format!("tally-testrun: --changed: {e}")),
            Ok((run, last)) if list => {
                run.iter().for_each(|s| println!("would run: {s}"));
                println!("--list: nothing was run");
                last.iter().for_each(|l| println!("{l}"));
                return ExitCode::SUCCESS;
            }
            Ok((run, last)) if run.is_empty() => {
                println!("no suite is tied to this change; nothing to run");
                last.iter().for_each(|l| println!("{l}"));
                return ExitCode::SUCCESS;
            }
            Ok((run, last)) => {
                last.iter().for_each(|l| println!("{l}"));
                // The timing-sensitive suites live under overlay/tests, measure wall-clock and must not share the machine.
                if run.iter().any(|s| s.starts_with("overlay/")) {
                    jobs = 1;
                    println!("a timing-sensitive suite is selected: running one at a time");
                }
                suites = run;
            }
        }
    }
    let work = match Scratch::new() {
        Ok(w) => w,
        Err(e) => return fail(&format!("tally-testrun: cannot make a temp directory: {e}")),
    };

    println!("running {} suites, {jobs} at a time", suites.len());
    let _ = std::io::stdout().flush();
    let began = Instant::now();
    let history = durations_path(
        std::env::var("XDG_CACHE_HOME").ok().as_deref(),
        std::env::var("HOME").ok().as_deref(),
    );
    let order = queue_order(&suites, &history.as_deref().map(load_durations).unwrap_or_default());
    let (outcomes, clean) = run_all(&suites, &order, jobs, &work.0);
    let elapsed = began.elapsed().as_secs();
    let failed = match write_report(&mut std::io::stdout().lock(), &outcomes, &work.0, elapsed) {
        Ok(n) => n,
        Err(e) => return fail(&format!("tally-testrun: cannot write the report: {e}")),
    };
    // The history only speeds up the next run: failing to write it never changes this one's verdict.
    if let Some(Err(e)) = history.as_deref().map(|p| save_durations(p, &suites, &outcomes)) {
        eprintln!("tally-testrun: could not record suite durations: {e}");
    }
    if failed > 0 {
        return ExitCode::from(1);
    }
    if !clean {
        // Every suite reported success and a worker still died: a failure of the run rather than
        // of a suite, and the safe reading of that is not "green".
        return fail("a worker thread died with no failing suite to explain it");
    }
    ExitCode::SUCCESS
}

/// `--changed [<base>] [--list]` -> Some((base, list)); anything else in `rest` is for the overlay.
fn parse_changed(rest: &[String]) -> Result<Option<(Option<String>, bool)>, String> {
    let Some(at) = rest.iter().position(|a| a == "--changed") else {
        return Ok(None);
    };
    let base = rest.get(at + 1).filter(|a| !a.starts_with("--")).cloned();
    let skip = at..=at + usize::from(base.is_some());
    let others: Vec<&String> = rest.iter().enumerate().filter(|(i, _)| !skip.contains(i)).map(|(_, a)| a).collect();
    match others.as_slice() {
        [] => Ok(Some((base, false))),
        [l] if *l == "--list" => Ok(Some((base, true))),
        _ => Err("usage: --changed [<base>] [--list]".into()),
    }
}

/// Prints the plan and returns the suites to run. In a remote job the base cannot be guessed (the
/// snapshot has no `main`), so it must be passed.
fn plan_changed(suites: &[String], base: Option<&str>) -> Result<(Vec<String>, Option<String>), String> {
    if base.is_none() && std::env::var_os("TALLY_POOL_JOB").is_some() {
        return Err("a remote job has no main to compare with; resend with the base passed explicitly: \
            ./tests/run-all-tests.sh --changed <base>".into());
    }
    let root = Path::new(".");
    let sha = changed::resolve_base(root, base)?;
    let paths = changed::changed_paths(root, &sha)?;
    let sel = changed::select(root, suites, &paths);
    sel.print(&sha, paths.len(), suites.len());
    if Path::new("overlay").is_dir() {
        println!("note: overlay/ is a separate checkout; this plan covers the public tree's diff only");
    }
    Ok((sel.to_run(suites), sel.not_run_line()))
}
