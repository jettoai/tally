//! The window-status query against real supervisors in an isolated home (B-6051), as
//! `tally-ptycheck window-status <test executable> [--evidence <dir>]`. The test executable is built from
//! tests/supervisor/windowstatusptyfixture.swift; it is both the supervisor and the fake native Codex.
//!
//! c1: one window goes online, then hand-off in progress, then online on a new child, then closed; the query
//! answers online, unknown/transitioning, online, confirmed_closed/window_ended with one window id. Then, on
//! further real supervisors: the same thread reopened in a new window (F), a replaced rollout (E: unknown
//! under the same id, and the status roster keeps the message address), a supervisor killed with SIGKILL
//! (G: must stay unknown), the reasons that need no window (J) and rc 2. Every query runs the real CLI
//! dispatch under the isolated HOME, and the isolated tree is compared before and after a batch of queries:
//! zero writes. `--evidence DIR` also writes the de-identified argv, rc and JSON of every answer.
use crate::window_status_support::*;
use crate::Child;
use serde_json::{json, Value};
use std::cell::RefCell;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const THREAD: &str = "11111111-1111-4111-8111-111111111111";

macro_rules! check {
    ($cond:expr, $($msg:tt)+) => {
        let ok: bool = $cond;
        if !ok {
            return Err(format!($($msg)+));
        }
    };
}

fn drain_all(children: &mut [Child]) {
    for c in children {
        loop {
            c.pump(0);
            if c.output.is_empty() {
                break;
            }
            c.output.clear();
        }
    }
}

/// Polls `pred` every 50 ms for 30 s, reading every window's terminal in between (a full pty stops the supervisor).
fn wait_for<T>(label: &str, children: &mut [Child], mut pred: impl FnMut() -> Result<Option<T>, String>) -> Result<T, String> {
    let deadline = Instant::now() + Duration::from_secs(30);
    while Instant::now() < deadline {
        if let Some(v) = pred()? {
            return Ok(v);
        }
        drain_all(children);
        std::thread::sleep(Duration::from_millis(50));
    }
    Err(format!("timed out waiting for {label}"))
}

fn spawn(children: &mut Vec<Child>, ctx: &Ctx) -> i32 {
    let child = Child::spawn_with(&[&ctx.binary, "--window-status-pty-fixture", THREAD], Path::new(&ctx.repo), &ctx.env);
    let pid = child.pid;
    children.push(child);
    pid
}

/// The raw wait status of one of our windows; a watchdog kills it after 60 s so a stuck exit cannot hang the run.
fn reap(children: &mut Vec<Child>, pid: i32) -> Result<i32, String> {
    let at = children.iter().position(|c| c.pid == pid).ok_or_else(|| format!("no child {pid}"))?;
    let done = Arc::new(AtomicBool::new(false));
    let flag = done.clone();
    std::thread::spawn(move || {
        for _ in 0..60 {
            std::thread::sleep(Duration::from_secs(1));
            if flag.load(Ordering::SeqCst) {
                return;
            }
        }
        // SAFETY: SIGKILL to our own child that has not been reaped yet.
        unsafe { libc::kill(pid, libc::SIGKILL) };
    });
    let status = children[at].wait();
    done.store(true, Ordering::SeqCst);
    children.remove(at);
    Ok(status)
}

fn touch(home: &Path, name: &str) -> Result<(), String> {
    std::fs::write(home.join(name), "").map_err(|e| format!("touch {name}: {e}"))
}

fn str_of(v: &Value) -> String {
    v.as_str().unwrap_or("").to_string()
}

/// (home, sid) of a status answer's `current` block, in the roster's shape.
fn pair(current: &Value) -> Address {
    Some((current["home"].as_str().map(String::from), current["sid"].as_str().map(String::from)))
}

fn no_address(got: &Address) -> bool {
    matches!(got, None | Some((None, None)))
}

fn body(ctx: &Ctx, root: &Path, children: &mut Vec<Child>) -> Result<(), String> {
    let home = root.join("home");
    let repo = PathBuf::from(&ctx.repo);
    let sessions = home.join("ws-accounts/ws-a/sessions");
    let state = home.join(".tally/supervisor-state");
    let windows = home.join(".tally/codex-windows/v1");
    let (home_a, home_b) = (home.join("ws-accounts/ws-a").display().to_string(), home.join("ws-accounts/ws-b").display().to_string());
    let started_in = repo.display().to_string();
    let real_windows = PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".tally/codex-windows");
    let real_windows_before = real_windows.exists();
    let mut seen: HashSet<String> = HashSet::new();

    // --- c1 / A: the window comes up and proves itself.
    let first = spawn(children, ctx);
    let (name, capture) = wait_for("the first child's capture", children, || Ok(captures(&home, &seen).into_iter().next()))?;
    seen.insert(name);
    let captured: Value = serde_json::from_str(capture["stdout"].as_str().unwrap_or("")).map_err(|e| format!("capture stdout: {e}"))?;
    let window = str_of(&captured["origin"]["windowId"]);
    check!(capture["rc"] == 0 && is_uuid(&window) && captured["identity"]["windowId"] == window.as_str(), "bad capture: {capture}");
    let capture_argv = ["session", "window-status", "--version", "1", "--sid", THREAD, "--cwd", &ctx.repo, "--capture"];
    ctx.answers.borrow_mut().push(("capture".into(), capture_argv.iter().map(|s| s.to_string()).collect(), 0, captured.clone()));
    wait_for("A online", children, || Ok((ctx.query(None, &[], Some(&window), None)?.1["state"] == "online").then_some(())))?;
    let (_, a) = ctx.query(Some("c1-A"), &[], Some(&window), None)?;
    check!(verdict(&a) == "online/window_ready" && a["current"]["sid"] == THREAD, "A: {a}");
    let monitor = read_json(&state.join(format!("{first}.monitoring"))).ok_or("no monitoring file for the first supervisor")?;
    check!(a["current"]["childPid"] == monitor["childPID"] && a["identity"]["supervisorPid"] == first, "A: {a} vs {monitor}");
    // Where the window really is: account a's home and the directory it was started in, not --cwd.
    check!(a["current"]["home"] == home_a.as_str() && a["current"]["cwd"] == started_in.as_str(), "A home/cwd: {a}");
    let (_, elsewhere) = ctx.query(Some("c1-A-asked-from-elsewhere"), &[], Some(&window), Some("/elsewhere/asked-from"))?;
    check!(
        elsewhere["origin"]["cwd"] == "/elsewhere/asked-from" && elsewhere["current"]["cwd"] == started_in.as_str(),
        "asked from elsewhere: {elsewhere}"
    );
    check!(elsewhere["current"]["home"] == a["current"]["home"], "asked from elsewhere: {elsewhere}");
    let got = ctx.address(first)?;
    check!(got == pair(&a["current"]), "A roster address: {got:?}");

    // --- c1 / B: a real hand-off to account b, held at the latch before the new child starts.
    let now = iso_now();
    let snapshot = json!({"version": 2, "generatedAt": now, "accounts": [
        {"id": "codex:ws-b", "provider": "codex", "label": "ws-b", "launchHome": home_b, "isStale": false}]});
    std::fs::write(home.join(".tally/snapshot.json"), snapshot.to_string()).map_err(|e| format!("snapshot: {e}"))?;
    touch(&home, "ws-hold")?;
    let nonce = uuid4();
    let request = json!({"nonce": nonce, "accountID": "codex:ws-b", "threadID": THREAD, "spendReserve": false, "at": now});
    std::fs::write(state.join(format!("{first}.codex-handoff")), request.to_string()).map_err(|e| format!("hand-off request: {e}"))?;
    let receipt = wait_for("the hand-off receipt", children, || Ok(read_json(&state.join(format!("{first}.codex-handoff-receipt")))))?;
    check!(receipt == json!({"nonce": nonce, "result": "queued"}), "receipt: {receipt}");
    let record = windows.join(format!("{window}.json"));
    wait_for("the transitioning record", children, || Ok((read_json(&record).is_some_and(|r| r["phase"] == "transitioning")).then_some(())))?;
    let (_, b) = ctx.query(Some("c1-B"), &[], Some(&window), None)?;
    check!(verdict(&b) == "unknown/transitioning" && b["identity"]["windowId"] == window.as_str() && b.get("current").is_none(), "B: {b}");
    let got = ctx.address(first)?;
    check!(no_address(&got), "B roster address: {got:?}");

    // --- c1 / C: release the latch; the exec'd supervisor proves the new child under the same id.
    std::fs::remove_file(home.join("ws-hold")).map_err(|e| format!("release the latch: {e}"))?;
    wait_for("C online on a new child", children, || {
        let (_, r) = ctx.query(None, &[], Some(&window), None)?;
        Ok((r["state"] == "online" && r["current"]["childPid"] != a["current"]["childPid"]).then_some(()))
    })?;
    let (_, c) = ctx.query(Some("c1-C"), &[], Some(&window), None)?;
    check!(verdict(&c) == "online/window_ready" && c["identity"] == a["identity"], "C: {a} vs {c}");
    check!(c["current"]["childPid"] != a["current"]["childPid"] || c["current"]["childStartedAt"] != a["current"]["childStartedAt"], "C kept the old child: {c}");
    let monitor = read_json(&state.join(format!("{first}.monitoring"))).ok_or("no monitoring file after the hand-off")?;
    check!(monitor["home"].as_str().is_some_and(|h| h.ends_with("ws-b")), "not on account b: {monitor}");
    check!(c["current"]["home"] == home_b.as_str() && c["current"]["cwd"] == started_in.as_str(), "C home/cwd: {c}");
    let got = ctx.address(first)?;
    check!(got == Some((Some(home_b.clone()), Some(THREAD.to_string()))), "C roster address: {got:?}");
    let (name, again) = wait_for("the second child's capture", children, || Ok(captures(&home, &seen).into_iter().next()))?;
    seen.insert(name);
    let again_out: Value = serde_json::from_str(again["stdout"].as_str().unwrap_or("")).map_err(|e| format!("capture stdout: {e}"))?;
    check!(again_out["origin"]["windowId"] == window.as_str(), "second capture: {again}");

    // --- c1 / D: the child exits on its own; the supervisor reaps it and records the end.
    touch(&home, "ws-child-exit")?;
    let status = reap(children, first)?;
    check!(libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0, "first supervisor status {status}");
    let (_, d) = ctx.query(Some("c1-D"), &[], Some(&window), None)?;
    check!(verdict(&d) == "confirmed_closed/window_ended" && d["identity"] == a["identity"], "D: {d}");
    // Closed at the record's own time, and not before the child had ended.
    let closed_us = parse_iso_us(d["closedAt"].as_str().unwrap_or("")).ok_or_else(|| format!("D closedAt: {d}"))?;
    let exited: f64 = std::fs::read_to_string(home.join("ws-child-exited-at")).map_err(|e| format!("exit time: {e}"))?.trim().parse().map_err(|e| format!("exit time: {e}"))?;
    let exited_us = (exited * 1e6).round() as i64;
    let recorded = read_json(&record).and_then(|r| r["updatedAt"].as_f64()).ok_or("no updatedAt in the window record")? + 978_307_200.0;
    check!(d["evidence"] == "supervisor_closed_record" && closed_us >= exited_us, "D: {d} (child exited at {exited})");
    check!((closed_us as f64 / 1e6 - recorded).abs() < 0.001, "D closedAt is not the record's time: {d} vs {recorded}");
    let c1: Vec<String> = [&a, &b, &c, &d].iter().map(|x| verdict(x)).collect();
    check!(c1 == ["online/window_ready", "unknown/transitioning", "online/window_ready", "confirmed_closed/window_ended"], "c1: {c1:?}");
    println!(
        "PASS: window-status c1 on real supervisors: online, unknown/transitioning, online on a new child, confirmed_closed/window_ended, one window id across a real hand-off exec"
    );

    // --- F: the same thread in a new window; the old answer does not move.
    std::fs::remove_file(home.join("ws-child-exit")).map_err(|e| format!("clear ws-child-exit: {e}"))?;
    let second = spawn(children, ctx);
    let (name, capture) = wait_for("the reopened window's capture", children, || Ok(captures(&home, &seen).into_iter().next()))?;
    seen.insert(name);
    let reopened: Value = serde_json::from_str(capture["stdout"].as_str().unwrap_or("")).map_err(|e| format!("capture stdout: {e}"))?;
    let window2 = str_of(&reopened["origin"]["windowId"]);
    check!(window2 != window, "the reopened window reused id {window}");
    wait_for("F online", children, || Ok((ctx.query(None, &[], Some(&window2), None)?.1["state"] == "online").then_some(())))?;
    let (_, f_new) = ctx.query(Some("c2-F-new-window"), &[], Some(&window2), None)?;
    let (_, f_old) = ctx.query(Some("c2-F-old-window"), &[], Some(&window), None)?;
    check!(verdict(&f_new) == "online/window_ready" && verdict(&f_old) == "confirmed_closed/window_ended", "F: {f_new} vs {f_old}");
    println!("PASS: window-status F: the same thread reopened is a new window id online; the ended one stays confirmed_closed");

    // --- E: the rollout the window was proved on is replaced (new inode).
    let rollout = sessions.join(format!("rollout-{THREAD}.jsonl"));
    let swap = sessions.join(format!("rollout-{THREAD}.jsonl.swap"));
    std::fs::copy(&rollout, &swap).map_err(|e| format!("copy the rollout: {e}"))?;
    std::fs::rename(&swap, &rollout).map_err(|e| format!("replace the rollout: {e}"))?;
    let (_, e) = ctx.query(Some("c2-E-rollout-replaced"), &[], Some(&window2), None)?;
    check!(verdict(&e) == "unknown/binding_unverified" && e["identity"]["windowId"] == window2.as_str(), "E: {e}");
    check!(state.join(format!("{second}.codex-binding")).exists(), "the binding file is gone");
    // The message address does not look at the rollout inode: the roster keeps the home and the thread (codex_route).
    check!(f_new["current"]["home"] == home_a.as_str(), "the second supervisor is not on account a: {f_new}");
    let got = ctx.address(second)?;
    check!(got == Some((Some(home_a.clone()), Some(THREAD.to_string()))), "E roster address: {got:?}");
    println!(
        "PASS: window-status E: a replaced rollout on a live window is unknown/binding_unverified under the same id, and the status roster keeps its home and thread (the message address, codex_route) while the binding file stays"
    );

    // --- G: the supervisor is killed outright. No record of an end, so never closed.
    let orphan = f_new["current"]["childPid"].as_i64().unwrap_or(0) as i32;
    // SAFETY: SIGKILL to our own supervisor child, reaped right below.
    unsafe { libc::kill(second, libc::SIGKILL) };
    reap(children, second)?;
    let (_, g) = ctx.query(Some("c2-G-supervisor-killed"), &[], Some(&window2), None)?;
    check!(verdict(&g) == "unknown/monitor_unavailable", "G: {g}");
    let got = ctx.address(second)?;
    check!(no_address(&got), "G roster address: {got:?}");
    if orphan > 1 {
        // SAFETY: the fake child of the killed supervisor; it may already be gone (ESRCH is fine).
        unsafe { libc::kill(orphan, libc::SIGKILL) };
    }
    println!("PASS: window-status G: a SIGKILLed supervisor leaves the window unknown/monitor_unavailable, not closed");

    // --- J, rc 2, and zero writes, on a quiescent tree.
    let before = tree(root);
    let (rc, j1) = ctx.query(Some("c2-J-no-window-id"), &[], None, None)?;
    check!(rc == 0 && verdict(&j1) == "unknown/origin_id_missing", "J1: {rc} {j1}");
    let (rc, j2) = ctx.query(Some("c2-J-never-published"), &[], Some(&uuid4()), None)?;
    check!(rc == 0 && verdict(&j2) == "unknown/window_not_found", "J2: {rc} {j2}");
    let (rc, bad) = ctx.query(Some("rc2-invalid"), &["--capture"], Some(&window), None)?;
    check!(rc == 2 && bad == json!({"version": 1, "error": {"code": "invalid_arguments"}}), "rc2 invalid: {rc} {bad}");
    let unsupported = ["session", "window-status", "--version", "2", "--sid", THREAD, "--cwd", &ctx.repo].iter().map(|s| s.to_string()).collect();
    let (rc, bad) = ctx.run_json(Some("rc2-unsupported"), unsupported)?;
    check!(rc == 2 && bad == json!({"version": 1, "error": {"code": "unsupported_version"}}), "rc2 unsupported: {rc} {bad}");
    for w in [&window, &window2] {
        ctx.query(None, &[], Some(w), None)?;
    }
    ctx.address(second)?;
    let after = tree(root);
    check!(before == after, "the queries wrote in the isolated tree: {:?}", before.iter().filter(|r| !after.contains(r)).chain(after.iter().filter(|r| !before.contains(r))).take(5).collect::<Vec<_>>());
    check!(real_windows.exists() == real_windows_before, "the suite wrote the real home's window records");
    println!("PASS: window-status J and rc 2 answers; the queries wrote nothing in the isolated tree and nothing in the real home");
    Ok(())
}

fn write_evidence(ctx: &Ctx, root: &Path, dir: &str) -> Result<(), String> {
    std::fs::create_dir_all(dir).map_err(|e| format!("evidence dir: {e}"))?;
    let root_text = root.display().to_string();
    let mut cleaner = Cleaner::new(&root_text, THREAD);
    let mut out = String::new();
    for (label, argv, rc, answer) in ctx.answers.borrow().iter() {
        let mut shown = vec![json!("tally")];
        shown.extend(argv.iter().map(|a| cleaner.clean(&json!(a), None)));
        out.push_str(&json!({"case": label, "argv": shown, "rc": rc, "json": cleaner.clean(answer, None)}).to_string());
        out.push('\n');
    }
    let path = Path::new(dir).join("window-status-answers.jsonl");
    std::fs::write(&path, out).map_err(|e| format!("write evidence: {e}"))?;
    println!("evidence written: {}", path.display());
    Ok(())
}

/// `window-status <test executable> [--evidence <dir>]`: 0 only if every case passed; a failure keeps the fixture directory.
pub fn run(binary: &str, evidence: Option<&str>) -> i32 {
    let root = match mkdtemp("tally-window-status-pty-") {
        Ok(r) => r,
        Err(e) => {
            eprintln!("window-status: {e}");
            return 1;
        }
    };
    let (home, repo) = (root.join("home"), root.join("repo"));
    let prepared = std::fs::create_dir_all(&repo)
        .and_then(|_| std::fs::create_dir_all(home.join("ws-accounts/ws-a/sessions")))
        .and_then(|_| std::fs::create_dir_all(home.join("ws-accounts/ws-b")))
        // Both accounts share one history, as a hand-off requires (codexSharesHistory).
        .and_then(|_| std::os::unix::fs::symlink(home.join("ws-accounts/ws-a/sessions"), home.join("ws-accounts/ws-b/sessions")));
    if let Err(e) = prepared {
        eprintln!("window-status: fixture setup: {e}");
        return 1;
    }
    let mut env: Vec<(String, String)> =
        std::env::vars().filter(|(k, _)| !k.starts_with("TALLY_") && k != "HOME" && k != "CFFIXED_USER_HOME").collect();
    env.push(("HOME".into(), home.display().to_string()));
    env.push(("CFFIXED_USER_HOME".into(), home.display().to_string()));
    let ctx = Ctx { binary: binary.to_string(), env, repo: repo.display().to_string(), thread: THREAD.to_string(), answers: RefCell::new(Vec::new()) };
    let mut children: Vec<Child> = Vec::new();
    let mut result = body(&ctx, &root, &mut children);
    if result.is_ok() {
        if let Some(dir) = evidence {
            result = write_evidence(&ctx, &root, dir);
        }
    }
    drop(children);
    match result {
        Ok(()) => {
            let _ = std::fs::remove_dir_all(&root);
            0
        }
        Err(e) => {
            println!("FAIL: window-status: {e}");
            eprintln!("window-status fixture retained for diagnosis: {}", root.display());
            for (label, _, rc, answer) in ctx.answers.borrow().iter() {
                eprintln!("{label} {rc} {answer}");
            }
            1
        }
    }
}
