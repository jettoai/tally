//! What the kernel says about a process: its controlling terminal and its parent. Used to show that
//! a herdr terminal's program runs on the same terminal device as the supervisor that claims it.

/// An unreaped child still belongs to this supervisor and its PID cannot be
/// reused. Leave its exit status for the normal reaper after exec.
#[cfg(target_os = "macos")]
pub fn pending_child_exit(pid: u32) -> bool {
    child_exit_status(pid) == Some(true)
}

/// `Some(false)` is a child that has not yet become waitable, `None` is not
/// an observable child. WNOWAIT leaves the status for the supervisor's reaper.
#[cfg(target_os = "macos")]
pub fn child_exit_status(pid: u32) -> Option<bool> {
    if pid <= 1 || pid > i32::MAX as u32 {
        return None;
    }
    loop {
        // SAFETY: info has the native layout. WNOWAIT only observes the exit.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let options = libc::WNOHANG | libc::WEXITED | libc::WNOWAIT;
        if unsafe { libc::waitid(libc::P_PID, pid, &mut info, options) } == 0 {
            return Some(info.si_pid == pid as i32);
        }
        if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            return None;
        }
    }
}

#[cfg(not(target_os = "macos"))]
pub fn child_exit_status(_: u32) -> Option<bool> { None }

#[cfg(not(target_os = "macos"))]
pub fn pending_child_exit(_: u32) -> bool {
    false
}

/// `/dev/ttysNNN` of the terminal `pid` is attached to, None when it has none or does not exist.
#[cfg(target_os = "macos")]
pub fn controlling_tty(pid: u32) -> Option<String> {
    use std::os::unix::fs::MetadataExt;
    let dev = bsd_info(pid)?.e_tdev;
    // NODEV: no controlling terminal.
    if dev == u32::MAX {
        return None;
    }
    std::fs::read_dir("/dev")
        .ok()?
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("ttys"))
        .find(|e| std::fs::metadata(e.path()).is_ok_and(|m| m.rdev() == u64::from(dev)))
        .map(|e| e.path().to_string_lossy().into_owned())
}

/// The kernel's BSD record of `pid` (parent, user, start time, terminal device); None when it cannot be read.
#[cfg(target_os = "macos")]
pub fn bsd_info(pid: u32) -> Option<libc::proc_bsdinfo> {
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    // SAFETY: `info` is a plain-data struct of exactly `size` bytes that the kernel fills in.
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let n = unsafe { libc::proc_pidinfo(pid as libc::c_int, libc::PROC_PIDTBSDINFO, 0, std::ptr::addr_of_mut!(info).cast(), size) };
    (n == size).then_some(info)
}

/// The kernel start time of `pid` in the text a supervisor publishes as its start (microseconds since
/// the epoch, decimal; same value as `ProcessIdentity.startedAt` in Swift): None when it cannot be read.
#[cfg(target_os = "macos")]
pub fn start_text(pid: u32) -> Option<String> {
    let i = bsd_info(pid)?;
    let us = i64::try_from(i.pbi_start_tvsec).ok()?.checked_mul(1_000_000)?.checked_add(i64::try_from(i.pbi_start_tvusec).ok()?)?;
    Some(us.to_string())
}

/// Whether `pid` is `ancestor` or runs below it. A process that cannot be read ends the walk
/// with false: an unknown parent is not evidence of descent.
#[cfg(target_os = "macos")]
pub fn is_same_or_descendant(pid: u32, ancestor: u32) -> bool {
    let mut at = pid;
    for _ in 0..64 {
        if at == ancestor {
            return true;
        }
        match bsd_info(at).map(|i| i.pbi_ppid) {
            Some(parent) if parent > 1 && parent != at => at = parent,
            _ => return false,
        }
    }
    false
}

#[cfg(not(target_os = "macos"))]
pub fn controlling_tty(_pid: u32) -> Option<String> {
    None
}

#[cfg(not(target_os = "macos"))]
pub fn start_text(_pid: u32) -> Option<String> {
    None
}

#[cfg(not(target_os = "macos"))]
pub fn is_same_or_descendant(pid: u32, ancestor: u32) -> bool {
    pid == ancestor
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_process_is_its_own_ancestor_and_its_parents_child() {
        let me = unsafe { libc::getpid() } as u32;
        assert!(is_same_or_descendant(me, me));
        assert!(!is_same_or_descendant(me, u32::MAX - 1));
        #[cfg(target_os = "macos")]
        assert!(is_same_or_descendant(me, unsafe { libc::getppid() } as u32));
    }

    #[test]
    fn a_live_process_has_a_recent_start_and_a_gone_one_has_none() {
        let me = unsafe { libc::getpid() } as u32;
        assert_eq!(start_text(u32::MAX - 1), None);
        #[cfg(target_os = "macos")]
        {
            let us: i64 = start_text(me).expect("this process has a start").parse().unwrap();
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_micros() as i64;
            assert!((0..3_600_000_000).contains(&(now - us)), "start {us} vs now {now}");
        }
        #[cfg(not(target_os = "macos"))]
        assert_eq!(start_text(me), None);
    }

    #[test]
    fn a_process_that_is_gone_has_no_terminal() {
        assert_eq!(controlling_tty(u32::MAX - 1), None);
    }
}
