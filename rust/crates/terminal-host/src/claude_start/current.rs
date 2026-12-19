//! The supervisor's verified answer, published for the other readers of "which conversation is this
//! window in": `<supervisor pid>.claude-current-v1`. A held window publishes that it is held, so a
//! reader never falls back to an older sidecar; a verified one names the full id and the file. The
//! record carries no nonce, no settings and nothing of the conversation, and is readable by its owner
//! only. A reader trusts it only for the supervisor whose pid AND kernel start it names.

use super::peer::Stamp;
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
struct Record {
    v: u8,
    supervisor_pid: u32,
    supervisor_start: String,
    child_pid: u32,
    child_start: String,
    revision: u64,
    /// `verified` or `held`.
    state: String,
    id: Option<String>,
    transcript_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Projection {
    /// Nothing published, or not by this supervisor, or unreadable: say nothing about the window.
    Absent,
    /// The window is in doubt: use no older answer either.
    Held { revision: u64 },
    Verified { child: Stamp, revision: u64, id: String, path: String },
}

pub fn file(dir: &Path, supervisor_pid: u32) -> PathBuf {
    dir.join(format!("{supervisor_pid}.claude-current-v1"))
}

/// Publishes the answer: `Some((id, path))` for a verified conversation, None for held. Whole or not at all.
pub fn publish(dir: &Path, supervisor: &Stamp, child: &Stamp, revision: u64, verified: Option<(&str, &str)>) -> std::io::Result<()> {
    let rec = Record {
        v: 1,
        supervisor_pid: supervisor.pid,
        supervisor_start: supervisor.start.clone(),
        child_pid: child.pid,
        child_start: child.start.clone(),
        revision,
        state: if verified.is_some() { "verified" } else { "held" }.into(),
        id: verified.map(|v| v.0.to_string()),
        transcript_path: verified.map(|v| v.1.to_string()),
    };
    let target = file(dir, supervisor.pid);
    let tmp = dir.join(format!(".{}.claude-current-v1.tmp", supervisor.pid));
    let _ = std::fs::remove_file(&tmp);
    let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
    f.write_all(&serde_json::to_vec(&rec).map_err(std::io::Error::other)?)?;
    f.sync_all()?;
    std::fs::rename(&tmp, target)
}

/// What `supervisor` published, if it is still that process.
pub fn read(dir: &Path, supervisor: &Stamp) -> Projection {
    let Ok(bytes) = std::fs::read(file(dir, supervisor.pid)) else { return Projection::Absent };
    let Ok(r) = serde_json::from_slice::<Record>(&bytes) else { return Projection::Absent };
    if r.v != 1 || r.supervisor_pid != supervisor.pid || r.supervisor_start != supervisor.start {
        return Projection::Absent;
    }
    match (r.state.as_str(), r.id, r.transcript_path) {
        ("verified", Some(id), Some(path)) => Projection::Verified { child: Stamp { pid: r.child_pid, start: r.child_start }, revision: r.revision, id, path },
        ("held", None, None) => Projection::Held { revision: r.revision },
        _ => Projection::Absent,
    }
}

/// Takes the record away (the window's child is gone or replaced): readers see nothing, not a stale answer.
pub fn revoke(dir: &Path, supervisor_pid: u32) {
    let _ = std::fs::remove_file(file(dir, supervisor_pid));
}
