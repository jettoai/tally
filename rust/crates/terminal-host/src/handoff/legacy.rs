//! The old per-file stores and the snapshot: what is brought in, what is held back, and what goes back.
//!
//! The old stores are `conversation-pins/<provider>-<fnv(cwd)>-<id>.json` (pins), its `last-ran/`
//! subdirectory, the request files `switch/<pid>` and `model/<pid>`, and the claim records of
//! `restart-requests/`. Each file is classed once: absent, unreadable, suspected pre-write, or
//! confirmed. Only confirmed values become state; the rest is listed, never guessed at.
//!
//! - A pin is SUSPECT when a request it lists as served is still on disk as a request file and no
//!   last-ran record shows its account running: the old protocol wrote the pin before the move.
//! - An old pin stays a preference. It never creates a last-ran record or an `Applied` request.
//! - A request file carries its owner by pid only (no start time, no exec generation) and no directory: it
//!   never becomes a pending request. It is listed as held for a resend (or as unknown when a claimant
//!   had begun to start its child), and it stays on disk.
//! - Importing is idempotent: the same files over the same snapshot change nothing the second time.
//!
//! `export` writes what the old version can read into a clean directory: pins and last-ran records,
//! and the rest (open requests, attempts, suspect pins) as `unfinished.json`, never as request files
//! (an old pid slot must not come back to life).

use super::{ConvKey, LastRan, Pin, Scope, Seen, SeenState, Snapshot, KEEP_MS};
use crate::restart_request::{parse, Kind};
use crate::Error;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct OldPin {
    version: u32,
    provider: String,
    cwd: String,
    conversation: String,
    account: String,
    #[serde(default)]
    identity_uuid: Option<String>,
    #[serde(default)]
    identity_email: Option<String>,
    revision: u64,
    requests: Vec<String>,
    #[serde(default)]
    updated_ms: u64,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct OldLastRan {
    version: u32,
    provider: String,
    cwd: String,
    conversation: String,
    account: String,
    #[serde(default)]
    identity_uuid: Option<String>,
    #[serde(default)]
    identity_email: Option<String>,
    generation: u64,
    started_ms: u64,
}

#[derive(Deserialize)]
struct OldClaim {
    kind: Kind,
    state: String,
    sources: Vec<(u32, u64)>,
}

/// What an import did, for the person who has to trust it.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Imported {
    pub pins: usize,
    pub last_ran: usize,
    pub served_evidence: usize,
    pub suspect_pins: Vec<String>,
    pub unreadable: Vec<String>,
    /// Request files whose owner is still running: left where they are.
    pub live_owner: Vec<String>,
    /// Request files left on disk for the sender to resend (they carry no owner generation, see `import`).
    pub held_for_resend: Vec<String>,
    /// Request files whose claimant may have started the child: the outcome is unknown, never redone.
    pub unknown_outcome: Vec<String>,
    pub expired: usize,
}

struct Slot {
    kind: Kind,
    pid: u32,
    epoch: u64,
    name: String,
}

fn json_files(dir: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(dir).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.is_file() && p.extension().is_some_and(|x| x == "json")).collect();
    v.sort();
    v
}

fn read_json<T: for<'a> Deserialize<'a>>(p: &Path) -> Option<T> {
    serde_json::from_slice(&std::fs::read(p).ok()?).ok()
}

fn slots(tally: &Path) -> Vec<Slot> {
    let mut out = vec![];
    for kind in [Kind::Switch, Kind::Model] {
        for e in std::fs::read_dir(tally.join(kind.name())).into_iter().flatten().flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            let Some(pid) = name.parse::<u32>().ok().filter(|p| p.to_string() == name) else { continue };
            let Ok(body) = std::fs::read_to_string(e.path()) else { continue };
            let Some((epoch, _)) = parse(kind, &body) else { continue };
            out.push(Slot { kind, pid, epoch, name: format!("{}/{name}", kind.name()) });
        }
    }
    out.sort_by_key(|s| (s.epoch, s.pid));
    out
}

/// The id a request file has in the snapshot: the key the old pin store lists for a switch.
fn request_id(s: &Slot) -> String {
    match s.kind {
        Kind::Switch => format!("{}:{}", s.pid, s.epoch),
        Kind::Model => format!("model:{}:{}", s.pid, s.epoch),
    }
}

fn mark_served(snap: &mut Snapshot, id: &str, scope: &Scope, epoch: u64, ms: u64) {
    let sk = super::scope_kind(scope, Kind::Switch);
    let f = snap.dedup.floor.entry(sk.clone()).or_insert(0);
    *f = (*f).max(epoch);
    snap.dedup.seen.insert(id.into(), Seen { seq: 0, state: SeenState::Served, scope_kind: sk, source_epoch_ms: epoch, ms });
    snap.dirty = true;
}

pub fn import(tally: &Path, snap: &mut Snapshot, now: u64, pid_alive: &dyn Fn(u32) -> bool) -> Imported {
    let mut rep = Imported::default();
    let pins_dir = tally.join("conversation-pins");
    let ran: Vec<(String, Option<OldLastRan>)> = json_files(&pins_dir.join("last-ran")).into_iter().map(|p| (p.file_name().unwrap_or_default().to_string_lossy().into_owned(), read_json::<OldLastRan>(&p).filter(|r| r.version == 1))).collect();
    for (name, r) in ran {
        let Some(r) = r else {
            rep.unreadable.push(format!("last-ran/{name}"));
            continue;
        };
        let key = ConvKey::new(&r.provider, &r.cwd, &r.conversation);
        if snap.conversation(&key).and_then(|c| c.last_ran.as_ref()).is_some_and(|o| o.generation >= r.generation) {
            continue;
        }
        let c = snap.conversation_mut(&key, now);
        c.last_ran = Some(LastRan { account: r.account, identity_uuid: r.identity_uuid, identity_email: r.identity_email, generation: r.generation, started_ms: r.started_ms });
        c.last_ran_version += 1;
        rep.last_ran += 1;
    }
    let all_slots = slots(tally);
    for p in json_files(&pins_dir) {
        let name = p.file_name().unwrap_or_default().to_string_lossy().into_owned();
        let Some(o) = read_json::<OldPin>(&p).filter(|o| o.version == 1) else {
            rep.unreadable.push(name);
            continue;
        };
        let key = ConvKey::new(&o.provider, &o.cwd, &o.conversation);
        let shown_running = snap.conversation(&key).and_then(|c| c.last_ran.as_ref()).is_some_and(|r| r.account == o.account);
        let pre_written = !shown_running && all_slots.iter().any(|s| s.kind == Kind::Switch && o.requests.contains(&request_id(s)));
        let pin = Pin { account: o.account, identity_uuid: o.identity_uuid, identity_email: o.identity_email, revision: o.revision, requests: o.requests, updated_ms: o.updated_ms };
        if pre_written {
            if snap.conversation(&key).is_none_or(|c| c.suspect_pin.as_ref() != Some(&pin)) {
                snap.conversation_mut(&key, now).suspect_pin = Some(pin);
            }
            rep.suspect_pins.push(name);
            continue;
        }
        let scope = Scope::Conversation { key: key.clone() };
        for r in &pin.requests {
            let epoch = r.rsplit(':').next().and_then(|e| e.parse::<u64>().ok()).unwrap_or(0);
            if !snap.dedup.seen.contains_key(r) {
                mark_served(snap, r, &scope, epoch, pin.updated_ms);
                rep.served_evidence += 1;
            }
        }
        if snap.conversation(&key).is_some_and(|c| c.pin.is_some()) {
            continue;
        }
        let c = snap.conversation_mut(&key, now);
        c.pin = Some(pin);
        c.pin_version += 1;
        rep.pins += 1;
    }
    let claims: Vec<OldClaim> = json_files(&tally.join("restart-requests")).iter().filter_map(|p| read_json(p)).collect();
    for s in all_slots {
        if now.saturating_sub(s.epoch) > KEEP_MS {
            rep.expired += 1;
            continue;
        }
        if pid_alive(s.pid) {
            rep.live_owner.push(s.name);
            continue;
        }
        let claim_state = claims.iter().find(|c| c.kind == s.kind && c.sources.contains(&(s.pid, s.epoch))).map(|c| c.state.as_str());
        // A request file names its owner by pid alone: no start time, no exec generation, no directory.
        // Nothing here can show the owner is the process that wrote it or that its conversation is the one
        // it names, so no old request file ever becomes a pending request. It is listed for a resend, and
        // one a claimant may already have started is listed as unknown (never redone).
        match claim_state {
            Some("done") => {}
            Some("spawning") | Some("interrupted") => rep.unknown_outcome.push(s.name),
            _ => rep.held_for_resend.push(s.name),
        }
    }
    rep
}

/// FNV-1a of the canonical directory: the file-name part the old pin store uses.
fn fnv(text: &str) -> u64 {
    text.bytes().fold(0xcbf29ce484222325, |h, b| (h ^ u64::from(b)).wrapping_mul(0x100000001b3))
}

fn old_file(dir: &Path, key: &ConvKey) -> PathBuf {
    dir.join(format!("{}-{:016x}-{}.json", key.provider, fnv(&key.cwd), key.conversation))
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Exported {
    pub pins: usize,
    pub last_ran: usize,
    /// Requests, attempts and suspect pins the old version cannot express: kept in `unfinished.json`.
    pub unfinished: usize,
}

fn private_dir(p: &Path) -> Result<(), Error> {
    std::fs::create_dir_all(p)?;
    std::fs::set_permissions(p, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
    Ok(())
}

/// Write what the old version reads into `out` (a clean Tally home). A directory that already holds
/// old records is refused: an export never overwrites.
pub fn export(snap: &Snapshot, out: &Path) -> Result<Exported, Error> {
    let pins = out.join("conversation-pins");
    if json_files(&pins).len() + json_files(&pins.join("last-ran")).len() > 0 || out.join("unfinished.json").exists() {
        return Err(Error("export target is not clean".into()));
    }
    private_dir(out)?;
    private_dir(&pins)?;
    private_dir(&pins.join("last-ran"))?;
    let mut rep = Exported::default();
    for c in snap.conversations.values() {
        if let Some(p) = &c.pin {
            let old = OldPin { version: 1, provider: c.key.provider.clone(), cwd: c.key.cwd.clone(), conversation: c.key.conversation.clone(), account: p.account.clone(), identity_uuid: p.identity_uuid.clone(), identity_email: p.identity_email.clone(), revision: p.revision, requests: p.requests.clone(), updated_ms: p.updated_ms };
            write(&old_file(&pins, &c.key), &old)?;
            rep.pins += 1;
        }
        if let Some(r) = &c.last_ran {
            let old = OldLastRan { version: 1, provider: c.key.provider.clone(), cwd: c.key.cwd.clone(), conversation: c.key.conversation.clone(), account: r.account.clone(), identity_uuid: r.identity_uuid.clone(), identity_email: r.identity_email.clone(), generation: r.generation, started_ms: r.started_ms };
            write(&old_file(&pins.join("last-ran"), &c.key), &old)?;
            rep.last_ran += 1;
        }
    }
    let open: Vec<&str> = snap.requests.values().filter(|r| r.state.is_open()).map(|r| r.id.as_str()).collect();
    let suspects: Vec<String> = snap.conversations.values().filter(|c| c.suspect_pin.is_some()).map(|c| c.key.id()).collect();
    let attempts: Vec<&str> = snap.attempts.values().filter(|a| a.phase.is_open()).map(|a| a.id.as_str()).collect();
    rep.unfinished = open.len() + suspects.len() + attempts.len();
    write(&out.join("unfinished.json"), &serde_json::json!({ "requests": open, "suspectPins": suspects, "openAttempts": attempts }))?;
    Ok(rep)
}

fn write<T: Serialize>(path: &Path, v: &T) -> Result<(), Error> {
    let mut bytes = serde_json::to_vec(v).map_err(|e| Error(e.to_string()))?;
    bytes.push(b'\n');
    crate::write_private_atomic(path, &bytes)
}
