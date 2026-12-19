//! `tally-ptycheck cap-resume <tally binary> [case|all]`: the cap resume, end to end and offline (B-5936).
//!
//! The real `tally claude --new` supervises a fake `claude` (fakeclaude.rs) in a pane of a PRIVATE tmux
//! server, on an isolated HOME (snapshot with accounts A and B, A first; MCP grant seeding off). The
//! replayer appends the weekly-limit error to A's transcript and then only READS: it never sends a key
//! (`pane_writes` counts every tmux command that could, and stays 0). The expected outcome is taken
//! from the brief, not from the code under test: B is started with `--resume <A's id>`, the ownership
//! dialog is walked by the supervisor itself (Copy, then Continue, once each, no Esc), and the resume
//! line reaches the copied conversation exactly once and is answered. Each negative case must end with
//! nothing typed and nothing pressed.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Case {
    Positive,
    OldCap,
    NoPane,
    NoNotice,
    WrongAccount,
    Draft,
    Permission,
    /// The registry says `waiting` while the dialog is up and `idle` after the copy, the words a real child writes.
    PositiveIdle,
    /// The same registry, with a draft in the composer that goes away only when the replayer drops a file.
    DraftIdle,
}

pub const ALL: [Case; 9] = [Case::Positive, Case::OldCap, Case::NoPane, Case::NoNotice, Case::WrongAccount, Case::Draft, Case::Permission, Case::PositiveIdle, Case::DraftIdle];

pub fn parse(name: &str) -> Option<Case> {
    Some(match name {
        "positive" => Case::Positive,
        "old-cap" => Case::OldCap,
        "no-pane" => Case::NoPane,
        "no-notice" => Case::NoNotice,
        "wrong-account" => Case::WrongAccount,
        "draft" => Case::Draft,
        "permission" => Case::Permission,
        "positive-idle" => Case::PositiveIdle,
        "draft-idle" => Case::DraftIdle,
        _ => return None,
    })
}

pub struct Outcome {
    pub case: Case,
    pub failures: Vec<String>,
    pub notes: Vec<String>,
}

fn sh(cmd: &str, args: &[&str], env: &[(&str, &str)]) -> (i32, String) {
    let out = Command::new(cmd).args(args).envs(env.iter().copied()).stdin(Stdio::null()).output();
    match out {
        Ok(o) => (o.status.code().unwrap_or(-1), String::from_utf8_lossy(&o.stdout).into_owned()),
        Err(_) => (-1, String::new()),
    }
}

/// A file with a stray byte still reads, as text with a replacement mark: an unreadable log must not read as an empty one.
pub(crate) fn read(p: &Path) -> String {
    std::fs::read(p).map(|b| String::from_utf8_lossy(&b).into_owned()).unwrap_or_default()
}

/// Whether any registry file under this config home says `status`.
fn registry_says(config: &Path, status: &str) -> bool {
    std::fs::read_dir(config.join("sessions")).into_iter().flatten().flatten().any(|e| read(&e.path()).contains(&format!("\"status\":\"{status}\"")))
}

fn now_iso(offset_secs: i64) -> String {
    // SAFETY: time/gmtime_r/strftime with valid buffers.
    unsafe {
        let t = libc::time(std::ptr::null_mut()) + offset_secs as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        libc::gmtime_r(&t, &mut tm);
        let mut buf = [0u8; 40];
        let n = libc::strftime(buf.as_mut_ptr().cast(), buf.len(), c"%Y-%m-%dT%H:%M:%S.500Z".as_ptr(), &tm);
        String::from_utf8_lossy(&buf[..n]).into_owned()
    }
}

pub(crate) fn iso_s(offset_secs: i64) -> String {
    now_iso(offset_secs)[..19].to_string() + "Z"
}

pub(crate) fn newest_transcript(config: &Path) -> Option<PathBuf> {
    let mut best: Option<(std::time::SystemTime, PathBuf)> = None;
    for slug in std::fs::read_dir(config.join("projects")).ok()?.flatten() {
        for f in std::fs::read_dir(slug.path()).ok()?.flatten() {
            let p = f.path();
            if p.extension().is_some_and(|e| e == "jsonl") {
                let m = f.metadata().ok()?.modified().ok()?;
                if best.as_ref().is_none_or(|(t, _)| m > *t) {
                    best = Some((m, p));
                }
            }
        }
    }
    best.map(|(_, p)| p)
}

pub fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let fake = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("tally-fakeclaude")));
    let Some(fake) = fake.filter(|p| p.exists()) else {
        out.failures.push("tally-fakeclaude is not built next to tally-ptycheck".into());
        return out;
    };
    let name = format!("{case:?}").to_lowercase();
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap_or_default().join(format!("tally-capresume-{}-{name}", std::process::id()));
    let (home, cwd, bin, tmpd, ready, tmuxd) = ["home", "cwd", "bin", "tmp", "ready", "tmux"].map(|d| root.join(d)).into();
    for d in [&home, &cwd, &bin, &tmpd, &ready, &tmuxd] {
        let _ = std::fs::create_dir_all(d);
    }
    let _ = Command::new("/bin/chmod").arg("700").arg(&root).status();
    let events = root.join("events.log");
    let _ = std::fs::copy(tally, bin.join("tally"));
    let _ = std::fs::copy(&fake, bin.join("claude"));
    let (a, b) = (home.join(".claude-A"), home.join(".claude-B"));
    for (dir, mail) in [(&a, "a@example.test"), (&b, "b@example.test")] {
        let _ = std::fs::create_dir_all(dir);
        let _ = std::fs::write(dir.join(".claude.json"), format!("{{\"oauthAccount\":{{\"emailAddress\":\"{mail}\"}}}}"));
    }
    let tally_dir = home.join(".tally");
    let _ = std::fs::create_dir_all(tally_dir.join("owner-copy"));
    let notice = if case == Case::NoNotice { "false" } else { "true" };
    let _ = std::fs::write(tally_dir.join("owner-copy/settings.json"), format!("{{\"autoCopy\":true,\"noticeShown\":{notice}}}"));
    let account = |id: &str, dir: &Path, left: u32| {
        format!(
            "{{\"id\":\"{id}\",\"provider\":\"claude\",\"label\":\"Claude {id}\",\"launchHome\":\"{}\",\"sessionRemaining\":{left},\"weeklyRemaining\":{left},\"modelRemaining\":{left},\"sessionResetsAt\":\"{}\",\"weeklyResetsAt\":\"{}\",\"isStale\":false,\"refreshedAt\":\"{}\"}}",
            dir.display(), iso_s(3 * 3600), iso_s(90 * 3600), iso_s(0)
        )
    };
    let _ = std::fs::write(
        tally_dir.join("snapshot.json"),
        format!("{{\"version\":2,\"generatedAt\":\"{}\",\"accounts\":[{},{}]}}", iso_s(0), account("A", &a, 90), account("B", &b, 60)),
    );
    let sock = format!("/tmp/cr{}{}.sock", std::process::id(), name);
    // The replayer's only tmux verbs are these three; any other one is counted as a write to the pane.
    let pane_writes = std::cell::Cell::new(0u32);
    let tmux = |args: &[&str]| {
        if !args.iter().any(|a| ["new-session", "capture-pane", "kill-server"].contains(a)) {
            pane_writes.set(pane_writes.get() + 1);
        }
        sh("/opt/homebrew/bin/tmux", &[&["-S", &sock][..], args].concat(), &[])
    };
    let mut extra = String::new();
    match case {
        Case::Draft => extra.push_str("FAKE_AFTER_COPY=draft "),
        Case::Permission => extra.push_str("FAKE_AFTER_COPY=permission "),
        Case::PositiveIdle => extra.push_str("FAKE_REGISTRY=real "),
        Case::DraftIdle => extra.push_str("FAKE_REGISTRY=real FAKE_AFTER_COPY=draft-clear "),
        Case::WrongAccount => extra.push_str("FAKE_LOGIN=other@example.test "),
        _ => {}
    }
    let pane_env = if case == Case::NoPane { "" } else { "TMUX=\"$TMUX\" TMUX_PANE=\"$TMUX_PANE\"" };
    let launch = format!(
        "cd {cwd} && exec env -i HOME={home} CFFIXED_USER_HOME={home} PATH={bin}:/usr/bin:/bin:/opt/homebrew/bin TERM=xterm-256color LANG=en_US.UTF-8 TMPDIR={tmpd} TALLY_MCP_GRANT_SEEDING=0 FAKE_EVENTS={events} FAKE_READY={ready} FAKE_STATUSLINE=1 {extra}{pane_env} {bin}/tally claude --new",
        cwd = cwd.display(), home = home.display(), bin = bin.display(), tmpd = tmpd.display(), events = events.display(), ready = ready.display()
    );
    let (rc, _) = tmux(&["-f", "/dev/null", "new-session", "-d", "-x", "120", "-y", "40", "-c", cwd.to_str().unwrap(), &launch]);
    if rc != 0 {
        out.failures.push(format!("tmux new-session rc={rc}"));
        return out;
    }
    let wait = |limit: u64, mut done: Box<dyn FnMut() -> bool + '_>| {
        let t = Instant::now();
        while t.elapsed() < Duration::from_secs(limit) {
            if done() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        false
    };
    // 1. the first child comes up on A and writes its transcript; the supervisor binds it
    let first = wait(40, Box::new(|| newest_transcript(&a).is_some() && std::fs::read_dir(tally_dir.join("supervisor-state")).map(|d| d.flatten().any(|e| e.file_name().to_string_lossy().ends_with(".state"))).unwrap_or(false)));
    if !first {
        out.failures.push(format!("the first child never came up on A: events={:?} pane={:?}", read(&events), tmux(&["capture-pane", "-p", "-t", "0"]).1));
    } else {
        std::thread::sleep(Duration::from_secs(6));
        let transcript = newest_transcript(&a).unwrap();
        let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
        // 2. the wall: appended to A's main chain (or, for old-cap, stamped an hour before this child started)
        let stamp = if case == Case::OldCap { now_iso(-3600) } else { now_iso(0) };
        let wall = format!(
            "{{\"type\":\"assistant\",\"timestamp\":\"{stamp}\",\"sessionId\":\"{id}\",\"isSidechain\":false,\"isApiErrorMessage\":true,\"error\":\"rate_limit\",\"message\":{{\"role\":\"assistant\",\"model\":\"<synthetic>\",\"content\":[{{\"type\":\"text\",\"text\":\"You've hit your weekly limit · resets 8pm (Asia/Taipei)\"}}]}}}}\n"
        );
        let mut f = std::fs::OpenOptions::new().append(true).open(&transcript).unwrap();
        std::io::Write::write_all(&mut f, wall.as_bytes()).unwrap();
        drop(f);
        let started_b = wait(if case == Case::OldCap { 20 } else { 40 }, Box::new(|| read(&events).lines().any(|l| l.starts_with("start") && l.contains(".claude-B") && l.contains(&format!("resume={id}")))));
        let ev = || read(&events);
        let count = |needle: &str| ev().lines().filter(|l| l.contains(needle)).count();
        match case {
            Case::OldCap => {
                if started_b {
                    out.failures.push("a cap older than the child started a handoff".into());
                }
            }
            Case::Positive | Case::PositiveIdle => {
                if !started_b {
                    out.failures.push(format!("B never started with --resume {id}: events={:?}", ev()));
                } else {
                    // a second line typed after the first answer must still be counted
                    if wait(60, Box::new(|| ev().contains("answered"))) {
                        std::thread::sleep(Duration::from_secs(6));
                    }
                    let e = ev();
                    if case == Case::PositiveIdle {
                        if !registry_says(&b, "idle") {
                            out.failures.push("B's registry never said idle, so the real-child path was not tested".into());
                        }
                    }
                    let lines = count("line [tally] auto-resume:");
                    let picked: Vec<&str> = e.lines().filter(|l| l.starts_with("picked")).collect();
                    let keys_after_answer = e.lines().skip_while(|l| !l.starts_with("answered")).filter(|l| l.starts_with("key")).count();
                    if lines != 1 {
                        out.failures.push(format!("the resume line was typed {lines} times, want 1"));
                    }
                    if picked != ["picked Copy to b@example.test and continue", "picked Continue"] {
                        out.failures.push(format!("dialog walk was {picked:?}"));
                    }
                    if e.contains("escape") {
                        out.failures.push("an Esc reached the dialog".into());
                    }
                    if !e.contains("copied") || !e.contains("answered") {
                        out.failures.push("no copy or no first answer".into());
                    }
                    if keys_after_answer != 0 {
                        out.failures.push("keys after the first answer".into());
                    }
                    let copy = newest_transcript(&b).map(|p| read(&p)).unwrap_or_default();
                    let users = copy.lines().filter(|l| l.contains("\"type\":\"user\"") && l.contains("[tally] auto-resume:")).count();
                    if users != 1 || !copy.starts_with("{\"type\":\"session-owner\"") || !copy.contains(&format!("\"forkedFrom\":{{\"sessionId\":\"{id}\"")) {
                        out.failures.push(format!("copied transcript wrong: resume turns={users}"));
                    }
                    out.notes.push(format!("picked={picked:?} resume-lines={lines} keys-total={} copy-turns={users}", count("key")));
                }
            }
            _ => {
                if !started_b {
                    out.failures.push(format!("B never started: events={:?}", ev()));
                } else {
                    let b_up = Instant::now();
                    let composer_case = matches!(case, Case::Draft | Case::Permission | Case::DraftIdle);
                    if composer_case {
                        // Sample only once the supervisor has walked the dialog (the fake never changes the
                        // conversation id, so no `cap-resume-rebound` line comes) and B has been up 40 s (the
                        // screen evidence is only trusted after 30).
                        let input_log = tally_dir.join("logs/input.log");
                        if !wait(60, Box::new(|| read(&input_log).contains("input=owner-dialog-probe"))) {
                            out.failures.push("the dialog was never walked, so the composer was never in question".into());
                        }
                        std::thread::sleep(Duration::from_secs(40).saturating_sub(b_up.elapsed()));
                    } else {
                        std::thread::sleep(Duration::from_secs(25));
                    }
                    let e = ev();
                    let after_copy = e.lines().skip_while(|l| !l.starts_with("copied")).filter(|l| l.starts_with("key") || l.starts_with("line")).count();
                    match case {
                        Case::Draft | Case::Permission | Case::DraftIdle => {
                            if !e.contains("copied") {
                                out.failures.push("the dialog was not walked, so nothing was tested".into());
                            }
                            if after_copy != 0 || e.contains("line [tally]") {
                                out.failures.push(format!("typed into a {case:?} screen: {after_copy} keys"));
                            }
                            if case == Case::DraftIdle {
                                if !registry_says(&b, "idle") {
                                    out.failures.push("B's registry never said idle, so the draft case did not run on the real path".into());
                                }
                                if !tmux(&["capture-pane", "-p", "-t", "0"]).1.contains("half a sente") {
                                    out.failures.push("the draft is not in the composer".into());
                                }
                                // the draft goes away from outside; the line then goes in exactly once
                                let _ = std::fs::write(ready.join("clear-draft"), "");
                                wait(40, Box::new(|| ev().contains("answered")));
                                std::thread::sleep(Duration::from_secs(6));
                                let sent = count("line [tally] auto-resume:");
                                if sent != 1 {
                                    out.failures.push(format!("after the draft was cleared the line was typed {sent} times, want 1"));
                                }
                                out.notes.push(format!("draft held then sent once: {}", read(&tally_dir.join("logs/input.log")).lines().filter(|l| l.contains("input=cap-resume-held") || l.contains("input=cap-resume ") || l.contains("draft-stashed")).map(|l| l.chars().take(110).collect::<String>()).collect::<Vec<_>>().join(" | ")));
                            }
                        }
                        _ => {
                            if e.contains("picked") || e.contains("copied") || e.lines().any(|l| l.starts_with("key")) {
                                out.failures.push(format!("something was pressed or typed: {e:?}"));
                            }
                        }
                    }
                    out.notes.push(format!("input.log: {}", read(&tally_dir.join("logs/input.log")).lines().filter(|l| l.contains("owner-dialog") || l.contains("cap-resume")).map(|l| l.split_once(' ').map(|x| x.1).unwrap_or(l)).collect::<Vec<_>>().join(" | ")));
                }
            }
        }
        if case == Case::OldCap {
            let h = read(&tally_dir.join("handoff.log"));
            if h.contains("reason=cap") {
                out.failures.push("handoff.log shows a cap handoff".into());
            }
        }
    }
    if !out.failures.is_empty() {
        let tail = |p: PathBuf, n: usize| read(&p).lines().rev().take(n).collect::<Vec<_>>().into_iter().rev().collect::<Vec<_>>().join(" | ");
        out.notes.push(format!("pane: {:?}", tmux(&["capture-pane", "-p", "-t", "0"]).1.lines().filter(|l| !l.trim().is_empty()).collect::<Vec<_>>().join(" / ")));
        out.notes.push(format!("input.log: {}", tail(tally_dir.join("logs/input.log"), 14)));
        out.notes.push(format!("handoff.log: {}", tail(tally_dir.join("handoff.log"), 6)));
        out.notes.push(format!("events: {}", tail(events.clone(), 12)));
    }
    out.notes.push(format!("pane_writes={}", pane_writes.get()));
    if pane_writes.get() != 0 {
        out.failures.push("the replayer wrote to the pane".into());
    }
    // what is ours: the supervisors under this root, found by their state files, then the private server
    let pids: Vec<String> = std::fs::read_dir(tally_dir.join("supervisor-state")).map(|d| d.flatten().filter_map(|e| e.file_name().to_string_lossy().split('.').next().map(str::to_string)).collect()).unwrap_or_default();
    // the real ~/.tally must not know any of them
    if let Ok(real) = std::env::var("HOME") {
        for log in ["handoff.log", "logs/input.log"] {
            // by bytes: a cut inside a multi-byte character is a replacement mark, not a panic
            let bytes = std::fs::read(Path::new(&real).join(".tally").join(log)).unwrap_or_default();
            let tail = String::from_utf8_lossy(&bytes[bytes.len().saturating_sub(4_000_000)..]).into_owned();
            for pid in pids.iter().filter(|p| p.chars().all(|c| c.is_ascii_digit())) {
                if tail.contains(&format!(" pid={pid} ")) && tail.contains(root.to_str().unwrap()) {
                    out.failures.push(format!("the real {log} mentions test pid {pid}"));
                }
            }
        }
    }
    tmux(&["kill-server"]);
    let _ = std::fs::remove_file(&sock);
    for e in std::fs::read_dir(&ready).into_iter().flatten().flatten() {
        let pid = e.file_name().to_string_lossy().trim_end_matches(".txt").to_string();
        let (_, cmd) = sh("/bin/ps", &["-o", "command=", "-p", &pid], &[]);
        if cmd.contains(root.to_str().unwrap()) {
            let _ = sh("/bin/kill", &[&pid], &[]);
        }
    }
    let _ = std::fs::remove_dir_all(&root);
    out
}
