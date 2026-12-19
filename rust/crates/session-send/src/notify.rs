//! Which wait events deserve a macOS notification: the only place that decides it. The app polls
//! `Notifier::poll` on a timer and turns each `Action` into a post or a removal; it keeps no state.
//!
//! A request is announced once, by its id, when it is `confirmed` (a permission prompt or a pending
//! question) and has stood for `hold_ms`. It is withdrawn when it resolves, drops back below
//! `confirmed`, or its session ends. `suspected` and `unknown` requests never post.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::Path;

use crate::approval::Adapter;
use serde::Deserialize;

/// A dialog that stands this long is worth interrupting for; shorter ones are mostly answered by an agent.
pub const DEFAULT_HOLD_MS: i64 = 30_000;
/// A fresh `Notifier` rebuilds the dialogs still open from this much of the spool's end.
const TAIL_BYTES: u64 = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    Post { id: String, kind: String, project: Option<String>, directory: Option<String>, child_pid: Option<u32> },
    Withdraw { id: String },
}

#[derive(Deserialize)]
struct Line {
    at: String,
    provider: String,
    kind: String,
    session: Option<Session>,
    request: Option<Request>,
}

#[derive(Deserialize)]
struct Session {
    key: String,
    directory: Option<String>,
    project: Option<String>,
    #[serde(rename = "childPid")]
    child_pid: Option<u32>,
    /// The supervisor that wrote the line: its pid and the start time (microseconds) it had then.
    #[serde(rename = "supervisorPid")]
    supervisor_pid: Option<i32>,
    #[serde(rename = "supervisorStartedAt")]
    supervisor_started_at: Option<i64>,
}

#[derive(Deserialize)]
struct Request {
    id: String,
    kind: String,
    confidence: String,
    since: String,
}

struct Held {
    adapter: Adapter,
    session_key: String,
    since_ms: i64,
    kind: String,
    project: Option<String>,
    directory: Option<String>,
    child_pid: Option<u32>,
    /// (pid, start) of the supervisor that wrote it; None for a line from before the spool carried them.
    supervisor: Option<(i32, i64)>,
    posted: bool,
}

pub struct Notifier {
    started_ms: i64,
    /// None until the first poll, which starts from the spool's tail instead of its head.
    offset: Option<u64>,
    inode: u64,
    /// An unfinished last line, completed by the next poll.
    carry: Vec<u8>,
    open: BTreeMap<String, Held>,
    /// Ids that resolved: a replayed `wait.opened` for one of them must not bring it back.
    closed: BTreeSet<(Adapter, String, String)>,
    /// Lines that did not parse, for whoever wants to know the spool is being misread.
    pub skipped: u64,
    /// The kernel start time (microseconds) of a pid, when it is running: a request whose supervisor is
    /// gone, or whose pid now belongs to another process, can no longer be waiting for anyone.
    start: Option<fn(i32) -> Option<i64>>,
}

impl Notifier {
    pub fn new(now_ms: i64) -> Notifier {
        Notifier { started_ms: now_ms, offset: None, inode: 0, carry: Vec::new(), open: BTreeMap::new(), closed: BTreeSet::new(), skipped: 0, start: None }
    }

    /// Checks every open request's supervisor with `start` before anything posts; an unreadable pid counts as gone.
    pub fn with_start(mut self, start: fn(i32) -> Option<i64>) -> Notifier {
        self.start = Some(start);
        self
    }

    pub fn poll(&mut self, spool: &Path, now_ms: i64, hold_ms: i64) -> io::Result<Vec<Action>> {
        let mut file = std::fs::File::open(spool)?;
        let meta = file.metadata()?;
        let (len, ino) = (meta.len(), meta.ino());
        // After a rotation only events newer than this notifier count: older ones were never seen live.
        let mut min_at = None;
        let (from, skip_partial) = match self.offset {
            None => (len.saturating_sub(TAIL_BYTES), len > TAIL_BYTES),
            Some(o) if ino != self.inode || len < o => {
                min_at = Some(self.started_ms);
                (0, false)
            }
            Some(o) => (o, false),
        };
        if from != self.offset.unwrap_or(from) {
            self.carry.clear();
        }
        self.inode = ino;
        file.seek(SeekFrom::Start(from))?;
        let mut buf = std::mem::take(&mut self.carry);
        file.take(len - from).read_to_end(&mut buf)?;
        self.offset = Some(len);
        let mut out = Vec::new();
        let mut rest = &buf[..];
        if skip_partial {
            rest = rest.iter().position(|&b| b == b'\n').map_or(&[][..], |i| &rest[i + 1..]);
        }
        while let Some(i) = rest.iter().position(|&b| b == b'\n') {
            self.apply(&rest[..i], min_at, &mut out);
            rest = &rest[i + 1..];
        }
        self.carry = rest.to_vec();
        if let Some(start) = self.start {
            self.open.retain(|id, h| {
                let alive = h.supervisor.is_none_or(|(pid, at)| start(pid) == Some(at));
                if !alive {
                    // Withdraw even when this instance never posted it: after an app restart the earlier instance's notice
                    // is still on screen, and the Swift side removes by id, a no-op for an id that was never delivered.
                    out.push(Action::Withdraw { id: id.clone() });
                    self.closed.insert((h.adapter, h.session_key.clone(), id.clone()));
                }
                alive
            });
        }
        for (id, h) in self.open.iter_mut().filter(|(_, h)| !h.posted && now_ms - h.since_ms >= hold_ms) {
            h.posted = true;
            out.push(Action::Post { id: id.clone(), kind: h.kind.clone(), project: h.project.clone(), directory: h.directory.clone(), child_pid: h.child_pid });
        }
        Ok(out)
    }

    fn apply(&mut self, raw: &[u8], min_at: Option<i64>, out: &mut Vec<Action>) {
        let Ok(line) = serde_json::from_slice::<Line>(raw) else {
            self.skipped += 1;
            return;
        };
        if let Some(min) = min_at {
            if !iso_ms(&line.at).is_some_and(|t| t >= min) {
                return;
            }
        }
        let adapter = Adapter::for_provider(&line.provider);
        if !adapter.capabilities().reminder { return; }
        // An id alone cannot update or dismiss a different provider's dialog.
        if let Some(held) = line.request.as_ref().and_then(|r| self.open.get(&r.id)) {
            if held.adapter != adapter || line.session.as_ref().map(|s| &s.key) != Some(&held.session_key) {
                return;
            }
        }
        match (line.kind.as_str(), line.request, line.session) {
            ("wait.opened" | "wait.updated", Some(r), Some(s)) => {
                if adapter.should_remind(&r.kind, &r.confidence) {
                    let Some(since_ms) = iso_ms(&r.since) else {
                        self.skipped += 1;
                        return;
                    };
                    if !self.closed.contains(&(adapter, s.key.clone(), r.id.clone())) {
                        let held = self.open.entry(r.id).or_insert_with(|| Held {
                            adapter, session_key: s.key, since_ms, kind: r.kind.clone(), project: s.project, directory: s.directory, child_pid: s.child_pid,
                            supervisor: s.supervisor_pid.zip(s.supervisor_started_at), posted: false,
                        });
                        // A registry update can refine a permission into a question before the hold expires.
                        if line.kind == "wait.updated" { held.kind = r.kind; }
                    }
                } else if line.kind == "wait.updated" {
                    self.drop_open(&r.id, out);
                }
            }
            ("wait.resolved", Some(r), Some(s)) => {
                self.drop_open(&r.id, out);
                self.closed.insert((adapter, s.key, r.id));
            }
            ("session.ended", _, Some(s)) => {
                let ids: Vec<String> = self.open.iter().filter(|(_, h)| h.adapter == adapter && h.session_key == s.key).map(|(id, _)| id.clone()).collect();
                for id in ids {
                    self.drop_open(&id, out);
                    self.closed.insert((adapter, s.key.clone(), id));
                }
            }
            _ => {}
        }
    }

    fn drop_open(&mut self, id: &str, out: &mut Vec<Action>) {
        if self.open.remove(id).is_some_and(|h| h.posted) {
            out.push(Action::Withdraw { id: id.to_string() });
        }
    }
}

/// Milliseconds since the epoch of `YYYY-MM-DDTHH:MM:SS(.fff)Z`, the one stamp the spool writes.
fn iso_ms(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() < 20 || b[b.len() - 1] != b'Z' || b[4] != b'-' || b[7] != b'-' || b[10] != b'T' || b[13] != b':' || b[16] != b':' {
        return None;
    }
    let num = |r: std::ops::Range<usize>| s.get(r)?.parse::<i64>().ok();
    let (y, mo, d) = (num(0..4)?, num(5..7)?, num(8..10)?);
    let (h, mi, sec) = (num(11..13)?, num(14..16)?, num(17..19)?);
    let frac = match b.len() {
        20 => 0,
        22..=24 if b[19] == b'.' => num(20..b.len() - 1)? * [100, 10, 1][b.len() - 22],
        _ => return None,
    };
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) {
        return None;
    }
    // Howard Hinnant's days_from_civil.
    let y = if mo <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * ((mo + 9) % 12) + 2) / 5 + d - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    Some(((days * 86_400 + h * 3_600 + mi * 60 + sec) * 1000) + frac)
}

#[cfg(test)]
mod tests {
    use super::iso_ms;

    #[test]
    fn stamps_match_known_epochs() {
        assert_eq!(iso_ms("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(iso_ms("2000-03-01T00:00:00.5Z"), Some(951_868_800_500));
        assert_eq!(iso_ms("2026-12-12T09:52:50.596Z"), Some(1_797_069_170_596));
        assert_eq!(iso_ms("2026-12-12 09:52:50Z"), None);
    }
}
