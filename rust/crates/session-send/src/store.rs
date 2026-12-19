//! The request slots of one supervised window, and the one permit that lets a byte be written for a
//! request taken from them.
//!
//! FOUR SLOTS PER WINDOW, each named here and nowhere else: `<pid>` (a plain line, the v1 wire an old
//! supervisor and an old CLI both speak), `<pid>.exact-v1` (a line pinned to one window),
//! `<pid>.interrupt-v1` (one Esc) and `<pid>.first-v1` (the one first prompt of a window with no
//! conversation yet; an older supervisor never reads it). Slot and answer names are spelled in this file only. A request moves through `enqueue` -> `claim` -> `begin_write` ->
//! `report`; every step that decides who owns the slot runs under the directory lock `request` takes.
//!
//! WHAT A CLAIM IS. `claim` reads the slot once and keeps the bytes and the request's identity in a
//! `Claim` the caller cannot take apart. Nothing is renamed: the request stays where it was, so a
//! second sender still finds the slot occupied and a CLI that gives up can still withdraw it. Every
//! later step compares against what was read, never against whatever is in the slot now, which is the
//! defect this replaces (a reporter that looked the slot up again could delete a request that arrived
//! in the meantime).
//!
//! WHEN WITHDRAWAL STOPS. `begin_write` is the one step that ends it: under the lock it re-reads the
//! slot, refuses a deadline that has passed or a request that is gone, and leaves a marker
//! (`<slot>.writing`) holding the request's identity. From then on a withdrawal fails and a restarted
//! supervisor finds the marker, deletes the request and never types it again; what happened to the
//! terminal is `possibly written`, not `withdrawn`.
//!
//! WHAT THE PERMIT GUARDS. Every syscall that writes a byte, paste segment, Return or Esc goes through
//! `WritePermit::write` (permit.rs), whose gate compares a clock that keeps counting through system sleep
//! against the deadline (`now >= deadline` is expired) before each one. The wire carries wall-clock milliseconds, and a
//! request the CLI publishes (`enqueue_with`) also carries `boot`: the boot it was published in, the
//! sleep-counting clock and the caller's wall clock at that moment. `begin_write` turns the remaining time
//! into a monotonic deadline once: a stamped request of this boot is judged on both clocks (the earlier
//! deadline wins, so a wall clock set back cannot lengthen it); one of another boot, or whose boot cannot
//! be read on either side, is refused as expired; an unstamped one (an older CLI) is judged by the wall
//! clock as before. A marker an earlier boot left is swept with its request
//! (`sweep_marker_from_earlier_boot`); the marker itself stays the bare request id, which an older
//! supervisor reads whole.

pub use crate::permit::{Clock, WritePermit};
use crate::request::publish_exclusive_locked;
use crate::{write_private_atomic, Error};
use std::path::{Path, PathBuf};

/// The four request slots of a window.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Plain,
    Exact,
    Interrupt,
    FirstPrompt,
}

impl Kind {
    /// `key` is the supervisor's pid as text (a suite may use any text: nothing here parses it).
    pub fn slot_name(self, key: &str) -> String {
        match self {
            Kind::Plain => key.to_string(),
            Kind::Exact => format!("{key}{}", crate::request::ENTRY_SUFFIX),
            Kind::Interrupt => format!("{key}{}", crate::interrupt::SUFFIX),
            Kind::FirstPrompt => format!("{key}{FIRST_PROMPT_SUFFIX}"),
        }
    }
}

/// A supervisor that predates the first prompt reads no name ending this way.
pub const FIRST_PROMPT_SUFFIX: &str = ".first-v1";
const PLAIN_ANSWER_SUFFIX: &str = ".result";
const EXACT_ANSWER_SUFFIX: &str = ".exact-result";
const MARKER_SUFFIX: &str = ".writing";

/// The files an answer to one request is published in: a pinned line's own `<requestId>` file, plus the
/// shared `<pid>.result` an older CLI still reads; a plain line's `<pid>.result`; an interrupt's
/// `<requestId>` file.
pub fn answer_names(kind: Kind, key: &str, request_id: &str) -> Vec<String> {
    let shared = format!("{key}{PLAIN_ANSWER_SUFFIX}");
    match kind {
        Kind::Plain => vec![shared],
        Kind::Exact => vec![format!("{request_id}{EXACT_ANSWER_SUFFIX}"), shared],
        // Its own file only: no older CLI waits on a first prompt, so there is no shared mirror to keep.
        Kind::FirstPrompt => vec![format!("{request_id}{EXACT_ANSWER_SUFFIX}")],
        Kind::Interrupt => vec![crate::interrupt::result_name(request_id)],
    }
}

/// The answer to a pinned request: its own file when there is one, else the shared file when that one
/// is judged to be this request's by `own` (a supervisor that predates the per-request file wrote only
/// the shared one).
pub fn read_exact_answer(dir: &Path, key: &str, request_id: &str, own: impl Fn(&[u8]) -> bool) -> Option<Vec<u8>> {
    let by_id = std::fs::read(dir.join(format!("{request_id}{EXACT_ANSWER_SUFFIX}"))).ok();
    by_id.or_else(|| std::fs::read(dir.join(format!("{key}{PLAIN_ANSWER_SUFFIX}"))).ok().filter(|b| own(b)))
}

/// Remove a pinned request's own answer file. The shared `<pid>.result` is the caller's to clear.
pub fn clear_exact_answer(dir: &Path, request_id: &str) {
    let _ = std::fs::remove_file(dir.join(format!("{request_id}{EXACT_ANSWER_SUFFIX}")));
}

/// The name an answer file for a pinned request ends in, for the sweep of answers nobody collected.
pub const fn exact_answer_suffix() -> &'static str {
    EXACT_ANSWER_SUFFIX
}

/// The suffix of the marker `begin_write` leaves beside a slot, for the sweep of a dead supervisor's files.
pub const fn marker_suffix() -> &'static str {
    MARKER_SUFFIX
}

/// Run `f` holding the exclusive lock on the request directory. The directory is NOT created here: a
/// supervisor polls this every tick, and a directory made by a poll would not have the owner-only mode
/// the CLI gives it (`enqueue` creates it for the writers).
pub(crate) fn with_lock<T>(dir: &Path, f: impl FnOnce() -> T) -> Result<T, Error> {
    let lock = std::fs::File::open(dir)?;
    lock.lock()?;
    Ok(f())
}

/// Who a request is: `pin.requestId` (pinned), `requestId` (interrupt) or `epoch-<n>` (plain).
pub(crate) fn identity(bytes: &[u8]) -> Option<String> {
    let v: serde_json::Value = serde_json::from_slice(bytes).ok()?;
    let id = |p: &[&str]| p.iter().try_fold(&v, |v, k| v.get(*k)).and_then(serde_json::Value::as_str).map(str::to_string);
    id(&["pin", "requestId"])
        .or_else(|| id(&["requestId"]))
        .or_else(|| v.get("epoch").and_then(serde_json::Value::as_i64).map(|e| format!("epoch-{e}")))
}

fn marker_path(dir: &Path, slot_name: &str) -> PathBuf {
    dir.join(format!("{slot_name}{MARKER_SUFFIX}"))
}

pub(crate) fn marker_id(dir: &Path, slot_name: &str) -> Option<String> {
    std::fs::read_to_string(marker_path(dir, slot_name)).ok()
}

fn same_json(a: &[u8], b: &[u8]) -> bool {
    matches!((serde_json::from_slice::<serde_json::Value>(a), serde_json::from_slice::<serde_json::Value>(b)), (Ok(x), Ok(y)) if x == y)
}

/// Publish a request into its slot. An exact or interrupt request is refused with `Error::Busy` while a
/// live one holds the slot; a plain line is written over (the v1 wire has always replaced; the CLI
/// publishes through `enqueue_vacant`, which refuses instead). The check and the write are one step under the directory lock. Publishes
/// `bytes` unchanged, with no boot stamp (the wire an older CLI writes); the CLI publishes through `enqueue_with`.
pub fn enqueue(dir: &Path, kind: Kind, key: &str, bytes: &[u8], now_ms: i64, max_age_ms: i64) -> Result<(), Error> {
    let name = kind.slot_name(key);
    std::fs::create_dir_all(dir)?;
    with_lock(dir, || match kind {
        Kind::Plain => write_private_atomic(&dir.join(&name), bytes, false),
        Kind::Exact | Kind::Interrupt | Kind::FirstPrompt => publish_exclusive_locked(dir, &name, bytes, now_ms, max_age_ms),
    })?
}

/// `enqueue`, with the request stamped with the boot it is published in (`boot`: session, the
/// sleep-counting clock now, and `now_ms`, the caller's wall clock its deadline is counted from). Bytes
/// that are not a JSON object, or a clock that cannot read its boot, are published as they are.
pub fn enqueue_with(dir: &Path, kind: Kind, key: &str, bytes: &[u8], now_ms: i64, max_age_ms: i64, clock: &Clock) -> Result<(), Error> {
    let stamped = stamp_boot(bytes, now_ms, clock);
    enqueue(dir, kind, key, stamped.as_deref().unwrap_or(bytes), now_ms, max_age_ms)
}

/// Who stands at the address a line was about to be published into, and the sentence the sender is told.
#[derive(Debug)]
pub enum Vacancy {
    Occupied(crate::preflight::Occupant, crate::result::Refusal),
    Failed(Error),
}

/// Publish a plain or pinned line only when nothing stands at its supervisor's address: a request not past
/// `queued_life` seconds in either slot (or one `begin_write` marked as being written), or the shared answer
/// `<key>.result` its caller may still collect. The reads, the removal of an answer nobody can collect and the
/// publish are ONE step under the directory lock, so two senders cannot both find the address empty. A plain
/// sender replaces nothing: it is refused, with the sentence `preflight::busy_refusal` words.
#[allow(clippy::too_many_arguments)]
pub fn enqueue_vacant(
    dir: &Path,
    kind: Kind,
    key: &str,
    bytes: &[u8],
    now_ms: i64,
    queued_life: f64,
    default_answer_wait: f64,
    clock: &Clock,
) -> Result<(), Vacancy> {
    let stamped = stamp_boot(bytes, now_ms, clock);
    let bytes = stamped.as_deref().unwrap_or(bytes);
    let name = kind.slot_name(key);
    let shared = dir.join(&answer_names(Kind::Plain, key, "")[0]);
    let now = now_ms as f64 / 1000.0;
    let json = |b: &[u8]| serde_json::from_slice::<serde_json::Value>(b).ok();
    std::fs::create_dir_all(dir).map_err(|e| Vacancy::Failed(e.into()))?;
    with_lock(dir, || {
        // The request that is furthest from its end speaks for both slots; a marked one never expires.
        let request = [Kind::Exact, Kind::FirstPrompt, Kind::Plain]
            .into_iter()
            .filter_map(|k| {
                let slot = k.slot_name(key);
                let b = std::fs::read(dir.join(&slot)).ok()?;
                let marked = identity(&b).is_some_and(|id| marker_id(dir, &slot).as_deref() == Some(id.as_str()));
                if marked { Some(now_ms) } else { json(&b)?.get("epoch")?.as_i64() }
            })
            .max();
        let answer = std::fs::read(&shared).ok().and_then(|b| json(&b)).and_then(|v| {
            let outcome = v.get("outcome").and_then(serde_json::Value::as_str).unwrap_or("").to_string();
            Some((v.get("epoch")?.as_i64()?, v.get("waitSeconds").and_then(serde_json::Value::as_i64), outcome))
        });
        let stamp = answer.as_ref().map(|(e, w, _)| (*e, *w));
        if let Some(who) = crate::preflight::occupant(request, stamp, now, queued_life, default_answer_wait) {
            let (epoch, life, outcome) = match (who, request, &answer) {
                (crate::preflight::Occupant::Request, Some(e), _) => (e, queued_life, ""),
                (_, _, Some((e, w, o))) => (*e, crate::preflight::answer_life(*w, default_answer_wait), o.as_str()),
                _ => (now_ms, queued_life, ""),
            };
            return Err(Vacancy::Occupied(who, crate::preflight::busy_refusal(who, key, epoch, life, outcome, now)));
        }
        // What is left is a husk: nobody can still come back for it.
        let _ = std::fs::remove_file(&shared);
        let published = match kind {
            Kind::Plain => write_private_atomic(&dir.join(&name), bytes, false),
            Kind::Exact | Kind::Interrupt | Kind::FirstPrompt => publish_exclusive_locked(dir, &name, bytes, now_ms, (queued_life * 1000.0) as i64),
        };
        published.map_err(Vacancy::Failed)
    })
    .map_err(Vacancy::Failed)?
}

/// Remove the shared answer `<key>.result` only while it is the one for the request stamped `epoch_ms`: a
/// caller that comes late must not delete the answer of a line published after its own.
pub fn clear_shared_answer(dir: &Path, key: &str, epoch_ms: i64) -> bool {
    let path = dir.join(&answer_names(Kind::Plain, key, "")[0]);
    with_lock(dir, || {
        let same = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
            .is_some_and(|v| v.get("epoch").and_then(serde_json::Value::as_i64) == Some(epoch_ms));
        same && std::fs::remove_file(&path).is_ok()
    })
    .unwrap_or(false)
}

fn stamp_boot(bytes: &[u8], now_ms: i64, clock: &Clock) -> Option<Vec<u8>> {
    let session = clock.boot()?;
    let mut v: serde_json::Value = serde_json::from_slice(bytes).ok()?;
    v.as_object_mut()?.insert("boot".into(), serde_json::json!({"session": session, "monoMs": clock.mono_ms(), "wallMs": now_ms}));
    serde_json::to_vec(&v).ok()
}

/// The boot stamp of a request: absent (an older CLI), unreadable, or what `enqueue_with` wrote.
enum Stamp {
    Absent,
    Unreadable,
    Of { session: String, mono_ms: i64, wall_ms: i64 },
}

fn stamp_of(bytes: &[u8]) -> Stamp {
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(bytes) else { return Stamp::Unreadable };
    let Some(b) = v.get("boot") else { return Stamp::Absent };
    let read = || Some(Stamp::Of {
        session: b.get("session")?.as_str()?.to_string(),
        mono_ms: b.get("monoMs")?.as_i64()?,
        wall_ms: b.get("wallMs")?.as_i64()?,
    });
    read().unwrap_or(Stamp::Unreadable)
}

/// A marker `begin_write` left in an earlier boot (modified before `boot_wall_ms`) is removed, with the
/// request in its slot when that request is the one the marker names: it was being written when the
/// machine went down and is never typed again (the rule `claim` applies). A request of another id stays.
/// True only when a marker was removed; false when any reading is missing. Runs under the directory lock.
pub fn sweep_marker_from_earlier_boot(dir: &Path, slot_name: &str, boot_wall_ms: Option<i64>) -> bool {
    let Some(boot) = boot_wall_ms else { return false };
    if slot_name.is_empty() || slot_name.contains('/') {
        return false;
    }
    with_lock(dir, || {
        let marker = marker_path(dir, slot_name);
        let modified = std::fs::metadata(&marker)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .and_then(|d| i64::try_from(d.as_millis()).ok());
        let Some(at) = modified else { return false };
        if at >= boot {
            return false;
        }
        let id = marker_id(dir, slot_name);
        let slot = dir.join(slot_name);
        if id.is_some() && std::fs::read(&slot).ok().and_then(|b| identity(&b)) == id {
            let _ = std::fs::remove_file(&slot);
        }
        std::fs::remove_file(&marker).is_ok()
    })
    .unwrap_or(false)
}

/// Take a request back while it has not begun writing. True only when this call removed it.
pub fn withdraw(dir: &Path, kind: Kind, key: &str, expected: &[u8]) -> bool {
    crate::request::remove_if_same(dir, &kind.slot_name(key), expected)
}

/// The request in a slot as the supervisor read it, and the right to answer exactly that one.
#[derive(Debug)]
pub struct Claim {
    dir: PathBuf,
    kind: Kind,
    key: String,
    name: String,
    bytes: Vec<u8>,
    id: String,
}

/// Read the slot once. None when it is empty or unreadable, and when the request in it was already
/// handed to a writer (`begin_write` left its marker): that one is deleted here and never retried.
pub fn claim(dir: &Path, kind: Kind, key: &str) -> Option<Claim> {
    let name = kind.slot_name(key);
    with_lock(dir, || {
        let path = dir.join(&name);
        let bytes = std::fs::read(&path).ok()?;
        let id = identity(&bytes)?;
        match marker_id(dir, &name) {
            Some(m) if m == id => {
                let _ = std::fs::remove_file(&path);
                let _ = std::fs::remove_file(marker_path(dir, &name));
                return None;
            }
            Some(_) => {
                let _ = std::fs::remove_file(marker_path(dir, &name));
            }
            None => {}
        }
        // A guarded clear may move or reopen without calling begin_write. Its
        // claim is the commit point for withdrawal, under the same lock.
        if kind == Kind::Exact && crate::guarded_clear::reserved(&bytes) {
            write_private_atomic(&marker_path(dir, &name), id.as_bytes(), false).ok()?;
        }
        Some(Claim { dir: dir.to_path_buf(), kind, key: key.to_string(), name, bytes, id })
    })
    .ok()
    .flatten()
}

/// Why `begin_write` did not hand out a permit. Nothing was written in any of these.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum BeginRefusal {
    /// `now >= deadline` at the moment of asking.
    Expired,
    /// The request is no longer in its slot: the sender took it back, or another replaced it.
    Withdrawn,
    Io(String),
}

/// What `report` did.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Reported {
    Done,
    /// The request was withdrawn or replaced before anything was written; no answer was published.
    Lost,
}

impl Claim {
    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }

    pub fn request_id(&self) -> &str {
        &self.id
    }

    /// End withdrawal and get the permit that gates every write. `deadline_ms` is wall-clock.
    pub fn begin_write(&self, clock: &Clock, deadline_ms: i64) -> Result<WritePermit, BeginRefusal> {
        self.begin_write_at(clock, clock.wall_ms(), deadline_ms)
    }

    /// `begin_write` with the caller's own reading of the wall clock (`now_ms`), which the deadline and the
    /// request's stamp are measured against. A stamped request of this boot is also judged on the
    /// sleep-counting clock; another boot's, or one whose boot cannot be read, is refused as expired.
    pub fn begin_write_at(&self, clock: &Clock, now_ms: i64, deadline_ms: i64) -> Result<WritePermit, BeginRefusal> {
        // Both readings are taken on entry, before the lock is waited for: the wait counts against the
        // deadline, so a permit handed out after a long wait is already as old as the wait made it.
        let mono0 = clock.mono_ms();
        if now_ms >= deadline_ms {
            return Err(BeginRefusal::Expired);
        }
        let by_wall = mono0.saturating_add(deadline_ms.saturating_sub(now_ms));
        let deadline_mono = match (stamp_of(&self.bytes), clock.boot()) {
            (Stamp::Absent, _) => by_wall,
            (Stamp::Of { session, mono_ms, wall_ms }, Some(boot)) if session == boot => {
                let by_boot = mono_ms.saturating_add(deadline_ms.saturating_sub(wall_ms));
                if mono0 >= by_boot {
                    return Err(BeginRefusal::Expired);
                }
                by_wall.min(by_boot)
            }
            // Another boot's request, a stamp that cannot be read, or a machine whose boot cannot: fail closed.
            _ => return Err(BeginRefusal::Expired),
        };
        let outcome = with_lock(&self.dir, || {
            let held = std::fs::read(self.dir.join(&self.name)).is_ok_and(|b| same_json(&b, &self.bytes));
            if !held {
                return Err(BeginRefusal::Withdrawn);
            }
            write_private_atomic(&marker_path(&self.dir, &self.name), self.id.as_bytes(), false).map_err(|e| BeginRefusal::Io(format!("{e:?}")))
        });
        match outcome {
            Ok(Ok(())) => Ok(WritePermit::new(clock.clone(), deadline_mono)),
            Ok(Err(refusal)) => Err(refusal),
            Err(e) => Err(BeginRefusal::Io(format!("{e:?}"))),
        }
    }

    /// A writer that found it could not start (the terminal was busy) and wrote NOTHING gives the permit
    /// back: the marker goes, the request stays queued and may be withdrawn or claimed again. Never call
    /// this after a byte went out.
    pub fn abort_write(&self) {
        let _ = with_lock(&self.dir, || self.remove_own_marker());
    }

    /// Publish the answer, then remove exactly this request. `wrote` is whether `begin_write` ran for it.
    /// A request that never began writing and is no longer in its slot was withdrawn: nothing is
    /// published for it (its sender already left with `withdrawn`).
    pub fn report(self, answer: &[u8], wrote: bool) -> Result<Reported, Error> {
        with_lock(&self.dir, || {
            let path = self.dir.join(&self.name);
            let held = std::fs::read(&path).is_ok_and(|b| same_json(&b, &self.bytes));
            if !wrote && !held {
                return Ok(Reported::Lost);
            }
            // A lost answer must not leave the request behind: its bytes are already on the terminal, and a
            // request that stayed would be typed again. Every answer file is tried, the request is removed
            // regardless, and the first failure is what the caller hears.
            // Only the first file is the answer the caller reads; the second of a pinned request is the
            // older CLI's shared mirror, whose loss costs nothing here.
            let mut failed = None;
            for (i, name) in answer_names(self.kind, &self.key, &self.id).into_iter().enumerate() {
                if let Err(e) = write_private_atomic(&self.dir.join(name), answer, false) {
                    if i == 0 {
                        failed = Some(e);
                    }
                }
            }
            if held {
                let _ = std::fs::remove_file(&path);
            }
            self.remove_own_marker();
            failed.map_or(Ok(Reported::Done), Err)
        })?
    }

    /// Remove the slot's marker while it is THIS request's. Call under the directory lock.
    fn remove_own_marker(&self) {
        if marker_id(&self.dir, &self.name).as_deref() == Some(self.id.as_str()) {
            let _ = std::fs::remove_file(marker_path(&self.dir, &self.name));
        }
    }
}
