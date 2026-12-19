//! A window in a herdr TUI pane: found by its terminal device, looked at and never moved.
//!
//! The server is a fixture on a unix socket in a scratch directory. Its reply shapes are the ones a
//! real herdr 0.9.1 server sent (tests/fixtures/herdr-tui-0.9.1/, recorded on an isolated server);
//! the fixture records every method it is asked, so "never asked" is a fact the tests read.
//! `herdr` and `hc` on PATH are stand-ins that only touch a marker file: nothing here may run them.
#![allow(dead_code)]
mod common;

use common::scratch;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, Once};
use std::time::Duration;
use tally_terminal_host::attach::{self, Plan, Refusal};
use tally_terminal_host::herdr_core::World;
use tally_terminal_host::herdr_tui;
use tally_terminal_host::herdr_write;
use tally_terminal_host::host::{self, HostKind, Native};
use tally_terminal_host::observe;

const START: &str = "S1";
const SUP: u32 = 4242;
const TTY: &str = "/dev/ttys777";
const SHORT: Duration = Duration::from_millis(1000);

const PING: &str = include_str!("fixtures/herdr-tui-0.9.1/ping-result.json");
const LIST_ENTRY: &str = include_str!("fixtures/herdr-tui-0.9.1/pane-list-entry.json");
const PROCESS_INFO: &str = include_str!("fixtures/herdr-tui-0.9.1/process-info-result.json");
const PANE_READ: &str = include_str!("fixtures/herdr-tui-0.9.1/pane-read-result.json");
const SEND_OK: &str = include_str!("fixtures/herdr-tui-0.9.1/pane-send-text-ok.json");
const SEND_BAD_KEY: &str = include_str!("fixtures/herdr-tui-0.9.1/pane-send-keys-invalid-key.json");

/// Supervisors of the revalidation cases: one pid each, because the process table is a fn pointer and
/// cargo runs these tests on several threads. Each counts how often the table was asked about it.
const GONE_AT_READ: u32 = 4301;
const GONE_BETWEEN: u32 = 4302;
const REUSED: u32 = 4303;
const MOVED_TTY: u32 = 4304;
const SIDECAR_GONE: u32 = 4305;
static ASKED_START: [AtomicUsize; 6] = [const { AtomicUsize::new(0) }; 6];
static ASKED_TTY: [AtomicUsize; 6] = [const { AtomicUsize::new(0) }; 6];
static SIDECAR: Mutex<Option<PathBuf>> = Mutex::new(None);

fn nth(counters: &[AtomicUsize; 6], pid: u32) -> usize {
    counters[(pid - 4300) as usize].fetch_add(1, Ordering::SeqCst) + 1
}

/// The machine the locator reasons about: a fixed process table instead of the real one.
fn tty_of(pid: u32) -> Option<String> {
    match pid {
        SUP | 9002 | 9003 | GONE_AT_READ | GONE_BETWEEN | REUSED | SIDECAR_GONE => Some(TTY.into()),
        // The first answer is the one `open` takes; after it the supervisor sits on another terminal.
        MOVED_TTY if nth(&ASKED_TTY, pid) == 1 => Some(TTY.into()),
        MOVED_TTY => Some("/dev/ttys888".into()),
        9100 => Some("/dev/ttys888".into()),
        _ => None,
    }
}

/// When each supervisor started: the same text its sidecar publishes, until the case says otherwise.
fn start_of(pid: u32) -> Option<String> {
    match pid {
        SUP | MOVED_TTY => Some(START.into()),
        // Asked once before a reading and once after it: gone from the second answer on.
        GONE_AT_READ => (nth(&ASKED_START, pid) <= 1).then(|| START.into()),
        // Two answers for the first sample (before, after); the second sample finds it gone.
        GONE_BETWEEN => (nth(&ASKED_START, pid) <= 2).then(|| START.into()),
        REUSED => Some("S-other".into()),
        // The sidecar is deleted while the first sample is under way (after its first look).
        SIDECAR_GONE => {
            if let Some(path) = SIDECAR.lock().unwrap().take() {
                std::fs::remove_file(path).unwrap();
            }
            Some(START.into())
        }
        _ => None,
    }
}

const WORLD: World = World { tty_of, under: |_, _| false, start_of };

fn marker() -> PathBuf {
    static ONCE: Once = Once::new();
    let dir = std::env::temp_dir().join(format!("hcfake-tui-{}", std::process::id()));
    let mark = dir.join("ran");
    ONCE.call_once(|| {
        std::fs::create_dir_all(dir.join("bin")).unwrap();
        for name in ["hc", "herdr"] {
            let f = dir.join("bin").join(name);
            std::fs::write(&f, format!("#!/bin/sh\n/usr/bin/touch {}\nexit 99\n", mark.display())).unwrap();
            std::fs::set_permissions(&f, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        }
        std::env::set_var("PATH", format!("{}:/usr/bin:/bin", dir.join("bin").display()));
    });
    mark
}

#[derive(Clone)]
struct PaneSpec {
    id: &'static str,
    workspace: &'static str,
    status: &'static str,
    /// What herdr says in `tty`; 0.9.1 on macOS says nothing.
    tty: Option<&'static str>,
    shell_pid: u32,
}

fn pane(id: &'static str, workspace: &'static str, shell_pid: u32) -> PaneSpec {
    PaneSpec { id, workspace, status: "unknown", tty: None, shell_pid }
}

/// Pane p1 of workspace 1 is on another terminal; the window's own pane is `w2:p5` (it was `w1:p2`
/// when the window started, before the pane moved).
fn moved_panes() -> Vec<PaneSpec> {
    vec![pane("w1:p1", "w1", 9100), PaneSpec { status: "idle", ..pane("w2:p5", "w2", 9002) }]
}

struct Server {
    socket: PathBuf,
    methods: Arc<Mutex<Vec<String>>>,
    params: Arc<Mutex<Vec<Value>>>,
    stop: Arc<AtomicBool>,
}

impl Server {
    fn asked(&self) -> Vec<String> {
        self.methods.lock().unwrap().clone()
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

fn answer(method: &str, params: &Value, panes: &[PaneSpec]) -> Value {
    let spec = params["pane_id"].as_str().and_then(|id| panes.iter().find(|p| p.id == id));
    match method {
        "ping" => json!({"id": null, "result": serde_json::from_str::<Value>(PING).unwrap()}),
        "pane.list" => {
            let entries: Vec<Value> = panes
                .iter()
                .map(|p| serde_json::from_str(&LIST_ENTRY.replace("@PANE@", p.id).replace("@WS@", p.workspace).replace("@STATUS@", p.status)).unwrap())
                .collect();
            json!({"result": {"type": "pane_list", "panes": entries}})
        }
        "pane.process_info" => match spec {
            Some(p) => {
                let mut v: Value = serde_json::from_str(&PROCESS_INFO.replace("@PANE@", p.id).replace("@SHELL@", &p.shell_pid.to_string())).unwrap();
                if let Some(t) = p.tty {
                    v["process_info"]["tty"] = json!(t);
                }
                json!({"result": v})
            }
            None => json!({"error": {"code": "pane_not_found", "message": "pane not found"}}),
        },
        "pane.read" => match spec {
            Some(p) => {
                let v: Value = serde_json::from_str(&PANE_READ.replace("@PANE@", p.id).replace("@TEXT@", &format!("screen of {}", p.id))).unwrap();
                json!({"result": v})
            }
            None => json!({"error": {"code": "pane_not_found", "message": "pane not found"}}),
        },
        // The recorded replies of herdr 0.9.1: `ok`, or its error for a key it has no name for.
        "pane.send_text" | "pane.send_keys" if spec.is_none() => json!({"error": {"code": "pane_not_found", "message": "pane not found"}}),
        "pane.send_keys" if params["keys"].as_array().is_some_and(|k| k.iter().any(|k| k == "bogus-key")) => serde_json::from_str(SEND_BAD_KEY).unwrap(),
        "pane.send_text" | "pane.send_keys" => serde_json::from_str(SEND_OK).unwrap(),
        _ => json!({"error": {"code": "unknown_method", "message": "no such method"}}),
    }
}

/// A method whose reply is written in `parts` pieces with `gap` between them (a server that stalls mid-reply).
type Split = (&'static str, usize, Duration);

fn start(socket: &Path, panes: Vec<PaneSpec>) -> Server {
    start_split(socket, panes, None)
}

fn start_split(socket: &Path, panes: Vec<PaneSpec>, split: Option<Split>) -> Server {
    let listener = UnixListener::bind(socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let methods = Arc::new(Mutex::new(Vec::new()));
    let params = Arc::new(Mutex::new(Vec::new()));
    let stop = Arc::new(AtomicBool::new(false));
    let (m2, p2, stop2) = (methods.clone(), params.clone(), stop.clone());
    std::thread::spawn(move || {
        while !stop2.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((conn, _)) => {
                    conn.set_nonblocking(false).unwrap();
                    let (panes, m, p) = (panes.clone(), m2.clone(), p2.clone());
                    std::thread::spawn(move || {
                        let _ = serve(conn, &panes, &m, &p, split);
                    });
                }
                Err(_) => std::thread::sleep(Duration::from_millis(5)),
            }
        }
    });
    Server { socket: socket.to_path_buf(), methods, params, stop }
}

#[allow(clippy::never_loop)]
fn serve(mut s: UnixStream, panes: &[PaneSpec], methods: &Mutex<Vec<String>>, params: &Mutex<Vec<Value>>, split: Option<Split>) -> Option<()> {
    s.set_read_timeout(Some(Duration::from_secs(20))).ok()?;
    let mut buf: Vec<u8> = Vec::new();
    loop {
        while !buf.contains(&b'\n') {
            let mut chunk = [0u8; 4096];
            match s.read(&mut chunk) {
                Ok(0) | Err(_) => return Some(()),
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
            }
        }
        let at = buf.iter().position(|b| *b == b'\n')?;
        let rest = buf.split_off(at + 1);
        let line = std::mem::replace(&mut buf, rest);
        let req: Value = serde_json::from_slice(&line[..at]).ok()?;
        let method = req["method"].as_str().unwrap_or("").to_string();
        methods.lock().unwrap().push(method.clone());
        params.lock().unwrap().push(req["params"].clone());
        let mut reply = answer(&method, &req["params"], panes);
        reply["id"] = req["id"].clone();
        match split.filter(|(m, ..)| *m == method) {
            Some((_, parts, gap)) => {
                let bytes = format!("{reply}\n").into_bytes();
                for piece in bytes.chunks(bytes.len().div_ceil(parts)) {
                    // The pause comes first: the last piece, and so the whole reply, arrives `parts * gap` in.
                    std::thread::sleep(gap);
                    s.write_all(piece).ok()?;
                    s.flush().ok()?;
                }
            }
            None => writeln!(s, "{reply}").ok()?,
        }
        // A real herdr 0.9.1 server answers one request per connection and closes it (measured on a live server).
        return Some(());
    }
}

struct Setup {
    state: PathBuf,
    socket: PathBuf,
}

fn setup(tag: &str) -> Setup {
    marker();
    let dir = scratch(tag);
    Setup { state: dir.join("state"), socket: dir.join("h.sock") }
}

/// The window's published record: a herdr TUI pane, under the id it started with.
fn published(s: &Setup, pane_id: &str, workspace: &str) {
    published_for(s, SUP, pane_id, workspace)
}

fn published_for(s: &Setup, pid: u32, pane_id: &str, workspace: &str) {
    let n = Native {
        version: 1,
        supervisor_pid: pid,
        supervisor_start: START.into(),
        kind: HostKind::HerdrTui,
        socket: Some(s.socket.display().to_string()),
        terminal: Some(pane_id.into()),
        workspace: Some(workspace.into()),
        core_id: None,
        terminal_pid: None,
        created_ms: None,
        tty: None,
    };
    std::fs::create_dir_all(&s.state).unwrap();
    std::fs::write(host::native_path(&s.state, pid), serde_json::to_vec(&n).unwrap()).unwrap();
}

fn nothing_ran() {
    assert!(!marker().exists(), "a stand-in hc or herdr ran");
}

#[test]
fn a_herdr_tui_window_is_located_by_its_terminal() {
    let s = setup("a");
    let server = start(&s.socket, moved_panes());
    // The window started as w1:p2; that id is gone, and w1:p1 now exists on another terminal.
    published(&s, "w1:p2", "w1");
    let found = herdr_tui::locate(&s.socket, TTY, Some("w1:p2"), &WORLD, SHORT).expect("the pane on this terminal");
    assert_eq!((found.pane_id.as_str(), found.workspace_id.as_str()), ("w2:p5", "w2"));
    let d = host::describe_with(&s.state, SUP, START, &WORLD);
    assert_eq!((d.host, d.screen_state, d.native_state, d.attach, d.read_screen), (HostKind::HerdrTui, true, true, false, false));
    assert!(server.asked().iter().all(|m| herdr_tui::METHODS.contains(&m.as_str())), "{:?}", server.asked());
    nothing_ran();
}

#[test]
fn the_published_pane_id_is_not_the_answer_even_when_it_exists() {
    let s = setup("b");
    let _server = start(&s.socket, moved_panes());
    // w1:p1 exists and is what the window started under, but it is on another terminal now.
    let found = herdr_tui::locate(&s.socket, TTY, Some("w1:p1"), &WORLD, SHORT).unwrap();
    assert_eq!(found.pane_id, "w2:p5");
    // A hint that names no pane changes nothing either.
    assert_eq!(herdr_tui::locate(&s.socket, TTY, Some("w9:p9"), &WORLD, SHORT).unwrap().pane_id, "w2:p5");
}

#[test]
fn an_explicit_tty_from_herdr_is_what_a_pane_is_compared_by() {
    let s = setup("c");
    // The schema allows herdr to name the device itself; its shell is on no known terminal here.
    let panes = vec![PaneSpec { tty: Some("/dev/ttys999"), ..pane("w1:p1", "w1", 9002) }, PaneSpec { tty: Some(TTY), ..pane("w1:p2", "w1", 1) }];
    let _server = start(&s.socket, panes);
    assert_eq!(herdr_tui::locate(&s.socket, TTY, None, &WORLD, SHORT).unwrap().pane_id, "w1:p2");
}

#[test]
fn herdr_tui_attach_never_moves_focus() {
    let s = setup("d");
    let server = start(&s.socket, moved_panes());
    published(&s, "w1:p2", "w1");
    let Plan::Refused(kind, message) = attach::plan_with(&s.state, SUP, START, None, &WORLD) else { panic!("a herdr TUI window must be refused") };
    assert_eq!((kind, kind.exit_code(), kind.name()), (Refusal::UnsupportedHost, 7, "unsupported_host"));
    assert!(message.contains("w2:p5") && message.contains("workspace w2"), "{message}");
    assert!(!message.contains("w1:p2"), "the stale published id was repeated: {message}");
    let asked = server.asked();
    assert!(!asked.is_empty());
    let allowed = ["ping", "pane.list", "pane.get", "pane.process_info"];
    assert!(asked.iter().all(|m| allowed.contains(&m.as_str())), "{asked:?}");
    for m in &asked {
        assert!(!m.ends_with(".focus") && m != "agent.view.set" && m != "workspace.focus" && m != "tab.focus", "{m}");
    }
    nothing_ran();
}

#[test]
fn two_tui_panes_on_one_terminal_locate_nothing() {
    let s = setup("e");
    let _server = start(&s.socket, vec![pane("w1:p1", "w1", 9002), pane("w1:p2", "w1", 9003)]);
    published(&s, "w1:p2", "w1");
    assert_eq!(herdr_tui::locate(&s.socket, TTY, Some("w1:p2"), &WORLD, SHORT), None);
    let d = host::describe_with(&s.state, SUP, START, &WORLD);
    assert_eq!((d.host, d.screen_state, d.native_state), (HostKind::HerdrTui, false, false));
    // Attach falls back to what was published, and says it was not verified.
    let Plan::Refused(Refusal::UnsupportedHost, message) = attach::plan_with(&s.state, SUP, START, None, &WORLD) else { panic!("refused") };
    assert!(message.contains("w1:p2") && message.contains("has not verified"), "{message}");
    assert!(herdr_tui::read_screen(&s.socket, TTY, Some("w1:p2"), &WORLD).is_err());
}

#[test]
fn no_pane_on_the_terminal_and_no_server_locate_nothing() {
    let s = setup("f");
    assert_eq!(herdr_tui::locate(&s.socket, TTY, None, &WORLD, SHORT), None, "no socket");
    let _server = start(&s.socket, vec![pane("w1:p1", "w1", 9100)]);
    assert_eq!(herdr_tui::locate(&s.socket, TTY, None, &WORLD, SHORT), None, "no pane on this terminal");
}

#[test]
fn the_screen_is_read_from_the_located_pane_by_detection() {
    let s = setup("g");
    let server = start(&s.socket, moved_panes());
    let text = herdr_tui::read_screen(&s.socket, TTY, Some("w1:p2"), &WORLD).unwrap();
    assert_eq!(text, "screen of w2:p5");
    let asked = server.asked();
    assert_eq!(asked.iter().filter(|m| *m == "pane.read").count(), 1, "{asked:?}");
    let params = server.params.lock().unwrap();
    let at = asked.iter().position(|m| m == "pane.read").unwrap();
    assert_eq!((params[at]["pane_id"].as_str(), params[at]["source"].as_str()), (Some("w2:p5"), Some("detection")));
    assert!(asked.iter().all(|m| herdr_tui::METHODS.contains(&m.as_str())));
}

#[test]
fn a_detection_reading_carries_what_is_needed_to_trust_it_and_stops_at_its_deadline() {
    let s = setup("g2");
    let server = start(&s.socket, moved_panes());
    let later = Some(std::time::Instant::now() + Duration::from_secs(5));
    let d = herdr_tui::read_detection(&s.socket, TTY, Some("w1:p2"), &WORLD, later).unwrap();
    // The recorded 0.9.1 replies: not truncated, at the bottom, and zsh in the foreground before and after.
    assert_eq!((d.text.as_str(), d.truncated, d.scrolled_back), ("screen of w2:p5", false, false));
    assert_eq!((d.foreground_before, d.foreground_after), (vec![18593], vec![18593]));
    // A deadline that has passed asks herdr nothing at all.
    let asked_before = server.asked().len();
    let past = Some(std::time::Instant::now() - Duration::from_millis(1));
    let refused = herdr_tui::read_detection(&s.socket, TTY, Some("w1:p2"), &WORLD, past).unwrap_err();
    assert!(format!("{refused:?}").contains("the time allowed ran out"), "{refused:?}");
    // Give a request that was wrongly sent time to reach the server thread before counting.
    std::thread::sleep(Duration::from_millis(200));
    assert_eq!(server.asked().len(), asked_before);
}

#[test]
fn a_split_reply_respects_the_absolute_deadline() {
    // Every piece arrives inside the 2 s per-read limit, so only a deadline recomputed before each
    // read stops these: 3 x 450 ms is 1.35 s and 6 x 300 ms is 1.8 s against a 1 s allowance.
    for (method, parts, gap_ms) in [("ping", 3, 450), ("pane.read", 6, 300)] {
        let s = setup(&format!("split-{parts}"));
        let _server = start_split(&s.socket, moved_panes(), Some((method, parts, Duration::from_millis(gap_ms))));
        let began = std::time::Instant::now();
        let err = herdr_tui::read_detection(&s.socket, TTY, Some("w1:p2"), &WORLD, Some(began + SHORT)).unwrap_err();
        let took = began.elapsed();
        assert!(format!("{err:?}").contains("the time allowed ran out"), "{method}: {err:?}");
        assert!(took < Duration::from_millis(1200), "{method}: gave up after {took:?}");
    }
}

fn observe_tui(s: &Setup, verb: &str, args: &[&str]) -> (i32, Value) {
    observe_tui_as(s, SUP, verb, args)
}

fn observe_tui_as(s: &Setup, pid: u32, verb: &str, args: &[&str]) -> (i32, Value) {
    let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
    let resolve = |_: &str| observe::Resolution { supervisor_pid: pid, supervisor_start: START.into(), refusal: None };
    let hosts = s.state.parent().unwrap().join("hosts");
    std::fs::create_dir_all(&hosts).unwrap();
    let o = observe::run_in(verb, &args, &s.state, &hosts, resolve, &WORLD);
    (o.exit_code, serde_json::from_str(&o.stdout).unwrap_or(Value::Null))
}

#[test]
fn tally_read_and_wait_text_look_at_the_located_pane_only() {
    let s = setup("h");
    let server = start(&s.socket, moved_panes());
    published(&s, "w1:p2", "w1");
    let (code, v) = observe_tui(&s, "read", &["--target", "t7", "--json"]);
    assert_eq!((code, v["state"].as_str(), v["source"].as_str()), (0, Some("ok"), Some("herdr_tui")), "{v}");
    assert_eq!(v["screen"], json!(["screen of w2:p5"]));
    let (code, v) = observe_tui(&s, "wait-text", &["--target", "t7", "--timeout", "2", "--json", "--", "screen of w2:p5"]);
    assert_eq!((code, v["state"].as_str()), (0, Some("matched")), "{v}");
    assert!(server.asked().iter().all(|m| herdr_tui::METHODS.contains(&m.as_str())));
    nothing_ran();
}

#[test]
fn tally_read_of_a_window_with_two_panes_on_its_terminal_reads_nothing() {
    let s = setup("i");
    let server = start(&s.socket, vec![pane("w1:p1", "w1", 9002), pane("w1:p2", "w1", 9003)]);
    published(&s, "w1:p2", "w1");
    let (code, v) = observe_tui(&s, "read", &["--target", "t7", "--json"]);
    assert_eq!((code, v["state"].as_str()), (4, Some("stale_target")), "{v}");
    assert!(!server.asked().contains(&"pane.read".to_string()));
}

fn reads(server: &Server) -> usize {
    server.asked().iter().filter(|m| *m == "pane.read").count()
}

/// The window is still published and still on `TTY`, so only the supervisor's own state decides.
fn revalidation_case(tag: &str, pid: u32, verb: &str, args: &[&str]) -> (Server, i32, Value) {
    let s = setup(tag);
    let server = start(&s.socket, moved_panes());
    published_for(&s, pid, "w1:p2", "w1");
    let (code, v) = observe_tui_as(&s, pid, verb, args);
    assert!(server.asked().iter().all(|m| herdr_tui::METHODS.contains(&m.as_str())), "{:?}", server.asked());
    nothing_ran();
    (server, code, v)
}

#[test]
fn a_supervisor_that_left_during_the_reading_has_the_reading_refused() {
    let (server, code, v) = revalidation_case("j", GONE_AT_READ, "read", &["--target", "t7", "--json"]);
    assert_eq!((code, v["state"].as_str(), v["source"].as_str()), (4, Some("stale_target"), Some("herdr_tui")), "{v}");
    assert!(v.get("screen").is_none(), "{v}");
    assert_eq!(reads(&server), 1);
}

#[test]
fn a_wait_whose_supervisor_left_between_two_samples_stops_at_the_second() {
    let (server, code, v) = revalidation_case("k", GONE_BETWEEN, "wait-text", &["--target", "t7", "--timeout", "3", "--json", "--", "never on this screen"]);
    assert_eq!((code, v["state"].as_str()), (4, Some("stale_target")), "{v}");
    assert_eq!(reads(&server), 1, "the second sample must not read a screen of someone else");
}

#[test]
fn a_reused_supervisor_pid_is_not_the_supervisor_that_published() {
    let (server, code, v) = revalidation_case("l", REUSED, "read", &["--target", "t7", "--json"]);
    assert_eq!((code, v["state"].as_str()), (4, Some("stale_target")), "{v}");
    assert_eq!(reads(&server), 0);
}

#[test]
fn a_supervisor_that_moved_to_another_terminal_has_nothing_read() {
    let (server, code, v) = revalidation_case("m", MOVED_TTY, "read", &["--target", "t7", "--json"]);
    assert_eq!((code, v["state"].as_str()), (4, Some("stale_target")), "{v}");
    assert_eq!(reads(&server), 0);
}

#[test]
fn a_published_record_deleted_during_the_reading_has_the_reading_refused() {
    let s = setup("n");
    let server = start(&s.socket, moved_panes());
    published_for(&s, SIDECAR_GONE, "w1:p2", "w1");
    *SIDECAR.lock().unwrap() = Some(host::native_path(&s.state, SIDECAR_GONE));
    let (code, v) = observe_tui_as(&s, SIDECAR_GONE, "read", &["--target", "t7", "--json"]);
    assert_eq!((code, v["state"].as_str()), (4, Some("stale_target")), "{v}");
    assert!(SIDECAR.lock().unwrap().is_none(), "the deletion must have happened inside the reading");
    nothing_ran();
    let _ = server;
}

#[test]
fn a_window_whose_pane_changed_workspace_is_still_read_while_its_supervisor_lives() {
    let s = setup("o");
    // The same supervisor, on the same terminal; herdr gave the pane a new id when it moved.
    let server = start(&s.socket, vec![pane("w9:p1", "w9", 9002)]);
    published(&s, "w1:p2", "w1");
    let (code, v) = observe_tui(&s, "read", &["--target", "t7", "--json"]);
    assert_eq!((code, v["state"].as_str()), (0, Some("ok")), "{v}");
    assert_eq!(v["screen"], json!(["screen of w9:p1"]));
    assert_eq!(reads(&server), 1);
}

#[test]
fn herdr_tui_asks_only_reads_and_never_spawns() {
    assert_eq!(herdr_tui::METHODS, ["ping", "pane.list", "pane.process_info", "pane.read"]);
    let source = include_str!("../src/herdr_tui.rs");
    for needle in ["Command::new", "process::Command", "std::process"] {
        assert!(!source.contains(needle), "herdr_tui.rs contains {needle}");
    }
    // Every quoted method name in the code (comments aside) is one of the allowed reads.
    let code: String = source.lines().filter(|l| !l.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
    for (i, quoted) in code.split('"').enumerate().filter(|(i, _)| i % 2 == 1) {
        let method_like = quoted == "ping" || (quoted.contains('.') && quoted.split('.').all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')));
        assert!(!method_like || herdr_tui::METHODS.contains(&quoted), "segment {i}: {quoted} is not an allowed method");
    }
}

// ---- typing into a pane: herdr_write ----

const AGENT: u32 = 18593;

fn soon() -> std::time::Instant {
    std::time::Instant::now() + Duration::from_secs(5)
}

fn writes(server: &Server) -> Vec<(String, Value)> {
    let (asked, params) = (server.asked(), server.params.lock().unwrap().clone());
    asked.into_iter().zip(params).filter(|(m, _)| herdr_write::METHODS.contains(&m.as_str())).collect()
}

#[test]
fn a_line_and_a_key_go_to_the_pane_on_the_agents_terminal_and_nowhere_else() {
    let s = setup("w1");
    let server = start(&s.socket, moved_panes());
    // The pane the window started in (w1:p2) is gone; w1:p1 is on another terminal: the line goes to w2:p5.
    herdr_write::send_text(&s.socket, TTY, Some("w1:p2"), AGENT, "reply with the single word ok", &WORLD, soon()).unwrap();
    herdr_write::send_keys(&s.socket, TTY, Some("w1:p2"), AGENT, &["enter"], &WORLD, soon()).unwrap();
    assert_eq!(
        writes(&server),
        [
            ("pane.send_text".to_string(), json!({"pane_id": "w2:p5", "text": "reply with the single word ok"})),
            ("pane.send_keys".to_string(), json!({"pane_id": "w2:p5", "keys": ["enter"]})),
        ]
    );
}

#[test]
fn nothing_is_typed_unless_exactly_one_pane_has_the_agent_in_its_foreground() {
    let s = setup("w2");
    let server = start(&s.socket, moved_panes());
    // Another program in the foreground of the right pane.
    let other = herdr_write::send_text(&s.socket, TTY, None, AGENT + 1, "x", &WORLD, soon()).unwrap_err();
    assert!(matches!(&other, herdr_write::WriteError::NotSent(w) if w.contains("foreground")), "{other:?}");
    // No pane on the terminal asked about.
    let none = herdr_write::send_keys(&s.socket, "/dev/ttys999", None, AGENT, &["enter"], &WORLD, soon()).unwrap_err();
    assert!(matches!(none, herdr_write::WriteError::NotSent(_)), "{none:?}");
    assert!(writes(&server).is_empty(), "{:?}", server.asked());
    // Two panes on the terminal.
    let s2 = setup("w3");
    let two = start(&s2.socket, vec![pane("w1:p1", "w1", 9002), pane("w1:p2", "w1", 9003)]);
    assert!(herdr_write::send_text(&s2.socket, TTY, None, AGENT, "x", &WORLD, soon()).is_err());
    assert!(writes(&two).is_empty());
}

#[test]
fn an_error_reply_is_not_sent_and_a_reply_that_never_finishes_is_unknown() {
    let s = setup("w4");
    let server = start(&s.socket, moved_panes());
    let refused = herdr_write::send_keys(&s.socket, TTY, None, AGENT, &["bogus-key"], &WORLD, soon()).unwrap_err();
    assert!(matches!(&refused, herdr_write::WriteError::NotSent(w) if w.contains("invalid_key")), "{refused:?}");
    assert_eq!(writes(&server).len(), 1, "herdr was asked once and said no");
    // The request is out whole and the answer comes in pieces that outlast the deadline: it may have been acted on.
    let s2 = setup("w5");
    let slow = start_split(&s2.socket, moved_panes(), Some(("pane.send_text", 3, Duration::from_millis(450))));
    let began = std::time::Instant::now();
    let lost = herdr_write::send_text(&s2.socket, TTY, None, AGENT, "x", &WORLD, began + SHORT).unwrap_err();
    assert!(matches!(lost, herdr_write::WriteError::Unknown(_)), "{lost:?}");
    assert!(began.elapsed() < Duration::from_millis(1200));
    assert_eq!(writes(&slow).len(), 1);
}

#[test]
fn herdr_write_names_only_its_two_methods_and_never_spawns() {
    assert_eq!(herdr_write::METHODS, ["pane.send_text", "pane.send_keys"]);
    let source = include_str!("../src/herdr_write.rs");
    for needle in ["Command::new", "process::Command", "std::process"] {
        assert!(!source.contains(needle), "herdr_write.rs contains {needle}");
    }
    let code: String = source.lines().filter(|l| !l.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
    for (i, quoted) in code.split('"').enumerate().filter(|(i, _)| i % 2 == 1) {
        let method_like = quoted.contains('.') && quoted.split('.').all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_lowercase() || b == b'_'));
        assert!(!method_like || herdr_write::METHODS.contains(&quoted), "segment {i}: {quoted} is not one of the two writes");
    }
}

#[test]
fn a_deadline_that_has_passed_does_not_even_connect() {
    let s = setup("g9");
    // A listener that only counts: a client that connected and then gave up would sit in its backlog.
    let listener = std::os::unix::net::UnixListener::bind(&s.socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let past = std::time::Instant::now() - Duration::from_millis(1);
    assert!(herdr_tui::read_detection(&s.socket, TTY, Some("w1:p2"), &WORLD, Some(past)).is_err());
    assert!(herdr_write::send_text(&s.socket, TTY, None, AGENT, "x", &WORLD, past).is_err());
    assert_eq!(listener.accept().err().map(|e| e.kind()), Some(std::io::ErrorKind::WouldBlock), "something connected after the deadline");
}
