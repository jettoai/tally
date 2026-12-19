//! `--wait`: one line was sent, and this follows the provider's own record until the turn THAT line
//! started has ended, or the deadline does.
//!
//! WHO DECIDES WHAT. The verdict (which turn, whether it ended, how) is `claude_state::ClaudeTurn` /
//! `CodexTurn`, and nothing here reads a record for itself: a Stop, an idle state or a quiet file never
//! completes a wait, only the turn judge's `Completed` does. What this owns is the file around it: the
//! whole history is fed first (so the previous turn can be recognised), `submit()` marks the cursor,
//! then appended bytes are fed on every `poll`. One deadline, started at `open`, covers queueing, the
//! receipt and the turn, because the caller opens the wait BEFORE it queues the line.
//!
//! WHO TYPED IT. Records alone never say whether this request or another input opened a turn. The
//! supervisor's receipt for a pinned `--wait` line carries the evidence (`Receipt`: which release row
//! let it through, the Return time, for Codex the confirmed turn id); `attach` checks it names THIS
//! request and window, and the judge then admits only the one prompt written inside its window. A
//! wait that is never given evidence (an older supervisor, a lost receipt) ends `unconfirmed`, and
//! `unconfirmed` may mean the line WAS typed: callers must not resend on it. NAMED BLIND SPOTS are in
//! `claude_state::WaitEvidence`.
//!
//! THE ANSWER IS SEALED, NOT RETURNED EARLY. A held end is a candidate: the poll that finds one reads
//! on to the file's length at that moment (no cap), counting any second prompt of the same text, and
//! only then answers. What is written after that never changes it.
//!
//! THE CURSOR is the first record boundary at or after the file's length at `open`: a record that
//! straddles that length is history whole, so the rest of it landing later is never this request's.
//! A wait only ends when the judge says the verdict is settled (`settled()`) or the deadline passes: an
//! `Unconfirmed` a later record may still resolve is read on, so the answer does not depend on how the
//! polls cut the bytes. The poll that finds the deadline passed reads the file to its current length
//! first, so what was written before the deadline is never reported as a timeout.
//!
//! A replaced, shortened or rewritten file, and a conversation that moved on, are `invalidated`: the
//! cursor belonged to a file that is no longer there, so nothing that follows can be attributed.
//! "Rewritten" is judged on two fixed windows per poll, never the whole prefix: the last 4 KiB read and
//! the first 4 KiB after the cursor (where the request's own prompt sits).
//! NAMED BLIND SPOTS. A same-length in-place rewrite of the history before the cursor, or of the middle
//! between the two windows, is not detected: reading the whole prefix on every poll costs megabytes per
//! poll on a long turn. A Claude window launched through the sdk-cli entry never writes `turn_duration`,
//! a slash command or a task-notification does not open a model turn: those end `timed_out` with the
//! reason the judge gave (`prompt_not_seen`, `no_turn_duration`), never as `completed`.
//! `--result-text`: only the judge's own `Completed` carries `resultText`, taken from the turn it attributed.
//! WHERE A TIMEOUT STOOD. `timed_out` carries `phase` (phase.rs), read from the window's state card the
//! caller reports with `note_window` before each poll; it is the last reading, not a history, and a
//! dialog is never inferred from silence.

use crate::phase::{self, BlockedOn};
use crate::result::Completion;
use claude_state::codex::CodexTurn;
use claude_state::{ClaudeTurn, TurnState, TurnVerdict, WaitEvidence};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// Longest wait a caller may ask for: the longest a queued line lives (SessionInputRequest.swift).
pub const MAX_TIMEOUT_SECS: u64 = 900;
/// Read at most this much per `poll`, so a huge append cannot stall the caller's loop.
const READ_CAP: u64 = 8 << 20;
const CHUNK: usize = 1 << 20;
/// How much of the last bytes read, and of the bytes read from the cursor on, is kept to notice a file
/// rewritten in place under the same inode.
const TAIL: usize = 4096;

enum Judge {
    Claude(ClaudeTurn),
    Codex(CodexTurn),
}

pub struct Wait {
    judge: Judge,
    path: PathBuf,
    /// Bytes of the file fed so far.
    offset: u64,
    /// The file's length when the wait was opened: the submit cursor is the first record boundary at or after it.
    arm_from: u64,
    /// Where `submit()` was called; `None` until a record boundary at or after `arm_from` was fed.
    cursor: Option<u64>,
    /// The last byte fed (a record boundary is a newline) and the last `TAIL` bytes fed.
    last_byte: Option<u8>,
    tail: Vec<u8>,
    /// The first `TAIL` bytes fed from the cursor on: the span the request's own prompt is written in.
    head: Vec<u8>,
    inode: u64,
    started: Instant,
    timeout: Duration,
    claude: bool,
    /// True once `submit()` was called: from then on a settled verdict stops the feeding.
    armed: bool,
    /// Wall clock at `open`: a Return before it cannot belong to this wait.
    opened_ms: i64,
    has_evidence: bool,
    /// The child process the receipt was attached for: a dialog card counts only when it is about this one.
    pin_child: Option<u32>,
    /// `--result-text`: a `completed` answer carries the turn's own last text.
    want_text: bool,
    /// The dialog the window's state record reported at the last `note_window`; each call replaces it.
    window: Option<BlockedOn>,
    /// The wait's answer once it has one: a settled verdict or the deadline. Final.
    done: Option<Completion>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum OpenError {
    UnknownProvider,
    Unreadable(String),
}

#[derive(Debug)]
pub enum Poll {
    Pending,
    Done(Completion),
}

/// What the supervisor's receipt says about one pinned `--wait` request.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Receipt {
    pub version: u32,
    pub request_id: String,
    pub child_pid: u32,
    pub child_start: String,
    pub released_by: String,
    pub return_at_ms: i64,
    pub turn_id: Option<String>,
}

const CLAUDE_RELEASES: [&str; 3] = ["claudeStopSettled", "claudeQuietComposer", "claudeQuietWithSubagents"];
const CODEX_RELEASES: [&str; 1] = ["codexObserverIdle"];

/// How a wait ends for a reason its file cannot see. No arbitrary text: the only successful ending is
/// the judge's sealed `Completed`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    /// The line was withdrawn, or refused as expired, before anything was typed.
    NotTyped,
    /// The window's supervisor went away while waiting.
    WindowClosed,
    /// The receipt carried no usable evidence for this request.
    NoEvidence,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

fn inode(meta: &std::fs::Metadata) -> u64 {
    std::os::unix::fs::MetadataExt::ino(meta)
}

impl Wait {
    /// Feed the provider's record from its first byte, then mark the cursor. `text` is exactly what
    /// will be typed. Call BEFORE the line is queued: the deadline starts here.
    pub fn open(provider: &str, path: &Path, text: &str, timeout: Duration) -> Result<Wait, OpenError> {
        let claude = match provider {
            "claude" => true,
            "codex" => false,
            _ => return Err(OpenError::UnknownProvider),
        };
        let started = Instant::now();
        let mut file = std::fs::File::open(path).map_err(|e| OpenError::Unreadable(e.to_string()))?;
        let meta = file.metadata().map_err(|e| OpenError::Unreadable(e.to_string()))?;
        let judge = if claude { Judge::Claude(ClaudeTurn::new(text)) } else { Judge::Codex(CodexTurn::new(text)) };
        let mut w = Wait { judge, path: path.to_path_buf(), offset: 0, arm_from: meta.len(), cursor: None, last_byte: None, tail: Vec::new(), head: Vec::new(), inode: inode(&meta), started, timeout, claude, armed: false, opened_ms: now_ms(), has_evidence: false, pin_child: None, want_text: false, window: None, done: None };
        // The history is read in full: a prompt typed before this wait, and the close of the turn it
        // started, must be on the cursor's near side or they would be taken for this request's.
        w.pump(&mut file, u64::MAX).map_err(OpenError::Unreadable)?;
        w.arm_at_boundary();
        Ok(w)
    }

    fn feed(&mut self, bytes: &[u8]) {
        let Some(&last) = bytes.last() else { return };
        if self.cursor.is_some() {
            let room = TAIL - self.head.len();
            self.head.extend_from_slice(&bytes[..room.min(bytes.len())]);
        }
        match &mut self.judge {
            Judge::Claude(t) => t.feed(bytes),
            Judge::Codex(t) => t.feed(bytes),
        }
        self.offset += bytes.len() as u64;
        self.last_byte = Some(last);
    }

    /// Mark the cursor if everything fed so far ends a record and reaches `arm_from`.
    fn arm_at_boundary(&mut self) {
        if self.armed || self.offset < self.arm_from || !(self.offset == 0 || self.last_byte == Some(b'\n')) {
            return;
        }
        match &mut self.judge {
            Judge::Claude(t) => t.submit(),
            Judge::Codex(t) => t.submit(),
        }
        self.cursor = Some(self.offset);
        self.armed = true;
    }

    /// Feed one chunk. Before the cursor is marked, bytes up to `arm_from` are history; past it the
    /// line in progress is history too, and the cursor is marked at its newline.
    fn take(&mut self, mut bytes: &[u8]) {
        self.tail.extend_from_slice(bytes);
        let excess = self.tail.len().saturating_sub(TAIL);
        self.tail.drain(..excess);
        if !self.armed {
            let hist = usize::try_from(self.arm_from.saturating_sub(self.offset)).map_or(bytes.len(), |h| h.min(bytes.len()));
            self.feed(&bytes[..hist]);
            bytes = &bytes[hist..];
            self.arm_at_boundary();
        }
        if !self.armed && self.offset >= self.arm_from {
            let upto = bytes.iter().position(|&b| b == b'\n').map_or(bytes.len(), |i| i + 1);
            self.feed(&bytes[..upto]);
            bytes = &bytes[upto..];
            self.arm_at_boundary();
        }
        self.feed(bytes);
    }

    /// Feed `file` from `self.offset` to its end (at most `cap` bytes), and stop at the first chunk
    /// after which the verdict is settled: whatever is written after that never changes it.
    fn pump(&mut self, file: &mut std::fs::File, cap: u64) -> Result<(), String> {
        file.seek(SeekFrom::Start(self.offset)).map_err(|e| e.to_string())?;
        let mut buf = vec![0u8; CHUNK];
        let mut fed = 0u64;
        while fed < cap {
            let want = usize::try_from(cap - fed).map_or(CHUNK, |left| left.min(CHUNK));
            let n = file.read(&mut buf[..want]).map_err(|e| e.to_string())?;
            if n == 0 {
                break;
            }
            self.take(&buf[..n]);
            fed += n as u64;
            if self.armed && self.settled() {
                break;
            }
        }
        Ok(())
    }

    fn elapsed_ms(&self) -> u64 {
        u64::try_from(self.started.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    pub fn remaining(&self) -> Duration {
        self.timeout.saturating_sub(self.started.elapsed())
    }

    fn invalidate(&mut self, reason: &'static str) {
        match &mut self.judge {
            Judge::Claude(t) => t.invalidate(reason),
            Judge::Codex(t) => t.invalidate(reason),
        }
    }

    /// Give the judge the receipt of THIS request. Refused (and the wait left without evidence) when
    /// it names another request or child, a release row the provider does not have, a Codex turn
    /// that is missing, or a Return outside this wait's lifetime.
    pub fn attach(&mut self, pin: &crate::request::Pin, r: Receipt) -> Result<(), &'static str> {
        let releases: &[&str] = if self.claude { &CLAUDE_RELEASES } else { &CODEX_RELEASES };
        if r.version != 1 {
            return Err("receipt_version");
        }
        if r.request_id != pin.request_id || Some(r.child_pid) != pin.child_pid || Some(&r.child_start) != pin.child_start.as_ref() {
            return Err("receipt_not_for_this_request");
        }
        if !releases.contains(&r.released_by.as_str()) {
            return Err("receipt_release_unknown");
        }
        if !self.claude && r.turn_id.is_none() {
            return Err("receipt_turn_missing");
        }
        if r.return_at_ms < self.opened_ms || r.return_at_ms > now_ms().saturating_add(1000) {
            return Err("receipt_time_outside_wait");
        }
        let e = WaitEvidence { released_by: r.released_by, return_at_ms: r.return_at_ms, turn_id: r.turn_id };
        match &mut self.judge {
            Judge::Claude(t) => t.set_evidence(e),
            Judge::Codex(t) => t.set_evidence(e),
        }
        self.has_evidence = true;
        self.pin_child = pin.child_pid;
        Ok(())
    }

    /// Ask for `resultText` on a `completed` answer (nothing else ever carries one).
    pub fn want_result_text(&mut self) {
        self.want_text = true;
    }

    /// What the window's state record says right now: its card key and the child it is about
    /// (`None` for a record that is missing or unreadable). Replaces the last reading, so a dialog that
    /// closed stops being reported at the next poll.
    pub fn note_window(&mut self, card: Option<&str>, child_pid: Option<u32>) {
        self.window = phase::blocked_on(card, child_pid, self.pin_child);
    }

    fn seal(&mut self) {
        match &mut self.judge {
            Judge::Claude(t) => t.seal(),
            Judge::Codex(t) => t.seal(),
        }
    }

    /// The window opened a turn after this request's. A dialog on its card then belongs to that turn, so
    /// it is not reported for this one. Claude only: a Codex rollout also carries spawned agents' turns.
    fn superseded(&self) -> bool {
        match &self.judge {
            Judge::Claude(t) => t.superseded(),
            Judge::Codex(_) => false,
        }
    }

    fn candidate(&self) -> bool {
        match &self.judge {
            Judge::Claude(t) => t.candidate(),
            Judge::Codex(t) => t.candidate(),
        }
    }

    fn verdict(&self) -> TurnVerdict {
        match &self.judge {
            Judge::Claude(t) => t.verdict(),
            Judge::Codex(t) => t.verdict(),
        }
    }

    fn settled(&self) -> bool {
        match &self.judge {
            Judge::Claude(t) => t.settled(),
            Judge::Codex(t) => t.settled(),
        }
    }

    /// Whether the last bytes read, and the first ones read after the cursor, are still where they were read.
    fn tail_intact(&self, file: &mut std::fs::File) -> Result<bool, String> {
        let mut same_at = |at: u64, want: &[u8]| -> Result<bool, String> {
            let mut now = vec![0u8; want.len()];
            file.seek(SeekFrom::Start(at)).map_err(|e| e.to_string())?;
            file.read_exact(&mut now).map_err(|e| e.to_string())?;
            Ok(now == want)
        };
        let tail = same_at(self.offset - self.tail.len() as u64, &self.tail)?;
        let head = match self.cursor {
            Some(cursor) if tail => same_at(cursor, &self.head)?,
            _ => true,
        };
        Ok(tail && head)
    }

    fn result_text(&self) -> Option<claude_state::ResultText> {
        match &self.judge {
            Judge::Claude(t) => t.result_text(),
            Judge::Codex(t) => t.result_text(),
        }
    }

    fn completion(&self, v: TurnVerdict, state: &'static str, reason: Option<&'static str>) -> Completion {
        Completion {
            state,
            turn_id: v.turn_id,
            cursor: self.cursor.map(|c| c.to_string()),
            reason,
            evidence: v.evidence,
            elapsed_ms: Some(self.elapsed_ms()),
            phase: None,
            blocked_on: None,
            result_text: if state == "completed" && self.want_text { self.result_text() } else { None },
        }
    }

    /// Read what was appended and judge it. `Done` is final: the same wait is not polled again.
    pub fn poll(&mut self) -> Poll {
        if let Some(c) = &self.done {
            return Poll::Done(c.clone());
        }
        let p = self.judge_now();
        if let Poll::Done(c) = &p {
            self.done = Some(c.clone());
        }
        p
    }

    fn judge_now(&mut self) -> Poll {
        // Decided BEFORE the read: a poll that finds the deadline passed reads to the file's current
        // length, so what was written before the deadline is judged, not reported as a timeout.
        let expired = self.started.elapsed() >= self.timeout;
        match std::fs::File::open(&self.path).and_then(|f| f.metadata().map(|m| (f, m))) {
            Ok((mut file, meta)) => {
                if inode(&meta) != self.inode {
                    self.invalidate("source_replaced");
                } else if meta.len() < self.offset {
                    self.invalidate("source_truncated");
                } else {
                    // shortcut: past the deadline one read has no READ_CAP (the file's length now), once.
                    let cap = if expired { meta.len() - self.offset } else { READ_CAP };
                    match self.tail_intact(&mut file) {
                        Ok(true) => {
                            // A held end is read on to the file's length now, then sealed.
                            let read = self.pump(&mut file, cap).and_then(|()| {
                                if self.candidate() {
                                    self.pump(&mut file, meta.len().saturating_sub(self.offset))?;
                                    self.seal();
                                }
                                Ok(())
                            });
                            if read.is_err() {
                                self.invalidate("source_unreadable");
                            }
                        }
                        Ok(false) => self.invalidate("source_rewritten"),
                        Err(_) => self.invalidate("source_unreadable"),
                    }
                }
            }
            Err(_) => self.invalidate("source_gone"),
        }
        if !self.settled() && !expired {
            return Poll::Pending;
        }
        let v = self.verdict();
        if !self.has_evidence && v.state != TurnState::Invalidated {
            // Whatever the record says, nothing ties it to this request.
            return Poll::Done(self.completion(v, "unconfirmed", Some("no_wait_evidence")));
        }
        let state = match v.state {
            TurnState::Completed => "completed",
            TurnState::Interrupted => "interrupted",
            TurnState::Failed => "failed",
            TurnState::Unconfirmed => "unconfirmed",
            TurnState::Invalidated => "invalidated",
            TurnState::Pending => {
                // WHY nothing ended, from how far it got. Claude's close is `turn_duration` alone, and a
                // window that never writes one (sdk-cli) must say so rather than look merely slow.
                let reason = match (v.turn_id.is_some(), self.claude) {
                    (false, _) => "prompt_not_seen",
                    (true, true) => "no_turn_duration",
                    (true, false) => "turn_running",
                };
                let window = if self.superseded() { None } else { self.window };
                let (p, blocked) = phase::phase(true, v.turn_id.is_some(), window);
                return Poll::Done(Completion { phase: Some(p), blocked_on: blocked.map(BlockedOn::as_str), ..self.completion(v, "timed_out", Some(reason)) });
            }
        };
        let reason = v.reason;
        Poll::Done(self.completion(v, state, reason))
    }

    /// The wait ended for a reason this file cannot see: the same document, with the verdict as far
    /// as it got. Never `completed`.
    pub fn end(&self, how: End) -> Completion {
        let (state, reason) = match how {
            End::NotTyped => ("timed_out", "not_typed"),
            End::WindowClosed => ("invalidated", "window_closed"),
            End::NoEvidence => ("unconfirmed", "no_wait_evidence"),
        };
        let c = self.completion(self.verdict(), state, Some(reason));
        // Only the line that never reached the window ends `timed_out` here.
        if how == End::NotTyped { Completion { phase: Some(phase::phase(false, false, None).0), ..c } } else { c }
    }
}
