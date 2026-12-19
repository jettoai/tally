//! The newest write under `<transcript stem>/subagents/`: the evidence a session is waiting on
//! dispatched work (an Agent tool package, a team member, a Workflow fan-out). Behind
//! TallyCLI/SessionQuiet.swift, which turns it into "this session is not quiet".
//!
//! BLACKLIST, NOT WHITELIST, on purpose. Claude Code writes `model-calls/calls.jsonl.record`
//! (a per-model-call log) into this tree while the main transcript sits idle, so counting it pinned
//! idle sessions busy forever (jettoai/tally#28). Everything else is still counted: the tree holds
//! agent transcripts, their `.meta.json` sidecars and workflow journals, and a shape we have not
//! seen yet is more safely read as work than as silence. A wrong "busy" only delays a relaunch
//! (the old symptom); a wrong "quiet" would restart a session while its subagents are working.
//! Only regular files count: a directory's mtime moves when entries are created or removed, not
//! when a descendant is appended to, so it says nothing about work in progress.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// The tree Claude Code keeps its model-call records in; skipped whole.
const IGNORED_DIR: &str = "model-calls";

/// The newest mtime strictly after `since` among the regular files under the transcript's
/// `subagents/` tree, or None when there is no such file. Unreadable entries are skipped, and
/// symlinks are neither followed nor counted. Every call reads mtimes afresh.
pub fn newest_subagent_write(transcript: &Path, since: SystemTime) -> Option<SystemTime> {
    let mut newest = None;
    walk(&transcript.with_extension("").join("subagents"), since, &mut newest);
    newest
}

fn walk(dir: &Path, since: SystemTime, newest: &mut Option<SystemTime>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        // Hidden entries were never counted (the Swift walk skipped them).
        if name.starts_with('.') {
            continue;
        }
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() {
            if name != IGNORED_DIR {
                walk(&entry.path(), since, newest);
            }
        } else if kind.is_file() {
            let Ok(modified) = entry.metadata().and_then(|m| m.modified()) else { continue };
            if modified > since && newest.map_or(true, |n| modified > n) {
                *newest = Some(modified);
            }
        }
    }
}

/// What a pin move may be released by (jettoai/tally#28): the newest write that is plainly an agent's work
/// and the newest one that is not, both strictly after `since`.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct WritesByClass {
    /// Agent work: `agent-*.jsonl`, `agent-*.meta.json`, or anything under a `workflows/` directory
    /// (the shapes SessionQuiet.swift's 2026-08-02 census found).
    pub work: Option<SystemTime>,
    /// Any other file, with its path relative to `subagents/` (a writer nobody has classified yet).
    pub other: Option<(SystemTime, PathBuf)>,
}

/// `newest_subagent_write`, split by what wrote it: the same walk, the same `model-calls/` and hidden-file skips.
/// None when the walk could not read part of the tree (anything but a missing directory or a file that vanished):
/// "no agent work was written" is then unknown, and a caller releasing a move on it must keep its prior verdict.
pub fn newest_writes_by_class(transcript: &Path, since: SystemTime) -> Option<WritesByClass> {
    let root = transcript.with_extension("").join("subagents");
    let mut out = WritesByClass::default();
    walk_classed(&root, Path::new(""), since, false, &mut out).then_some(out)
}

fn is_agent_file(name: &str) -> bool {
    name.starts_with("agent-") && (name.ends_with(".jsonl") || name.ends_with(".meta.json"))
}

/// False when any read failed other than "gone" (a directory or file that vanished mid-walk is not unknown, it is
/// not there); the caller drops `out` then.
fn walk_classed(dir: &Path, rel: &Path, since: SystemTime, in_workflows: bool, out: &mut WritesByClass) -> bool {
    let entries = match fs::read_dir(dir) {
        Ok(e) => e,
        Err(e) => return e.kind() == std::io::ErrorKind::NotFound,
    };
    for entry in entries {
        let Ok(entry) = entry else { return false };
        let name = entry.file_name();
        let name = name.to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        let Ok(kind) = entry.file_type() else { return false };
        if kind.is_dir() {
            if name != IGNORED_DIR
                && !walk_classed(&entry.path(), &rel.join(&name), since, in_workflows || name == "workflows", out)
            {
                return false;
            }
        } else if kind.is_file() {
            let modified = match entry.metadata().and_then(|m| m.modified()) {
                Ok(m) => m,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => return false,
            };
            if modified <= since {
                continue;
            }
            if in_workflows || is_agent_file(&name) {
                if out.work.map_or(true, |w| modified > w) {
                    out.work = Some(modified);
                }
            } else if out.other.as_ref().map_or(true, |(t, _)| modified > *t) {
                out.other = Some((modified, rel.join(&name)));
            }
        }
    }
    true
}

/// What the supervisor read, each as a fact; every one must hold for an empty census to release a pin move
/// that the file-mtime reading is holding (`SessionQuiet.subagentsWriting`).
#[derive(Debug, Clone, Copy)]
pub struct CensusOverride {
    /// A roster exists, Claude Code can vouch for its count, and this child wrote it.
    pub census_current: bool,
    /// Subagents the roster names as working.
    pub live: usize,
    /// Background tasks the last roll call counted; None when no roll call has.
    pub background: Option<u32>,
    /// When the Stop roll call behind `background` was taken and when the turn ended, in seconds since the epoch.
    pub census_updated_at: f64,
    pub boundary: f64,
    /// The transcript says the turn is over, and no tool call is still open.
    pub turn_ended: bool,
    pub tool_call_open: bool,
    /// Newest agent-work write after the boundary, in seconds since the epoch.
    pub newest_work_write_after_boundary: Option<f64>,
}

/// The one rule an auto turn-boundary move already stands on (a current census naming nobody, covering this
/// turn's boundary, plus a transcript that says the turn is over), and one it does not have: no agent work was
/// written after the boundary. The roster is whole seconds, the boundary is not, so it covers the boundary
/// when written within the boundary's own second (`rosterCoversBoundary`, TurnBoundaryMove.swift).
pub fn census_releases_move(f: &CensusOverride) -> bool {
    f.census_current
        && f.live == 0
        && f.background == Some(0)
        && f.census_updated_at >= f.boundary.floor()
        && f.turn_ended
        && !f.tool_call_open
        && f.newest_work_write_after_boundary.is_none()
}
