//! What Claude Code itself says about a running session: `<config home>/sessions/<pid>.json`. THE
//! ONLY FILE OPENED IS THAT ONE, named by the pid; the directory is never listed, because it also
//! holds `<pid>.<hash>.key` messaging credentials that the census must never open.
//!
//! The file belongs to a process only when its `procStart` (a UTC string despite the name, second precision; measured 2026-12-08, see `format_proc_start`)
//! equals the kernel's start time of that pid, so a leftover file of a dead process whose pid was
//! reused is never taken as the new one's. Same-second pid reuse is a named blind spot (design M6).

use serde::Deserialize;
use std::io::Read;
use std::path::{Path, PathBuf};

/// The oldest Claude Code whose registry this reads. Shortcut: not measured, set below every version
/// seen on the machine (2.1.339) so only an obviously old build is refused; raise it when one is found.
pub const MIN_REGISTRY_VERSION: &str = "2.1.300";

pub trait Fs {
    fn read(&self, path: &Path) -> std::io::Result<Vec<u8>>;
}

pub struct StdFs;

impl Fs for StdFs {
    fn read(&self, path: &Path) -> std::io::Result<Vec<u8>> {
        let mut out = Vec::new();
        std::fs::File::open(path)?.take(64 * 1024).read_to_end(&mut out)?;
        Ok(out)
    }
}

#[derive(Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub pid: u32,
    #[serde(rename = "procStart")]
    pub proc_start: String,
    pub version: String,
    pub status: String,
    #[serde(rename = "waitingFor")]
    pub waiting_for: Option<String>,
    pub cwd: Option<String>,
}

/// The config homes to look in: every account Tally knows (`claude:<dir name>` ids, the directory
/// being under `home`) plus the default `~/.claude`. Derived, never a fixed list: a home Tally does
/// not know is invisible by design (design M5), and one it does know is never skipped.
pub fn config_homes(home: &Path, account_ids: &[String]) -> Vec<PathBuf> {
    let mut homes = vec![home.join(".claude")];
    for id in account_ids {
        if let Some(dir) = id.strip_prefix("claude:").filter(|d| !d.is_empty() && !d.contains('/')) {
            let p = home.join(dir);
            if !homes.contains(&p) {
                homes.push(p);
            }
        }
    }
    homes
}

/// A UTC calendar breakdown of `unix_sec` (`tm_year` from 1900, `tm_mon` from 0).
pub fn utc(unix_sec: i64) -> libc::tm {
    // SAFETY: gmtime_r fills a plain-data struct from a value we own.
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::gmtime_r(&unix_sec, &mut tm) };
    tm
}

/// `Tue Dec  8 12:27:17 2026`: how Claude Code writes `procStart`, for the kernel's start second.
/// IN UTC, not local time (measured 2026-12-08 against `ps -o lstart` of pid 19443 on a UTC+8 Mac:
/// local 20:27:17, file 12:27:17; the design note says local, which is wrong). Pure, so the format
/// is pinned by a literal in the tests.
pub fn format_proc_start(unix_sec: i64) -> String {
    let tm = utc(unix_sec);
    const DAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
    const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    format!(
        "{} {} {:>2} {:02}:{:02}:{:02} {}",
        DAYS[tm.tm_wday as usize % 7],
        MONTHS[tm.tm_mon as usize % 12],
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec,
        tm.tm_year + 1900
    )
}

/// `2026-12-08T12:27:17Z`: a kernel start time (microseconds since the epoch) as ISO 8601 UTC, the
/// sub-second part dropped. What `tally session list --all` prints as `processStart`.
pub fn format_iso_utc(unix_us: i64) -> String {
    let tm = utc(unix_us.div_euclid(1_000_000));
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec
    )
}

fn version_parts(v: &str) -> Vec<u64> {
    v.split('.').map(|p| p.parse().unwrap_or(0)).collect()
}

pub fn version_at_least(version: &str, floor: &str) -> bool {
    version_parts(version) >= version_parts(floor)
}

/// The registry entry that belongs to the process `pid` started at `start_sec`, from the first home
/// that has one for exactly that start.
pub fn lookup(fs: &dyn Fs, homes: &[PathBuf], pid: u32, start_sec: i64) -> Option<Entry> {
    let expected = format_proc_start(start_sec);
    homes.iter().find_map(|h| {
        let bytes = fs.read(&h.join("sessions").join(format!("{pid}.json"))).ok()?;
        let e: Entry = serde_json::from_slice(&bytes).ok()?;
        (e.pid == pid && e.proc_start == expected).then_some(e)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proc_start_is_written_the_way_claude_code_writes_it() {
        // A live registry file of this machine: startedAt 1796732837816 ms, procStart below.
        assert_eq!(format_proc_start(1_796_732_837), "Tue Dec  8 12:27:17 2026");
        assert_eq!(format_proc_start(1_796_732_837 + 86_400 * 2), "Thu Dec 10 12:27:17 2026");
    }

    #[test]
    fn iso_utc_start_drops_the_subsecond_and_agrees_with_proc_start() {
        // Same second as the live registry file above: startedAt 1796732837816 ms.
        assert_eq!(format_iso_utc(1_796_732_837_816_000), "2026-12-08T12:27:17Z");
    }

    #[test]
    fn iso_utc_start_is_the_epoch_at_zero_and_moves_by_whole_days() {
        assert_eq!(format_iso_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_iso_utc(1_796_732_837_000_000 + 86_400 * 2 * 1_000_000), "2026-12-10T12:27:17Z");
    }

    #[test]
    fn homes_come_from_the_known_accounts() {
        let ids = ["claude:.claude2".to_string(), "claude:.claude8".into(), "codex:.codex".into(), "claude:.claude2".into(), "claude:../x".into()];
        let homes = config_homes(Path::new("/h"), &ids);
        assert_eq!(homes, vec![PathBuf::from("/h/.claude"), "/h/.claude2".into(), "/h/.claude8".into()]);
    }

    #[test]
    fn versions_compare_numerically() {
        assert!(version_at_least("2.1.339", "2.1.300"));
        assert!(version_at_least("2.10.0", "2.9.9"));
        assert!(!version_at_least("2.1.99", "2.1.300"));
    }
}
