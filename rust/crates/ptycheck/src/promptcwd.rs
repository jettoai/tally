//! `tally-ptycheck prompt-cwd <tally binary>`: jettoai/tally#27, end to end and offline.
//!
//! A session started in `~/proj` whose Claude Code later `cd`s into `~/proj/sub` sends `/tally X` with
//! `cwd=~/proj/sub`, a directory no supervisor published. The real `tally hook-tally` must still queue the
//! switch for the supervisor whose own child sent the prompt, and only for it. Nothing here is a real
//! session: the "supervisors" are copies of this binary named `tally` (the registry only accepts a live
//! process called `tally`), each with a direct child that runs the hook, on an isolated HOME, so the
//! request file is still on disk to be read back. The expected outcomes come from the issue and the brief,
//! not from the code under test.

use crate::capresume::{iso_s, read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const DEADLINE: Duration = Duration::from_secs(120);
const ACCOUNT_ID: &str = "claude:X";
const SESSIONS: [&str; 4] = [
    "11111111-1111-4111-8111-111111111111",
    "22222222-2222-4222-8222-222222222222",
    "33333333-3333-4333-8333-333333333333",
    "44444444-4444-4444-8444-444444444444",
];

fn wait_for(limit: Duration, mut done: impl FnMut() -> bool) -> bool {
    let t = Instant::now();
    while t.elapsed() < limit {
        if done() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

/// The two stand-in processes, started by the driver as `<bin>/tally` and `<bin>/claude`. Args:
/// `<role> <ctl dir> <name> <tally> <home> <tmp>`. Both give up when the control directory is gone or after
/// `DEADLINE`, so a killed driver leaves nothing behind.
pub fn actor(args: &[String]) -> i32 {
    let [role, ctl, name, tally, home, tmp] = args else { return 2 };
    let ctl = Path::new(ctl);
    let start = Instant::now();
    match role.as_str() {
        // The stand-in supervisor: owns one direct child and does nothing else.
        "prompt-cwd-supervisor" => {
            let Some(claude) = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("claude"))) else { return 2 };
            let Ok(mut child) = Command::new(claude).args(["prompt-cwd-child"]).args([ctl.to_str().unwrap(), name, tally, home, tmp]).stdin(Stdio::null()).spawn() else { return 2 };
            while start.elapsed() < DEADLINE && ctl.exists() && child.try_wait().ok().flatten().is_none() {
                std::thread::sleep(Duration::from_millis(100));
            }
            let _ = child.kill();
            let _ = child.wait();
            0
        }
        // The stand-in Claude Code: runs `tally hook-tally` as ITS child (so the hook's parent is this
        // process) each time the driver drops `<name>.<k>.go`, then writes `.err` and, last, `.rc`.
        "prompt-cwd-child" => {
            let _ = std::fs::write(ctl.join(format!("{name}.child")), std::process::id().to_string());
            let prefix = format!("{name}.");
            while start.elapsed() < DEADLINE && ctl.exists() {
                let go = std::fs::read_dir(ctl).into_iter().flatten().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).find(|f| f.starts_with(&prefix) && f.ends_with(".go"));
                let Some(go) = go else {
                    std::thread::sleep(Duration::from_millis(50));
                    continue;
                };
                let stem = ctl.join(go.trim_end_matches(".go"));
                let _ = std::fs::remove_file(ctl.join(&go));
                let env: Vec<(String, String)> = read(&ext(&stem, "env")).lines().filter_map(|l| l.split_once('=')).map(|(k, v)| (k.to_string(), v.to_string())).collect();
                let out = std::fs::File::open(ext(&stem, "in")).ok().and_then(|input| {
                    Command::new(tally)
                        .arg("hook-tally")
                        .env_clear()
                        .envs([("HOME", home.as_str()), ("CFFIXED_USER_HOME", home.as_str()), ("TMPDIR", tmp.as_str()), ("PATH", "/usr/bin:/bin"), ("LANG", "en_US.UTF-8")])
                        .envs(env)
                        .stdin(input)
                        .output()
                        .ok()
                });
                let (rc, text) = out.map(|o| (o.status.code().unwrap_or(-1), String::from_utf8_lossy(&o.stderr).into_owned() + &String::from_utf8_lossy(&o.stdout))).unwrap_or((-1, String::new()));
                let _ = std::fs::write(ext(&stem, "err"), text);
                let _ = std::fs::write(ext(&stem, "rc"), rc.to_string());
            }
            0
        }
        _ => 2,
    }
}

struct Rig {
    ctl: PathBuf,
    home: PathBuf,
    cases: u32,
    failures: Vec<String>,
    notes: Vec<String>,
}

impl Rig {
    /// One `/tally X` typed as `payload_cwd`, by the Claude Code called `name`. Returns the hook's exit code, its
    /// output, and every request file the hook left behind (supervisor pid -> body); the request directory is
    /// emptied afterwards so the next case starts clean.
    fn prompt(&mut self, name: &str, payload_cwd: &Path, session: &str, env: &[(&str, String)]) -> (String, Vec<(String, String)>) {
        self.cases += 1;
        let stem = self.ctl.join(format!("{name}.{}", self.cases));
        let payload = serde_json::json!({"hook_event_name": "UserPromptExpansion", "cwd": payload_cwd, "session_id": session, "command_name": "tally", "command_args": "X"});
        let _ = std::fs::write(ext(&stem, "in"), payload.to_string());
        let _ = std::fs::write(ext(&stem, "env"), env.iter().map(|(k, v)| format!("{k}={v}\n")).collect::<String>());
        let _ = std::fs::write(ext(&stem, "go"), "");
        if !wait_for(Duration::from_secs(60), || ext(&stem, "rc").exists()) {
            self.failures.push(format!("{name}: the hook did not finish in 60 s"));
        }
        let (rc, text) = (read(&ext(&stem, "rc")), read(&ext(&stem, "err")));
        let dir = self.home.join(".tally/switch");
        let mut requests: Vec<(String, String)> = std::fs::read_dir(&dir).into_iter().flatten().flatten().map(|e| (e.file_name().to_string_lossy().into_owned(), read(&e.path()))).collect();
        requests.sort();
        for (file, _) in &requests {
            let _ = std::fs::remove_file(dir.join(file));
        }
        (format!("rc={rc} {}", text.replace('\n', " | ")), requests)
    }

    /// The switch went to `sup` and to nobody else, carrying the account and the conversation the prompt came from.
    fn expect_queued(&mut self, what: &str, sup: u32, session: &str, got: (String, Vec<(String, String)>)) {
        let (said, requests) = got;
        let keys: Vec<&str> = requests.iter().map(|(k, _)| k.as_str()).collect();
        let want = sup.to_string();
        if keys != [want.as_str()] {
            self.failures.push(format!("{what}: requests addressed to {keys:?}, want only [{want}]; hook said: {said}"));
            return;
        }
        let lines: Vec<&str> = requests[0].1.lines().collect();
        if lines.get(1) != Some(&ACCOUNT_ID) || lines.get(2) != Some(&session) {
            self.failures.push(format!("{what}: request body {:?}, want account {ACCOUNT_ID} and conversation {session}", requests[0].1));
        }
        self.notes.push(format!("{what}: queued for {sup}"));
    }

    fn expect_refused(&mut self, what: &str, got: (String, Vec<(String, String)>)) {
        let (said, requests) = got;
        if !requests.is_empty() {
            self.failures.push(format!("{what}: a request was queued for {:?}, want none; hook said: {said}", requests.iter().map(|(k, _)| k).collect::<Vec<_>>()));
        } else if !said.contains("not supervised") {
            self.failures.push(format!("{what}: nothing queued but the refusal is not 'not supervised': {said}"));
        } else if !said.contains("--session") {
            self.failures.push(format!("{what}: the refusal does not name the supervisor the marker pointed at and a command that reaches it: {said}"));
        } else {
            self.notes.push(format!("{what}: refused, nothing queued"));
        }
    }
}

pub struct Outcome {
    pub failures: Vec<String>,
    pub notes: Vec<String>,
}

pub fn run(tally: &str) -> Outcome {
    let mut out = Outcome { failures: vec![], notes: vec![] };
    let Ok(me) = std::env::current_exe() else {
        out.failures.push("cannot find this binary".into());
        return out;
    };
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap_or_default().join(format!("tally-promptcwd-{}", std::process::id()));
    let [home, proj, legacy, bin, ctl, tmp] = ["home", "proj", "legacy", "bin", "ctl", "tmp"].map(|d| root.join(d));
    let sub = proj.join("sub");
    for d in [&home, &sub, &legacy, &bin, &ctl, &tmp] {
        let _ = std::fs::create_dir_all(d);
    }
    for name in ["tally", "claude"] {
        let _ = std::fs::copy(&me, bin.join(name));
    }
    let state = home.join(".tally/supervisor-state");
    let _ = std::fs::create_dir_all(&state);
    let _ = std::fs::write(
        home.join(".tally/snapshot.json"),
        serde_json::json!({"version": 2, "generatedAt": iso_s(0), "accounts": [{"id": ACCOUNT_ID, "provider": "claude", "label": "X", "launchHome": home.join(".claude-X"), "sessionRemaining": 90, "weeklyRemaining": 90, "modelRemaining": 90, "isStale": false, "refreshedAt": iso_s(0)}]}).to_string(),
    );
    let args = |name: &str| [ctl.to_str().unwrap().to_string(), name.to_string(), tally.to_string(), home.to_str().unwrap().to_string(), tmp.to_str().unwrap().to_string()];
    // Two sessions in one project directory, one session of an older build (no child pid published) in another.
    let mut procs: Vec<std::process::Child> = vec![];
    let mut pid_of = std::collections::HashMap::new();
    for name in ["s1", "s2", "old"] {
        match Command::new(bin.join("tally")).arg("prompt-cwd-supervisor").args(args(name)).stdin(Stdio::null()).spawn() {
            Ok(c) => {
                pid_of.insert(name, c.id());
                procs.push(c);
            }
            Err(e) => out.failures.push(format!("cannot start the stand-in supervisor {name}: {e}")),
        }
    }
    // The stand-in for a Claude Code that is nobody's child: parent is this driver, and it inherits S1's marker.
    match Command::new(bin.join("claude")).arg("prompt-cwd-child").args(args("nested")).stdin(Stdio::null()).spawn() {
        Ok(c) => procs.push(c),
        Err(e) => out.failures.push(format!("cannot start the nested stand-in: {e}")),
    }
    let up = out.failures.is_empty() && ["s1", "s2", "old", "nested"].iter().all(|n| wait_for(Duration::from_secs(20), || ctl.join(format!("{n}.child")).exists()));
    if !up {
        out.failures.push("the stand-in processes did not come up".into());
    } else {
        for (name, dir, child_published) in [("s1", &proj, true), ("s2", &proj, true), ("old", &legacy, false)] {
            let pid = pid_of[name].to_string();
            let _ = std::fs::write(state.join(&pid), "");
            let _ = std::fs::write(state.join(format!("{pid}.cwd")), dir.to_str().unwrap());
            if child_published {
                let _ = std::fs::write(state.join(format!("{pid}.child")), read(&ctl.join(format!("{name}.child"))));
            }
        }
        let mut rig = Rig { ctl: ctl.clone(), home: home.clone(), cases: 0, failures: vec![], notes: vec![] };
        let (s1, s2, old) = (pid_of["s1"], pid_of["s2"], pid_of["old"]);
        let marker = [("TALLY_SUPERVISOR_PID", s1.to_string())];
        // Controls: the prompt's directory is the one the supervisors published. Both children, so a rule that
        // always picks the first of the directory fails here and not only below.
        let r = rig.prompt("s2", &proj, SESSIONS[1], &[]);
        rig.expect_queued("control, second session of two in the directory", s2, SESSIONS[1], r);
        let r = rig.prompt("s1", &proj, SESSIONS[0], &[]);
        rig.expect_queued("control, first session of two in the directory", s1, SESSIONS[0], r);
        // THE ISSUE: the Claude Code `cd`ed into a subdirectory nobody published.
        let r = rig.prompt("s2", &sub, SESSIONS[1], &[]);
        rig.expect_queued("#27, second session typed from a subdirectory", s2, SESSIONS[1], r);
        let r = rig.prompt("s1", &sub, SESSIONS[0], &[]);
        rig.expect_queued("#27, first session typed from a subdirectory", s1, SESSIONS[0], r);
        // The same, with the environment a real session has (its supervisor stamps its pid and build): still that session, and only that one.
        let r = rig.prompt("s2", &sub, SESSIONS[1], &[("TALLY_SUPERVISOR_PID", s2.to_string()), ("TALLY_SUPERVISOR_VERSION", "0.85.0".to_string())]);
        rig.expect_queued("#27, with its own marker in the environment", s2, SESSIONS[1], r);
        // A nested, unsupervised session inherits S1's marker: it must reach nobody, in the directory and below it.
        let r = rig.prompt("nested", &sub, SESSIONS[2], &marker);
        rig.expect_refused("nested unsupervised session in a subdirectory", r);
        let r = rig.prompt("nested", &proj, SESSIONS[2], &marker);
        rig.expect_refused("nested unsupervised session in the project directory", r);
        // A session of an older build publishes no child pid: its directory still names it.
        let r = rig.prompt("old", &legacy, SESSIONS[3], &[]);
        rig.expect_queued("older build without a child pid, in its own directory", old, SESSIONS[3], r);
        out.failures.append(&mut rig.failures);
        out.notes.append(&mut rig.notes);
    }
    for p in &mut procs {
        let _ = p.kill();
        let _ = p.wait();
    }
    // The stand-in children outlive a killed supervisor only until they see the control directory gone.
    let _ = std::fs::remove_dir_all(&root);
    out
}

/// `tally-ptycheck prompt-cwd <tally binary>`: prints one line per case, returns 0 only if every case passed.
pub fn cli(tally: &str) -> i32 {
    let started = Instant::now();
    let o = run(tally);
    for n in &o.notes {
        println!("PASS {n}");
    }
    for f in &o.failures {
        println!("FAIL {f}");
    }
    println!("prompt-cwd: {} passed, {} failure(s) in {:.0}s", o.notes.len(), o.failures.len(), started.elapsed().as_secs_f64());
    i32::from(!o.failures.is_empty())
}

/// `<stem>.<ext>`; `Path::with_extension` would replace the case number in `s2.3`, and every case of one stand-in would share files.
fn ext(stem: &Path, ext: &str) -> PathBuf {
    let mut s = stem.as_os_str().to_owned();
    s.push(".");
    s.push(ext);
    s.into()
}
