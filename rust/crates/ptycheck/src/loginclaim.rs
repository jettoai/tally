//! `tally-ptycheck login-claim <tally binary> [case|all]`: a home that now names somebody else than
//! its login claim is no launch target, end to end and offline (the check is wired at the binary's
//! entry point, which only the real binary proves).
//!
//! The real `tally claude --account A` runs in an isolated HOME whose snapshot lists A with a home and
//! a login claim for account X (the sha256 hex of its uuid and address, taken with `shasum -a 256`,
//! not from the code under test). In E1 the home's own `.claude.json` says Y: no stand-in `claude`
//! may start and the existing refusal sentence is printed. In E2 it says X: the stand-in starts on that
//! home.

use crate::capresume::{iso_s, read};
use crate::{drain, Child};
use std::path::Path;
use std::time::{Duration, Instant};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Case {
    /// E1: the home says Y.
    Displaced,
    /// E2: the home says X.
    Holds,
}

pub const ALL: [Case; 2] = [Case::Displaced, Case::Holds];

pub fn parse(name: &str) -> Option<Case> {
    Some(match name {
        "displaced" => Case::Displaced,
        "holds" => Case::Holds,
        _ => return None,
    })
}

pub struct Outcome {
    pub case: Case,
    pub failures: Vec<String>,
    pub notes: Vec<String>,
}

// printf %s uuid-X | shasum -a 256, and printf %s x@example.test | shasum -a 256
const UUID_X_DIGEST: &str = "8195c60fbd7112a1e08f0886c3d5ec4fb0c858aee85c06d7fedc0a20165abe96";
const EMAIL_X_DIGEST: &str = "78a6fcee8d35f37e1a50778279c20d1e909899cf6b4b0b7a406987afa0e3e664";

pub fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let fake = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("tally-fakeclaude")));
    let Some(fake) = fake.filter(|p| p.exists()) else {
        out.failures.push("tally-fakeclaude is not built next to tally-ptycheck".into());
        return out;
    };
    let name = format!("{case:?}").to_lowercase();
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap_or_default().join(format!("tally-loginclaim-{}-{name}", std::process::id()));
    let (home, cwd, bin, tmp, ready) = ["home", "cwd", "bin", "tmp", "ready"].map(|d| root.join(d)).into();
    for d in [&home, &cwd, &bin, &tmp, &ready] {
        let _ = std::fs::create_dir_all(d);
    }
    let _ = std::fs::copy(tally, bin.join("tally"));
    let _ = std::fs::copy(&fake, bin.join("claude"));
    let a = home.join(".claude-A");
    let _ = std::fs::create_dir_all(&a);
    let (uuid, mail) = if case == Case::Displaced { ("uuid-Y", "y@example.test") } else { ("uuid-X", "x@example.test") };
    let _ = std::fs::write(a.join(".claude.json"), format!("{{\"oauthAccount\":{{\"accountUuid\":\"{uuid}\",\"emailAddress\":\"{mail}\"}}}}"));
    let tally_dir = home.join(".tally");
    let _ = std::fs::create_dir_all(&tally_dir);
    let _ = std::fs::write(
        tally_dir.join("snapshot.json"),
        format!(
            "{{\"version\":2,\"generatedAt\":\"{}\",\"accounts\":[{{\"id\":\"A\",\"provider\":\"claude\",\"label\":\"Claude A\",\"launchHome\":\"{}\",\"sessionRemaining\":90,\"weeklyRemaining\":90,\"modelRemaining\":90,\"sessionResetsAt\":\"{}\",\"weeklyResetsAt\":\"{}\",\"isStale\":false,\"refreshedAt\":\"{}\",\"loginClaim\":{{\"uuid\":\"{UUID_X_DIGEST}\",\"email\":\"{EMAIL_X_DIGEST}\"}}}}]}}",
            iso_s(0), a.display(), iso_s(3 * 3600), iso_s(90 * 3600), iso_s(0)
        ),
    );
    let events = root.join("events.log");
    let env: Vec<String> = [
        ("HOME", home.display().to_string()),
        ("CFFIXED_USER_HOME", home.display().to_string()),
        ("PATH", format!("{}:/usr/bin:/bin", bin.display())),
        ("TERM", "xterm-256color".into()),
        ("LANG", "en_US.UTF-8".into()),
        ("TMPDIR", tmp.display().to_string()),
        ("TALLY_MCP_GRANT_SEEDING", "0".into()),
        ("FAKE_EVENTS", events.display().to_string()),
        ("FAKE_READY", ready.display().to_string()),
    ]
    .iter()
    .map(|(k, v)| format!("{k}={v}"))
    .collect();
    let command = format!("cd {} && exec env -i {} {}/tally claude --account A", cwd.display(), env.join(" "), bin.display());
    let mut kid = [Child::spawn(&["/bin/sh", "-c", &command])];
    // Keep the original observation window. A busy Mac can stall in exec for
    // longer than that even after the pin is resolved. Only a still-open,
    // positive case without a complete launch record can wait for that event.
    let began = Instant::now();
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    if case == Case::Holds && kid[0].open && !read(&events).contains('\n') {
        out.notes.push("still waiting for the provider's start record after 12s".into());
        while kid[0].open && began.elapsed() < Duration::from_secs(300) {
            kid[0].pump(100);
            if read(&events).contains('\n') { break; }
        }
    }
    let pane = String::from_utf8_lossy(&kid[0].output).replace('\r', "");
    let started = read(&events).lines().filter(|l| l.starts_with("start ")).count();
    match case {
        Case::Displaced => {
            if started != 0 {
                out.failures.push(format!("the stand-in claude started {started} time(s) on a home that names somebody else: {:?}", read(&events)));
            }
            if !pane.contains("Claude A is signed out - renew its login in Tally") {
                out.failures.push(format!("the refusal sentence is missing: {pane:?}"));
            }
        }
        Case::Holds => {
            let on_a = read(&events).lines().filter(|l| l.starts_with("start ") && l.contains(&format!("config={} ", a.display()))).count();
            if started != 1 || on_a != 1 {
                out.failures.push(format!("the stand-in started {on_a} time(s) on the home that still says X, want 1: events={:?} pane={pane:?}", read(&events)));
            }
        }
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {pane:?}"));
    }
    let reaped = kid[0].pid;
    drop(kid);
    kill_stand_ins(&ready, &root, reaped);
    let _ = std::fs::remove_dir_all(&root);
    out
}

/// Ends any stand-in this case started (the supervisor's child outlives a killed supervisor).
fn kill_stand_ins(ready: &Path, root: &Path, reaped: libc::pid_t) {
    for e in std::fs::read_dir(ready).into_iter().flatten().flatten() {
        let pid = e.file_name().to_string_lossy().trim_end_matches(".txt").to_string();
        // A pinned launch execs in place. Never look up or signal its PID after reaping it.
        if pid == reaped.to_string() { continue; }
        let command = std::process::Command::new("/bin/ps").args(["-o", "command=", "-p", &pid]).output().map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
        if command.contains(root.to_str().unwrap_or("-")) {
            let _ = std::process::Command::new("/bin/kill").arg(&pid).status();
        }
    }
}
