//! The sidecar `<supervisor pid>.terminal-host-v1.json`, written by the supervisor that runs inside
//! a Tally-owned tmux pane, and the pure comparison of it against what the server says now.

use crate::host::HostKind;
use crate::{write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const VERSION: u32 = 1;
pub const SUFFIX: &str = ".terminal-host-v1.json";

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Binding {
    pub version: u32,
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub socket: String,
    pub server_pid: u32,
    /// tmux's `#{start_time}` of the server: a new server on the same socket path never repeats it.
    pub server_start: String,
    pub session: String,
    pub pane_id: String,
    pub pane_pid: u32,
    /// Whose tmux this is. A file written before this field existed is a Tally-owned server.
    #[serde(default)]
    pub host: HostKind,
    /// The pane's own terminal device when it was published: the proof that the supervisor runs in
    /// this pane and not in one a stale `$TMUX_PANE` points at. Absent in a file from before it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pane_tty: Option<String>,
}

/// What the tmux server answers about the pane a binding names.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Live {
    pub server_pid: u32,
    pub server_start: String,
    pub session_name: String,
    pub session_id: String,
    pub pane_id: String,
    pub pane_pid: u32,
    pub pane_dead: bool,
    pub pane_tty: String,
    /// Clients attached to the session right now. A window nobody is looking at has none, and is
    /// exactly as alive as one somebody is.
    pub attached: u32,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Verdict {
    /// Every fact matches; `session_id` is the session the pane lives in, to attach by.
    Match { session_id: String },
    Stale(&'static str),
}

pub fn path(state_dir: &Path, pid: u32) -> PathBuf {
    state_dir.join(format!("{pid}{SUFFIX}"))
}

/// The binding of the supervisor process that is running now (same pid AND start time).
pub fn read(state_dir: &Path, pid: u32, supervisor_start: &str) -> Option<Binding> {
    let bytes = std::fs::read(path(state_dir, pid)).ok()?;
    let b: Binding = serde_json::from_slice(&bytes).ok()?;
    (b.version == VERSION && b.supervisor_pid == pid && b.supervisor_start == supervisor_start).then_some(b)
}

/// The binding some supervisor published for the tmux server on `socket`, or None. This is the only
/// proof that a window is the one a launch started: the socket is made for that launch alone, so no
/// other window can carry it (time, cwd and "the newest window" prove nothing).
pub fn find_by_socket(state_dir: &Path, socket: &str) -> Option<Binding> {
    // A binding names the socket as tmux resolved it (symlinks followed), a plan names it as it built it.
    let real = std::fs::canonicalize(socket).ok().map(|p| p.to_string_lossy().into_owned());
    std::fs::read_dir(state_dir).ok()?.flatten().find_map(|e| {
        let pid: u32 = e.file_name().to_str()?.strip_suffix(SUFFIX)?.parse().ok()?;
        let b: Binding = serde_json::from_slice(&std::fs::read(e.path()).ok()?).ok()?;
        (b.version == VERSION && b.supervisor_pid == pid && (b.socket == socket || real.as_deref() == Some(b.socket.as_str()))).then_some(b)
    })
}

pub fn write(state_dir: &Path, binding: &Binding) -> Result<(), Error> {
    std::fs::create_dir_all(state_dir)?;
    let mut bytes = serde_json::to_vec(binding).map_err(|e| Error(e.to_string()))?;
    bytes.push(b'\n');
    write_private_atomic(&path(state_dir, binding.supervisor_pid), &bytes)
}

/// Whether `live` is the pane `binding` was published for. Every field is compared: the server
/// (pid and start time), the pane id, the pid of the process in it and its terminal device, and the
/// session name only for a Tally-owned server (a user renames and moves sessions at will).
pub fn verify(binding: &Binding, live: &Live) -> Verdict {
    if live.server_pid != binding.server_pid {
        return Verdict::Stale("the tmux server is not the one that held this window");
    }
    if live.server_start != binding.server_start {
        return Verdict::Stale("the tmux server was restarted since this window was published");
    }
    if binding.host == HostKind::TallyTmux && live.session_name != binding.session {
        return Verdict::Stale("the session was replaced");
    }
    if live.pane_id != binding.pane_id || live.pane_pid != binding.pane_pid {
        return Verdict::Stale("the pane is not the one that held this window");
    }
    if binding.pane_tty.as_deref().is_some_and(|t| t != live.pane_tty) {
        return Verdict::Stale("the pane's terminal is not the one this window runs on");
    }
    if live.pane_dead {
        return Verdict::Stale("the pane has ended");
    }
    Verdict::Match { session_id: live.session_id.clone() }
}
