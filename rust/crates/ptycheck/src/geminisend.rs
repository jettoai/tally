//! `tally-ptycheck gemini-send <tally binary> [case|all]`: the real CLI's send to a Gemini window (B-5936#14), offline.
//!
//! The window is a fake `herdr` process with a fake `gemini` under it on a pseudo terminal
//! (fakegemini.rs), so the census finds a Gemini in a herdr pane by the same path, terminal and
//! ancestor it uses for a real one. The herdr API they point at is a server in this process that
//! answers like herdr 0.9.1 (one request per connection), shows the screens recorded from a real
//! Gemini 0.35.3 (tests/fixtures/gemini-0.35.3/), and logs every request. The CLI runs on an isolated
//! HOME and the server only ever hears from it. The expected outcome is the brief's: the line is
//! typed once and Return pressed once when the box was empty and idle and showed exactly the line,
//! and in every other case what the brief says (nothing, or the part that went, and no Return).
//!
//! The screens are the recordings; the replies are synthetic (a recorded session cannot be replayed
//! against a different line), which is stated here and in the delivery.

use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const LINE: &str = "reply with the single word ok";

macro_rules! shot {
    ($n:literal) => {
        text_of(include_str!(concat!("../../agent-census/tests/fixtures/gemini-0.35.3/", $n, ".read_detection.json")))
    };
}

fn text_of(raw: &str) -> String {
    serde_json::from_str::<Value>(raw).ok().and_then(|v| v["result"]["read"]["text"].as_str().map(str::to_string)).unwrap_or_default()
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Case {
    Smoke,
    HalfText,
    Draft,
    Working,
    Permission,
    Scrolled,
    Foreground,
    NoBox,
    EnterNoEffect,
    Menu,
    Bang,
    OldVersion,
    Ambiguous,
    TwoSenders,
}

pub const ALL: [Case; 14] = [
    Case::Smoke,
    Case::HalfText,
    Case::Draft,
    Case::Working,
    Case::Permission,
    Case::Scrolled,
    Case::Foreground,
    Case::NoBox,
    Case::EnterNoEffect,
    Case::Menu,
    Case::Bang,
    Case::OldVersion,
    Case::Ambiguous,
    Case::TwoSenders,
];

pub fn parse(name: &str) -> Option<Case> {
    let n = name.replace('-', "").to_lowercase();
    ALL.iter().copied().find(|c| format!("{c:?}").to_lowercase() == n)
}

pub struct Outcome {
    pub case: Case,
    pub failures: Vec<String>,
    pub notes: Vec<String>,
}

/// What the fake herdr shows and records for one window.
struct Server {
    stage: Mutex<usize>,
    log: Mutex<Vec<(String, Value)>>,
    stop: AtomicBool,
    case: Case,
    info: PathBuf,
    release: PathBuf,
}

impl Server {
    fn writes(&self) -> Vec<(String, Value)> {
        self.log.lock().unwrap().iter().filter(|(m, _)| m.starts_with("pane.send_")).cloned().collect()
    }

    fn screen(&self, stage: usize, typed: &str) -> String {
        match (stage, self.case) {
            (0, Case::Draft) => shot!("input-draft"),
            (0, Case::Working) => shot!("working"),
            (0, Case::Permission) => shot!("blocked"),
            (0, Case::NoBox) => shot!("input-empty").replace('▀', "-").replace('▄', "-"),
            (0, _) => shot!("input-empty"),
            (1, Case::Menu) => shot!("slash-menu"),
            (1, Case::HalfText) => shot!("typed-line").replace(LINE, &typed[..typed.len() / 2]),
            (1, _) => shot!("typed-line").replace(LINE, typed),
            (_, Case::EnterNoEffect) => shot!("typed-line").replace(LINE, typed),
            _ => shot!("after-enter-working"),
        }
    }

    fn answer(&self, req: &Value) -> Value {
        let (method, params) = (req["method"].as_str().unwrap_or(""), &req["params"]);
        self.log.lock().unwrap().push((method.to_string(), params.clone()));
        let gemini = std::fs::read_to_string(self.info.join("pid")).unwrap_or_default();
        let tty = std::fs::read_to_string(self.info.join("tty")).unwrap_or_default();
        match method {
            "ping" => json!({"result": {"type": "pong", "version": "0.9.1", "protocol": 22}}),
            "pane.list" => {
                let offset = u64::from(self.case == Case::Scrolled);
                json!({"result": {"type": "pane_list", "panes": [{"pane_id": "w1:p1", "terminal_id": "term_fake", "workspace_id": "w1", "tab_id": "w1:t1", "focused": true, "agent_status": "idle",
                    "scroll": {"offset_from_bottom": offset, "max_offset_from_bottom": offset, "viewport_rows": 47}, "revision": 1}]}})
            }
            "pane.process_info" => {
                let pid: u64 = if self.case == Case::Foreground { 1 } else { gemini.trim().parse().unwrap_or(0) };
                json!({"result": {"type": "pane_process_info", "process_info": {"pane_id": "w1:p1", "shell_pid": 1, "foreground_process_group_id": pid, "tty": tty.trim(),
                    "foreground_processes": [{"pid": pid, "name": "node", "argv0": "node", "argv": ["node"], "cmdline": "node", "cwd": "/"}]}}})
            }
            "pane.read" => {
                let typed = self.log.lock().unwrap().iter().rev().find(|(m, _)| m == "pane.send_text").and_then(|(_, p)| p["text"].as_str().map(str::to_string)).unwrap_or_default();
                let text = self.screen(*self.stage.lock().unwrap(), &typed);
                json!({"result": {"type": "pane_read", "read": {"pane_id": "w1:p1", "workspace_id": "w1", "tab_id": "w1:t1", "source": "detection", "format": "text", "text": text, "truncated": false}}})
            }
            "pane.send_text" => {
                *self.stage.lock().unwrap() = 1;
                // A first sender that is slow to hear back: the second one has to find the window taken.
                let t = Instant::now();
                while self.case == Case::TwoSenders && !self.release.exists() && t.elapsed() < Duration::from_secs(15) {
                    std::thread::sleep(Duration::from_millis(50));
                }
                json!({"result": {"type": "ok"}})
            }
            "pane.send_keys" => {
                *self.stage.lock().unwrap() = 2;
                json!({"result": {"type": "ok"}})
            }
            _ => json!({"error": {"code": "unknown_method", "message": "no such method"}}),
        }
    }
}

fn serve(server: &Server, mut s: UnixStream) {
    let _ = s.set_read_timeout(Some(Duration::from_secs(20)));
    let mut buf = Vec::new();
    while !buf.contains(&b'\n') {
        let mut chunk = [0u8; 4096];
        match s.read(&mut chunk) {
            Ok(0) | Err(_) => return,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
        }
    }
    let Ok(req) = serde_json::from_slice::<Value>(buf.split(|b| *b == b'\n').next().unwrap_or(&[])) else { return };
    let mut reply = server.answer(&req);
    reply["id"] = req["id"].clone();
    let _ = writeln!(s, "{reply}");
}

fn start(server: &Arc<Server>, sock: &Path) {
    let _ = std::fs::remove_file(sock);
    let listener = UnixListener::bind(sock).expect("bind the fake herdr socket");
    listener.set_nonblocking(true).unwrap();
    let server = server.clone();
    std::thread::spawn(move || {
        while !server.stop.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((conn, _)) => {
                    let _ = conn.set_nonblocking(false);
                    let server = server.clone();
                    std::thread::spawn(move || serve(&server, conn));
                }
                Err(_) => std::thread::sleep(Duration::from_millis(5)),
            }
        }
    });
}

/// A fake herdr with a fake Gemini under it: killed on drop.
struct Window {
    herdr: std::process::Child,
    gemini: u32,
}

impl Drop for Window {
    fn drop(&mut self) {
        // SAFETY: both pids are processes this check started.
        unsafe { libc::kill(self.gemini as libc::pid_t, libc::SIGKILL) };
        let _ = self.herdr.kill();
        let _ = self.herdr.wait();
    }
}

fn open_window(fake: &Path, root: &Path, tag: &str, cwd: &Path, sock: &Path, version: &str) -> Result<Window, String> {
    let dir = root.join(tag);
    let (info, bin) = (dir.join("info"), dir.join("bin"));
    let pkg = dir.join("lib/node_modules/@google/gemini-cli");
    for d in [&info, &bin, &pkg.join("dist"), &cwd.to_path_buf()] {
        std::fs::create_dir_all(d).map_err(|e| e.to_string())?;
    }
    std::fs::write(pkg.join("package.json"), format!("{{\"name\":\"@google/gemini-cli\",\"version\":\"{version}\"}}")).map_err(|e| e.to_string())?;
    std::fs::write(pkg.join("dist/index.js"), "").map_err(|e| e.to_string())?;
    std::fs::copy(fake, dir.join("herdr")).and_then(|_| std::fs::copy(fake, bin.join("gemini"))).map_err(|e| e.to_string())?;
    // The install is older than the process: the version gate reads the install's change time.
    std::thread::sleep(Duration::from_millis(1100));
    let herdr = Command::new(dir.join("herdr"))
        .args([bin.join("gemini").to_str().unwrap(), pkg.join("dist/index.js").to_str().unwrap(), cwd.to_str().unwrap(), sock.to_str().unwrap(), info.to_str().unwrap()])
        .env_clear()
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| e.to_string())?;
    let t = Instant::now();
    while !info.join("pid").exists() && t.elapsed() < Duration::from_secs(10) {
        std::thread::sleep(Duration::from_millis(50));
    }
    let gemini = std::fs::read_to_string(info.join("pid")).ok().and_then(|p| p.trim().parse().ok()).ok_or("the fake Gemini did not start")?;
    std::thread::sleep(Duration::from_millis(300));
    Ok(Window { herdr, gemini })
}

/// The CLI's own run: (exit code, stdout, stderr), on an isolated HOME and nothing else of this user's environment.
fn tally_send(tally: &Path, home: &Path, tmp: &Path, args: &[&str]) -> (i32, String, String) {
    let child = Command::new(tally)
        .args(["send", "gemini"])
        .args(args)
        .env_clear()
        .env("HOME", home)
        .env("CFFIXED_USER_HOME", home)
        .env("TMPDIR", tmp)
        .env("PATH", "/usr/bin:/bin")
        .env("LANG", "en_US.UTF-8")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn();
    let Ok(child) = child else { return (-1, String::new(), "could not start the CLI".into()) };
    let id = child.id();
    let waiter = std::thread::spawn(move || child.wait_with_output());
    let t = Instant::now();
    while !waiter.is_finished() && t.elapsed() < Duration::from_secs(40) {
        std::thread::sleep(Duration::from_millis(50));
    }
    if !waiter.is_finished() {
        // SAFETY: the pid is the CLI this function started.
        unsafe { libc::kill(id as libc::pid_t, libc::SIGKILL) };
        // A grandchild that holds the pipe open must not hold this check with it.
        let t = Instant::now();
        while !waiter.is_finished() && t.elapsed() < Duration::from_secs(5) {
            std::thread::sleep(Duration::from_millis(50));
        }
        if !waiter.is_finished() {
            return (-1, String::new(), "the CLI did not finish".into());
        }
    }
    match waiter.join() {
        Ok(Ok(o)) => (o.status.code().unwrap_or(-1), String::from_utf8_lossy(&o.stdout).into_owned(), String::from_utf8_lossy(&o.stderr).into_owned()),
        _ => (-1, String::new(), "the CLI did not finish".into()),
    }
}

pub fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let fake = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("tally-fakegemini")));
    let Some(fake) = fake.filter(|p| p.exists()) else {
        out.failures.push("tally-fakegemini is not built next to tally-ptycheck".into());
        return out;
    };
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap_or_default().join(format!("tally-geminisend-{}-{:?}", std::process::id(), case));
    let (home, tmp) = (root.join("home"), root.join("tmp"));
    for d in [&home, &tmp] {
        let _ = std::fs::create_dir_all(d);
    }
    let sock = PathBuf::from(format!("/tmp/gs{}{:?}.sock", std::process::id(), case));
    let server = Arc::new(Server { stage: Mutex::new(0), log: Mutex::new(vec![]), stop: AtomicBool::new(false), case, info: root.join("a/info"), release: root.join("release") });
    start(&server, &sock);
    let version = if case == Case::OldVersion { "0.73.0" } else { "0.35.3" };
    // The process table is the machine's: another run (or a leftover) must not share this run's name.
    let name = format!("crm{}x{}", std::process::id(), format!("{case:?}").to_lowercase());
    let target = format!("{name}/gemini");
    let (cwd_a, cwd_b) = (root.join("work").join(&name), root.join("other").join(&name));
    let mut windows = vec![];
    match open_window(&fake, &root, "a", &cwd_a, &sock, version) {
        Ok(w) => windows.push(w),
        Err(e) => {
            out.failures.push(format!("window a: {e}"));
            return out;
        }
    }
    if case == Case::Ambiguous {
        match open_window(&fake, &root, "b", &cwd_b, &sock, version) {
            Ok(w) => windows.push(w),
            Err(e) => out.failures.push(format!("window b: {e}")),
        }
    }
    let tally = Path::new(tally);
    let send = |line: &str| tally_send(tally, &home, &tmp, &["--target", &target, "--", line]);
    let mut check = |ok: bool, what: String| {
        if !ok {
            out.failures.push(what);
        }
    };
    let texts = |s: &Server| s.writes().iter().filter(|(m, _)| m == "pane.send_text").map(|(_, p)| p["text"].as_str().unwrap_or("").to_string()).collect::<Vec<_>>();
    let keys = |s: &Server| s.writes().iter().filter(|(m, _)| m == "pane.send_keys").map(|(_, p)| p["keys"].to_string()).collect::<Vec<_>>();
    match case {
        Case::Smoke => {
            let (rc, stdout, stderr) = send(LINE);
            check(rc == 0 && stdout.contains("submitted"), format!("smoke: rc={rc} stdout={stdout:?} stderr={stderr:?}"));
            check(texts(&server) == [LINE] && keys(&server) == ["[\"enter\"]"], format!("smoke writes: {:?} {:?}", texts(&server), keys(&server)));
        }
        Case::HalfText => {
            let (rc, _, stderr) = send(LINE);
            check(rc == 1 && stderr.contains("first 14 bytes"), format!("half text: rc={rc} stderr={stderr:?}"));
            check(texts(&server) == [LINE] && keys(&server).is_empty(), format!("half text must not press Return: {:?} {:?}", texts(&server), keys(&server)));
        }
        Case::Draft | Case::Working | Case::Permission | Case::Scrolled | Case::Foreground | Case::NoBox => {
            let (want_rc, want) = match case {
                Case::Draft => (3, "already holds text"),
                Case::Working => (3, "is working"),
                Case::Permission => (6, "permission"),
                Case::Scrolled => (3, "scrolled back"),
                Case::Foreground => (3, "foreground"),
                _ => (3, "input box was not found"),
            };
            let (rc, _, stderr) = send(LINE);
            check(rc == want_rc && stderr.starts_with("nothing was typed") && stderr.contains(want), format!("{case:?}: rc={rc} stderr={stderr:?}"));
            check(server.writes().is_empty(), format!("{case:?} must write nothing: {:?}", server.writes()));
        }
        Case::EnterNoEffect => {
            let (rc, _, stderr) = send(LINE);
            check(rc == 1 && stderr.contains("still holds it"), format!("Return without effect: rc={rc} stderr={stderr:?}"));
            check(texts(&server) == [LINE] && keys(&server).len() == 1, format!("one line and one Return, never more: {:?} {:?}", texts(&server), keys(&server)));
        }
        Case::Menu => {
            let (rc, _, stderr) = send("/");
            check(rc == 1 && stderr.contains("menu is open"), format!("menu: rc={rc} stderr={stderr:?}"));
            check(keys(&server).is_empty(), format!("Return with a menu open: {:?}", keys(&server)));
        }
        Case::Bang => {
            let (rc, _, stderr) = send("!ls");
            check(rc == 2 && stderr.contains("shell command"), format!("bang: rc={rc} stderr={stderr:?}"));
            let reached = server.log.lock().unwrap().clone();
            check(reached.is_empty(), format!("a line starting with ! must reach nothing: {reached:?}"));
        }
        Case::OldVersion => {
            let (rc, _, stderr) = send(LINE);
            check(rc == 3 && stderr.contains("no recorded screen layout"), format!("old version: rc={rc} stderr={stderr:?}"));
            check(server.log.lock().unwrap().is_empty(), "an unrecorded version must not even be read".into());
        }
        Case::Ambiguous => {
            let (rc, _, stderr) = send(LINE);
            check(rc == 8 && stderr.contains(&format!("work/{name}")) && stderr.contains(&format!("other/{name}")), format!("ambiguous: rc={rc} stderr={stderr:?}"));
            check(server.log.lock().unwrap().is_empty(), "two windows with one name must not be read".into());
        }
        Case::TwoSenders => {
            // A types and waits for herdr to answer; B comes in while A holds the window.
            let a = {
                let (t, h, tm, tg) = (tally.to_path_buf(), home.clone(), tmp.clone(), target.clone());
                std::thread::spawn(move || tally_send(&t, &h, &tm, &["--target", &tg, "--", LINE]))
            };
            let t = Instant::now();
            while texts(&server).is_empty() && t.elapsed() < Duration::from_secs(20) {
                std::thread::sleep(Duration::from_millis(50));
            }
            let (rc_b, _, stderr_b) = send(LINE);
            check(rc_b == 3 && stderr_b.contains("another send is typing"), format!("second sender: rc={rc_b} stderr={stderr_b:?}"));
            check(texts(&server).len() == 1 && keys(&server).is_empty(), format!("the second sender wrote: {:?} {:?}", texts(&server), keys(&server)));
            let _ = std::fs::write(&server.release, "go");
            let (rc_a, stdout_a, _) = a.join().unwrap_or((-1, String::new(), String::new()));
            check(rc_a == 0 && stdout_a.contains("submitted"), format!("first sender: rc={rc_a} stdout={stdout_a:?}"));
            // The window is free again (and shows an empty box again): the next send goes through, exactly once more.
            *server.stage.lock().unwrap() = 0;
            let (rc_c, stdout_c, stderr_c) = send(LINE);
            check(rc_c == 0 && stdout_c.contains("submitted"), format!("retry after the first ended: rc={rc_c} stderr={stderr_c:?}"));
            check(texts(&server).len() == 2 && keys(&server).len() == 2, format!("one send each from A and the retry: {:?} {:?}", texts(&server), keys(&server)));
        }
    }
    server.stop.store(true, Ordering::SeqCst);
    let _ = std::fs::remove_file(&sock);
    out.notes.push(format!("{} requests reached the fake herdr", server.log.lock().unwrap().len()));
    drop(windows);
    let _ = std::fs::remove_dir_all(&root);
    out
}
