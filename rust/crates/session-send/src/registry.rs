//! The per-window sidecar `<pid>.send-address-v1.json`, written by the supervisor that owns the window.
//!
//! WHAT KEEPS AN ADDRESS: the same supervisor process (pid AND kernel start time), so a self-update
//! exec, an account handoff and an Enter after sleep all keep it, while a reused pid, a closed window
//! and a reboot allocate a new one. WHAT REVOKES A BINDING: a different child process or conversation
//! under the same address, which gets a new `binding_id` so a send resolved against the old child can
//! tell it is stale.

use crate::{address, new_uuid, write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const VERSION: u32 = 1;
pub const SUFFIX: &str = ".send-address-v1.json";

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Record {
    pub version: u32,
    pub address: String,
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub provider: String,
    pub checkout: Option<String>,
    pub phase: String,
    pub child_pid: Option<u32>,
    pub child_start: Option<String>,
    pub conversation_id: Option<String>,
    pub binding_id: String,
    /// This supervisor claims requests that carry a pin (`request.rs`). A sidecar written by a build
    /// that predates it has no such key, which reads as false: the window is not given a pinned request.
    #[serde(default)]
    pub exact: bool,
    /// This supervisor serves `<pid>.interrupt-v1` requests (`interrupt.rs`): Claude and Codex windows of a build
    /// that has it. Absent in older sidecars, which reads as false, so a window that would never read
    /// the request is refused up front instead of timing out.
    #[serde(default)]
    pub interrupt: bool,
}

/// What a supervisor observed this tick.
#[derive(Clone, Debug)]
pub struct Reading {
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub provider: String,
    pub checkout: Option<String>,
    pub phase: String,
    pub child_pid: Option<u32>,
    pub child_start: Option<String>,
    pub conversation_id: Option<String>,
}

pub fn path(state_dir: &Path, pid: u32) -> PathBuf {
    state_dir.join(format!("{pid}{SUFFIX}"))
}

fn load(state_dir: &Path, pid: u32) -> Option<Record> {
    let bytes = std::fs::read(path(state_dir, pid)).ok()?;
    let r: Record = serde_json::from_slice(&bytes).ok()?;
    (r.version == VERSION && r.supervisor_pid == pid && address::parse(&r.address).is_some()).then_some(r)
}

/// The window's record, only while it was written by the supervisor process that is running now.
pub fn read(state_dir: &Path, pid: u32, supervisor_start: &str) -> Option<Record> {
    load(state_dir, pid).filter(|r| r.supervisor_start == supervisor_start)
}

fn held_by_another(state_dir: &Path, address: &str, pid: u32) -> bool {
    let Ok(entries) = std::fs::read_dir(state_dir) else { return false };
    entries.flatten().any(|e| {
        let name = e.file_name().to_string_lossy().into_owned();
        let other = name.strip_suffix(SUFFIX).and_then(|p| p.parse::<u32>().ok());
        other.is_some_and(|other| other != pid && load(state_dir, other).is_some_and(|r| r.address == address))
    })
}

/// Bring the sidecar in step with `reading` and return it. Writes only when something changed, so a
/// supervisor can call this every tick. `counter_dir` is where the shared counter lives.
pub fn publish(state_dir: &Path, counter_dir: &Path, reading: &Reading) -> Result<Record, Error> {
    let previous = read(state_dir, reading.supervisor_pid, &reading.supervisor_start)
        .filter(|r| r.provider == reading.provider);
    let (address, binding_id) = match &previous {
        Some(p) => {
            let same = p.child_pid == reading.child_pid
                && p.child_start == reading.child_start
                && p.conversation_id == reading.conversation_id;
            (p.address.clone(), if same { p.binding_id.clone() } else { new_uuid() })
        }
        None => {
            let fresh = address::allocate(counter_dir)?;
            if held_by_another(state_dir, &fresh, reading.supervisor_pid) {
                return Err(Error::Duplicate(fresh));
            }
            (fresh, new_uuid())
        }
    };
    let record = Record {
        version: VERSION,
        address,
        supervisor_pid: reading.supervisor_pid,
        supervisor_start: reading.supervisor_start.clone(),
        provider: reading.provider.clone(),
        checkout: reading.checkout.clone(),
        phase: reading.phase.clone(),
        child_pid: reading.child_pid,
        child_start: reading.child_start.clone(),
        conversation_id: reading.conversation_id.clone(),
        binding_id,
        exact: true,
        interrupt: matches!(reading.provider.as_str(), "claude" | "codex"),
    };
    if previous.as_ref() == Some(&record) {
        return Ok(record);
    }
    std::fs::create_dir_all(state_dir)?;
    let mut advertised = serde_json::to_value(&record).map_err(|e| Error::Io(e.to_string()))?;
    advertised["guardedClear"] = serde_json::json!(1);
    let mut bytes = serde_json::to_vec(&advertised).map_err(|e| Error::Io(e.to_string()))?;
    bytes.push(b'\n');
    write_private_atomic(&path(state_dir, reading.supervisor_pid), &bytes, false)?;
    Ok(record)
}

/// Whether the window's supervisor serves interrupt requests (see `Record::interrupt`).
pub fn serves_interrupt(state_dir: &Path, pid: u32, supervisor_start: &str) -> bool {
    read(state_dir, pid, supervisor_start).is_some_and(|r| r.interrupt)
}
