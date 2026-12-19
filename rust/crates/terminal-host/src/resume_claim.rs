//! One writer per conversation: a non-blocking lock keyed by provider and the full conversation id
//! (`~/.tally/claims/<provider>.<id>.lock`), taken before the provider is spawned and held by the
//! supervisor that manages the child, from before the child starts until that supervisor ends.
//!
//! A collision is never a fresh start. A live window that holds the conversation is named (`Join`: the
//! caller attaches to it or says where it is); a launch still starting it, or one whose provider is
//! still running after the launcher died, is `Pending`. The lock file records the holder and, once it
//! is known, the provider's pid, so a launcher that died after spawning cannot be retried until its
//! provider has been shown gone (pid AND start time).
//!
//! Blind spots: a provider started by hand (not by Tally) takes no lock, so its window is only seen
//! through the supervisors' own sidecars; a supervisor that exec's itself releases the lock at the
//! exec and takes it again, and its own sidecar is not a rival; a launcher that dies between spawning
//! the provider and the first publish leaves no pid to wait for.

use crate::recovery::{alive, held_except, plain, Proc};
use crate::start_mode;
use serde::{Deserialize, Serialize};
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};

pub fn dir(home: &Path) -> PathBuf {
    home.join(".tally").join("claims")
}

#[derive(Serialize, Deserialize, Default, PartialEq, Eq, Clone, Debug)]
struct Holder {
    holder: Option<Proc>,
    child: Option<Proc>,
}

/// The lock, released when this is dropped (or when the process ends).
#[derive(Debug)]
pub struct Claim(std::fs::File);

impl Claim {
    /// Hold the lock for the rest of the process's life; the descriptor closes on exec.
    pub fn keep(self) {
        std::mem::forget(self.0);
    }
}

#[derive(Debug)]
pub enum Outcome {
    Held(Claim),
    /// A live window holds the conversation: its address.
    Join(String),
    /// Someone is starting it, or an earlier start left a provider running: why it cannot go on.
    Pending(String),
}

fn path(dir: &Path, provider: &str, conversation: &str) -> Option<PathBuf> {
    (plain(provider) && plain(conversation)).then(|| dir.join(format!("{provider}.{conversation}.lock")))
}

fn read(p: &Path) -> Holder {
    std::fs::read(p).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

/// Rewritten in place, never replaced: a new file would be a new lock.
fn write(f: &std::fs::File, h: &Holder) {
    let _ = f.set_len(0);
    let _ = f.write_all_at(&serde_json::to_vec(h).unwrap_or_default(), 0);
}

pub fn claim(dir: &Path, state_dir: &Path, provider: &str, conversation: &str, me: &Proc) -> Outcome {
    let pending = |why: &str| Outcome::Pending(why.to_string());
    let Some(path) = path(dir, provider, conversation) else { return pending("this conversation id cannot be locked") };
    let opened = std::fs::create_dir_all(dir).and_then(|()| {
        std::fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
        std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).mode(0o600).open(&path)
    });
    let Ok(file) = opened else { return pending("the lock of this conversation cannot be opened") };
    let rival = || held_except(state_dir, conversation, me.pid);
    // SAFETY: flock on a descriptor this function owns.
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return rival().map_or_else(|| pending("another launch is starting this conversation and has not shown up yet"), Outcome::Join);
    }
    // Everything above was before the lock: what counts is what it sees.
    let prior = read(&path);
    let leftover = prior.child.filter(|c| prior.holder.as_ref() != Some(me) && alive(c));
    if let Some(c) = leftover {
        return rival().map_or_else(|| Outcome::Pending(format!("the provider of an earlier launch of this conversation (pid {}) is still running", c.pid)), Outcome::Join);
    }
    if let Some(at) = rival() {
        return Outcome::Join(at);
    }
    write(&file, &Holder { holder: Some(me.clone()), child: None });
    Outcome::Held(Claim(file))
}

/// The holder's provider process, once spawned. Only the holder writes it.
pub fn note_child(dir: &Path, provider: &str, conversation: &str, me: &Proc, child: Proc) {
    let Some(path) = path(dir, provider, conversation) else { return };
    let Ok(file) = std::fs::OpenOptions::new().read(true).write(true).open(&path) else { return };
    let h = read(&path);
    if h.holder.as_ref() == Some(me) && h.child.as_ref() != Some(&child) {
        write(&file, &Holder { child: Some(child), ..h });
    }
}

/// How a launch stands toward the conversation its args resume.
#[derive(PartialEq, Eq, Debug)]
pub enum Resumed {
    /// It resumes none, or does not write the one it names: a print run, and a fork (it reads its
    /// parent and writes a new file). No conflict with a live window, no lock.
    NotWritten,
    /// A supervised (handoff) Claude launch that writes it by its full transcript id: the one-writer
    /// lock is taken next, and it names or joins a live holder.
    Locked(String),
    /// It writes it and takes no lock: a live holder must be looked for before anything starts.
    Unlocked(String),
}

/// What the launch's own args say, from the options only (before a bare `--`; past it is the prompt).
/// The one table of launches that write nothing of the conversation they name, shared by the lock
/// and the pane's live check. `--resume` is read before `-r`, a dangling flag has no value.
pub fn resumed(provider: &str, handoff: bool, args: &[String]) -> Resumed {
    // The one reading of `--resume` / `-r` is `start_mode::selectors` (jettoai/tally#30): launch,
    // relaunch and this lock share it, so a bare `--resume --model sonnet` resumes no one anywhere.
    let s = start_mode::selectors(args);
    let Some(id) = s.chosen.filter(|_| !s.print && !s.fork) else { return Resumed::NotWritten };
    if provider == "claude" && handoff && start_mode::is_transcript_id(&id) { Resumed::Locked(id) } else { Resumed::Unlocked(id) }
}

/// The conversation whose one-writer lock this launch takes, or None.
pub fn lock_conversation(provider: &str, handoff: bool, args: &[String]) -> Option<String> {
    match resumed(provider, handoff, args) {
        Resumed::Locked(id) => Some(id),
        _ => None,
    }
}

/// Whether a pane that resumes `conversation` with `args` must look for a live holder itself: the
/// launch will run `args` with `--resume <conversation>` injected before the first `--`
/// (`injectingOptions`, Snapshot.swift). Claude only: `pane_start` leaves other providers' records alone.
pub fn pane_checks_live(handoff: bool, args: &[String], conversation: &str) -> bool {
    let end = args.iter().position(|a| a == "--").unwrap_or(args.len());
    let injected: Vec<String> = args[..end].iter().cloned().chain(["--resume".to_string(), conversation.to_string()]).chain(args[end..].iter().cloned()).collect();
    match resumed("claude", handoff, &injected) {
        Resumed::NotWritten => false,
        // A lock on some other conversation (args already name one) leaves this pane's unlocked.
        Resumed::Locked(id) => id != conversation,
        Resumed::Unlocked(_) => true,
    }
}
