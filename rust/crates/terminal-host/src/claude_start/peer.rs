//! Who is on the other end of the report: kernel facts, not claims. A process is named by its pid AND
//! its kernel start time (a pid alone is reused), and the reporter must stand below the child this
//! supervisor started, which stands directly below the supervisor. The nonce only says which spawn a
//! report belongs to; it never proves who sent it.

use serde::{Deserialize, Serialize};
#[cfg(target_os = "macos")]
use crate::proc_tty::bsd_info;
use crate::proc_tty::start_text;

#[derive(Debug, PartialEq, Eq, Clone, Serialize, Deserialize)]
pub struct Stamp {
    pub pid: u32,
    pub start: String,
}

impl Stamp {
    /// The stamp of a live process, None when it cannot be read.
    pub fn of(pid: u32) -> Option<Stamp> {
        start_text(pid).map(|start| Stamp { pid, start })
    }
}

/// The processes from `pid` up to and including `top`, each with its start time: `[pid, parent, ..., top]`.
/// None when `top` is not reached within `max` steps or any link cannot be read (an unknown parent is
/// not evidence of descent).
#[cfg(target_os = "macos")]
pub fn chain_to(pid: u32, top: u32, max: usize) -> Option<Vec<Stamp>> {
    let mut out = vec![Stamp::of(pid)?];
    let mut at = pid;
    for _ in 0..max {
        if at == top {
            return Some(out);
        }
        let parent = bsd_info(at)?.pbi_ppid;
        if parent <= 1 || parent == at {
            return None;
        }
        out.push(Stamp::of(parent)?);
        at = parent;
    }
    (at == top).then_some(out)
}

/// The path of the executable `pid` runs, None when unreadable.
#[cfg(target_os = "macos")]
pub fn exe_path(pid: u32) -> Option<std::path::PathBuf> {
    let mut buf = vec![0u8; 4096];
    // SAFETY: the buffer is valid for its stated length; the kernel writes at most that many bytes.
    let n = unsafe { libc::proc_pidpath(pid as libc::c_int, buf.as_mut_ptr().cast(), buf.len() as u32) };
    (n > 0).then(|| std::path::PathBuf::from(String::from_utf8_lossy(&buf[..n as usize]).into_owned()))
}

#[cfg(not(target_os = "macos"))]
pub fn exe_path(_pid: u32) -> Option<std::path::PathBuf> {
    None
}

/// The name of the process (for evidence lines only, never for a decision).
#[cfg(target_os = "macos")]
pub fn comm(pid: u32) -> String {
    bsd_info(pid).map(|i| i.pbi_comm.iter().take_while(|c| **c != 0).map(|c| *c as u8 as char).collect()).unwrap_or_default()
}

#[cfg(not(target_os = "macos"))]
pub fn comm(_pid: u32) -> String {
    String::new()
}

/// What a received report's chain says about a child: Claude's own child started by this supervisor,
/// the reporter below it by at most `max_between` steps, nothing else in between that is the supervisor.
#[derive(Debug, PartialEq, Eq)]
pub enum Standing {
    /// `[reporter, ..., child, supervisor]` with the child directly under the supervisor.
    Below,
    /// A real chain to the supervisor that does not pass through this child (a sibling, an older
    /// child, a nested Claude whose own child is not ours).
    Elsewhere,
}

/// Judges a chain taken when the report arrived against the stamps this generation knows.
pub fn standing(chain: &[Stamp], supervisor: &Stamp, child: &Stamp, max_between: usize) -> Standing {
    let n = chain.len();
    let ok = n >= 3 && n <= 3 + max_between && chain[n - 1] == *supervisor && chain[n - 2] == *child;
    if ok { Standing::Below } else { Standing::Elsewhere }
}

#[cfg(not(target_os = "macos"))]
pub fn chain_to(_pid: u32, _top: u32, _max: usize) -> Option<Vec<Stamp>> {
    None
}
