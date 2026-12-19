//! What a SessionStart report says about WHICH file holds the conversation, checked against what this
//! spawn knows: the full id, the account's config home, the project folder, the cwd, and the file
//! itself (a plain readable file whose own main-chain records carry that id). The transcript is
//! written after the hook runs, so a file that is not there yet, or has no main-chain record yet, is
//! `Pending` (look again), never a refusal and never a reason to make one.

use crate::start_mode::is_transcript_id;
use serde_json::Value;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Component, Path};

/// How much of the file's start and end is read to find a main-chain record.
const SCAN: u64 = 64 * 1024;

#[derive(Debug, PartialEq, Eq, Clone)]
pub enum FileState {
    /// Not there yet, or there but its main chain does not name the id yet (empty, half a line, only
    /// another conversation's history).
    Pending,
    /// A plain readable file that names the id, with the identity the kernel gives it (device, inode).
    Readable { dev: u64, ino: u64 },
    /// A symlink, a directory, a pipe, something unreadable, or a project folder that leads outside
    /// the account's `projects` root: never a transcript.
    Bad(&'static str),
}

#[derive(Debug, PartialEq, Eq, Clone)]
pub struct Check {
    /// A whole id of the shape Claude Code uses.
    pub id_ok: bool,
    /// Absolute, named `<id>.jsonl`, in one project folder directly under `<config home>/projects`.
    pub path_ok: bool,
    /// The cwd the hook reports is the folder this spawn started in.
    pub cwd_ok: bool,
    pub file: FileState,
}

impl Check {
    pub fn accepts(&self) -> bool {
        self.id_ok && self.path_ok && self.cwd_ok && !matches!(self.file, FileState::Bad(_))
    }
}

fn same_dir(a: &Path, b: &Path) -> bool {
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(x), Ok(y)) => x == y,
        _ => a == b,
    }
}

pub fn id_ok(session_id: &str) -> bool {
    is_transcript_id(session_id) && session_id.len() >= 32
}

/// The path half of the check: nothing is read from disk but directory names.
pub fn path_ok(session_id: &str, transcript_path: &str, config_home: &Path) -> bool {
    let path = Path::new(transcript_path);
    let named = path.file_name().and_then(|n| n.to_str()) == Some(&format!("{session_id}.jsonl"));
    let plain = path.components().all(|c| !matches!(c, Component::ParentDir));
    let project = path.parent();
    let under_home = project.and_then(Path::parent).is_some_and(|projects| projects.file_name().is_some_and(|n| n == "projects") && projects.parent().is_some_and(|h| same_dir(h, config_home)));
    id_ok(session_id) && path.is_absolute() && plain && named && under_home && project.and_then(Path::file_name).is_some()
}

/// Whether a main-chain record (top level, not a sidechain) of these lines names `id`. Records nested
/// under `forkedFrom` and a sidechain's records are the parent's or a helper's, never this file's own.
fn names(chunk: &[u8], id: &str) -> bool {
    String::from_utf8_lossy(chunk).lines().any(|l| serde_json::from_str::<Value>(l).is_ok_and(|v| v["isSidechain"] != true && v["sessionId"].as_str() == Some(id)))
}

fn main_chain_names(file: &mut std::fs::File, len: u64, id: &str) -> bool {
    let mut head = vec![0u8; SCAN.min(len) as usize];
    if file.read_exact(&mut head).is_err() {
        return false;
    }
    // a line cut by the read limit is not a record yet
    let whole = head.iter().rposition(|b| *b == b'\n').map_or(0, |i| i + 1);
    if names(&head[..whole], id) {
        return true;
    }
    if len <= SCAN {
        return false;
    }
    let mut tail = vec![0u8; SCAN as usize];
    // the first line of the tail is cut at its start; a cut line does not parse and is skipped
    file.seek(SeekFrom::End(-(SCAN as i64))).and_then(|_| file.read_exact(&mut tail)).is_ok() && names(&tail, id)
}

/// The file's state, judged from disk now. Called again before anything is stopped, so a file that was
/// replaced or turned into something else since it was adopted shows as a different identity.
pub fn file_state(session_id: &str, transcript_path: &str, config_home: &Path) -> FileState {
    if !path_ok(session_id, transcript_path, config_home) {
        return FileState::Bad("path");
    }
    let path = Path::new(transcript_path);
    let project = path.parent().expect("path_ok has a parent");
    match (std::fs::canonicalize(project), std::fs::canonicalize(config_home.join("projects"))) {
        (Ok(p), Ok(root)) if p.parent() == Some(root.as_path()) => {}
        (Err(e), _) if e.kind() == std::io::ErrorKind::NotFound => return FileState::Pending,
        _ => return FileState::Bad("outside_projects"),
    }
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => FileState::Pending,
        Err(_) => FileState::Bad("unreadable"),
        Ok(m) if m.file_type().is_symlink() => FileState::Bad("symlink"),
        Ok(m) if !m.is_file() => FileState::Bad("not_a_file"),
        Ok(m) => {
            use std::os::unix::fs::MetadataExt;
            let Ok(mut file) = std::fs::File::open(path) else { return FileState::Bad("unreadable") };
            // the file just opened must be the one just inspected, or it was swapped in between
            let Some(o) = file.metadata().ok().filter(|o| (o.dev(), o.ino()) == (m.dev(), m.ino())) else { return FileState::Bad("replaced") };
            if main_chain_names(&mut file, o.len(), session_id) { FileState::Readable { dev: m.dev(), ino: m.ino() } } else { FileState::Pending }
        }
    }
}

pub fn check(session_id: &str, transcript_path: &str, cwd: &str, spawn_cwd: &Path, config_home: &Path) -> Check {
    let cwd_ok = Path::new(cwd).is_absolute() && same_dir(Path::new(cwd), spawn_cwd);
    Check { id_ok: id_ok(session_id), path_ok: path_ok(session_id, transcript_path, config_home), cwd_ok, file: file_state(session_id, transcript_path, config_home) }
}
