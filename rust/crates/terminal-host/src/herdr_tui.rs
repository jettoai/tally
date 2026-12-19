//! A read-only client of a herdr TUI server socket (herdr 0.9.1, API protocol 22): find the pane a
//! window runs in, and read that pane's screen.
//!
//! THE PANE ID A WINDOW STARTED WITH IS A HINT, NEVER THE ANSWER. herdr gives a pane that moves to
//! another workspace a new id, and the old id is not reserved: after a restart `w1:p1` is handed out
//! again (measured on 0.9.1). The answer is the one pane whose terminal device is the supervisor's
//! own; zero panes or two panes on it is no answer, because guessing shows someone else's screen.
//!
//! NOTHING HERE RUNS A PROCESS AND NOTHING HERE CHANGES HERDR. Every request is one of `METHODS`,
//! all reads: no focus, no attach, no input. A test reads this file's source and fails if it could
//! start a process or name any other method.

use crate::herdr_core::{protocol, Fail, World};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const IO_TIMEOUT: Duration = Duration::from_secs(2);

/// The only methods this client sends; `call` refuses any other name.
pub const METHODS: [&str; 4] = ["ping", "pane.list", "pane.process_info", "pane.read"];

/// A pane as `pane.list` describes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pane {
    pub pane_id: String,
    pub workspace_id: String,
    /// herdr's own word: `unknown` when no agent was recognised in the pane.
    pub agent_status: String,
    /// The viewport was scrolled away from the bottom when the pane was listed.
    pub scrolled_back: bool,
    /// The pids in the pane's foreground process group, as `pane.process_info` named them.
    pub foreground: Vec<u32>,
}

pub(crate) struct Client {
    pub(crate) socket: PathBuf,
    timeout: Duration,
    next: u64,
    /// One wall-clock limit for everything this client asks; None keeps only the per-call timeout.
    deadline: Option<Instant>,
    /// Set once a whole request line has been written: from then on a failure says nothing about whether it was acted on.
    pub(crate) wrote: bool,
}

fn gone(what: &str, e: impl std::fmt::Display) -> Fail {
    Fail::Gone(format!("herdr is not answering ({what}: {e})"))
}

impl Client {
    pub(crate) fn connect(socket: &Path, timeout: Duration, deadline: Option<Instant>) -> Result<Client, Fail> {
        let mut c = Client { socket: socket.to_path_buf(), timeout, next: 1, deadline, wrote: false };
        let pong = c.call("ping", json!({}))?;
        if pong["type"] != "pong" {
            return Err(protocol("ping was not answered with a pong"));
        }
        Ok(c)
    }

    /// One request and its reply: a line each way, `{"id","method","params"}` and `{"id","result"}`.
    /// herdr 0.9.1 answers one request per connection and then closes it (measured on a live server:
    /// the second request on a connection gets a broken pipe), so every request has its own.
    pub(crate) fn call(&mut self, method: &str, params: Value) -> Result<Value, Fail> {
        assert!(METHODS.contains(&method) || crate::herdr_write::METHODS.contains(&method), "{method} is not a method this client may send");
        // One cut-off for connect, write and every read of this request: a reply written in slow
        // pieces cannot stretch it, because each read is given only what is left.
        let mut until = Instant::now() + self.timeout;
        if let Some(d) = self.deadline {
            until = until.min(d);
        }
        let left = || until.checked_duration_since(Instant::now()).filter(|l| !l.is_zero()).ok_or_else(|| gone("deadline", "the time allowed ran out"));
        left()?;
        let mut stream = UnixStream::connect(&self.socket).map_err(|e| gone("connect", e))?;
        let first = left()?;
        stream.set_read_timeout(Some(first)).and_then(|()| stream.set_write_timeout(Some(first))).map_err(|e| gone("timeouts", e))?;
        let id = format!("tally-{}", self.next);
        self.next += 1;
        let line = format!("{}\n", json!({"id": id, "method": method, "params": params}));
        stream.write_all(line.as_bytes()).map_err(|e| gone("write", e))?;
        self.wrote = true;
        let mut buf: Vec<u8> = Vec::new();
        while !buf.contains(&b'\n') {
            let mut chunk = [0u8; 65536];
            // Each read is given what is left. macOS refuses this call (EINVAL) once the server has
            // answered and closed, and then nothing can stall the read: the reply is already queued.
            let _ = stream.set_read_timeout(Some(left()?));
            match stream.read(&mut chunk) {
                Ok(0) => return Err(Fail::Gone("herdr closed the connection".into())),
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
                Err(e) => return Err(if left().is_err() { gone("deadline", "the time allowed ran out") } else { gone("read", e) }),
            }
        }
        let at = buf.iter().position(|b| *b == b'\n').unwrap_or(0);
        let reply: Value = serde_json::from_slice(&buf[..at]).map_err(|e| protocol(e.to_string()))?;
        if reply["id"] != json!(id) {
            return Err(protocol("the reply answered another request"));
        }
        match reply.get("error") {
            Some(e) => Err(Fail::Refused {
                kind: e["code"].as_str().unwrap_or("error").to_string(),
                message: e["message"].as_str().unwrap_or("").to_string(),
            }),
            None => Ok(reply["result"].clone()),
        }
    }

    /// The terminal device of `pane_id` (the `tty` herdr names when it does; 0.9.1 on macOS leaves it
    /// out, then the controlling terminal of the pane's shell) and the pids in its foreground group.
    fn pane_facts(&mut self, pane_id: &str, world: &World) -> Result<(Option<String>, Vec<u32>), Fail> {
        let r = self.call("pane.process_info", json!({"pane_id": pane_id}))?;
        let info = &r["process_info"];
        if info["pane_id"] != json!(pane_id) {
            return Err(protocol("process_info answered for another pane"));
        }
        let foreground = info["foreground_processes"]
            .as_array()
            .map(|a| a.iter().filter_map(|p| p["pid"].as_u64().and_then(|p| u32::try_from(p).ok())).collect())
            .unwrap_or_default();
        if let Some(tty) = info["tty"].as_str().filter(|t| !t.is_empty()) {
            return Ok((Some(tty.to_string()), foreground));
        }
        Ok((info["shell_pid"].as_u64().and_then(|p| u32::try_from(p).ok()).and_then(world.tty_of), foreground))
    }

    /// The one pane on `supervisor_tty`. `hint` (the id the window was published with) is asked
    /// about first and counts for nothing else.
    pub(crate) fn locate(&mut self, supervisor_tty: &str, hint: Option<&str>, world: &World) -> Result<Option<Pane>, Fail> {
        let listed = self.call("pane.list", json!({}))?;
        let mut panes: Vec<Pane> = listed["panes"]
            .as_array()
            .ok_or_else(|| protocol("pane.list had no panes"))?
            .iter()
            .filter_map(|p| {
                Some(Pane {
                    pane_id: p["pane_id"].as_str()?.to_string(),
                    workspace_id: p["workspace_id"].as_str()?.to_string(),
                    agent_status: p["agent_status"].as_str().unwrap_or("unknown").to_string(),
                    scrolled_back: p["scroll"]["offset_from_bottom"].as_u64() != Some(0),
                    foreground: Vec::new(),
                })
            })
            .collect();
        panes.sort_by_key(|p| Some(p.pane_id.as_str()) != hint);
        let mut found = None;
        for mut p in panes {
            let (tty, foreground) = self.pane_facts(&p.pane_id, world)?;
            if tty.as_deref() == Some(supervisor_tty) {
                if found.is_some() {
                    return Ok(None);
                }
                p.foreground = foreground;
                found = Some(p);
            }
        }
        Ok(found)
    }
}

/// The pane whose terminal device is `supervisor_tty`, None when there is none, two, or herdr cannot
/// be asked.
pub fn locate(socket: &Path, supervisor_tty: &str, hint: Option<&str>, world: &World, timeout: Duration) -> Option<Pane> {
    Client::connect(socket, timeout, None).and_then(|mut c| c.locate(supervisor_tty, hint, world)).ok().flatten()
}

/// One reading of a pane's detection screen with what is needed to trust it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Detection {
    pub text: String,
    /// herdr says the text was cut short.
    pub truncated: bool,
    pub scrolled_back: bool,
    /// The foreground pids when the pane was found and again once its screen had been read.
    pub foreground_before: Vec<u32>,
    pub foreground_after: Vec<u32>,
}

/// The screen of the pane `supervisor_tty` is on, as herdr's own detection reads it: plain text.
/// The pane is shown to be that one again after the read; a pane that changed under it is not read.
/// `deadline` bounds every request together (None: only the per-call timeout applies).
pub fn read_detection(socket: &Path, supervisor_tty: &str, hint: Option<&str>, world: &World, deadline: Option<Instant>) -> Result<Detection, Fail> {
    let mut c = Client::connect(socket, IO_TIMEOUT, deadline)?;
    let pane = c
        .locate(supervisor_tty, hint, world)?
        .ok_or_else(|| Fail::Refused { kind: "no_pane".into(), message: "no single herdr pane is on this window's terminal".into() })?;
    let r = c.call("pane.read", json!({"pane_id": pane.pane_id, "source": "detection", "format": "text"}))?;
    let text = r["read"]["text"].as_str().ok_or_else(|| protocol("pane.read had no text"))?.to_string();
    let truncated = r["read"]["truncated"].as_bool().unwrap_or(true);
    let (tty, foreground_after) = c.pane_facts(&pane.pane_id, world)?;
    if tty.as_deref() != Some(supervisor_tty) {
        return Err(Fail::Refused { kind: "changed".into(), message: "the pane changed while its screen was read".into() });
    }
    Ok(Detection { text, truncated, scrolled_back: pane.scrolled_back, foreground_before: pane.foreground, foreground_after })
}

pub fn read_screen(socket: &Path, supervisor_tty: &str, hint: Option<&str>, world: &World) -> Result<String, Fail> {
    read_detection(socket, supervisor_tty, hint, world, None).map(|d| d.text)
}
