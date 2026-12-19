//! A direct client of a herdr Core socket (herdr-core protocol generation 1): ask about a terminal,
//! read its screen, and show that a terminal is still the one a window was published for.
//!
//! NOTHING HERE RUNS A PROCESS. The `hc` command line starts a core when none is listening (`hc ls`,
//! `hc get`, `hc read` and `hc server status` all do, measured on 0.1.23), so every question goes
//! straight to the socket: a socket nobody listens on is `ENOENT` or `ECONNREFUSED`, which is a
//! core that is not there, and cannot become one. A test reads this file's source and fails if it
//! could start any process.

use crate::frame::{self, Decoder, Frame};
use crate::host::Native;
use crate::proc_tty;
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

const IO_TIMEOUT: Duration = Duration::from_secs(2);
/// The one protocol generation this client speaks; any other is `Fail::Unsupported`.
pub const GENERATION: u64 = 1;
/// The longest one read or write of `bind` may wait.
const BIND_TIMEOUT: Duration = Duration::from_millis(800);

#[derive(Debug, PartialEq, Eq)]
pub enum Fail {
    /// Nobody answers: no socket, no listener, a closed or silent connection.
    Gone(String),
    /// The core speaks another protocol generation.
    Unsupported(String),
    /// The core answered with an error (`kind` is its `error.data.kind`) or with something unreadable.
    Refused { kind: String, message: String },
}

impl Fail {
    pub fn why(&self) -> String {
        match self {
            Fail::Gone(w) | Fail::Unsupported(w) => w.clone(),
            Fail::Refused { kind, message } => format!("the herdr core said {kind}: {message}"),
        }
    }
}

fn gone(what: &str, e: std::io::Error) -> Fail {
    Fail::Gone(format!("the herdr core is not answering ({what}: {e})"))
}

/// The core said something this client cannot read.
pub(crate) fn protocol(message: impl Into<String>) -> Fail {
    Fail::Refused { kind: "protocol".into(), message: message.into() }
}

pub struct Conn {
    pub(crate) stream: UnixStream,
    framed: bool,
    line: Vec<u8>,
    decoder: Decoder,
    /// Frames read ahead of the one a call waited for (stream bytes that followed an attach reply).
    pending: VecDeque<Frame>,
    next_id: u64,
}

/// What `hello` said about the core.
pub struct Hello {
    pub core_id: String,
}

/// One connection, one `hello`. `framed` switches the connection to framed mode after the reply.
pub fn connect(socket: &Path, framed: bool) -> Result<(Conn, Hello), Fail> {
    connect_within(socket, framed, IO_TIMEOUT)
}

/// `connect` with `timeout` as the longest any one read or write may wait.
pub fn connect_within(socket: &Path, framed: bool, timeout: Duration) -> Result<(Conn, Hello), Fail> {
    let stream = UnixStream::connect(socket).map_err(|e| gone("connect", e))?;
    stream.set_read_timeout(Some(timeout)).and_then(|()| stream.set_write_timeout(Some(timeout))).map_err(|e| gone("timeouts", e))?;
    let mut c = Conn { stream, framed: false, line: Vec::new(), decoder: Decoder::default(), pending: VecDeque::new(), next_id: 1 };
    let result = c.call("hello", json!({"generation": GENERATION, "framed": framed})).map_err(|f| match f {
        Fail::Refused { kind, message } if kind == "unsupported_generation" => {
            Fail::Unsupported(format!("this herdr core does not speak protocol generation {GENERATION} ({message})"))
        }
        other => other,
    })?;
    if result["generation"].as_u64() != Some(GENERATION) {
        return Err(Fail::Unsupported(format!("this herdr core speaks protocol generation {}, not {GENERATION}", result["generation"])));
    }
    let core_id = result["core"]["id"].as_str().filter(|s| !s.is_empty()).ok_or_else(|| protocol("hello named no core id"))?;
    c.framed = framed;
    // Whatever followed the reply in the same read is already framed.
    let rest = std::mem::take(&mut c.line);
    if framed && !rest.is_empty() {
        c.keep(&rest)?;
    }
    Ok((c, Hello { core_id: core_id.to_string() }))
}

impl Conn {
    fn read_more(&mut self) -> Result<Vec<u8>, Fail> {
        let mut buf = [0u8; 65536];
        match self.stream.read(&mut buf) {
            Ok(0) => Err(Fail::Gone("the herdr core closed the connection".into())),
            Ok(n) => Ok(buf[..n].to_vec()),
            Err(e) => Err(gone("read", e)),
        }
    }

    /// The next frame, from what was read ahead or from the socket.
    pub fn next_frame(&mut self) -> Result<Frame, Fail> {
        loop {
            if let Some(f) = self.pending.pop_front() {
                return Ok(f);
            }
            self.read_available()?;
        }
    }

    /// A frame that was already read, without touching the socket.
    pub fn buffered_frame(&mut self) -> Option<Frame> {
        self.pending.pop_front()
    }

    /// One read from the socket, cut into frames and kept for `buffered_frame`.
    pub fn read_available(&mut self) -> Result<(), Fail> {
        let bytes = self.read_more()?;
        self.keep(&bytes)
    }

    /// Framed bytes cut into frames, queued behind any already read.
    fn keep(&mut self, bytes: &[u8]) -> Result<(), Fail> {
        let frames = self.decoder.push(bytes).map_err(|e| protocol(e.0))?;
        self.pending.extend(frames);
        Ok(())
    }

    pub fn send_frame(&mut self, channel: u32, kind: u8, payload: &[u8]) -> Result<(), Fail> {
        let bytes = frame::encode(channel, kind, payload).map_err(|e| protocol(e.0))?;
        self.stream.write_all(&bytes).map_err(|e| gone("write", e))
    }

    /// One request and its reply (`result`), notifications and other ids skipped. Stream frames that
    /// arrive first are kept, in order, for `next_frame`.
    pub fn call(&mut self, method: &str, params: Value) -> Result<Value, Fail> {
        let id = self.next_id;
        self.next_id += 1;
        let request = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string();
        if self.framed {
            self.send_frame(0, frame::DATA, request.as_bytes())?;
        } else {
            self.stream.write_all(format!("{request}\n").as_bytes()).map_err(|e| gone("write", e))?;
        }
        let mut skipped = Vec::new();
        let outcome = loop {
            match self.next_message(&mut skipped) {
                Ok(m) if m["id"].as_u64() == Some(id) => break Ok(m),
                Ok(_) => {}
                Err(e) => break Err(e),
            }
        };
        for f in skipped.into_iter().rev() {
            self.pending.push_front(f);
        }
        let message = outcome?;
        match message.get("error") {
            Some(e) => Err(Fail::Refused {
                kind: e["data"]["kind"].as_str().unwrap_or("error").to_string(),
                message: e["message"].as_str().unwrap_or("").to_string(),
            }),
            None => Ok(message["result"].clone()),
        }
    }

    /// The next JSON-RPC message: a line in plain mode, a channel 0 DATA frame in framed mode.
    fn next_message(&mut self, skipped: &mut Vec<Frame>) -> Result<Value, Fail> {
        if self.framed {
            loop {
                let f = self.next_frame()?;
                if f.channel == 0 && f.kind == frame::DATA {
                    return serde_json::from_slice(&f.payload).map_err(|e| protocol(e.to_string()));
                }
                skipped.push(f);
            }
        }
        while !self.line.contains(&b'\n') {
            let more = self.read_more()?;
            self.line.extend(more);
        }
        let at = self.line.iter().position(|b| *b == b'\n').unwrap_or(0);
        let rest = self.line.split_off(at + 1);
        let one = std::mem::replace(&mut self.line, rest);
        serde_json::from_slice(&one[..at]).map_err(|e| protocol(e.to_string()))
    }

    /// `terminal.get`: the terminal's record as the core wrote it.
    pub fn get_raw(&mut self, address: &str) -> Result<Value, Fail> {
        self.call("terminal.get", json!({"terminal": address}))
    }

    /// `terminal.read`: the screen (and `lines` of history above it) as plain text. A reply the core
    /// marks `complete:false` is `Screen::Partial`, and one without the flag is a protocol error: a
    /// reader must never take a partial screen for the whole one.
    pub fn read(&mut self, address: &str, lines: u32) -> Result<Screen, Fail> {
        let r = self.call("terminal.read", json!({"terminal": address, "lines": lines}))?;
        let complete = r["complete"].as_bool().ok_or_else(|| protocol("read had no complete flag"))?;
        let text = r["text"].as_str().map(str::to_string).ok_or_else(|| protocol("read had no text"))?;
        Ok(if complete { Screen::Whole(text) } else { Screen::Partial(text) })
    }
}

/// What `terminal.read` gave. `Partial` is a reply the core marked `complete:false` (hc 0.1.23 keeps a
/// live terminal it took back after a crash `inexact` for good): what is on it is on screen, but it
/// cannot show that something is not.
#[derive(Debug, PartialEq, Eq)]
pub enum Screen {
    Whole(String),
    Partial(String),
}

/// The facts of a `Terminal` record that identify it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Terminal {
    pub address: String,
    pub pid: Option<u32>,
    pub created_ms: u64,
    pub live: bool,
}

impl Terminal {
    pub fn from_json(v: &Value) -> Option<Terminal> {
        Some(Terminal {
            address: v["address"].as_str()?.to_string(),
            pid: v["pid"].as_u64().and_then(|p| u32::try_from(p).ok()),
            created_ms: v["created_ms"].as_u64()?,
            live: v["state"].as_str()? == "live",
        })
    }
}

/// How this machine answers about processes; a test replaces it.
#[derive(Clone, Copy)]
pub struct World {
    pub tty_of: fn(u32) -> Option<String>,
    pub under: fn(u32, u32) -> bool,
    /// `proc_tty::start_text`: the start a live pid has now, to tell a reused pid from the one published.
    pub start_of: fn(u32) -> Option<String>,
}

pub const REAL: World = World { tty_of: proc_tty::controlling_tty, under: proc_tty::is_same_or_descendant, start_of: proc_tty::start_text };

/// Whether `t`, as the core (identified by `core_id`) describes it now, is the terminal `native`
/// was published for. Each fact closes a way for the same address to mean another program:
/// `core_id` (state wiped: addresses start again at t1), `pid` (a kept terminal recovered in place
/// with a new shell keeps its address AND `created_ms`: measured on hc 0.1.23), `created_ms`, and
/// the terminal device, which the supervisor that claims the window must still be running on.
pub fn verify_core(native: &Native, core_id: &str, t: &Terminal, supervisor_pid: u32, world: &World) -> Result<(), &'static str> {
    if native.core_id.as_deref() != Some(core_id) {
        return Err("the herdr core is not the one that held this window");
    }
    if native.terminal.as_deref() != Some(t.address.as_str()) {
        return Err("the terminal at this address is not the one that held this window");
    }
    if !t.live {
        return Err("the herdr terminal has finished");
    }
    let Some(pid) = t.pid else { return Err("the herdr terminal has no program running") };
    if Some(pid) != native.terminal_pid {
        return Err("the program in the herdr terminal was replaced since this window was published");
    }
    if Some(t.created_ms) != native.created_ms {
        return Err("the herdr terminal was created again since this window was published");
    }
    let published = native.tty.as_deref();
    if published.is_none() || (world.tty_of)(pid).as_deref() != published || (world.tty_of)(supervisor_pid).as_deref() != published {
        return Err("the herdr terminal's device is not the one this window runs on");
    }
    if !(world.under)(supervisor_pid, pid) {
        return Err("this window's supervisor does not run inside that herdr terminal");
    }
    Ok(())
}

/// What a supervisor records about the Core terminal it claims to run in.
#[derive(Debug, PartialEq, Eq)]
pub struct Bound {
    pub core_id: String,
    pub pid: u32,
    pub created_ms: u64,
    pub tty: String,
}

#[derive(Debug, PartialEq, Eq)]
pub enum BindFail {
    /// The core could not be asked (not running, another generation): nothing is learned.
    Unreachable(String),
    /// The core answered and this window is not that terminal's: the claim is stale or foreign.
    NotThis(String),
}

/// Ask the core at `socket` whether terminal `address` is the one this supervisor runs in: it must
/// be live, and its program's terminal device must be the supervisor's own, with the supervisor
/// the program or below it.
pub fn bind(socket: &Path, address: &str, supervisor_pid: u32, supervisor_tty: &str, world: &World) -> Result<Bound, BindFail> {
    // The supervisor publishes from its own loop: a core that accepts and never answers must not hold it.
    let (mut conn, hello) = connect_within(socket, false, BIND_TIMEOUT).map_err(|f| BindFail::Unreachable(f.why()))?;
    let raw = match conn.get_raw(address) {
        Ok(v) => v,
        Err(Fail::Refused { kind, message }) if kind == "not_found" => return Err(BindFail::NotThis(message)),
        Err(f) => return Err(BindFail::Unreachable(f.why())),
    };
    let t = Terminal::from_json(&raw).ok_or_else(|| BindFail::Unreachable("terminal.get answered something unexpected".into()))?;
    let not_this = |why: &str| Err(BindFail::NotThis(why.to_string()));
    let Some(pid) = t.pid.filter(|_| t.live && t.address == address) else { return not_this("the terminal is not live") };
    if (world.tty_of)(pid).as_deref() != Some(supervisor_tty) || !(world.under)(supervisor_pid, pid) {
        return not_this("the terminal's program is not on the supervisor's own terminal");
    }
    Ok(Bound { core_id: hello.core_id, pid, created_ms: t.created_ms, tty: supervisor_tty.to_string() })
}

/// The screen of terminal `address` on the core at `socket`, plain text; never starts a core.
pub fn read_screen(socket: &Path, address: &str, lines: u32, timeout: Duration) -> Result<Screen, Fail> {
    connect_within(socket, false, timeout)?.0.read(address, lines)
}

/// The terminal's record as the core wrote it (`hc get --json` prints the same object).
pub fn terminal_json(socket: &Path, address: &str, timeout: Duration) -> Result<String, Fail> {
    Ok(connect_within(socket, false, timeout)?.0.get_raw(address)?.to_string())
}
