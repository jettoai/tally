//! Transfer the supervisor's own state across exec. Nothing is put in the
//! environment, a named file, or the agent's terminal. All failure paths
//! before exec leave the old loop in charge of the very same child.
use std::ffi::CString;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use tally_agent_census::proc::{Probe, SysProbe};

const MAX_PACKET: usize = 192 * 1024;
const VALIDATED: i32 = 73;

fn packet(bytes: &[u8]) -> io::Result<UnixStream> {
    if bytes.is_empty() || bytes.len() > MAX_PACKET {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let (reader, mut writer) = UnixStream::pair()?;
    // No writer thread may be needed after exec. A full buffer defers the
    // upgrade, even if this kernel cannot raise the socket buffer size.
    let capacity = MAX_PACKET as libc::c_int;
    for (sock, option) in [(&reader, libc::SO_RCVBUF), (&writer, libc::SO_SNDBUF)] {
        unsafe {
            libc::setsockopt(
                sock.as_raw_fd(),
                libc::SOL_SOCKET,
                option,
                (&capacity as *const libc::c_int).cast(),
                std::mem::size_of_val(&capacity) as _,
            );
        }
    }
    writer.set_nonblocking(true)?;
    writer.write_all(bytes)?;
    Ok(reader)
}

fn flags(fd: RawFd) -> io::Result<i32> {
    let value = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if value < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(value)
    }
}

fn set_flags(fd: RawFd, value: i32) -> io::Result<()> {
    if unsafe { libc::fcntl(fd, libc::F_SETFD, value) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

struct Inherit(Vec<(RawFd, i32)>);
impl Inherit {
    fn include(&mut self, fd: RawFd) -> io::Result<()> {
        if fd < 3 || self.0.iter().any(|&(old, _)| old == fd) {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let original = flags(fd)?;
        set_flags(fd, original & !libc::FD_CLOEXEC)?;
        self.0.push((fd, original));
        Ok(())
    }
}
impl Drop for Inherit {
    fn drop(&mut self) {
        for &(fd, original) in &self.0 {
            let _ = set_flags(fd, original);
        }
    }
}

fn same_child(child: u32, start: i64) -> bool {
    SysProbe
        .process(child)
        .is_some_and(|row| row.ppid == std::process::id() && row.start_us == start && start > 0)
}

fn preflight(path: &str, bytes: &[u8]) -> io::Result<bool> {
    let input: OwnedFd = packet(bytes)?.into();
    let mut check = Command::new(path)
        .arg("__tally-live-check")
        .stdin(Stdio::from(input))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let deadline = Instant::now() + Duration::from_millis(1100);
    loop {
        match check.try_wait() {
            Ok(Some(status)) => return Ok(status.code() == Some(VALIDATED)),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(4)),
            _ => {
                // This is our disposable decoder, never the supervised agent.
                let _ = check.kill();
                let _ = check.wait();
                return Ok(false);
            }
        }
    }
}

fn image(path: &str) -> io::Result<(u64, u64, i64, i64)> {
    let meta = std::fs::symlink_metadata(path)?;
    if !meta.is_file() || !path.starts_with('/') {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    Ok((meta.dev(), meta.ino(), meta.mtime(), meta.mtime_nsec()))
}

/// A macOS volume-relative directory reference pins the *bundle* being
/// checked across a subsequent atomic Sparkle swap. Hold the directory
/// open to rule out inode reuse. On a volume with no such lookup, defer.
pub struct Prepared {
    _directory: File,
    installed: String,
    pinned: String,
    fingerprint: (u64, u64, i64, i64),
    child: u32,
    start: i64,
    socket: UnixStream,
    keep: Vec<i32>,
}

fn pinned_helper(path: &str) -> io::Result<(File, String)> {
    let path = Path::new(path);
    if path.file_name().and_then(|s| s.to_str()) != Some("tally") {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let directory = File::open(path.parent().ok_or(io::ErrorKind::InvalidInput)?)?;
    let meta = directory.metadata()?;
    let pinned = format!("/.vol/{}/{}/tally", meta.dev(), meta.ino());
    Ok((directory, pinned))
}

pub fn prepare(
    path: String,
    bytes: &[u8],
    child: u32,
    start: i64,
    keep: Vec<i32>,
) -> io::Result<Prepared> {
    let fingerprint = image(&path)?;
    let (directory, pinned) = pinned_helper(&path)?;
    if !same_child(child, start) || image(&pinned)? != fingerprint || !preflight(&pinned, bytes)? {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(Prepared {
        _directory: directory,
        installed: path,
        pinned,
        fingerprint,
        child,
        start,
        socket: packet(bytes)?,
        keep,
    })
}

impl Prepared {
    /// Caller blocks termination signals and checks the old loop's exit
    /// flag after preflight. On failure all inherited fd flags roll back.
    pub fn replace(&self, previous_mask: u32) -> io::Result<()> {
        let path = CString::new(self.pinned.as_str())?;
        let argv0 = CString::new(self.installed.as_str())?;
        let fd = CString::new(self.socket.as_raw_fd().to_string())?;
        let mask = CString::new(previous_mask.to_string())?;
        let args = [
            argv0.as_ptr(),
            c"__tally-live-adopt".as_ptr(),
            fd.as_ptr(),
            mask.as_ptr(),
            std::ptr::null(),
        ];
        let mut inherit = Inherit(Vec::new());
        for &item in &self.keep {
            inherit.include(item)?;
        }
        inherit.include(self.socket.as_raw_fd())?;
        if !same_child(self.child, self.start)
            || image(&self.installed)? != self.fingerprint
            || image(&self.pinned)? != self.fingerprint
        {
            return Err(io::ErrorKind::InvalidData.into());
        }
        unsafe {
            libc::execv(path.as_ptr(), args.as_ptr());
        }
        Err(io::Error::last_os_error())
    }
}

/// Consume only a private snapshot socket. A mistaken invocation with a
/// terminal or pipe as input must not consume even one byte of user input.
pub fn receive(fd: i32) -> Option<Vec<u8>> {
    if fd != 0 && fd < 3 {
        return None;
    }
    let mut address: libc::sockaddr_storage = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of_val(&address) as libc::socklen_t;
    if unsafe {
        libc::getsockname(
            fd,
            (&mut address as *mut libc::sockaddr_storage).cast(),
            &mut len,
        )
    } != 0
        || address.ss_family as i32 != libc::AF_UNIX
    {
        return None;
    }
    // Duplicate for the read, leaving ownership of the original to the caller.
    let copy = unsafe { libc::dup(fd) };
    if copy < 0 {
        return None;
    }
    let stream = unsafe { UnixStream::from_raw_fd(copy) };
    stream.set_nonblocking(true).ok()?;
    let mut bytes = Vec::new();
    stream
        .take(MAX_PACKET as u64 + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    (1..=MAX_PACKET).contains(&bytes.len()).then_some(bytes)
}

pub fn adopt(child: u32, start: i64, keep: &[i32]) -> bool {
    // The old image checked this generation immediately before exec and sent it
    // in the private handoff. During exit, proc_pidinfo can disappear before
    // waitid reports a waitable status. Wait briefly for that transition without
    // consuming it. A waitable child is trusted only on that handoff path: once
    // its BSD record vanishes the kernel no longer exposes its original start.
    start > 0 && adoption_child(child, start)
        && keep.iter().all(|&fd| {
            fd >= 3
                && flags(fd)
                    .and_then(|old| set_flags(fd, old | libc::FD_CLOEXEC))
                    .is_ok()
        })
}

fn adoption_child(child: u32, start: i64) -> bool {
    let deadline = Instant::now() + Duration::from_secs(1);
    loop {
        if let Some(row) = SysProbe.process(child) {
            if row.ppid == std::process::id() && row.start_us > 0 {
                return row.start_us == start;
            }
            // A readable, fully identified different process is never ours.
            if row.ppid > 1 && row.start_us > 0 { return false; }
        }
        match tally_terminal_host::proc_tty::child_exit_status(child) {
            Some(true) => return true,
            Some(false) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(1)),
            _ => return false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exit_in_the_exec_gap_still_reaches_the_normal_reaper() {
        let mut child = Command::new("/bin/sh")
            .args(["-c", "read line; exit 7"])
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let pid = child.id();
        let start = SysProbe.process(pid).unwrap().start_us;
        assert!(same_child(pid, start));
        assert!(!adopt(pid, start + 1, &[]));
        assert!(!adopt(std::process::id(), start, &[]));
        drop(child.stdin.take());
        let deadline = Instant::now() + Duration::from_secs(5);
        while same_child(pid, start) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(!same_child(pid, start));
        let can_finish = adopt(pid, start, &[]);
        assert_eq!(child.wait().unwrap().code(), Some(7));
        assert!(can_finish);
        assert!(!adopt(pid, start, &[]));
    }

    #[test]
    fn another_bundle_swap_cannot_redirect_the_validated_path() {
        let root = std::env::temp_dir().join(format!("tally-live-pin-{}", std::process::id()));
        std::fs::create_dir(&root).unwrap();
        let first = root.join("live");
        std::fs::create_dir(&first).unwrap();
        let file = first.join("tally");
        std::fs::write(&file, b"first").unwrap();
        let (_directory, pinned) = pinned_helper(file.to_str().unwrap()).unwrap();
        std::fs::rename(&first, root.join("parked")).unwrap();
        std::fs::create_dir(&first).unwrap();
        std::fs::write(&file, b"second").unwrap();
        assert_eq!(std::fs::read(pinned).unwrap(), b"first");
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn packet_round_trip_and_limits() {
        let data = vec![42; 65536];
        let socket = packet(&data).unwrap();
        assert_eq!(receive(socket.as_raw_fd()).unwrap(), data);
        assert!(packet(&vec![1; MAX_PACKET + 1]).is_err());
        assert!(packet(&[]).is_err());
        assert!(receive(-1).is_none());
    }
    #[test]
    fn failed_handoff_restores_descriptor_flags() {
        let socket = packet(b"hello").unwrap();
        let fd = socket.as_raw_fd();
        let original = flags(fd).unwrap();
        assert_ne!(original & libc::FD_CLOEXEC, 0);
        {
            let mut guard = Inherit(Vec::new());
            guard.include(fd).unwrap();
            assert_eq!(flags(fd).unwrap() & libc::FD_CLOEXEC, 0);
            assert!(guard.include(fd).is_err());
            assert!(guard.include(1).is_err());
        }
        assert_eq!(flags(fd).unwrap(), original);
        assert!(!adopt(std::process::id(), 0, &[fd]));
        assert!(!preflight("/usr/bin/true", b"not validated").unwrap());
    }
}
