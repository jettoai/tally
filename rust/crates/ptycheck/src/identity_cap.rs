//! `claude-identity hook-cap`: a wall in a window whose conversation the hook reported. The window is moved to B
//! once, and the line that asks B to carry on is typed only after B's own report has bound it (plan 9.4).
//!
//! This one runs in a pane of a private tmux server, like `cap-resume`: the supervisor walks the ownership
//! dialog and types the carry-on line by reading the screen, which a bare pty does not give it. B's report is held
//! back by the stand-in (`FAKE_B_LATE`) until this case writes `b-report`, so "waits for B's identity" is
//! something that can be seen, not something that happens to be slow.

use crate::capresume::read;
use crate::handoffexit::{env_for, Outcome, Rig};
use crate::identity_moves::wall;
use crate::identity_rig::*;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn tmux(sock: &str, args: &[&str]) -> (i32, String) {
    let o = Command::new("/opt/homebrew/bin/tmux").args(["-S", sock]).args(args).stdin(Stdio::null()).output();
    o.map(|o| (o.status.code().unwrap_or(-1), String::from_utf8_lossy(&o.stdout).into_owned())).unwrap_or((-1, String::new()))
}

fn wait(limit: u64, mut done: impl FnMut() -> bool) -> bool {
    let t = Instant::now();
    while t.elapsed() < Duration::from_secs(limit) {
        if done() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    done()
}

pub(crate) fn run(tally: &str, out: &mut Outcome) {
    let r = match Rig::new(tally, "hookcap") {
        Ok(r) => r,
        Err(e) => return out.failures.push(e),
    };
    let sock = format!("/tmp/ci{}cap.sock", std::process::id());
    // the person has agreed once that a conversation may be copied to the account it moves to
    let _ = std::fs::create_dir_all(r.tally_dir.join("owner-copy"));
    let _ = std::fs::write(r.tally_dir.join("owner-copy/settings.json"), "{\"autoCopy\":true,\"noticeShown\":true}");
    let events = r.root.join("events.log");
    let extra = [("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_CTL", "1".into()), ("FAKE_CTL_A", r.a.display().to_string()), ("FAKE_SESSIONSTART", "1".into()), ("FAKE_DIALOG", "1".into()), ("FAKE_B_LATE", "1".into())];
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    let assignments: Vec<String> = env.iter().map(|(k, v)| format!("{k}={v}")).collect();
    let launch = format!("cd {} && exec env -i {} PATH={}:/usr/bin:/bin:/opt/homebrew/bin TMUX=\"$TMUX\" TMUX_PANE=\"$TMUX_PANE\" {}/tally claude --new", r.cwd.display(), assignments.iter().filter(|a| !a.starts_with("PATH=")).cloned().collect::<Vec<_>>().join(" "), r.bin.display(), r.bin.display());
    let (rc, _) = tmux(&sock, &["-f", "/dev/null", "new-session", "-d", "-x", "120", "-y", "40", "-c", r.cwd.to_str().unwrap_or("/"), &launch]);
    if rc != 0 {
        out.failures.push(format!("tmux new-session rc={rc}"));
        return r.finish();
    }
    let supervisor = tmux(&sock, &["display-message", "-p", "-t", "0", "#{pane_pid}"]).1.trim().parse::<i32>().unwrap_or(0);
    let q = P { log: r.tally_dir.join("handoff.log"), events: events.clone(), ready: r.ready.clone(), tally_dir: r.tally_dir.clone(), supervisor, home: r.home.clone(), cwd: r.cwd.clone() };
    let first = wait(60, || !q.sessions().is_empty());
    let x = q.sessions().first().cloned();
    let Some((x, xpath)) = x.filter(|_| first) else {
        out.failures.push(format!("the child opened no conversation: events={:?}", read(&events)));
        let _ = tmux(&sock, &["kill-server"]);
        return r.finish();
    };
    if !wait(60, || q.bound(&x) >= 1) {
        out.failures.push(format!("the supervisor never bound {x}: log={:?}", q.log().lines().rev().take(3).collect::<Vec<_>>()));
    } else {
        if let Ok(mut f) = std::fs::OpenOptions::new().append(true).open(Path::new(&xpath)) {
            let _ = std::io::Write::write_all(&mut f, wall(&x).as_bytes());
        }
        r.snapshot(0, 90);
        // B starts and its dialog is walked, but B has not reported: the carry-on line must not be typed yet
        let copied = wait(90, || !q.lines("copied").is_empty());
        let b_starts = q.on_b();
        if !copied || b_starts.len() != 1 || !b_starts[0].contains(&format!("resume={x} ")) {
            out.failures.push(format!("B did not start once on {x} and take its copy: starts={:?} log={:?}", q.starts(), q.log().lines().rev().take(4).collect::<Vec<_>>()));
        }
        std::thread::sleep(Duration::from_secs(20));
        if !q.typed().is_empty() || q.binds().len() != 1 {
            out.failures.push(format!("the carry-on line was typed (or B was bound) before B reported: typed={:?} binds={:?}", q.typed(), q.binds()));
        }
        let _ = std::fs::write(r.ready.join("b-report"), "go");
        if !wait(60, || q.binds().len() >= 2) {
            out.failures.push(format!("B was never bound once it reported: {:?}", q.log().lines().rev().take(4).collect::<Vec<_>>()));
        }
        let typed = wait(90, || !q.typed().is_empty());
        std::thread::sleep(Duration::from_secs(8));
        let lines = q.typed();
        let ev = q.events();
        let hook_at = ev.find("session-start-hook source=resume").unwrap_or(usize::MAX);
        let line_at = ev.find("line [tally] auto-resume:").unwrap_or(0);
        if !typed || lines.len() != 1 || line_at < hook_at {
            out.failures.push(format!("the carry-on line must be typed once, after B's report: typed={lines:?} hook_at={hook_at} line_at={line_at}"));
        }
        let fuse: Vec<String> = q.log().lines().filter(|l| l.contains("fuse")).map(String::from).collect();
        out.notes.push(format!("fuse lines: {fuse:?}; pins: {:?}; binds: {}", q.pins(), q.binds().len()));
        if q.on_b().len() != 1 || q.log().lines().filter(|l| l.contains("reason=cap-handoff")).count() != 1 {
            out.failures.push(format!("the cap was served more than once: b={:?}", q.on_b()));
        }
    }
    let _ = tmux(&sock, &["kill-server"]);
    r.finish();
}
