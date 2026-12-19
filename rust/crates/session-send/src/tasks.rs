//! One window's list of background tasks, `<supervisor pid>.background-v1` in the state directory.
//!
//! The supervisor that judges the window writes it (Claude: its roster; Codex: the rollout's subagent
//! activity); `tally session list --json` reads it back as `backgroundTasks`. First line names the
//! owner (the supervisor's kernel start time, as `progress.rs` does); the second is the whole list:
//! `{"tasks":[..]|null,"total":n}`. `null` is "the judge cannot say" (never an empty list), at most
//! `MAX_ROWS` rows are kept (newest first) with `total` the real count. A file that is another
//! supervisor's, or cannot be read, reads as absent.

use crate::{owned_sidecar_bytes, progress, read_owned_sidecar, write_private_atomic};
use serde::{Deserialize, Serialize};
use std::io;
use std::path::{Path, PathBuf};

pub const SUFFIX: &str = ".background-v1";
pub const MAX_ROWS: usize = 8;

/// The turn a task was started in. `seq` is that turn's number in the window's ledger
/// (`progress.rs`), filled in when read; None until the ledger has the turn.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ParentTurn {
    pub conversation_id: String,
    pub turn_id: String,
    #[serde(default)]
    pub seq: Option<u32>,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TaskRow {
    pub id: String,
    /// `subagent`, `shell`, `monitor`, `other` (Claude) or `codex_agent`.
    pub kind: String,
    pub started_at: String,
    /// The subagent task that started this one, when known.
    pub parent: Option<String>,
    pub parent_turn: Option<ParentTurn>,
}

/// What a reader gets: the newest rows and how many tasks there are in all.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Listed {
    #[serde(rename = "tasks")]
    pub rows: Vec<TaskRow>,
    pub total: u32,
}

#[derive(Serialize, Deserialize)]
struct Body {
    tasks: Option<Vec<TaskRow>>,
    total: u32,
}

pub fn path(dir: &Path, supervisor_pid: u32) -> PathBuf {
    dir.join(format!("{supervisor_pid}{SUFFIX}"))
}

pub fn clear(dir: &Path, supervisor_pid: u32) {
    let _ = std::fs::remove_file(path(dir, supervisor_pid));
}

/// Epoch seconds as `2026-12-07T10:00:00.000Z` (the form the ledger's `endedAt` has).
pub fn iso8601(secs: f64) -> String {
    let ms = (secs * 1000.0).round() as i64;
    let tm = tally_agent_census::registry::utc(ms.div_euclid(1000));
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec,
        ms.rem_euclid(1000)
    )
}

/// Brings the file in step with `tasks` (None: the judge cannot say) and writes only when the
/// content changed, so it can be called every tick. Ok(true) means the file was replaced.
pub fn publish(dir: &Path, supervisor_pid: u32, owner: &str, tasks: Option<Vec<TaskRow>>) -> io::Result<bool> {
    let body = tasks.map_or(Body { tasks: None, total: 0 }, |mut rows| {
        rows.sort_by(|a, b| b.started_at.cmp(&a.started_at).then_with(|| a.id.cmp(&b.id)));
        let total = rows.len() as u32;
        rows.truncate(MAX_ROWS);
        Body { tasks: Some(rows), total }
    });
    let bytes = owned_sidecar_bytes(owner, &body)?;
    let file = path(dir, supervisor_pid);
    if std::fs::read(&file).is_ok_and(|old| old == bytes) {
        return Ok(false);
    }
    write_private_atomic(&file, &bytes, false).map_err(|e| io::Error::other(format!("{e:?}")))?;
    Ok(true)
}

/// Outer None: no file for this supervisor. Inner None: the judge could not say. Rows carry the
/// ledger's turn number where the ledger has the turn.
pub fn read(dir: &Path, supervisor_pid: u32, owner: &str) -> Option<Option<Listed>> {
    let body: Body = read_owned_sidecar(&path(dir, supervisor_pid), owner)?;
    let Some(mut rows) = body.tasks else { return Some(None) };
    let ledger = progress::entries(dir, supervisor_pid, owner).unwrap_or_default();
    for t in rows.iter_mut().filter_map(|r| r.parent_turn.as_mut()) {
        t.seq = ledger.iter().find(|e| e.conversation_id == t.conversation_id && e.turn_id == t.turn_id).map(|e| e.seq);
    }
    Some(Some(Listed { rows, total: body.total }))
}
