//! The herdr Core fixture shared by the herdrcore test files: a core on a unix socket in a scratch
//! directory, stand-in `hc` and `herdr`, and the published window and viewer driver built on them.
#![allow(dead_code, unused_imports)]
use super::{drain, scratch};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, Once};
use std::time::Duration;
use tally_terminal_host::attach::{self, Plan, Refusal};
use tally_terminal_host::frame::{self, Decoder};
use tally_terminal_host::herdr_core::{self, BindFail, Fail, Terminal, World};
use tally_terminal_host::host::{self, HostEnv, HostKind, Native};
use tally_terminal_host::viewer::{self, Io};

pub const START: &str = "S1";
pub const SUP: u32 = 4242;
pub const TTY: &str = "/dev/ttys777";
pub const PROGRAM: u32 = 9001;
pub const CREATED: u64 = 1_796_725_753_767;
pub const SHORT: Duration = Duration::from_millis(1000);

pub const HELLO: &str = include_str!("../fixtures/herdr-core-0.1.23/hello-result.json");
pub const TERMINAL: &str = include_str!("../fixtures/herdr-core-0.1.23/terminal.json");
pub const CLOSE_EXITED: &str = include_str!("../fixtures/herdr-core-0.1.23/close-exited.json");
pub const CLOSE_KILLED: &str = include_str!("../fixtures/herdr-core-0.1.23/close-killed.json");
pub const READ_RESULT: &str = include_str!("../fixtures/herdr-core-0.1.23/read-result.json");

// ---- the machine the viewer reasons about: a fixed process table instead of the real one ----

pub fn tty_of(pid: u32) -> Option<String> {
    match pid {
        SUP | PROGRAM | 9002 => Some(TTY.into()),
        9100 => Some("/dev/ttys888".into()),
        _ => None,
    }
}

pub fn under(pid: u32, ancestor: u32) -> bool {
    pid == SUP && (ancestor == PROGRAM || ancestor == 9002 || ancestor == 9100)
}

pub const WORLD: World = World { tty_of, under, start_of: |_| None };

// ---- stand-in `hc` and `herdr`, first on PATH for this whole test binary ----

pub fn marker() -> PathBuf {
    static ONCE: Once = Once::new();
    let dir = std::env::temp_dir().join(format!("hcfake-{}", std::process::id()));
    let mark = dir.join("ran");
    ONCE.call_once(|| {
        std::fs::create_dir_all(dir.join("bin")).unwrap();
        for name in ["hc", "herdr", "herdr-core"] {
            let f = dir.join("bin").join(name);
            std::fs::write(&f, format!("#!/bin/sh\n/usr/bin/touch {}\nexit 99\n", mark.display())).unwrap();
            std::fs::set_permissions(&f, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        }
        std::env::set_var("PATH", format!("{}:/usr/bin:/bin", dir.join("bin").display()));
    });
    mark
}

// ---- the fixture core ----

#[derive(Clone)]
pub struct Term {
    pub address: &'static str,
    pub name: Option<&'static str>,
    pub pid: Option<u32>,
    pub live: bool,
}

#[derive(Clone)]
pub enum Out {
    Data(Vec<u8>),
    Close(&'static str),
    Hangup,
}

#[derive(Clone)]
pub struct Fixture {
    pub core_id: &'static str,
    pub terminals: Vec<Term>,
    /// What attach says the pid is, when it differs from `terminal.get`.
    pub attach_pid: Option<u32>,
    pub after_attach: Vec<Out>,
    /// `terminal.get` answers a record without `created_ms`.
    pub broken_get: bool,
}

pub fn t7() -> Term {
    Term { address: "t7", name: None, pid: Some(PROGRAM), live: true }
}

pub fn fixture() -> Fixture {
    Fixture {
        core_id: "C1",
        terminals: vec![t7()],
        attach_pid: None,
        after_attach: vec![Out::Data(PAINT.to_vec()), Out::Close(CLOSE_EXITED)],
        broken_get: false,
    }
}

pub const PAINT: &[u8] = b"PAINT-t7";
/// hc 0.1.23's RESET, written out again on purpose: the viewer's own constant is not the oracle.
pub const EXPECTED_RESET: &[u8] = b"\x1b[?2026l\x1b[?1049h\x1b[=0;1u\x1b[?1049l\x1b[?1047l\x1b[?47l\x1b[=0;1u\x1b[>4;0m\x1b7\x1b[4l\x1b[20l\
\x1b[?1l\x1b[?5l\x1b[?6l\x1b[?66l\x1b[?67l\x1b[?69l\x1b[?9l\x1b[?1000l\x1b[?1001l\x1b[?1002l\x1b[?1003l\x1b[?1004l\
\x1b[?1005l\x1b[?1006l\x1b[?1015l\x1b[?1016l\x1b[?2004l\x1b[?2031l\x1b[?2033l\x1b[?2048l\x1b[?7h\x1b[?25h\x1b[?1007h\
\x1b[r\x1b8\x1b[0 q\x1b(B\x1b[0m\x1b]104\x1b\\\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\\x1b]22;\x1b\\\r\n";

/// What the viewer leaves on the screen for a session that showed `paint`.
pub fn with_reset(paint: &[u8]) -> Vec<u8> {
    [paint, EXPECTED_RESET].concat()
}

#[derive(Default)]
pub struct Seen {
    pub methods: Mutex<Vec<String>>,
    pub asked: Mutex<Vec<String>>,
    pub connects: AtomicU32,
    pub closes: AtomicU32,
    pub credits: Mutex<Vec<u32>>,
    pub typed: Mutex<Vec<u8>>,
    pub resizes: AtomicU32,
    pub get_params: Mutex<Vec<Value>>,
    pub attach_params: Mutex<Vec<Value>>,
    /// The size the core applied for each attach it accepted.
    pub applied: Mutex<Vec<(u64, u64)>>,
}

pub struct Core {
    pub socket: PathBuf,
    pub seen: Arc<Seen>,
    pub stop: Arc<AtomicBool>,
}

impl Core {
    pub fn methods(&self) -> Vec<String> {
        self.seen.methods.lock().unwrap().clone()
    }
    pub fn asked(&self) -> Vec<String> {
        self.seen.asked.lock().unwrap().clone()
    }
}

impl Drop for Core {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

pub fn terminal_json(fx: &Fixture, t: &Term, attach: bool) -> Value {
    let pid = if attach { fx.attach_pid.or(t.pid) } else { t.pid };
    let text = TERMINAL
        .replace("@ADDRESS@", t.address)
        .replace("@PID@", &pid.map_or("null".into(), |p| p.to_string()))
        .replace("@CREATED@", &CREATED.to_string())
        .replace("@NAME@", &t.name.map_or("null".into(), |n| format!("\"{n}\"")))
        .replace("@STATE@", if t.live { "live" } else { "finished" });
    serde_json::from_str(&text).unwrap()
}

pub fn start(socket: &Path, fx: Fixture) -> Core {
    let listener = UnixListener::bind(socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    let seen = Arc::new(Seen::default());
    let stop = Arc::new(AtomicBool::new(false));
    let (s2, stop2) = (seen.clone(), stop.clone());
    std::thread::spawn(move || {
        while !stop2.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((conn, _)) => {
                    // A socket accepted from a non-blocking listener is non-blocking too (BSD).
                    conn.set_nonblocking(false).unwrap();
                    s2.connects.fetch_add(1, Ordering::SeqCst);
                    let (fx, seen) = (fx.clone(), s2.clone());
                    std::thread::spawn(move || {
                        let _ = serve(conn, &fx, &seen);
                    });
                }
                Err(_) => std::thread::sleep(Duration::from_millis(5)),
            }
        }
    });
    Core { socket: socket.to_path_buf(), seen, stop }
}

pub fn read_line(s: &mut UnixStream, buf: &mut Vec<u8>) -> Option<Vec<u8>> {
    loop {
        if let Some(at) = buf.iter().position(|b| *b == b'\n') {
            let rest = buf.split_off(at + 1);
            let line = std::mem::replace(buf, rest);
            return Some(line[..at].to_vec());
        }
        let mut chunk = [0u8; 4096];
        match s.read(&mut chunk) {
            Ok(0) | Err(_) => return None,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
        }
    }
}

pub fn reply(id: &Value, result: Result<Value, &str>) -> Value {
    match result {
        Ok(r) => json!({"jsonrpc": "2.0", "id": id, "result": r}),
        Err(kind) => json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32000, "message": "no terminal", "data": {"kind": kind}}}),
    }
}

/// Resolve what a request names the way a core does: an address, else a name.
pub fn find<'a>(fx: &'a Fixture, name: &str) -> Option<&'a Term> {
    fx.terminals.iter().find(|t| t.address == name).or_else(|| fx.terminals.iter().find(|t| t.name == Some(name) && t.live))
}

/// One request; the frames the connection sends after the reply (the attach stream).
pub fn answer(req: &Value, fx: &Fixture, seen: &Seen) -> (Value, Vec<Out>) {
    let method = req["method"].as_str().unwrap_or("").to_string();
    seen.methods.lock().unwrap().push(method.clone());
    let id = &req["id"];
    let wanted = req["params"]["terminal"].as_str().unwrap_or("");
    match method.as_str() {
        "terminal.get" => match find(fx, wanted) {
            Some(t) => {
                seen.get_params.lock().unwrap().push(req["params"].clone());
                let mut record = terminal_json(fx, t, false);
                if fx.broken_get {
                    record.as_object_mut().unwrap().remove("created_ms");
                }
                (reply(id, Ok(record)), vec![])
            }
            None => (reply(id, Err("not_found")), vec![]),
        },
        "terminal.read" => {
            let mut r: Value = serde_json::from_str(READ_RESULT).unwrap();
            let text = format!("screen of {wanted}");
            r["result"]["text"] = json!(text);
            // The address picks the flag: t-partial says false, t-noflag leaves it out.
            match wanted {
                "t-partial" => r["result"]["complete"] = json!(false),
                "t-noflag" => drop(r["result"].as_object_mut().unwrap().remove("complete")),
                _ => {}
            }
            (reply(id, Ok(r["result"].clone())), vec![])
        }
        "terminal.attach" => {
            seen.asked.lock().unwrap().push(wanted.to_string());
            seen.attach_params.lock().unwrap().push(req["params"].clone());
            // A core refuses a terminal attached from itself before it makes a viewer or resizes.
            if req["params"]["caller"].as_str() == Some(wanted) {
                return (reply(id, Err("refused")), vec![]);
            }
            match find(fx, wanted) {
                Some(t) if t.live => {
                    let size = (req["params"]["cols"].as_u64().unwrap_or(0), req["params"]["rows"].as_u64().unwrap_or(0));
                    seen.applied.lock().unwrap().push(size);
                    let result = json!({"automatic_input": true, "channel": 1, "resize_notifications": false, "terminal": terminal_json(fx, t, true)});
                    (reply(id, Ok(result)), fx.after_attach.clone())
                }
                Some(_) => (reply(id, Err("finished")), vec![]),
                None => (reply(id, Err("not_found")), vec![]),
            }
        }
        _ => (reply(id, Err("unknown_method")), vec![]),
    }
}

pub fn serve(mut s: UnixStream, fx: &Fixture, seen: &Seen) -> Option<()> {
    s.set_read_timeout(Some(Duration::from_secs(20))).ok()?;
    let mut buf = Vec::new();
    let hello: Value = serde_json::from_slice(&read_line(&mut s, &mut buf)?).ok()?;
    seen.methods.lock().unwrap().push("hello".into());
    let result: Value = serde_json::from_str(&HELLO.replace("@CORE@", fx.core_id)).ok()?;
    writeln!(s, "{}", reply(&hello["id"], Ok(result))).ok()?;
    if hello["params"]["framed"] != json!(true) {
        while let Some(line) = read_line(&mut s, &mut buf) {
            let req: Value = serde_json::from_slice(&line).ok()?;
            writeln!(s, "{}", answer(&req, fx, seen).0).ok()?;
        }
        return Some(());
    }
    let mut decoder = Decoder::default();
    let mut pending = decoder.push(&buf).ok()?;
    loop {
        for f in std::mem::take(&mut pending) {
            match (f.channel, f.kind) {
                (0, frame::DATA) => {
                    let req: Value = serde_json::from_slice(&f.payload).ok()?;
                    let (rep, stream) = answer(&req, fx, seen);
                    s.write_all(&frame::encode(0, frame::DATA, rep.to_string().as_bytes()).ok()?).ok()?;
                    for out in stream {
                        match out {
                            Out::Data(bytes) => s.write_all(&frame::encode(1, frame::DATA, &bytes).ok()?).ok()?,
                            Out::Close(why) => s.write_all(&frame::encode(1, frame::CLOSE, why.as_bytes()).ok()?).ok()?,
                            Out::Hangup => {
                                let _ = s.shutdown(std::net::Shutdown::Both);
                                return Some(());
                            }
                        }
                    }
                }
                (_, frame::CLOSE) => {
                    seen.closes.fetch_add(1, Ordering::SeqCst);
                    s.write_all(&frame::encode(f.channel, frame::CLOSE, b"").ok()?).ok()?;
                }
                (_, frame::RESIZE) => {
                    seen.resizes.fetch_add(1, Ordering::SeqCst);
                }
                (_, frame::CREDIT) => seen.credits.lock().unwrap().push(u32::from_le_bytes(f.payload[..4].try_into().ok()?)),
                (_, frame::DATA) => seen.typed.lock().unwrap().extend(&f.payload),
                _ => {}
            }
        }
        let mut chunk = [0u8; 65536];
        match s.read(&mut chunk) {
            Ok(0) | Err(_) => return Some(()),
            Ok(n) => pending = decoder.push(&chunk[..n]).ok()?,
        }
    }
}

// ---- a published window and the viewer ----

pub fn bound(socket: &Path, core_id: &str) -> Native {
    Native {
        version: 1,
        supervisor_pid: SUP,
        supervisor_start: START.into(),
        kind: HostKind::HerdrCore,
        socket: Some(socket.display().to_string()),
        terminal: Some("t7".into()),
        workspace: None,
        core_id: Some(core_id.into()),
        terminal_pid: Some(PROGRAM),
        created_ms: Some(CREATED),
        tty: Some(TTY.into()),
    }
}

pub fn store(state: &Path, n: &Native) {
    std::fs::create_dir_all(state).unwrap();
    std::fs::write(host::native_path(state, n.supervisor_pid), serde_json::to_vec(n).unwrap()).unwrap();
}

pub struct Run {
    pub exit_code: i32,
    pub message: String,
    pub shown: Vec<u8>,
}

/// `viewer::attach` with the user's keys and screen on socket pairs. `keys` are typed first.
pub fn view(state: &Path, keys: &[u8]) -> Run {
    let keys = keys.to_vec();
    view_driven(state, move |typed| typed.write_all(&keys).unwrap())
}

/// Like `view`, with `drive` typing on its own thread while the viewer runs (the keys stay open until it ends).
pub fn view_driven(state: &Path, drive: impl FnOnce(&mut UnixStream) + Send + 'static) -> Run {
    let (input, mut typed) = UnixStream::pair().unwrap();
    let (output, mut shown_end) = UnixStream::pair().unwrap();
    let driver = std::thread::spawn(move || {
        drive(&mut typed);
        typed
    });
    let io = Io { input: input.as_raw_fd(), output: output.as_raw_fd(), watch_resize: false };
    let ended = viewer::attach(state, SUP, START, Some("t3"), &io, &WORLD);
    drop(output);
    let mut shown = Vec::new();
    shown_end.read_to_end(&mut shown).unwrap();
    drop((input, driver.join().unwrap()));
    Run { exit_code: ended.exit_code, message: ended.message, shown }
}

/// Whether the first paint was shown (and its credit sent): the viewer is in raw mode by then.
pub fn painted(seen: &Seen) -> bool {
    !seen.credits.lock().unwrap().is_empty()
}

/// Waits (at most 5 s, without panicking: a typist thread must still type) for `ok`.
pub fn patiently(ok: impl Fn() -> bool) {
    for _ in 0..250 {
        if ok() {
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

pub struct Setup {
    pub state: PathBuf,
    pub socket: PathBuf,
}

pub fn setup(tag: &str) -> Setup {
    marker();
    let dir = scratch(tag);
    Setup { state: dir.join("state"), socket: dir.join("c.sock") }
}

pub fn nothing_ran() {
    assert!(!marker().exists(), "a stand-in hc or herdr ran");
}
