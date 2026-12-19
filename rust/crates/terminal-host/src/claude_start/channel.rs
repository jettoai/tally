//! The supervisor's end of the report channel: one Unix socket per spawn, in a private folder, served by
//! one bounded thread that is ready before the child starts. A report is kept only after the kernel
//! has said who sent it (user, pid, executable) and the sender's chain up to the supervisor was read
//! twice and agreed; the sender is still alive then because it waits for the answer. Whether that
//! chain runs through THIS spawn's child is decided later by `LaunchIdentity`, which may not know the
//! child yet when an early report arrives.

use super::peer::{chain_to, exe_path, Stamp};
use crate::Error;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::os::unix::io::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// One report line, the largest the server reads.
pub const MAX_PACKET: usize = 16 * 1024;
/// Reports kept waiting for the supervisor to look.
pub const MAX_PENDING: usize = 16;
/// Reading one report, from connect to the newline.
pub const DEADLINE: Duration = Duration::from_secs(1);
/// How far up a reporter's chain is walked before giving up.
const MAX_CHAIN: usize = 8;

/// What the hook sends: only the fields that name a conversation, nothing of the hook's other input.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Packet {
    pub v: u8,
    pub nonce: String,
    /// The sender's own pid; must equal the kernel's peer pid.
    pub pid: u32,
    pub event: String,
    pub source: String,
    pub session_id: String,
    pub transcript_path: String,
    pub cwd: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Received {
    pub seq: u64,
    pub packet: Packet,
    /// `[reporter, ..., supervisor]` as the kernel showed it when the report came.
    pub chain: Vec<Stamp>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Config {
    pub nonce: String,
    pub supervisor: Stamp,
    /// The one executable a reporter may run.
    pub reporter_exe: PathBuf,
    /// Where the private folder is made (`/private/tmp` in the app, a scratch folder in tests).
    pub base: PathBuf,
}

struct Shared {
    queue: Mutex<VecDeque<Received>>,
    refused: Mutex<Vec<&'static str>>,
    lost: AtomicU64,
    seq: AtomicU64,
    stop: AtomicBool,
}

#[derive(Serialize, Deserialize)]
pub struct ChannelSnapshot { path: PathBuf, dir: PathBuf, cfg: Config, queue: Vec<Received>, lost: u64, seq: u64 }

impl ChannelSnapshot {
    pub fn matches(&self, path: &std::path::Path, supervisor: &Stamp) -> bool {
        self.path == path && &self.cfg.supervisor == supervisor && self.queue.len() <= MAX_PENDING
    }
}

pub struct Channel {
    pub path: PathBuf,
    dir: PathBuf,
    shared: Arc<Shared>,
    thread: Option<std::thread::JoinHandle<()>>,
    listener: UnixListener,
    cfg: Config,
}

#[cfg(target_os = "macos")]
pub(crate) fn peer(stream: &UnixStream) -> Option<(u32, u32)> {
    let fd = stream.as_raw_fd();
    let (mut uid, mut gid, mut pid) = (0 as libc::uid_t, 0 as libc::gid_t, 0 as libc::pid_t);
    let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    // SAFETY: valid out-pointers of the sizes the calls state, on a descriptor this thread owns.
    unsafe {
        if libc::getpeereid(fd, &mut uid, &mut gid) != 0 {
            return None;
        }
        if libc::getsockopt(fd, libc::SOL_LOCAL, libc::LOCAL_PEERPID, std::ptr::addr_of_mut!(pid).cast(), &mut len) != 0 {
            return None;
        }
    }
    Some((uid, pid as u32))
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn peer(_stream: &UnixStream) -> Option<(u32, u32)> {
    None
}

fn read_line(stream: &mut UnixStream) -> Option<Vec<u8>> {
    let start = Instant::now();
    let mut out = Vec::new();
    let mut byte = [0u8; 1024];
    loop {
        let left = DEADLINE.checked_sub(start.elapsed())?;
        stream.set_read_timeout(Some(left.max(Duration::from_millis(1)))).ok()?;
        let n = stream.read(&mut byte).ok().filter(|n| *n > 0)?;
        out.extend_from_slice(&byte[..n]);
        if let Some(end) = out.iter().position(|b| *b == b'\n') {
            out.truncate(end);
            return Some(out);
        }
        if out.len() > MAX_PACKET {
            return None;
        }
    }
}

/// The report on one connection, or the reason it is not kept.
fn accept_one(stream: &mut UnixStream, cfg: &Config) -> Result<(Packet, Vec<Stamp>), &'static str> {
    let (uid, pid) = peer(stream).ok_or("peer_unknown")?;
    let line = read_line(stream).ok_or("unreadable")?;
    let packet: Packet = serde_json::from_slice(&line).map_err(|_| "bad_packet")?;
    vet(packet, uid, pid, cfg, &Os)
}

/// What the kernel is asked about a sender. The server asks `Os`; a test hands in its own answers, so
/// the judgement below can be driven with a sender of another user or a parent that changes between
/// two reads, neither of which a test can make the real kernel produce.
pub trait Kernel {
    fn euid(&self) -> u32;
    fn exe(&self, pid: u32) -> Option<PathBuf>;
    /// `[pid, parent, ..., top]`, see `peer::chain_to`.
    fn chain(&self, pid: u32, top: u32) -> Option<Vec<Stamp>>;
}

pub struct Os;

impl Kernel for Os {
    fn euid(&self) -> u32 {
        // SAFETY: geteuid has no preconditions.
        unsafe { libc::geteuid() }
    }
    fn exe(&self, pid: u32) -> Option<PathBuf> {
        exe_path(pid)
    }
    fn chain(&self, pid: u32, top: u32) -> Option<Vec<Stamp>> {
        chain_to(pid, top, MAX_CHAIN)
    }
}

/// Whether a parsed report from the connection (`uid`, `pid` as the kernel says) is kept, with the
/// sender's chain; otherwise the reason it is not.
pub fn vet(packet: Packet, uid: u32, pid: u32, cfg: &Config, k: &dyn Kernel) -> Result<(Packet, Vec<Stamp>), &'static str> {
    if uid != k.euid() {
        return Err("other_user");
    }
    if packet.v != 1 || packet.nonce != cfg.nonce || packet.pid != pid {
        return Err("wrong_nonce_or_pid");
    }
    let (theirs, ours) = (k.exe(pid).and_then(|p| std::fs::canonicalize(p).ok()), std::fs::canonicalize(&cfg.reporter_exe).ok());
    if theirs.is_none() || theirs != ours {
        return Err("foreign_executable");
    }
    // Read twice: a sender whose parent changes between the reads is not the process it looked like.
    let (first, second) = (k.chain(pid, cfg.supervisor.pid), k.chain(pid, cfg.supervisor.pid));
    match (first, second) {
        (Some(a), Some(b)) if a == b && a.last() == Some(&cfg.supervisor) => Ok((packet, a)),
        _ => Err("chain_unproven"),
    }
}

impl Channel {
    pub fn open(cfg: Config) -> Result<Channel, Error> {
        let dir = cfg.base.join(format!("tally-{}", crate::random_hex(6)?));
        std::fs::DirBuilder::new().mode(0o700).create(&dir)?;
        let path = dir.join("s");
        let listener = UnixListener::bind(&path).map_err(|e| {
            let _ = std::fs::remove_dir(&dir);
            Error(format!("bind {}: {e}", path.display()))
        })?;
        let ready = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).and_then(|()| listener.set_nonblocking(true));
        if let Err(e) = ready {
            let _ = std::fs::remove_file(&path);
            let _ = std::fs::remove_dir(&dir);
            return Err(e.into());
        }
        let shared = Arc::new(Shared { queue: Mutex::new(VecDeque::new()), refused: Mutex::new(vec![]), lost: AtomicU64::new(0), seq: AtomicU64::new(0), stop: AtomicBool::new(false) });
        let worker_listener = listener.try_clone()?;
        let thread = Self::serve(shared.clone(), cfg.clone(), worker_listener, false);
        Ok(Channel { path, dir, shared, thread: Some(thread), listener, cfg })
    }

    fn serve(worker: Arc<Shared>, thread_cfg: Config, listener: UnixListener, transition: bool) -> std::thread::JoinHandle<()> {
        std::thread::spawn(move || {
            let mut draining_transition = transition;
            while !worker.stop.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let _ = stream.set_write_timeout(Some(DEADLINE));
                        let answer = match accept_one(&mut stream, &thread_cfg) {
                            Ok((packet, chain)) => {
                                let mut queue = worker.queue.lock().unwrap();
                                if queue.len() >= MAX_PENDING {
                                    worker.lost.fetch_add(1, Ordering::SeqCst);
                                    "no\n"
                                } else {
                                    queue.push_back(Received { seq: worker.seq.fetch_add(1, Ordering::SeqCst), packet, chain });
                                    "ok\n"
                                }
                            }
                            Err(why) => {
                                if draining_transition { worker.lost.fetch_add(1, Ordering::SeqCst); }
                                let mut log = worker.refused.lock().unwrap();
                                if log.len() < 64 {
                                    log.push(why);
                                }
                                "no\n"
                            }
                        };
                        let _ = stream.write_all(answer.as_bytes());
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => { draining_transition = false; std::thread::sleep(Duration::from_millis(20)) },
                    Err(_) => std::thread::sleep(Duration::from_millis(100)),
                }
            }
        })
    }

    pub fn freeze(&mut self) -> Result<ChannelSnapshot, Error> {
        self.shared.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.take() {
            if t.join().is_err() {
                self.shared.lost.fetch_add(1, Ordering::SeqCst);
                self.resume(true)?;
                return Err(Error("channel worker panicked".into()));
            }
        }
        Ok(ChannelSnapshot { path: self.path.clone(), dir: self.dir.clone(), cfg: self.cfg.clone(),
            queue: self.shared.queue.lock().unwrap().iter().cloned().collect(),
            lost: self.shared.lost.load(Ordering::SeqCst), seq: self.shared.seq.load(Ordering::SeqCst) })
    }
    pub fn resume(&mut self, transition: bool) -> Result<(), Error> {
        if self.thread.is_some() { return Ok(()); }
        let listener = self.listener.try_clone()?;
        self.shared.stop.store(false, Ordering::SeqCst);
        self.thread = Some(Self::serve(self.shared.clone(), self.cfg.clone(), listener, transition));
        Ok(())
    }
    pub fn fd(&self) -> RawFd { self.listener.as_raw_fd() }
    pub unsafe fn restore(snapshot: ChannelSnapshot, fd: RawFd) -> Result<Self, Error> {
        let duplicated = libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0);
        if duplicated < 0 { return Err(std::io::Error::last_os_error().into()); }
        let listener = UnixListener::from_raw_fd(duplicated);
        if listener.local_addr()?.as_pathname() != Some(snapshot.path.as_path())
            || snapshot.path.parent() != Some(snapshot.dir.as_path())
            || snapshot.queue.len() > MAX_PENDING {
            return Err(Error("live launch listener does not match snapshot".into()));
        }
        listener.set_nonblocking(true)?;
        let shared = Arc::new(Shared { queue: Mutex::new(snapshot.queue.into()), refused: Mutex::new(vec![]),
            lost: AtomicU64::new(snapshot.lost), seq: AtomicU64::new(snapshot.seq), stop: AtomicBool::new(false) });
        let thread = Self::serve(shared.clone(), snapshot.cfg.clone(), listener.try_clone()?, true);
        Ok(Channel { path: snapshot.path, dir: snapshot.dir, cfg: snapshot.cfg, shared, listener, thread: Some(thread) })
    }

    /// Takes every report waiting, oldest first.
    pub fn take(&self) -> Vec<Received> {
        self.shared.queue.lock().unwrap().drain(..).collect()
    }

    /// How many reports were dropped because the queue was full. A nonzero count means a report the
    /// supervisor never saw: the window's identity must be confirmed again, not assumed.
    pub fn lost(&self) -> u64 {
        self.shared.lost.load(Ordering::SeqCst)
    }

    /// Why reports were refused, in order (capped); for evidence lines and tests.
    pub fn refusals(&self) -> Vec<&'static str> {
        self.shared.refused.lock().unwrap().clone()
    }

    /// Stops serving and removes the socket and its folder (only the ones this channel made).
    pub fn close(&mut self) {
        self.shared.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
        let _ = std::fs::remove_file(&self.path);
        let _ = std::fs::remove_dir(&self.dir);
    }
}

impl Drop for Channel {
    fn drop(&mut self) {
        self.close();
    }
}

#[cfg(test)]
mod live_tests {
    use super::*;
    #[test]
    fn freeze_resume_keeps_pending_and_detects_unverifiable_backlog() {
        let tmp = std::env::temp_dir().join(format!("tally-identity-live-{}", std::process::id()));
        std::fs::create_dir_all(&tmp).unwrap();
        let supervisor = Stamp { pid: std::process::id(), start: "stamp".into() };
        let mut channel = Channel::open(Config { nonce: "secret".into(), supervisor,
            reporter_exe: std::env::current_exe().unwrap(), base: tmp.clone() }).unwrap();
        let snap = channel.freeze().unwrap();
        let bytes = serde_json::to_vec(&snap).unwrap();
        let decoded: ChannelSnapshot = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(decoded.path, channel.path);
        let mut client = UnixStream::connect(&channel.path).unwrap();
        client.write_all(b"{}\n").unwrap();
        drop(client);
        channel.resume(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        while channel.lost() == 0 && Instant::now() < deadline { std::thread::sleep(Duration::from_millis(10)); }
        assert_eq!(channel.lost(), 1);
        channel.close();
        std::fs::remove_dir(tmp).unwrap();
    }
}
