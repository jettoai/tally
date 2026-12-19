//! What a person has looked at, per window: `<supervisor pid>.seen-v1` beside the turn ledger.
//!
//! Two marks that only ever go up. `seen` is the turn count the person had in front of them when they
//! last looked (a card jump, an attach). `consumed` holds the (conversation id, prompt id) of turns a
//! `--wait` handed to its caller; keys rather than numbers, because the wait can end before the
//! supervisor has written the turn into the ledger, and a key finds its number once it has.
//!
//! Every write takes the lock, reads what is there, merges (max of `seen`, union of keys) and renames
//! a new file in, so two writers can never move a mark backwards. A file that cannot be read back, or
//! belongs to another supervisor (a reused pid), reads as no marks: the worst that costs is a window
//! showing "done, unseen" when it need not.

use crate::{private_options, progress, write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const SUFFIX: &str = ".seen-v1";
const KEEP_KEYS: usize = 32;

#[derive(Serialize, Deserialize)]
struct Header {
    owner: String,
}

#[derive(Serialize, Deserialize, Default, Clone, Debug, PartialEq, Eq)]
pub struct Marks {
    pub seen: u32,
    /// (conversation id, prompt id), oldest first.
    pub consumed: Vec<(String, String)>,
}

pub fn path(dir: &Path, supervisor_pid: u32) -> PathBuf {
    dir.join(format!("{supervisor_pid}{SUFFIX}"))
}

pub fn lock_path(dir: &Path, supervisor_pid: u32) -> PathBuf {
    dir.join(format!("{supervisor_pid}{SUFFIX}.lock"))
}

pub fn read(dir: &Path, supervisor_pid: u32, owner: &str) -> Marks {
    let Ok(text) = std::fs::read_to_string(path(dir, supervisor_pid)) else { return Marks::default() };
    let mut lines = text.lines();
    let mine = lines.next().and_then(|l| serde_json::from_str::<Header>(l).ok()).is_some_and(|h| h.owner == owner);
    if !mine {
        return Marks::default();
    }
    lines.next().and_then(|l| serde_json::from_str(l).ok()).unwrap_or_default()
}

fn update(dir: &Path, supervisor_pid: u32, owner: &str, merge: impl FnOnce(&mut Marks)) -> Result<(), Error> {
    let lock = private_options().create(true).truncate(false).write(true).open(lock_path(dir, supervisor_pid))?;
    lock.lock()?;
    let mut marks = read(dir, supervisor_pid, owner);
    merge(&mut marks);
    let body = format!("{}\n{}\n", serde_json::to_string(&Header { owner: owner.into() }).unwrap(), serde_json::to_string(&marks).unwrap());
    write_private_atomic(&path(dir, supervisor_pid), body.as_bytes(), false)
}

/// `seen` goes to `turns` unless it is already further.
pub fn merge_seen(dir: &Path, supervisor_pid: u32, owner: &str, turns: u32) -> Result<(), Error> {
    update(dir, supervisor_pid, owner, |m| m.seen = m.seen.max(turns))
}

/// The person looked at the window: `seen` moves to the ledger's count now. None, and nothing written,
/// when the ledger has no readable count (no turn has ended, so there is nothing to have seen).
pub fn mark_seen(dir: &Path, supervisor_pid: u32, owner: &str) -> Result<Option<u32>, Error> {
    let Some(p) = progress::read(dir, supervisor_pid, owner) else { return Ok(None) };
    merge_seen(dir, supervisor_pid, owner, p.turns_completed).map(|()| Some(p.turns_completed))
}

/// A `--wait` ended in `state` on this turn. Only `completed` is a hand-over; an interrupted, failed or
/// timed-out wait delivered nothing. True when the key was written.
pub fn mark_consumed(dir: &Path, supervisor_pid: u32, owner: &str, conversation_id: &str, turn_id: &str, state: &str) -> Result<bool, Error> {
    if state != "completed" {
        return Ok(false);
    }
    let key = (conversation_id.to_string(), turn_id.to_string());
    update(dir, supervisor_pid, owner, |m| {
        m.consumed.retain(|k| *k != key);
        m.consumed.push(key);
        let extra = m.consumed.len().saturating_sub(KEEP_KEYS);
        m.consumed.drain(..extra);
    })?;
    Ok(true)
}

/// The highest ledger number among the consumed keys; keys the ledger does not hold yet count for nothing.
pub fn consumed_seq(marks: &Marks, entries: &[progress::Entry]) -> u32 {
    entries.iter().filter(|e| marks.consumed.iter().any(|(c, t)| *c == e.conversation_id && *t == e.turn_id)).map(|e| e.seq).max().unwrap_or(0)
}

pub struct UnseenFacts<'a> {
    pub turns_completed: Option<u32>,
    pub seen: u32,
    pub consumed: u32,
    pub state: Option<&'a str>,
}

/// A turn ended that nobody looked at or took, and the window is at rest. A blocked window is asking
/// for someone, not done; an unknown count is unknown, never 0.
pub fn done_unseen(f: &UnseenFacts) -> bool {
    f.turns_completed.is_some_and(|n| n > f.seen.max(f.consumed)) && matches!(f.state, Some("idle" | "sleeping"))
}

pub fn clear(dir: &Path, supervisor_pid: u32) {
    let _ = std::fs::remove_file(path(dir, supervisor_pid));
    let _ = std::fs::remove_file(lock_path(dir, supervisor_pid));
}

/// What one window's ledger and marks say, read once for the window they were written for (supervisor
/// pid and start both match; a reused pid reads as nothing). The one place `doneUnseen` is decided for
/// both `session list --json` and the Sessions panel.
#[derive(Debug, Default)]
pub struct Ledger {
    pub progress: Option<progress::Progress>,
    /// Marks only where the ledger holds a count to compare them with.
    pub seen: Option<u32>,
    pub consumed: Option<u32>,
}

impl Ledger {
    pub fn read(dir: &Path, provider: Option<&str>, supervisor_pid: Option<u32>, supervisor_start: Option<&str>) -> Ledger {
        let (Some("claude" | "codex"), Some(pid), Some(start)) = (provider, supervisor_pid, supervisor_start) else { return Ledger::default() };
        let Some(progress) = progress::read(dir, pid, start) else { return Ledger::default() };
        let marks = read(dir, pid, start);
        let taken = if marks.consumed.is_empty() { 0 } else { progress::entries(dir, pid, start).map_or(0, |e| consumed_seq(&marks, &e)) };
        Ledger { progress: Some(progress), seen: Some(marks.seen), consumed: Some(taken) }
    }

    pub fn done_unseen(&self, state: Option<&str>) -> bool {
        let turns_completed = self.progress.as_ref().map(|p| p.turns_completed);
        done_unseen(&UnseenFacts { turns_completed, seen: self.seen.unwrap_or(0), consumed: self.consumed.unwrap_or(0), state })
    }
}
