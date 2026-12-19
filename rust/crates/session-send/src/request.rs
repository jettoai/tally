//! The binding a send is pinned to, and the one slot a pinned request waits in.
//!
//! A `--target tN` resolves to a window once; what gets written later must still be THAT window. So
//! the request carries the binding it was resolved against (`Pin`), and the supervisor that claims it
//! checks it with `verify` before the first byte and again before Return. Anything that moved is
//! `Stale`: the caller is told, nothing is retyped and nothing is resolved again.
//!
//! WHAT MAKES A PIN CURRENT: the sidecar the supervisor publishes still names the same address,
//! provider, supervisor (pid AND start time), child (pid AND start time), conversation and
//! `binding_id`, the child's kernel start time still reads as pinned (a reused pid does not), and the
//! deadline has not passed. NAMED BLIND SPOT: the sidecar follows the supervisor's last tick, so a
//! `/clear` typed in the very tick that claims the request is seen at the next check, not this one.

use crate::registry::{self, Record};
use crate::{new_uuid, write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use std::path::Path;

/// File name suffix of a pinned request in the input directory (`<pid>.exact-v1`). A supervisor that
/// predates pins reads only `<pid>`, so it never consumes one.
pub const ENTRY_SUFFIX: &str = ".exact-v1";

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Pin {
    pub request_id: String,
    pub address: String,
    pub provider: String,
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub child_pid: Option<u32>,
    pub child_start: Option<String>,
    pub conversation_id: Option<String>,
    pub binding_id: String,
    /// Milliseconds since the unix epoch after which the pin is refused.
    pub deadline_ms: i64,
}

impl Pin {
    pub(crate) fn of(r: &Record, now_ms: i64, life_ms: i64) -> Pin {
        Pin {
            request_id: new_uuid(),
            address: r.address.clone(),
            provider: r.provider.clone(),
            supervisor_pid: r.supervisor_pid,
            supervisor_start: r.supervisor_start.clone(),
            child_pid: r.child_pid,
            child_start: r.child_start.clone(),
            conversation_id: r.conversation_id.clone(),
            binding_id: r.binding_id.clone(),
            deadline_ms: now_ms.saturating_add(life_ms),
        }
    }
}

/// The pin for the running window `supervisor_pid`, or None when it has no sidecar from this process
/// or published it without the `exact` claim (a build that would never read a pinned request).
pub fn pin(state_dir: &Path, supervisor_pid: u32, supervisor_start: &str, now_ms: i64, life_ms: i64) -> Option<Pin> {
    registry::read(state_dir, supervisor_pid, supervisor_start)
        .filter(|r| r.exact)
        .map(|r| Pin::of(&r, now_ms, life_ms))
}

/// Whether the conversation a native frame is about to name is the one the pin was made for. A pin
/// that recorded none cannot vouch for any.
pub fn conversation_is_pinned(pin: &Pin, conversation: &str) -> bool {
    pin.conversation_id.as_deref() == Some(conversation)
}

/// Why a pin no longer names the window it was made for.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Stale {
    Expired,
    /// The supervisor that published it is gone, or replaced under the same pid.
    WindowGone,
    /// Address, provider, child, conversation or binding id differ from what was pinned.
    Moved(&'static str),
    /// The pinned child pid now belongs to another process (or none).
    ChildReplaced,
}

impl Stale {
    pub fn message(&self) -> String {
        match self {
            Stale::Expired => "the request outlived its deadline".into(),
            Stale::WindowGone => "the window it was addressed to has closed or been replaced".into(),
            Stale::Moved(what) => format!("the window's {what} changed since the address was resolved"),
            Stale::ChildReplaced => "the process it was addressed to is no longer running".into(),
        }
    }
}

/// Whether `pin` still names the window, given the sidecar on disk, the clock and the kernel start
/// times of the pinned supervisor and child as read just now (`None` when the pid is not running).
pub fn verify(
    state_dir: &Path,
    pin: &Pin,
    now_ms: i64,
    live_supervisor_start: Option<&str>,
    live_child_start: Option<&str>,
) -> Result<(), Stale> {
    if now_ms >= pin.deadline_ms {
        return Err(Stale::Expired);
    }
    if live_supervisor_start != Some(pin.supervisor_start.as_str()) {
        return Err(Stale::WindowGone);
    }
    let r = registry::read(state_dir, pin.supervisor_pid, &pin.supervisor_start).ok_or(Stale::WindowGone)?;
    if r.address != pin.address {
        return Err(Stale::Moved("address"));
    }
    if r.provider != pin.provider {
        return Err(Stale::Moved("provider"));
    }
    if r.child_pid != pin.child_pid || r.child_start != pin.child_start {
        return Err(Stale::Moved("child process"));
    }
    if r.conversation_id != pin.conversation_id {
        return Err(Stale::Moved("conversation"));
    }
    if let Some(binding) = pin.binding_id.strip_prefix(crate::guarded_clear::PREFIX) {
        if r.binding_id != binding || crate::guarded_clear::admitted(state_dir, pin, &r).is_none() {
            return Err(Stale::Moved("clear preconditions"));
        }
    } else if r.binding_id != pin.binding_id {
        return Err(Stale::Moved("binding"));
    }
    if pin.child_pid.is_some() && live_child_start != pin.child_start.as_deref() {
        return Err(Stale::ChildReplaced);
    }
    Ok(())
}

/// Whether the process at the far end of a connected socket is the child that was pinned. Both the pid
/// and the kernel start time must agree: a peer that reused the pid is not the pinned child.
pub fn peer_is_pinned_child(pin: &Pin, peer_pid: u32, peer_start: &str) -> bool {
    pin.child_pid == Some(peer_pid) && pin.child_start.as_deref() == Some(peer_start)
}

/// Publish `bytes` as `dir/name` unless a live request already holds it. The check and the write
/// happen under one lock on the directory, so two senders that both found the slot empty cannot both
/// write: one gets `Error::Busy`. "Live" is a request whose `epoch` (ms) is within `max_age_ms` of
/// `now_ms`; an older or unreadable file is a husk and is replaced.
///
/// SERIALISES PINNED SENDERS ONLY: a legacy sender writes `<pid>` by plain rename and never takes
/// this lock, which is why pinned requests live under their own name.
pub fn publish_exclusive(dir: &Path, name: &str, bytes: &[u8], now_ms: i64, max_age_ms: i64) -> Result<(), Error> {
    std::fs::create_dir_all(dir)?;
    crate::store::with_lock(dir, || publish_exclusive_locked(dir, name, bytes, now_ms, max_age_ms))?
}

pub(crate) fn publish_exclusive_locked(dir: &Path, name: &str, bytes: &[u8], now_ms: i64, max_age_ms: i64) -> Result<(), Error> {
    let target = dir.join(name);
    if let Ok(existing) = std::fs::read(&target) {
        let epoch = serde_json::from_slice::<serde_json::Value>(&existing)
            .ok()
            .and_then(|v| v.get("epoch").and_then(serde_json::Value::as_i64));
        if epoch.is_some_and(|e| now_ms.saturating_sub(e) <= max_age_ms) {
            return Err(Error::Busy);
        }
    }
    write_private_atomic(&target, bytes, false)
}

/// Unlink `dir/name` only if it still holds the request the caller read (`expected`) and that
/// request has not begun writing (`store::begin_write` leaves a marker beside the slot). The check and
/// the unlink happen under the directory lock `publish_exclusive` takes, so a pinned sender cannot
/// publish into the slot between them; JSON values are compared, so key order does not matter.
/// False for a missing, replaced, unreadable or already-writing request and for an unlink that
/// failed: only a real unlink counts as removed.
///
/// SERIALISES AGAINST PINNED SENDERS ONLY, like `publish_exclusive`: a legacy plain sender renames
/// into place without the lock, so a plain slot replaced in the instant between compare and unlink
/// is still lost (a window the plain path has always had).
pub fn remove_if_same(dir: &Path, name: &str, expected: &[u8]) -> bool {
    crate::store::with_lock(dir, || remove_if_same_locked(dir, name, expected)).unwrap_or(false)
}

pub(crate) fn remove_if_same_locked(dir: &Path, name: &str, expected: &[u8]) -> bool {
    let target = dir.join(name);
    let (Ok(now), Ok(want)) = (std::fs::read(&target), serde_json::from_slice::<serde_json::Value>(expected)) else {
        return false;
    };
    if crate::store::marker_id(dir, name).is_some_and(|m| Some(m) == crate::store::identity(expected)) {
        return false;
    }
    // The CLI takes back the bytes it built, which carry no boot stamp; the slot holds them stamped.
    serde_json::from_slice::<serde_json::Value>(&now).is_ok_and(|mut have| {
        if want.get("boot").is_none() {
            if let Some(o) = have.as_object_mut() {
                o.remove("boot");
            }
        }
        have == want
    }) && std::fs::remove_file(&target).is_ok()
}
