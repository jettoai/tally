//! Which conversation each herdr Core pane ran, kept so the same pane can be given it back after a
//! reboot (`~/.tally/restore`, outside the supervisor-state sweep that deletes a dead pid's files).
//!
//! One file per pane, keyed by what herdr keeps across a restart of the Mac: the core's permanent id,
//! the terminal address and its creation time (`pane_key`). Never keyed by directory: two panes in
//! one directory each hold their own conversation, and a directory pointer has one slot. A record is
//! written only for a pane whose terminal was shown to be this supervisor's (`Native::core_bound`),
//! and only when something replayable changed (first binding, `/clear`, fork, account); a window that
//! ends on its own retires it. A new boot never drops another pane's record from an older boot.
//! Nothing that could hold a credential goes in: the arguments are the allow-listed model and effort.
//!
//! Blind spot: herdr TUI panes and tmux panes have no key that survives a reboot yet (a Tally-made
//! pane UUID in the pane's relaunch argv is a later step), so they get no record here.

use crate::host::{self, HostKind, Native};
use crate::recovery::{axes, held_except, launch_file, plain, resume_conflict, Conflict, Proc};
use crate::{write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const MAX_PANES: usize = 64;

pub fn dir(home: &Path) -> PathBuf {
    home.join(".tally").join("restore")
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub version: u32,
    pub pane: String,
    pub socket: String,
    pub terminal: String,
    pub boot: String,
    /// Canonical directory the window ran in.
    pub cwd: String,
    pub provider: String,
    pub conversation: String,
    /// Which account ran it: a hint for the account choice, never a credential.
    pub account: String,
    pub args: Vec<String>,
    /// The supervisor that wrote it, so only that supervisor's exit retires it.
    pub supervisor: Proc,
    #[serde(default)]
    pub updated_ms: u64,
}

pub struct Window<'a> {
    pub provider: &'a str,
    pub conversation: &'a str,
    pub account: &'a str,
    pub supervisor_pid: u32,
    pub supervisor_start: &'a str,
}

/// The pane's identity across a reboot; None unless the terminal was bound to its supervisor.
pub fn pane_key(n: &Native) -> Option<String> {
    let (id, terminal, created) = (n.core_id.as_deref()?, n.terminal.as_deref()?, n.created_ms?);
    (n.kind == HostKind::HerdrCore).then(|| key(id, terminal, created)).flatten()
}

fn key(core_id: &str, terminal: &str, created_ms: u64) -> Option<String> {
    let key = format!("core.{core_id}.{terminal}.{created_ms}");
    key.split('.').skip(1).all(plain).then_some(key)
}

fn file(dir: &Path, pane: &str) -> PathBuf {
    dir.join(format!("{pane}.json"))
}

fn load(dir: &Path, pane: &str) -> Option<Entry> {
    let e: Entry = serde_json::from_slice(&std::fs::read(file(dir, pane)).ok()?).ok()?;
    (e.version == 1 && e.pane == pane).then_some(e)
}

fn all(dir: &Path) -> Vec<Entry> {
    let names = std::fs::read_dir(dir).into_iter().flatten().flatten().filter_map(|e| e.file_name().to_str()?.strip_suffix(".json").map(String::from));
    names.filter_map(|p| load(dir, &p)).collect()
}

fn canonical(cwd: &str) -> String {
    std::fs::canonicalize(cwd).ok().and_then(|p| p.to_str().map(String::from)).unwrap_or_else(|| cwd.to_string())
}

/// Keep the pane's record in step with what the supervisor sees. Ok(false): nothing written (no
/// bound Core pane, nothing to name, or nothing new).
pub fn record(dir: &Path, state_dir: &Path, w: &Window, boot: &str) -> Result<bool, Error> {
    let Some(n) = host::native_read(state_dir, w.supervisor_pid, w.supervisor_start) else { return Ok(false) };
    let (Some(pane), Some(socket), Some(terminal)) = (pane_key(&n), n.socket.clone(), n.terminal.clone()) else { return Ok(false) };
    if !plain(w.conversation) || !["claude", "codex"].contains(&w.provider) {
        return Ok(false);
    }
    let Some(launch) = launch_file(state_dir, w.supervisor_pid) else { return Ok(false) };
    let next = Entry {
        version: 1,
        pane: pane.clone(),
        socket,
        terminal,
        boot: boot.into(),
        cwd: canonical(&launch.cwd),
        provider: w.provider.into(),
        conversation: w.conversation.into(),
        account: w.account.into(),
        args: axes(&launch.args),
        supervisor: Proc { pid: w.supervisor_pid, start: w.supervisor_start.into() },
        updated_ms: 0,
    };
    if load(dir, &pane).map(|old| Entry { updated_ms: 0, ..old }) == Some(next.clone()) {
        return Ok(false);
    }
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    std::fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
    // Room is made from the least recently written other panes, whatever boot they are from.
    let mut others: Vec<Entry> = all(dir).into_iter().filter(|e| e.pane != pane).collect();
    others.sort_by_key(|e| e.updated_ms);
    for gone in others.iter().take((others.len() + 1).saturating_sub(MAX_PANES)) {
        let _ = std::fs::remove_file(file(dir, &gone.pane));
    }
    let mut bytes = serde_json::to_vec(&Entry { updated_ms: crate::recovery::now_ms(), ..next }).map_err(|e| Error(e.to_string()))?;
    bytes.push(b'\n');
    write_private_atomic(&file(dir, &pane), &bytes)?;
    Ok(true)
}

#[derive(PartialEq, Eq, Debug)]
pub enum Lookup {
    Found(Entry),
    /// The pane has no record (never bound, or its window ended on its own).
    Missing,
    /// The pane has a record for another directory: not this window's, so not replayed.
    CwdMismatch(Entry),
}

/// The conversation this pane ran, asked by the pane and the directory the caller is in.
pub fn lookup(dir: &Path, pane: &str, cwd: &str) -> Lookup {
    match load(dir, pane) {
        None => Lookup::Missing,
        Some(e) if e.cwd == canonical(cwd) => Lookup::Found(e),
        Some(e) => Lookup::CwdMismatch(e),
    }
}

#[derive(PartialEq, Eq, Debug)]
pub enum PaneStart {
    /// Not a herdr Core pane, the core cannot be asked, or the pane has nothing recorded: start as usual.
    Unbound,
    /// This pane's own conversation, from this pane's own record.
    Resume { conversation: String, account: String, args: Vec<String> },
    /// A record exists that cannot be shown to be this pane's, or its conversation cannot be resumed.
    /// Never resumed and never replaced by the directory's pointer: the reason is said.
    Declined(String),
    /// This pane's own conversation is being written by a live window: start nothing (`resume_conflict`
    /// says `Report`), by a launch that writes it and takes no lock.
    Held(String),
}

/// What `tally claude` in terminal `terminal` of the core at `socket` resumes: the pane is shown to be
/// this process's own terminal (`herdr_core::bind`, one bounded socket read), its key is read off the
/// core, and only that key's record counts. `resumable` is the conversations of `cwd` that have a turn.
#[allow(clippy::too_many_arguments)]
pub fn pane_start(dir: &Path, state_dir: &Path, terminal: &str, socket: &str, pid: u32, tty: &str, cwd: &str, resumable: &[String], live: &[String], handoff: bool, args: &[String], world: &crate::herdr_core::World) -> PaneStart {
    let Ok(b) = crate::herdr_core::bind(Path::new(socket), terminal, pid, tty, world) else { return PaneStart::Unbound };
    let Some(pane) = key(&b.core_id, terminal, b.created_ms) else { return PaneStart::Unbound };
    match lookup(dir, &pane, cwd) {
        Lookup::Found(e) if e.provider != "claude" => PaneStart::Unbound,
        Lookup::Found(e) if !resumable.contains(&e.conversation) => {
            PaneStart::Declined(format!("this pane last ran conversation {}, but its transcript is gone or has no turn to resume", e.conversation))
        }
        // Whether this launch writes the pane's conversation, and under which lock, is resume_claim's one
        // rule: a fork or a print run writes nothing of it, a handoff launch leaves a live holder to the
        // lock it takes next, and any other launch that writes it looks for a live holder here.
        Lookup::Found(e) => {
            let checks = crate::resume_claim::pane_checks_live(handoff, args, &e.conversation);
            let held = checks && (held_except(state_dir, &e.conversation, pid).is_some() || live.contains(&e.conversation));
            match resume_conflict(held, false, true) {
                Conflict::Report => PaneStart::Held(e.conversation),
                _ => PaneStart::Resume { conversation: e.conversation, account: e.account, args: e.args },
            }
        }
        Lookup::CwdMismatch(e) => PaneStart::Declined(format!("this pane last ran conversation {} in {}, not in this directory", e.conversation, e.cwd)),
        Lookup::Missing => stale(dir, socket, terminal, &b.core_id).map_or(PaneStart::Unbound, PaneStart::Declined),
    }
}

/// A record kept for this terminal address under another core or another creation: the address was
/// reused, so what it ran says nothing about this pane.
fn stale(dir: &Path, socket: &str, terminal: &str, core_id: &str) -> Option<String> {
    let old = all(dir).into_iter().find(|e| e.socket == socket && e.terminal == terminal)?;
    let same_core = old.pane.split('.').nth(1) == Some(core_id);
    Some(if same_core {
        format!("terminal {terminal} was created again since it ran conversation {}, so that conversation is not shown to be this pane's", old.conversation)
    } else {
        format!("the herdr core is not the one that ran conversation {} in terminal {terminal}, so it is not shown to be this pane's", old.conversation)
    })
}

/// The window ended on its own: the pane has nothing to come back to. Only the supervisor that wrote
/// the record can retire it, so a newer window in the same pane keeps its own.
pub fn retire(dir: &Path, state_dir: &Path, supervisor_pid: u32, supervisor_start: &str) {
    let Some(pane) = host::native_read(state_dir, supervisor_pid, supervisor_start).as_ref().and_then(pane_key) else { return };
    if load(dir, &pane).is_some_and(|e| e.supervisor == Proc { pid: supervisor_pid, start: supervisor_start.into() }) {
        let _ = std::fs::remove_file(file(dir, &pane));
    }
}
