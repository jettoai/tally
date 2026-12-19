//! Typing into the one pane of a herdr TUI that holds a given agent: `pane.send_text` and
//! `pane.send_keys`, the only two writes this client knows. Reads stay in `herdr_tui`.
//!
//! WHAT A WRITE CHECKS FIRST. The pane is found again by the terminal device the agent runs on (the
//! id a window started with is a hint, never the answer, see `herdr_tui`), and the write goes only if
//! that is exactly one pane, its viewport is at the bottom and the agent's pid is in its foreground
//! group. Nothing is typed into a pane that is only probably the right one.
//!
//! WHAT A FAILURE SAYS. `NotSent`: herdr was never asked, or answered that it did nothing (an error
//! reply). `Unknown`: the request line went out whole and no usable answer came back, so the keys may
//! have arrived. The caller must not retry an `Unknown`.
//!
//! The wire shapes (herdr 0.9.1, recorded in tests/fixtures/herdr-tui-0.9.1/pane-send-*.json):
//! `{"method":"pane.send_text","params":{"pane_id","text"}}` and `{"method":"pane.send_keys","params":{"pane_id","keys":[..]}}`,
//! both answered `{"result":{"type":"ok"}}`; `text` arrives as its UTF-8 bytes, a newline as 0x0a, and
//! the key `enter` as 0x0d.

use crate::herdr_core::{Fail, World};
use crate::herdr_tui::Client;
use serde_json::{json, Value};
use std::path::Path;
use std::time::{Duration, Instant};

/// The only two write methods; `Client::call` admits them beside its reads.
pub const METHODS: [&str; 2] = ["pane.send_text", "pane.send_keys"];

#[derive(Debug, PartialEq, Eq)]
pub enum WriteError {
    NotSent(String),
    Unknown(String),
}

fn refuse(why: impl Into<String>) -> WriteError {
    WriteError::NotSent(why.into())
}

#[allow(clippy::too_many_arguments)]
fn run(socket: &Path, tty: &str, hint: Option<&str>, pid: u32, world: &World, deadline: Instant, method: &str, params: impl FnOnce(&str) -> Value) -> Result<(), WriteError> {
    let mut c = Client::connect(socket, Duration::from_secs(2), Some(deadline)).map_err(|e| refuse(e.why()))?;
    let pane = c.locate(tty, hint, world).map_err(|e| refuse(e.why()))?.ok_or_else(|| refuse("no single herdr pane is on this window's terminal"))?;
    if pane.scrolled_back {
        return Err(refuse("the pane is scrolled away from the bottom"));
    }
    if !pane.foreground.contains(&pid) {
        return Err(refuse("the agent is not in the foreground of its pane"));
    }
    c.wrote = false;
    match c.call(method, params(&pane.pane_id)) {
        Ok(r) if r["type"] == "ok" => Ok(()),
        Ok(_) => Err(WriteError::Unknown("herdr answered with something other than ok".into())),
        Err(Fail::Refused { kind, message }) => Err(refuse(format!("herdr refused ({kind}: {message})"))),
        Err(e) if c.wrote => Err(WriteError::Unknown(e.why())),
        Err(e) => Err(refuse(e.why())),
    }
}

/// Types `text` as is: no Return, no paste markers, a newline in it would arrive as a newline.
pub fn send_text(socket: &Path, tty: &str, hint: Option<&str>, pid: u32, text: &str, world: &World, deadline: Instant) -> Result<(), WriteError> {
    run(socket, tty, hint, pid, world, deadline, "pane.send_text", |p| json!({"pane_id": p, "text": text}))
}

/// Presses `keys` in order (`enter`, `escape`, `ctrl+u`, ...).
pub fn send_keys(socket: &Path, tty: &str, hint: Option<&str>, pid: u32, keys: &[&str], world: &World, deadline: Instant) -> Result<(), WriteError> {
    run(socket, tty, hint, pid, world, deadline, "pane.send_keys", |p| json!({"pane_id": p, "keys": keys}))
}
