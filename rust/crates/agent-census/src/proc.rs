//! The machine as the census reads it: the process table and four single answers about one process.
//! `Probe` is the seam: the real one (`SysProbe`) asks the kernel, tests hand in a table. Reads only;
//! nothing here signals a process.

use crate::env::Env;
use std::collections::HashMap;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcRow {
    pub pid: u32,
    pub ppid: u32,
    pub uid: u32,
    /// Kernel start time in microseconds: the same unit as `ProcessIdentity.startedAt` in Swift and
    /// as the `TALLY_SUPERVISOR_STARTED_AT` stamp, so a pid reused later never compares equal.
    pub start_us: i64,
    /// The controlling terminal device; None when the process has none.
    pub tty_dev: Option<u32>,
    /// `proc_pidpath`: the executable's real path (not the process name); None when unreadable.
    pub exe: Option<String>,
    /// `pbi_comm`, the name the program calls itself: only ever a shortlist for a row whose `exe` is None.
    pub comm: String,
}

/// `row`'s parent, grandparent and so on, nearest first: at most 64, ending at pid 1 or at the first
/// ancestor missing from `table`.
pub fn ancestors<'a>(row: &ProcRow, table: &'a HashMap<u32, &'a ProcRow>) -> impl Iterator<Item = &'a ProcRow> + 'a {
    let mut at = row.ppid;
    std::iter::from_fn(move || {
        if at <= 1 {
            return None;
        }
        let p = *table.get(&at)?;
        at = p.ppid;
        Some(p)
    })
    .take(64)
}

pub trait Probe {
    fn processes(&self) -> Vec<ProcRow>;
    /// One process, or None when it is gone or unreadable. The default scans `processes()`; the real
    /// probe asks the kernel for that pid alone.
    fn process(&self, pid: u32) -> Option<ProcRow> {
        self.processes().into_iter().find(|r| r.pid == pid)
    }
    /// Whether argument 1 of `pid` satisfies `test`. The argument itself is neither returned nor kept.
    fn argv1_matches(&self, pid: u32, test: &dyn Fn(&str) -> bool) -> bool;
    /// The saved exec path and argument 0 of `pid`: the two fields that survive a package upgrade
    /// replacing the file `proc_pidpath` would have named.
    fn exec_head(&self, pid: u32) -> Option<(String, String)>;
    /// One environment variable of `pid`, never the whole environment.
    fn env_value(&self, pid: u32, key: &str) -> Env;
    fn cwd(&self, pid: u32) -> Option<String>;
    /// `/dev/ttysNNN` of the terminal `pid` is attached to.
    fn tty_path(&self, pid: u32) -> Option<String>;
}

pub struct SysProbe;

#[cfg(target_os = "macos")]
impl Probe for SysProbe {
    fn processes(&self) -> Vec<ProcRow> {
        // The fill call returns a COUNT of pids, not bytes (the trap noted in ProcessTreeReaders.swift),
        // clamped to the buffer because processes may start between the sizing call and the fill.
        let capacity = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
        if capacity <= 0 {
            return vec![];
        }
        let mut pids = vec![0 as libc::c_int; capacity as usize];
        let bytes = (pids.len() * std::mem::size_of::<libc::c_int>()) as libc::c_int;
        let got = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), bytes) };
        pids.truncate((got.max(0) as usize).min(pids.len()));
        pids.into_iter().filter(|p| *p > 0).filter_map(|p| sys_row(p as u32)).collect()
    }

    fn process(&self, pid: u32) -> Option<ProcRow> {
        sys_row(pid)
    }

    fn argv1_matches(&self, pid: u32, test: &dyn Fn(&str) -> bool) -> bool {
        crate::env::read_procargs(pid).is_some_and(|b| crate::env::arg1_matches(&b, test))
    }

    fn exec_head(&self, pid: u32) -> Option<(String, String)> {
        crate::env::read_procargs(pid).and_then(|b| crate::env::head(&b))
    }

    fn env_value(&self, pid: u32, key: &str) -> Env {
        crate::env::read_procargs(pid).map_or(Env::Unreadable, |b| crate::env::value(&b, key))
    }

    fn cwd(&self, pid: u32) -> Option<String> {
        // SAFETY: a plain-data struct of exactly `size` bytes that the kernel fills in.
        let mut info: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as libc::c_int;
        let n = unsafe { libc::proc_pidinfo(pid as libc::c_int, libc::PROC_PIDVNODEPATHINFO, 0, std::ptr::addr_of_mut!(info).cast(), size) };
        if n != size {
            return None;
        }
        // SAFETY: vip_path is a NUL-terminated MAXPATHLEN buffer (libc spells it as 32x32 chars).
        let bytes: &[u8] = unsafe { std::slice::from_raw_parts(info.pvi_cdir.vip_path.as_ptr().cast(), 1024) };
        let end = bytes.iter().position(|b| *b == 0)?;
        (end > 0).then(|| String::from_utf8_lossy(&bytes[..end]).into_owned())
    }

    fn tty_path(&self, pid: u32) -> Option<String> {
        tally_terminal_host::proc_tty::controlling_tty(pid)
    }
}

#[cfg(target_os = "macos")]
fn sys_row(pid: u32) -> Option<ProcRow> {
    let i = tally_terminal_host::proc_tty::bsd_info(pid)?;
    let start_us = i64::try_from(i.pbi_start_tvsec).ok()?.checked_mul(1_000_000)?.checked_add(i64::try_from(i.pbi_start_tvusec).ok()?)?;
    Some(ProcRow {
        pid,
        ppid: i.pbi_ppid,
        uid: i.pbi_uid,
        start_us,
        tty_dev: (i.e_tdev != u32::MAX).then_some(i.e_tdev),
        exe: exe_path(pid as libc::c_int),
        comm: String::from_utf8_lossy(&i.pbi_comm.iter().take_while(|c| **c != 0).map(|c| *c as u8).collect::<Vec<u8>>()).into_owned(),
    })
}

#[cfg(target_os = "macos")]
fn exe_path(pid: libc::c_int) -> Option<String> {
    // PROC_PIDPATHINFO_MAXSIZE is four path lengths.
    let mut buf = vec![0u8; 4096];
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    (n > 0).then(|| String::from_utf8_lossy(&buf[..n as usize]).into_owned())
}

#[cfg(not(target_os = "macos"))]
impl Probe for SysProbe {
    fn processes(&self) -> Vec<ProcRow> {
        vec![]
    }
    fn argv1_matches(&self, _: u32, _: &dyn Fn(&str) -> bool) -> bool {
        false
    }
    fn exec_head(&self, _: u32) -> Option<(String, String)> {
        None
    }
    fn env_value(&self, _: u32, _: &str) -> Env {
        Env::Unreadable
    }
    fn cwd(&self, _: u32) -> Option<String> {
        None
    }
    fn tty_path(&self, _: u32) -> Option<String> {
        None
    }
}
