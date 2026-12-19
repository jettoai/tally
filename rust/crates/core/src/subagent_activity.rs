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
use std::path::Path;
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
