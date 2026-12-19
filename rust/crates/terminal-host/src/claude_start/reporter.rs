//! The hook's side: `tally claude-session-hook` hands Claude Code's SessionStart input to this. It sends
//! the fields that name a conversation to the supervisor's socket, waits for the answer, and says
//! nothing on stdout or stderr whatever happens (stdout of a SessionStart hook becomes model context).
//! A refusal is as silent as a success; the caller exits 0 either way.

use super::channel::{Packet, DEADLINE, MAX_PACKET};
use serde_json::Value;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;

/// The most hook input read (the caller reads no more than this).
pub const MAX_INPUT: usize = 64 * 1024;

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Outcome {
    Accepted,
    /// The supervisor answered no.
    Rejected,
    /// No answer: no socket, a dead supervisor, a deadline.
    Unreachable,
    /// The input is not a SessionStart event.
    NotSessionStart,
    /// The input is not what Claude Code sends, or too large.
    BadInput,
}

/// The packet for a hook input, or why there is none. Everything else in the input is dropped.
pub fn packet_from(input: &[u8], nonce: &str, pid: u32) -> Result<Packet, Outcome> {
    if input.len() > MAX_INPUT {
        return Err(Outcome::BadInput);
    }
    let v: Value = serde_json::from_slice(input).map_err(|_| Outcome::BadInput)?;
    if v["hook_event_name"].as_str() != Some("SessionStart") {
        return Err(Outcome::NotSessionStart);
    }
    let text = |k: &str| v[k].as_str().map(str::to_string).ok_or(Outcome::BadInput);
    let packet = Packet { v: 1, nonce: nonce.into(), pid, event: "SessionStart".into(), source: text("source")?, session_id: text("session_id")?, transcript_path: text("transcript_path")?, cwd: text("cwd")? };
    Ok(packet)
}

pub fn run(input: &[u8], nonce: &str, socket: &str) -> Outcome {
    // SAFETY: getpid has no preconditions.
    let packet = match packet_from(input, nonce, unsafe { libc::getpid() } as u32) {
        Ok(p) => p,
        Err(o) => return o,
    };
    let mut line = serde_json::to_vec(&packet).unwrap_or_default();
    line.push(b'\n');
    if line.len() > MAX_PACKET {
        return Outcome::BadInput;
    }
    let Ok(mut stream) = UnixStream::connect(socket) else { return Outcome::Unreachable };
    // Keep the reporter alive for peer verification across a supervisor
    // handoff. Leave headroom inside the three-second SessionStart hook.
    let ack = std::time::Duration::from_millis(2300);
    let _ = (stream.set_write_timeout(Some(DEADLINE)), stream.set_read_timeout(Some(ack)));
    if stream.write_all(&line).is_err() {
        return Outcome::Unreachable;
    }
    let mut answer = [0u8; 8];
    match stream.read(&mut answer) {
        Ok(n) if answer[..n].starts_with(b"ok") => Outcome::Accepted,
        Ok(n) if n > 0 => Outcome::Rejected,
        _ => Outcome::Unreachable,
    }
}
