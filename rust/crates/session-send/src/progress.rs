//! One window's ledger of ended turns, `<supervisor pid>.turn-progress-v1` in the state directory.
//!
//! Append-only JSON lines: a header naming the supervisor that owns it (its kernel start time), then
//! one line per ended turn, numbered 1, 2, 3... in the order they were first seen. The file is the
//! only memory: a restart, an exec update or a replayed transcript reads it back and counts nothing
//! twice, because a turn is identified by (conversation id, prompt id), never by position.
//!
//! No ended turn means no file and no write. A file that cannot be read back (a bad line in the
//! middle, a number out of order) answers "unknown" to readers and is never repaired or restarted
//! from zero; only an incomplete last line (a write cut short) is dropped, and the next append
//! removes it first. A file whose owner is another supervisor (a reused pid) is a dead window's.

use claude_state::NativeTurnEnd;
use serde::{Deserialize, Serialize};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

pub const SUFFIX: &str = ".turn-progress-v1";
const CODEX_ROLLOUT: &str = "codex_rollout";
const UNKNOWN: &str = "unknown";

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Header {
    owner: String,
}

/// One ended turn, as the ledger holds it and as `lastTurn` in `tally session list --json` prints it;
/// `seq` of the last one is how many this supervisor has seen end.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub seq: u32,
    pub conversation_id: String,
    pub turn_id: String,
    pub ended_at: String,
    pub outcome: String,
    #[serde(default = "claude_transcript")]
    pub source: String,
}

fn claude_transcript() -> String {
    "claude_transcript".into()
}

pub fn path(dir: &Path, supervisor_pid: u32) -> PathBuf {
    dir.join(format!("{supervisor_pid}{SUFFIX}"))
}

enum Loaded {
    Absent,
    /// Written by another supervisor that held this pid.
    Foreign,
    Unreadable,
    /// `keep` is the byte length of the complete lines; anything after it is a cut-short write.
    Ok { entries: Vec<Entry>, keep: usize },
}

fn load(file: &Path, owner: &str) -> Loaded {
    let bytes = match std::fs::read(file) {
        Ok(b) => b,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Loaded::Absent,
        Err(_) => return Loaded::Unreadable,
    };
    let keep = bytes.iter().rposition(|&b| b == b'\n').map_or(0, |i| i + 1);
    let mut lines = bytes[..keep].split(|&b| b == b'\n').filter(|l| !l.is_empty());
    let Some(first) = lines.next() else { return Loaded::Ok { entries: vec![], keep: 0 } };
    match serde_json::from_slice::<Header>(first) {
        Ok(h) if h.owner != owner => return Loaded::Foreign,
        Ok(_) => {}
        Err(_) => return Loaded::Unreadable,
    }
    let mut entries: Vec<Entry> = vec![];
    for line in lines {
        match serde_json::from_slice::<Entry>(line) {
            Ok(e) if e.seq as usize == entries.len() + 1 => entries.push(e),
            // A Codex correction: the same turn again under its own seq. Only the outcome changes.
            Ok(e) if e.source == CODEX_ROLLOUT && (1..=entries.len()).contains(&(e.seq as usize)) => {
                let held = &mut entries[e.seq as usize - 1];
                if held.source != CODEX_ROLLOUT || (&held.conversation_id, &held.turn_id) != (&e.conversation_id, &e.turn_id) {
                    return Loaded::Unreadable;
                }
                held.outcome = e.outcome;
            }
            _ => return Loaded::Unreadable,
        }
    }
    Loaded::Ok { entries, keep }
}

/// What a reader gets of the ledger: how many turns this supervisor has seen end, and the one that
/// ended last by its own clock (a replay can write an older turn after a newer one; that turn still
/// counts, it just is not the last).
#[derive(Debug, PartialEq, Eq)]
pub struct Progress {
    pub turns_completed: u32,
    pub last_turn: Entry,
}

/// Every entry, in seq order; None under the same conditions as `read`.
pub fn entries(dir: &Path, supervisor_pid: u32, owner: &str) -> Option<Vec<Entry>> {
    match load(&path(dir, supervisor_pid), owner) {
        Loaded::Ok { entries, .. } => Some(entries),
        _ => None,
    }
}

/// None when the ledger is absent (nothing has ended yet), belongs to another supervisor, or cannot
/// be read back. With no readable `ended_at` anywhere, the last written entry stands in.
pub fn read(dir: &Path, supervisor_pid: u32, owner: &str) -> Option<Progress> {
    let entries = entries(dir, supervisor_pid, owner)?;
    let last_turn = entries
        .iter()
        .filter_map(|e| claude_state::parse_timestamp(&e.ended_at).filter(|t| t.is_finite()).map(|t| (t, e)))
        .max_by(|(a, x), (b, y)| a.total_cmp(b).then(x.seq.cmp(&y.seq)))
        .map(|(_, e)| e)
        .or(entries.last())?
        .clone();
    Some(Progress { turns_completed: entries.len() as u32, last_turn })
}

/// Records the ends not already in the ledger, in one append. Ok means everything in `ends` is now
/// on disk (written now or before); an error leaves the ledger as it was, so the caller keeps them
/// and tries again.
pub fn commit(dir: &Path, supervisor_pid: u32, owner: &str, ends: &[NativeTurnEnd]) -> io::Result<()> {
    append(dir, supervisor_pid, owner, ends, false)
}

/// `commit` for a Codex window (rows say `codex_rollout`). A turn whose ends disagree, within the
/// batch or against what the ledger holds, is `unknown`: the first sight of the disagreement appends
/// a line with the same key and the same seq, and readers keep the first line's seq and end time.
/// A later replay of either end appends nothing.
pub fn commit_codex(dir: &Path, supervisor_pid: u32, owner: &str, ends: &[NativeTurnEnd]) -> io::Result<()> {
    let mut merged: Vec<NativeTurnEnd> = vec![];
    for e in ends {
        match merged.iter_mut().find(|m| m.conversation_id == e.conversation_id && m.turn_id == e.turn_id) {
            Some(m) if m.outcome != e.outcome => m.outcome = UNKNOWN.into(),
            Some(_) => {}
            None => merged.push(e.clone()),
        }
    }
    append(dir, supervisor_pid, owner, &merged, true)
}

/// Whether a clear of the window's state files keeps the ledger: at an image's start (the file says
/// whose it is, a stranger's is never read), and when the window goes on in another image or under
/// the same provider. A real exit or a reopen as another provider removes it.
pub fn retain_on_clear(image_start: bool, handoff: bool, update: bool, reopen: Option<&str>, provider: &str) -> bool {
    image_start || handoff || update || reopen == Some(provider)
}

/// A window of `provider` ends (or execs into `reopen`): removes its ledger unless `retain_on_clear`
/// keeps it. The same pid and start carry over a provider reopen, and a Codex image start keeps the
/// ledger, so this is the only moment a Claude window's turns can be kept out of the Codex one.
pub fn clear_on_exit(dir: &Path, supervisor_pid: u32, reopen: Option<&str>, provider: &str) {
    if !retain_on_clear(false, false, false, reopen, provider) {
        let _ = std::fs::remove_file(path(dir, supervisor_pid));
        crate::seen::clear(dir, supervisor_pid);
        crate::tasks::clear(dir, supervisor_pid);
        crate::lineage::clear(dir, supervisor_pid);
    }
}

fn append(dir: &Path, supervisor_pid: u32, owner: &str, ends: &[NativeTurnEnd], codex: bool) -> io::Result<()> {
    if ends.is_empty() {
        return Ok(());
    }
    let file = path(dir, supervisor_pid);
    let (mut entries, keep) = match load(&file, owner) {
        Loaded::Unreadable => return Err(io::Error::new(io::ErrorKind::InvalidData, "turn ledger unreadable")),
        Loaded::Ok { entries, keep } => (entries, keep),
        Loaded::Absent | Loaded::Foreign => (vec![], 0),
    };
    let mut lines: Vec<Entry> = vec![];
    for end in ends {
        match entries.iter().position(|e| e.conversation_id == end.conversation_id && e.turn_id == end.turn_id) {
            None => {
                let entry = Entry {
                    seq: entries.len() as u32 + 1,
                    conversation_id: end.conversation_id.clone(),
                    turn_id: end.turn_id.clone(),
                    ended_at: end.at.clone(),
                    outcome: end.outcome.clone(),
                    source: if codex { CODEX_ROLLOUT.into() } else { claude_transcript() },
                };
                lines.push(entry.clone());
                entries.push(entry);
            }
            Some(i) if codex && entries[i].source == CODEX_ROLLOUT && entries[i].outcome != UNKNOWN && entries[i].outcome != end.outcome => {
                entries[i].outcome = UNKNOWN.into();
                lines.push(entries[i].clone());
            }
            Some(_) => {}
        }
    }
    if lines.is_empty() {
        return Ok(());
    }
    let mut out = vec![];
    if keep == 0 {
        serde_json::to_writer(&mut out, &Header { owner: owner.to_string() })?;
        out.push(b'\n');
    }
    for e in &lines {
        serde_json::to_writer(&mut out, e)?;
        out.push(b'\n');
    }
    let mut f = std::fs::OpenOptions::new().create(true).write(true).truncate(keep == 0).open(&file)?;
    f.set_len(keep as u64)?;
    io::Seek::seek(&mut f, io::SeekFrom::End(0))?;
    f.write_all(&out)
}
