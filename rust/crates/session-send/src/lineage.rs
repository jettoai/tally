//! Which window a window was started from, `<supervisor pid>.parent-v1` in the state directory.
//!
//! A supervisor started inside another supervised window inherits that window's supervisor pid and
//! start time in its environment. The claim is made once, when the window starts, and frozen: a
//! later environment (a self-update exec carries the same one, a reused pid does not) never changes
//! it. It names a parent only when the environment's pid is a different supervisor that is alive with
//! that very start time and has published a send address; anything else freezes "none".

use crate::{owned_sidecar_bytes, read_owned_sidecar, registry, write_private_atomic};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const SUFFIX: &str = ".parent-v1";

#[derive(Serialize, Deserialize)]
struct Body {
    parent: Option<String>,
}

pub fn path(dir: &Path, supervisor_pid: u32) -> PathBuf {
    dir.join(format!("{supervisor_pid}{SUFFIX}"))
}

pub fn clear(dir: &Path, supervisor_pid: u32) {
    let _ = std::fs::remove_file(path(dir, supervisor_pid));
}

/// The frozen answer: Some(None) is "claimed, no parent"; None is "not claimed (or another supervisor's)".
fn load(dir: &Path, supervisor_pid: u32, owner: &str) -> Option<Option<String>> {
    read_owned_sidecar::<Body>(&path(dir, supervisor_pid), owner).map(|b| b.parent)
}

pub fn read_parent(dir: &Path, supervisor_pid: u32, owner: &str) -> Option<String> {
    load(dir, supervisor_pid, owner).flatten()
}

/// `env_pid` and `env_start` are what the window's own environment names; `env_pid_live_start` is that
/// pid's start time read from the kernel now (None: it is not running). Returns the parent window's
/// address, and freezes the answer on the first call.
pub fn claim_parent(
    dir: &Path, supervisor_pid: u32, owner: &str, env_pid: Option<u32>, env_start: Option<&str>, env_pid_live_start: Option<&str>,
) -> Option<String> {
    if let Some(frozen) = load(dir, supervisor_pid, owner) {
        return frozen;
    }
    let parent = match (env_pid, env_start, env_pid_live_start) {
        (Some(pid), Some(start), Some(live)) if pid != supervisor_pid && start == live => registry::read(dir, pid, start).map(|r| r.address),
        _ => None,
    };
    // A write that fails leaves the claim open; the next call decides again from the same evidence.
    if let Ok(bytes) = owned_sidecar_bytes(owner, &Body { parent: parent.clone() }) {
        let _ = write_private_atomic(&path(dir, supervisor_pid), &bytes, false);
    }
    parent
}
