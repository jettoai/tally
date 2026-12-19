//! A request a supervisor left behind for a conversation is taken over by the next window that resumes
//! that conversation, before its first child starts (jettoai/tally#29, package C2).
//!
//! The request is the file `tally switch` / `tally model` wrote for the supervisor's pid
//! (`~/.tally/switch/<pid>`, `~/.tally/model/<pid>`), carrying the FULL transcript id. When that
//! supervisor is gone, a launch resuming the same full id claims it: one claimant at a time, one
//! effect, and a claimant that dies is replaced. The claim record (`~/.tally/restart-requests/`) is
//! what makes "once" true while the source file is still there; the source is removed only after the
//! child has started, and only if it still says what was claimed.
//!
//! Never claimed: a request whose owner pid is alive (it may be reused by something else, and a legacy
//! file carries no start time to tell, so it stays until its owner is really gone), one with no or
//! another transcript id, one older than seven days, one the pin store already holds as served, and
//! `--handoff` (that one follows the cap rules of the running session).
//!
//! A request is also dropped when the conversation's last-ran record names a child that started after
//! the request was written (`superseded`): a later launch or move already chose, and an owner that
//! applied a model request just before dying has its child recorded the same way.

use crate::recovery::{alive, Proc};
use serde::{Deserialize, Serialize};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};

/// How long a request of a dead supervisor is kept for a successor, counted from when it was written.
pub const KEEP_MS: u64 = 7 * 24 * 3600 * 1000;
const HANDOFF: &str = "--handoff";

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Switch,
    Model,
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Switch => "switch",
            Kind::Model => "model",
        }
    }
    pub fn parse(name: &str) -> Option<Kind> {
        [Kind::Switch, Kind::Model].into_iter().find(|k| k.name() == name)
    }
    /// The line that names the conversation: 3 for a switch request, 4 for a model request.
    fn transcript_line(self) -> usize {
        match self {
            Kind::Switch => 2,
            Kind::Model => 3,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum State {
    Claimed,
    /// The claimant is about to start the child: a claimant that dies here leaves an outcome nobody can
    /// judge, which is never redone.
    Spawning,
    Done,
    Interrupted,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
struct Record {
    kind: Kind,
    conversation: String,
    state: State,
    claimant: Proc,
    /// `(pid, epoch)` of the request files this claim stands for: the one claimed and the older ones it supersedes.
    sources: Vec<(u32, u64)>,
}

/// A request handed to the claimant: its record id and the file's text (the caller parses it).
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Claimed {
    pub id: String,
    pub kind: Kind,
    pub body: String,
}

struct Cand {
    pid: u32,
    epoch: u64,
    body: String,
}

fn lines(body: &str) -> Vec<&str> {
    body.split('\n').map(str::trim).collect()
}

/// Epoch (ms) and the full transcript id of a request file, None when it is not a request of `kind`.
pub(crate) fn parse(kind: Kind, body: &str) -> Option<(u64, Option<String>)> {
    let l = lines(body);
    let epoch = l.first()?.parse::<u64>().ok()?;
    let target = l.get(1).filter(|t| !t.is_empty())?;
    if kind == Kind::Switch && *target == HANDOFF {
        return None;
    }
    let id = l.get(kind.transcript_line()).filter(|t| !t.is_empty() && t.chars().count() <= 128 && t.chars().all(|c| c.is_alphanumeric() || c == '-' || c == '_'));
    Some((epoch, id.map(|s| s.to_string())))
}

/// Whether the legacy sweep of dead supervisors' requests must leave this file: it names a full
/// conversation and is still inside its seven days. Without an id nobody else may take it over.
pub fn keeps_dead_slot(kind: Kind, body: &str, now_ms: u64) -> bool {
    parse(kind, body).is_some_and(|(epoch, id)| id.is_some() && now_ms.saturating_sub(epoch) <= KEEP_MS)
}

/// Whether something can still read the request: the pid exists and is not a zombie (a supervisor
/// killed before its parent reaped it is gone for this purpose).
fn owner_alive(pid: u32) -> bool {
    // SAFETY: signal 0 only asks whether the process exists.
    let exists = unsafe { libc::kill(pid as libc::pid_t, 0) == 0 } || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM);
    #[cfg(target_os = "macos")]
    let zombie = crate::proc_tty::bsd_info(pid).is_none_or(|i| i.pbi_status == 5); // SZOMB; the kernel will not describe a zombie (a supervisor is the same user's)
    #[cfg(not(target_os = "macos"))]
    let zombie = false;
    exists && !zombie
}

fn store(tally: &Path) -> PathBuf {
    tally.join("restart-requests")
}

/// The store lock: every claim, spawn mark, finish and sweep runs inside it, and nothing waits on
/// anything else while holding it.
struct Locked(#[allow(dead_code)] std::fs::File);

fn lock(tally: &Path) -> Option<Locked> {
    let dir = store(tally);
    std::fs::create_dir_all(&dir).ok()?;
    std::fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700)).ok()?;
    let f = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).mode(0o600).open(dir.join(".lock")).ok()?;
    // SAFETY: flock on a descriptor this function owns; released when it closes.
    (unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX) } == 0).then_some(Locked(f))
}

fn record_path(tally: &Path, id: &str) -> Option<PathBuf> {
    id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-').then(|| store(tally).join(format!("{id}.json")))
}

fn load(tally: &Path, id: &str) -> Option<Record> {
    serde_json::from_slice(&std::fs::read(record_path(tally, id)?).ok()?).ok()
}

fn save(tally: &Path, id: &str, r: &Record) -> bool {
    record_path(tally, id).is_some_and(|p| serde_json::to_vec(r).is_ok_and(|b| crate::write_private_atomic(&p, &b).is_ok()))
}

fn slot(tally: &Path, kind: Kind, pid: u32) -> PathBuf {
    tally.join(kind.name()).join(pid.to_string())
}

/// Every file of `kind` whose name is a pid, with the pid and its parsed epoch.
fn slots(tally: &Path, kind: Kind) -> Vec<(u32, u64, Option<String>, String)> {
    let mut out = vec![];
    for e in std::fs::read_dir(tally.join(kind.name())).into_iter().flatten().flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let Some(pid) = name.parse::<u32>().ok().filter(|p| p.to_string() == name) else { continue };
        let Ok(body) = std::fs::read_to_string(e.path()) else { continue };
        if let Some((epoch, id)) = parse(kind, &body) {
            out.push((pid, epoch, id, body));
        }
    }
    out
}

/// The requests of dead supervisors for `conversation` that `me` may take, newest of each kind.
/// `served(kind, pid, epoch)` says the pin store already holds that request's effect.
pub fn claim(tally: &Path, conversation: &str, me: &Proc, now_ms: u64, served: &dyn Fn(Kind, u32, u64) -> bool) -> Vec<Claimed> {
    let Some(_lock) = lock(tally) else { return vec![] };
    let mut out = vec![];
    for kind in [Kind::Switch, Kind::Model] {
        let mut cands: Vec<Cand> = slots(tally, kind)
            .into_iter()
            .filter(|(pid, epoch, id, _)| *pid != me.pid && id.as_deref() == Some(conversation) && now_ms.saturating_sub(*epoch) <= KEEP_MS && !owner_alive(*pid) && !served(kind, *pid, *epoch))
            .map(|(pid, epoch, _, body)| Cand { pid, epoch, body })
            .collect();
        cands.sort_by_key(|c| (c.epoch, c.pid));
        let Some(top) = cands.pop() else { continue };
        let id = format!("{}-{}-{}", kind.name(), top.pid, top.epoch);
        let sources: Vec<(u32, u64)> = std::iter::once((top.pid, top.epoch)).chain(cands.iter().map(|c| (c.pid, c.epoch))).collect();
        let mut rec = match load(tally, &id) {
            None => Record { kind, conversation: conversation.into(), state: State::Claimed, claimant: me.clone(), sources },
            Some(r) if r.state == State::Done => {
                remove_sources(tally, &r);
                continue;
            }
            Some(r) if r.state == State::Interrupted || (r.claimant != *me && alive(&r.claimant)) => continue,
            Some(mut r) if r.state == State::Spawning => {
                // The claimant died between "about to start the child" and the finish: nobody can say whether it ran.
                r.state = State::Interrupted;
                save(tally, &id, &r);
                continue;
            }
            Some(mut r) => {
                r.claimant = me.clone();
                r
            }
        };
        rec.conversation = conversation.into();
        if save(tally, &id, &rec) {
            out.push(Claimed { id, kind, body: top.body });
        }
    }
    sweep(tally, now_ms);
    out
}

/// The claimant is about to start the child. False when this record is not `me`'s to start.
pub fn begin_spawn(tally: &Path, id: &str, me: &Proc) -> bool {
    let Some(_lock) = lock(tally) else { return false };
    let Some(mut r) = load(tally, id).filter(|r| r.claimant == *me && r.state == State::Claimed) else { return false };
    r.state = State::Spawning;
    save(tally, id, &r)
}

/// The child started (`spawned`) or could not be started. The result is recorded first, then the
/// source files go (each only while it still says what was claimed).
pub fn finish(tally: &Path, id: &str, me: &Proc, spawned: bool) -> bool {
    let Some(_lock) = lock(tally) else { return false };
    let Some(mut r) = load(tally, id).filter(|r| r.claimant == *me && r.state == State::Spawning) else { return false };
    r.state = if spawned { State::Done } else { State::Interrupted };
    let saved = save(tally, id, &r);
    if saved && spawned {
        remove_sources(tally, &r);
    }
    saved
}

fn remove_sources(tally: &Path, r: &Record) {
    for (pid, epoch) in &r.sources {
        let path = slot(tally, r.kind, *pid);
        if std::fs::read_to_string(&path).ok().and_then(|b| parse(r.kind, &b)).is_some_and(|(e, _)| e == *epoch) {
            let _ = std::fs::remove_file(&path);
        }
    }
}

/// Past their seven days: requests of dead supervisors, and the records of requests that old.
fn sweep(tally: &Path, now_ms: u64) {
    for kind in [Kind::Switch, Kind::Model] {
        for (pid, epoch, ..) in slots(tally, kind) {
            if now_ms.saturating_sub(epoch) > KEEP_MS && !owner_alive(pid) {
                let _ = std::fs::remove_file(slot(tally, kind, pid));
            }
        }
    }
    for e in std::fs::read_dir(store(tally)).into_iter().flatten().flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let epoch = name.strip_suffix(".json").and_then(|n| n.rsplit('-').next()).and_then(|n| n.parse::<u64>().ok());
        if epoch.is_some_and(|ep| now_ms.saturating_sub(ep) > KEEP_MS) {
            let _ = std::fs::remove_file(e.path());
        }
    }
}

/// A child that started after the request was written has run the conversation since, so the request
/// is older than a choice already made and is not applied. `epoch` is the request's milliseconds,
/// `generation` the child's kernel start time in microseconds (the last-ran record's).
pub fn superseded(epoch_ms: u64, child_start_us: u64) -> bool {
    child_start_us / 1000 > epoch_ms
}

/// Removes the requests of dead supervisors for `conversation` that a child started after (`superseded`):
/// they are older than a choice already made and nobody should take them. A live owner's request stays.
pub fn drop_superseded(tally: &Path, conversation: &str, child_start_us: u64) -> usize {
    let Some(_lock) = lock(tally) else { return 0 };
    let mut dropped = 0;
    for kind in [Kind::Switch, Kind::Model] {
        for (pid, epoch, id, _) in slots(tally, kind) {
            if id.as_deref() == Some(conversation) && superseded(epoch, child_start_us) && !owner_alive(pid) && std::fs::remove_file(slot(tally, kind, pid)).is_ok() {
                dropped += 1;
            }
        }
    }
    dropped
}
