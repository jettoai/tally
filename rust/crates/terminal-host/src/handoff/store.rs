//! The write protocol of the snapshot: lock, re-read inside the lock, one transition, temp file,
//! fsync, rename, directory fsync (the seven steps of the design, in `Store::transact`).
//!
//! `handoff.lock` is a fixed file that is never replaced, so every process queues on the same inode.
//! A holder that dies releases it with its descriptor. Nothing inside the lock waits on a child, a
//! pty, a copy or another lock. The lock is polled with a deadline (`Limits::lock_deadline`): a
//! caller that cannot get it in time is told `Busy` and decides, nothing waits unboundedly.

use super::machine::Refusal;
use super::Snapshot;
use serde::Deserialize;
use std::cell::Cell;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub const FILE: &str = "handoff.json";
const BACKOFF_FIRST: Duration = Duration::from_micros(500);
const BACKOFF_CAP: Duration = Duration::from_millis(8);
pub const LOCK: &str = "handoff.lock";
const TMP_PREFIX: &str = ".handoff-tmp-";

#[derive(Debug, PartialEq, Eq, Clone)]
pub enum Error {
    /// The lock was not free within the deadline.
    Busy,
    /// There is no snapshot: refused, never an empty store.
    Missing,
    Unreadable(String),
    UnknownVersion(u32),
    Corrupt(String),
    /// The result would not fit (or would not leave room to finish what is open).
    Full { bytes: usize },
    /// Nothing was committed.
    Io(String),
    /// The new file may already be visible but its durability is not confirmed: check by request id, then `resync`.
    Unconfirmed(String),
    Refused(Refusal),
}

/// One pause between lock tries: half of `wait` plus jitter up to the other half, never past `left`.
fn backoff_pause(wait: Duration, jitter: &mut u64, left: Duration) -> Duration {
    *jitter ^= *jitter << 13;
    *jitter ^= *jitter >> 7;
    *jitter ^= *jitter << 17;
    (wait / 2 + Duration::from_nanos(*jitter % (wait.as_nanos() as u64 / 2 + 1))).min(left)
}

fn next_wait(wait: Duration) -> Duration {
    (wait * 2).min(BACKOFF_CAP)
}

/// Nothing was committed because an I/O or serialization step failed.
fn io(e: impl std::fmt::Display) -> Error {
    Error::Io(e.to_string())
}

impl From<Refusal> for Error {
    fn from(r: Refusal) -> Error {
        Error::Refused(r)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Step {
    Lock,
    Write1,
    Write2,
    SyncFile,
    Rename,
    SyncDir,
}

/// A point of the write protocol, reported before (`after` false) and after the step ran.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Stage {
    pub step: Step,
    pub after: bool,
}

/// Test seam: sees every step; an `Err` makes that step fail, and the process may kill itself here.
pub type Hook = Arc<dyn Fn(Stage) -> std::io::Result<()> + Send + Sync>;

#[derive(Clone, Copy, Debug)]
pub struct Limits {
    pub soft: usize,
    pub hard: usize,
    pub lock_deadline: Duration,
}

impl Default for Limits {
    fn default() -> Limits {
        Limits { soft: 4 << 20, hard: 8 << 20, lock_deadline: Duration::from_millis(250) }
    }
}

/// What a transaction is: taking in new work (needs room to finish it later) or finishing work.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Intake {
    Accept,
    Finish,
}

#[derive(Clone, Copy, Default, Debug)]
pub struct Timing {
    /// How many times the lock was tried (1 when it was free).
    pub lock_attempts: u32,
    pub wait_us: u64,
    pub hold_us: u64,
    pub total_us: u64,
}

pub struct Store {
    dir: PathBuf,
    pub limits: Limits,
    hook: Option<Hook>,
    last: Cell<Timing>,
    attempts: Cell<u32>,
}

// Held for its descriptor: closing it releases the flock.
struct Guard(#[allow(dead_code)] std::fs::File);

#[derive(Deserialize)]
struct Probe {
    header: ProbeHeader,
}
#[derive(Deserialize)]
struct ProbeHeader {
    schema: u32,
}

impl Store {
    /// The store of the Tally home `tally` (`~/.tally`): `<tally>/handoff/`.
    pub fn open(tally: &Path) -> Store {
        Store { dir: tally.join("handoff"), limits: Limits::default(), hook: None, last: Cell::new(Timing::default()), attempts: Cell::new(0) }
    }

    pub fn with_hook(mut self, hook: Hook) -> Store {
        self.hook = Some(hook);
        self
    }

    pub fn with_limits(mut self, limits: Limits) -> Store {
        self.limits = limits;
        self
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn file(&self) -> PathBuf {
        self.dir.join(FILE)
    }

    /// Lock tries of the most recent transaction, successful or not (a `Busy` one included).
    pub fn last_lock_attempts(&self) -> u32 {
        self.attempts.get()
    }

    pub fn last_timing(&self) -> Timing {
        self.last.get()
    }

    fn step(&self, step: Step, op: impl FnOnce() -> std::io::Result<()>) -> Result<(), (std::io::Error, bool)> {
        if let Some(h) = &self.hook {
            h(Stage { step, after: false }).map_err(|e| (e, false))?;
        }
        op().map_err(|e| (e, false))?;
        if let Some(h) = &self.hook {
            h(Stage { step, after: true }).map_err(|e| (e, true))?;
        }
        Ok(())
    }

    /// The lock, within `Limits::lock_deadline` on the monotonic clock. After the first refusal the
    /// wait doubles from 0.5 ms to a cap of 8 ms with jitter (never past the time that is left), the
    /// deadline is checked again once the lock is held, and a lock taken too late is released and
    /// answered with `Busy`. Nothing here retries beyond the deadline: the caller decides.
    fn lock(&self) -> Result<Guard, Error> {
        let started = Instant::now();
        let deadline = started + self.limits.lock_deadline;
        std::fs::create_dir_all(&self.dir).map_err(io)?;
        std::fs::set_permissions(&self.dir, std::os::unix::fs::PermissionsExt::from_mode(0o700)).map_err(io)?;
        let f = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).mode(0o600).open(self.dir.join(LOCK)).map_err(io)?;
        let mut wait = BACKOFF_FIRST;
        let mut attempts = 0u32;
        let mut jitter = (u64::from(std::process::id()) << 32) ^ started.elapsed().as_nanos() as u64 ^ 0x9e37_79b9_7f4a_7c15;
        loop {
            attempts += 1;
            // SAFETY: flock on a descriptor this function owns; released when it closes.
            if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
                if Instant::now() >= deadline {
                    self.attempts.set(attempts);
                    return Err(Error::Busy); // `f` closes here: the lock is released
                }
                break;
            }
            if std::io::Error::last_os_error().kind() != std::io::ErrorKind::WouldBlock {
                return Err(Error::Io(std::io::Error::last_os_error().to_string()));
            }
            let now = Instant::now();
            if now >= deadline {
                self.attempts.set(attempts);
                return Err(Error::Busy);
            }
            std::thread::sleep(backoff_pause(wait, &mut jitter, deadline - now));
            if Instant::now() >= deadline {
                // Woken at the deadline: no further try, a lock taken now would only be released again.
                self.attempts.set(attempts);
                return Err(Error::Busy);
            }
            wait = next_wait(wait);
        }
        self.attempts.set(attempts);
        self.step(Step::Lock, || Ok(())).map_err(|(e, _)| Error::Io(e.to_string()))?;
        Ok(Guard(f))
    }

    /// The snapshot as it is on disk, without the lock (a replacement is atomic, so what is read is
    /// one whole version). Missing, unreadable, unknown-version and corrupt files are each refused.
    pub fn read(&self) -> Result<Snapshot, Error> {
        let bytes = match std::fs::read(self.file()) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(Error::Missing),
            Err(e) => return Err(Error::Unreadable(e.to_string())),
        };
        let probe: Probe = serde_json::from_slice(&bytes).map_err(|e| Error::Corrupt(e.to_string()))?;
        if probe.header.schema != super::SCHEMA {
            return Err(Error::UnknownVersion(probe.header.schema));
        }
        let snap: Snapshot = serde_json::from_slice(&bytes).map_err(|e| Error::Corrupt(e.to_string()))?;
        snap.check().map_err(Error::Corrupt)?;
        Ok(snap)
    }

    /// Make the store: the explicit migration step. Whether it was made now (false: it was there).
    /// Every other operation refuses a missing snapshot.
    pub fn create(&self, generation: &str) -> Result<bool, Error> {
        let _g = self.lock()?;
        match self.read() {
            Ok(_) => return Ok(false),
            Err(Error::Missing) => {}
            Err(e) => return Err(e),
        }
        self.clean_tmp();
        let bytes = serde_json::to_vec(&Snapshot::empty(generation.into())).map_err(io)?;
        self.publish(&bytes)?;
        Ok(true)
    }

    /// Make the current file durable again after `Unconfirmed`: the revision that is on disk now.
    pub fn resync(&self) -> Result<u64, Error> {
        let _g = self.lock()?;
        let snap = self.read()?;
        let f = std::fs::File::open(self.file()).map_err(io)?;
        f.sync_all().map_err(io)?;
        std::fs::File::open(&self.dir).and_then(|d| d.sync_all()).map_err(io)?;
        Ok(snap.header.revision)
    }

    /// Every writer holds the lock while its temp file exists, so any temp file seen under the lock is dead.
    fn clean_tmp(&self) {
        for e in std::fs::read_dir(&self.dir).into_iter().flatten().flatten() {
            if e.file_name().to_string_lossy().starts_with(TMP_PREFIX) {
                let _ = std::fs::remove_file(e.path());
            }
        }
    }

    /// One transaction: lock, re-read, run `f` over the snapshot, and commit when `f` changed it.
    /// A refusal or an error leaves the file exactly as it was.
    pub fn transact<R>(&self, now_ms: u64, intake: Intake, f: impl FnOnce(&mut Snapshot) -> Result<R, Refusal>) -> Result<R, Error> {
        let t0 = Instant::now();
        let _g = self.lock()?;
        let t1 = Instant::now();
        let mut snap = self.read()?;
        self.clean_tmp();
        snap.dirty = false;
        // What finishing started from: it may never leave the document owing more than it did (see `commit`).
        let before = (intake == Intake::Finish).then(|| std::fs::metadata(self.file()).map_or(0, |m| m.len() as usize) + snap.owed_bytes());
        let r = f(&mut snap)?;
        if snap.dirty {
            self.commit(&mut snap, now_ms, before)?;
        }
        self.last.set(Timing { lock_attempts: self.attempts.get(), wait_us: (t1 - t0).as_micros() as u64, hold_us: t1.elapsed().as_micros() as u64, total_us: t0.elapsed().as_micros() as u64 });
        Ok(r)
    }

    /// `before`: for a Finish, the size plus the room owed when the transaction began.
    fn commit(&self, snap: &mut Snapshot, now_ms: u64, before: Option<usize>) -> Result<(), Error> {
        snap.header.revision += 1;
        snap.prune(now_ms);
        let mut bytes = serde_json::to_vec(&snap).map_err(io)?;
        if bytes.len() > self.limits.soft {
            snap.compact(self.limits.soft / 4 * 3);
            bytes = serde_json::to_vec(&snap).map_err(io)?;
        }
        // Every commit leaves room to finish everything already taken in: size + owed <= hard. Finishing
        // (an interruption, a recovery) is reserved for when the work was taken in, so it passes; if it
        // somehow does not, it is still let through when it owes no more than it did, so recovery itself
        // can never be what is refused.
        let total = bytes.len() + snap.owed_bytes();
        if bytes.len() > self.limits.hard || (total > self.limits.hard && !before.is_some_and(|b| total <= b)) {
            return Err(Error::Full { bytes: bytes.len() });
        }
        self.publish(&bytes)
    }

    /// Steps 5 and 6: a unique temp file written whole and synced, an atomic replacement, then the
    /// directory entry synced; success is only reported after the last.
    fn publish(&self, bytes: &[u8]) -> Result<(), Error> {
        let tmp = self.dir.join(format!("{TMP_PREFIX}{}-{}", std::process::id(), crate::random_hex(6).map_err(|e| Error::Io(e.0))?));
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp).map_err(io)?;
        let mid = bytes.len() / 2;
        let written = self
            .step(Step::Write1, || f.write_all(&bytes[..mid]))
            .and_then(|()| self.step(Step::Write2, || f.write_all(&bytes[mid..])))
            .and_then(|()| self.step(Step::SyncFile, || f.sync_all()));
        if let Err((e, _)) = written {
            let _ = std::fs::remove_file(&tmp);
            return Err(Error::Io(e.to_string()));
        }
        match self.step(Step::Rename, || std::fs::rename(&tmp, self.file())) {
            Ok(()) => {}
            Err((e, false)) => {
                let _ = std::fs::remove_file(&tmp);
                return Err(Error::Io(e.to_string()));
            }
            Err((e, true)) => return Err(Error::Unconfirmed(e.to_string())),
        }
        self.step(Step::SyncDir, || std::fs::File::open(&self.dir).and_then(|d| d.sync_all())).map_err(|(e, _)| Error::Unconfirmed(e.to_string()))
    }
}

#[cfg(test)]
mod backoff_tests {
    use super::*;

    const SEEDS: [u64; 4] = [0, 1, u64::MAX, 0x9e37_79b9_7f4a_7c15];
    const NOMINAL_US: [u64; 8] = [500, 1000, 2000, 4000, 8000, 8000, 8000, 8000];

    #[test]
    fn the_wait_doubles_from_half_a_millisecond_to_a_cap_of_eight_and_each_pause_is_half_to_all_of_it() {
        for seed in SEEDS {
            let (mut wait, mut jitter) = (BACKOFF_FIRST, seed);
            for want_us in NOMINAL_US {
                assert_eq!(wait, Duration::from_micros(want_us), "seed {seed}");
                let pause = backoff_pause(wait, &mut jitter, Duration::from_secs(1));
                assert!(pause >= wait / 2 && pause <= wait, "seed {seed}: {pause:?} for {wait:?}");
                wait = next_wait(wait);
            }
        }
    }

    #[test]
    fn a_pause_never_passes_the_time_left() {
        let left = Duration::from_micros(100);
        for seed in SEEDS {
            let mut jitter = seed;
            assert!(backoff_pause(BACKOFF_CAP, &mut jitter, left) <= left, "seed {seed}");
        }
    }

    /// The clock-free form of "about 28 to 51 tries in 200 ms": every sleep takes exactly its pause.
    #[test]
    fn a_200_ms_deadline_takes_15_to_80_tries() {
        for seed in SEEDS {
            let (mut wait, mut jitter, mut elapsed, mut tries) = (BACKOFF_FIRST, seed, Duration::ZERO, 0u32);
            let deadline = Duration::from_millis(200);
            loop {
                tries += 1;
                if elapsed >= deadline {
                    break;
                }
                elapsed += backoff_pause(wait, &mut jitter, deadline - elapsed);
                if elapsed >= deadline {
                    break;
                }
                wait = next_wait(wait);
            }
            assert!((15..=80).contains(&tries), "seed {seed}: {tries} tries");
        }
    }
}
