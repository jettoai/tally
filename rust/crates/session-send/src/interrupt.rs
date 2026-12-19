//! `tally interrupt --target tN`: one `0x1B` into one Claude or Codex window, and the verdict on whether
//! the turn it was meant for was stopped.
//!
//! WHO DOES WHAT. The CLI publishes a request in the window's interrupt slot (`<pid>.interrupt-v1`, a
//! name a build that predates it never reads, so it is never taken for a line to type). The window's
//! supervisor reads it once as a claim (`store::claim`), runs the gates it already has for every terminal writer, calls
//! `prepare` for the turn to stop, writes the single byte, and answers in `<requestId>.interrupt-result`
//! (`Dispatch`). The CLI then follows the window's own transcript from the cursor `prepare` gave
//! (`Run`) until the interrupt marker shows up or the deadline passes. Writing the byte is never the
//! evidence: a write with no marker after the cursor is `still_running` or `unconfirmed`.
//!
//! ONE REQUEST AT A TIME: the slot is published with `request::publish_exclusive`, so a second request
//! while one is in flight is `Busy` (`interrupt_busy`). A request the supervisor never claimed is taken
//! back with `store::withdraw`; `begin_write` (just before the key) and withdrawal cannot both succeed.
//!
//! CODEX differs only in the record judge: the supervisor's answer names the thread it proved the rollout
//! to be (`Dispatch.thread`), which selects `claude_state::codex::interrupt`. Everything else is shared.
//!
//! NAMED BLIND SPOTS (the transcript cannot tell): a dialog that appeared after the supervisor's last
//! gate may swallow the Esc (no marker, so never `stopped`); a person typing right after the last
//! keyboard probe has the Esc mixed into their input; a turn that ended by itself a moment before the
//! Esc lands in an empty composer, which Claude ignores (`already_finished`).

use crate::request::Pin;
use crate::result::{ErrorKind, TargetInfo};
use crate::new_uuid;
use claude_state::codex::interrupt as codex_ix;
use claude_state::interrupt::{Outcome, Watch};
use serde::{Deserialize, Serialize};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::time::{Duration, Instant};

pub const SUFFIX: &str = ".interrupt-v1";
pub const RESULT_SUFFIX: &str = ".interrupt-result";
pub const VERSION: u32 = 1;
pub const DEFAULT_TIMEOUT_SECS: u32 = 10;
pub const MAX_TIMEOUT_SECS: u32 = 60;
/// How long the CLI waits for the supervisor to claim and answer a request.
pub const DISPATCH_SECS: u64 = 5;
const READ_CAP: u64 = 8 << 20;
const CHUNK: usize = 1 << 20;
pub const EXIT_TIMED_OUT: i32 = 124;

pub fn slot_name(supervisor_pid: u32) -> String {
    format!("{supervisor_pid}{SUFFIX}")
}

pub fn result_name(request_id: &str) -> String {
    format!("{request_id}{RESULT_SUFFIX}")
}

/// What the CLI publishes.
#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub version: u32,
    /// Milliseconds since the unix epoch: `publish_exclusive` reads it to tell a live request from a husk.
    pub epoch: i64,
    pub request_id: String,
    pub pin: Pin,
    pub expect_turn: Option<String>,
    pub timeout_seconds: u32,
}

pub fn request_bytes(pin: &Pin, expect_turn: Option<&str>, timeout_seconds: u32, now_ms: i64) -> Vec<u8> {
    let r = Request {
        version: VERSION,
        epoch: now_ms,
        request_id: pin.request_id.clone(),
        pin: pin.clone(),
        expect_turn: expect_turn.map(str::to_string),
        timeout_seconds,
    };
    serde_json::to_vec(&r).unwrap_or_default()
}

/// When the supervisor may no longer press the key for `r`: the dispatch window after the CLI stamped it.
pub fn dispatch_deadline_ms(r: &Request) -> i64 {
    r.epoch.saturating_add(DISPATCH_SECS as i64 * 1000)
}

/// A request this build understands: right version, one id throughout, a timeout in range.
pub fn parse_request(bytes: &[u8]) -> Option<Request> {
    let r: Request = serde_json::from_slice(bytes).ok()?;
    let ok = r.version == VERSION && r.request_id == r.pin.request_id && (1..=MAX_TIMEOUT_SECS).contains(&r.timeout_seconds);
    ok.then_some(r)
}

/// What `tally interrupt` was asked for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Args {
    pub target: String,
    pub expect_turn: Option<String>,
    pub timeout_secs: u32,
    pub json: bool,
}

/// The command line after the verb. One window (`--target` required and well formed), no repeated
/// flag, no unknown flag, no missing value, a whole-second `--timeout` in 1..=60. The Esc itself has
/// no flag: what is pressed is fixed.
pub fn parse_args(args: &[String]) -> Result<Args, String> {
    let (mut target, mut expect, mut timeout, mut json) = (None, None, None, false);
    let mut it = args.iter();
    while let Some(flag) = it.next() {
        let mut value = |name: &str| it.next().cloned().ok_or(format!("{name} needs a value"));
        let seen = |taken: bool, name: &str| if taken { Err(format!("{name} was given twice")) } else { Ok(()) };
        match flag.as_str() {
            "--target" => {
                seen(target.is_some(), "--target")?;
                target = Some(value("--target")?);
            }
            "--expect-turn" => {
                seen(expect.is_some(), "--expect-turn")?;
                expect = Some(value("--expect-turn")?).filter(|v| !v.is_empty()).ok_or("--expect-turn needs a turn id")?.into();
            }
            "--timeout" => {
                seen(timeout.is_some(), "--timeout")?;
                let v = value("--timeout")?;
                let secs = v.parse::<u32>().ok().filter(|s| (1..=MAX_TIMEOUT_SECS).contains(s));
                timeout = Some(secs.ok_or(format!("--timeout takes whole seconds from 1 to {MAX_TIMEOUT_SECS}, not {v:?}"))?);
            }
            "--json" => {
                seen(json, "--json")?;
                json = true;
            }
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    let target = target.ok_or("--target <address> is required: the one window to stop")?;
    if crate::address::parse(&target).is_none() {
        return Err(format!("--target takes an address like t7 (from `tally status --json` sessions[].address), not {target:?}"));
    }
    Ok(Args { target, expect_turn: expect, timeout_secs: timeout.unwrap_or(DEFAULT_TIMEOUT_SECS), json })
}

/// How long a request lives in the slot: the dispatch deadline with a little slack.
pub const SLOT_MAX_AGE_MS: i64 = (DISPATCH_SECS as i64 + 5) * 1000;

/// What the supervisor tells the CLI. `state` is None when the byte was written (`dispatched`); a
/// refusal carries the state the CLI reports as it is.
#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Dispatch {
    pub version: u32,
    pub request_id: String,
    pub state: Option<String>,
    pub reason: Option<String>,
    pub requested_turn_id: Option<String>,
    pub cursor: Option<u64>,
    /// Codex only: the conversation the supervisor proved the rollout to be, which the CLI judges it against.
    #[serde(default)]
    pub thread: Option<String>,
}

impl Dispatch {
    pub fn sent(request_id: &str, turn_id: &str, cursor: u64) -> Self {
        Dispatch { version: VERSION, request_id: request_id.into(), state: None, reason: None, requested_turn_id: Some(turn_id.into()), cursor: Some(cursor), thread: None }
    }

    /// The answer of a Codex supervisor: the same, naming the thread whose rollout the cursor points into.
    pub fn with_thread(self, thread: &str) -> Self {
        Dispatch { thread: Some(thread.into()), ..self }
    }

    /// `state` is one of the report states; nothing was written.
    pub fn refused(request_id: &str, state: &str, reason: &str, turn_id: Option<&str>) -> Self {
        Dispatch {
            version: VERSION,
            request_id: request_id.into(),
            state: Some(state.into()),
            reason: Some(reason.into()),
            requested_turn_id: turn_id.map(str::to_string),
            cursor: None,
            thread: None,
        }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    pub fn parse(bytes: &[u8]) -> Option<Dispatch> {
        serde_json::from_slice::<Dispatch>(bytes).ok().filter(|d| d.version == VERSION)
    }
}

// The supervisor's last look (`Prepared`) and the gate order around it live in `interrupt_gate`.
pub use crate::interrupt_gate::{prepare, prepare_codex, Prepared};

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Evidence {
    pub kind: &'static str,
    pub turn_id: String,
    pub record_offset: u64,
}

#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
pub struct ErrorInfo {
    pub kind: &'static str,
    pub message: String,
}

/// The `--json` document, and the exit code it ends the command with.
#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    pub schema_version: u32,
    pub request_id: String,
    pub target: Option<TargetInfo>,
    pub state: &'static str,
    pub reason: Option<String>,
    pub requested_turn_id: Option<String>,
    /// true: one Esc written; false: nothing written; null: the answer was lost after the claim.
    pub dispatched: Option<bool>,
    pub evidence: Option<Evidence>,
    pub session_alive: Option<bool>,
    pub active_turn_id: Option<String>,
    pub active_turn_running: Option<bool>,
    pub error: Option<ErrorInfo>,
    #[serde(skip)]
    pub exit: i32,
}

/// The report states, as `Dispatch.state` carries them back.
pub fn state_of(s: &str) -> &'static str {
    ["not_running", "already_finished", "stale_target", "unsupported_state", "session_ended", "unconfirmed"]
        .into_iter()
        .find(|k| *k == s)
        .unwrap_or("unconfirmed")
}

fn exit_of(state: &str) -> i32 {
    match state {
        "stopped" | "not_running" | "already_finished" => 0,
        "still_running" => EXIT_TIMED_OUT,
        "stale_target" => 4,
        _ => 3,
    }
}

impl Report {
    fn base(request_id: &str, target: Option<TargetInfo>, state: &'static str) -> Self {
        Report {
            schema_version: 1,
            request_id: request_id.into(),
            target,
            state,
            reason: None,
            requested_turn_id: None,
            dispatched: Some(false),
            evidence: None,
            session_alive: None,
            active_turn_id: None,
            active_turn_running: None,
            error: None,
            exit: exit_of(state),
        }
    }

    /// A request that never reached a window (usage, no such address, ambiguity).
    pub fn error(kind: ErrorKind, message: String, target: Option<TargetInfo>) -> Self {
        let state = match kind {
            ErrorKind::AmbiguousTarget | ErrorKind::NotFound | ErrorKind::StaleTarget => "stale_target",
            _ => "unsupported_state",
        };
        Report { error: Some(ErrorInfo { kind: kind.as_str(), message }), exit: kind.exit_code(), ..Report::base(&new_uuid(), target, state) }
    }

    /// A request that never reached a window, with the exit code its refusal carries.
    pub fn refusal(r: crate::result::Refusal, target: Option<TargetInfo>) -> Self {
        Report { exit: r.exit_code, ..Report::error(r.kind, r.message, target) }
    }

    /// Nothing was written, for a reason the CLI itself found out.
    pub fn refused(request_id: &str, target: Option<TargetInfo>, state: &'static str, reason: &str) -> Self {
        Report { reason: Some(reason.into()), ..Report::base(request_id, target, state) }
    }

    /// The supervisor never answered: the byte may or may not have been written.
    pub fn no_answer(request_id: &str, target: Option<TargetInfo>) -> Self {
        Report {
            reason: Some("no_dispatch_answer".into()),
            dispatched: None,
            exit: EXIT_TIMED_OUT,
            ..Report::base(request_id, target, "unconfirmed")
        }
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| "{}".into())
    }

    pub fn sentence(&self) -> String {
        if let Some(e) = &self.error {
            return format!("{}: {}", self.state, e.message);
        }
        let turn = self.requested_turn_id.as_deref().map(|t| format!(" (turn {t})")).unwrap_or_default();
        let why = self.reason.as_deref().map(|r| format!(": {r}")).unwrap_or_default();
        format!("{}{turn}{why}", self.state)
    }
}

pub enum Begin {
    Done(Box<Report>),
    Running(Box<Run>),
}

/// Following the transcript after the byte was written.
pub struct Run {
    request_id: String,
    target: Option<TargetInfo>,
    requested: String,
    cursor: u64,
    path: std::path::PathBuf,
    inode: u64,
    offset: u64,
    watch: Follow,
    started: Instant,
    timeout: Duration,
}

/// The judge that reads this window's record.
enum Follow {
    Claude(Watch),
    Codex(codex_ix::Watch),
}

impl Follow {
    fn feed(&mut self, bytes: &[u8]) {
        match self {
            Follow::Claude(w) => w.feed(bytes),
            Follow::Codex(w) => w.feed(bytes),
        }
    }
    fn outcome(&self) -> Outcome {
        match self {
            Follow::Claude(w) => w.outcome(),
            Follow::Codex(w) => w.outcome(),
        }
    }
}

fn inode(meta: &std::fs::Metadata) -> u64 {
    std::os::unix::fs::MetadataExt::ino(meta)
}

impl Run {
    /// Turn the supervisor's answer into a report, or into a run that follows `path` for `timeout_secs`.
    pub fn begin(dispatch: &Dispatch, target: Option<TargetInfo>, path: Option<&Path>, timeout_secs: u32) -> Begin {
        Run::begin_for(dispatch, target, path, Duration::from_secs(u64::from(timeout_secs.clamp(1, MAX_TIMEOUT_SECS))))
    }

    /// `begin` with the observation time as a duration (the CLI only ever passes whole seconds).
    pub fn begin_for(dispatch: &Dispatch, target: Option<TargetInfo>, path: Option<&Path>, timeout: Duration) -> Begin {
        let id = dispatch.request_id.as_str();
        if let Some(state) = &dispatch.state {
            let mut r = Report::refused(id, target, state_of(state), dispatch.reason.as_deref().unwrap_or("refused"));
            r.requested_turn_id.clone_from(&dispatch.requested_turn_id);
            return Begin::Done(Box::new(r));
        }
        let (Some(requested), Some(cursor)) = (dispatch.requested_turn_id.clone(), dispatch.cursor) else {
            return Begin::Done(Box::new(Report::no_answer(id, target)));
        };
        let unconfirmed = |why: &str, target| {
            let mut r = Report::refused(id, target, "unconfirmed", why);
            (r.dispatched, r.requested_turn_id, r.active_turn_id, r.active_turn_running) = (Some(true), Some(requested.clone()), Some(requested.clone()), None);
            Begin::Done(Box::new(r))
        };
        let Some(path) = path else { return unconfirmed("record_path_unknown", target) };
        let Ok(meta) = std::fs::metadata(path) else { return unconfirmed("record_unreadable", target) };
        let cursor_at = usize::try_from(cursor).unwrap_or(usize::MAX);
        let watch = match &dispatch.thread {
            Some(thread) => Follow::Codex(codex_ix::Watch::new(&requested, cursor_at, thread)),
            None => Follow::Claude(Watch::new(&requested, cursor_at)),
        };
        let run = Run {
            request_id: id.into(),
            target,
            requested: requested.clone(),
            cursor,
            path: path.to_path_buf(),
            inode: inode(&meta),
            offset: 0,
            watch,
            started: Instant::now(),
            timeout,
        };
        Begin::Running(Box::new(run))
    }

    fn report(&self, state: &'static str, reason: Option<&str>) -> Report {
        let mut r = Report::base(&self.request_id, self.target.clone(), state);
        r.reason = reason.map(str::to_string);
        r.requested_turn_id = Some(self.requested.clone());
        r.dispatched = Some(true);
        r.session_alive = Some(true);
        r
    }

    /// Read what was appended. Err is a reason the file can no longer be trusted.
    fn read(&mut self, expired: bool) -> Result<(), &'static str> {
        let mut file = std::fs::File::open(&self.path).map_err(|_| "source_gone")?;
        let meta = file.metadata().map_err(|_| "source_unreadable")?;
        if inode(&meta) != self.inode {
            return Err("source_replaced");
        }
        if meta.len() < self.offset || meta.len() < self.cursor {
            return Err("source_truncated");
        }
        // shortcut: past the deadline one read has no READ_CAP (the file's length now), once.
        // The history before the cursor is read in one go; READ_CAP only bounds the tail after it.
        let cap = if expired { meta.len() - self.offset } else { self.cursor.saturating_sub(self.offset) + READ_CAP };
        file.seek(SeekFrom::Start(self.offset)).map_err(|_| "source_unreadable")?;
        let mut buf = vec![0u8; CHUNK];
        let mut fed = 0u64;
        while fed < cap {
            let want = usize::try_from(cap - fed).map_or(CHUNK, |left| left.min(CHUNK));
            let n = file.read(&mut buf[..want]).map_err(|_| "source_unreadable")?;
            if n == 0 {
                break;
            }
            self.watch.feed(&buf[..n]);
            self.offset += n as u64;
            fed += n as u64;
        }
        Ok(())
    }

    /// None while the answer is still open within the deadline. `alive`: the window's supervisor is
    /// still running. Final once it returns Some.
    pub fn poll(&mut self, alive: bool) -> Option<Report> {
        let expired = self.started.elapsed() >= self.timeout;
        if let Err(why) = self.read(expired) {
            let mut r = self.report("unconfirmed", Some(why));
            r.active_turn_id = Some(self.requested.clone());
            r.exit = 3;
            return Some(r);
        }
        let outcome = self.watch.outcome();
        if let Outcome::Stopped { turn_id, offset, successor } = outcome {
            let state = if alive { "stopped" } else { "session_ended" };
            let mut r = self.report(state, successor.then_some("successor_interrupted"));
            r.evidence = Some(Evidence { kind: "interrupt", turn_id: turn_id.clone(), record_offset: offset as u64 });
            r.session_alive = Some(alive);
            // After a successor was stopped the window may already be on a third turn: only the one
            // this record proves is named, and it is not running.
            (r.active_turn_id, r.active_turn_running) = (Some(turn_id), Some(false));
            return Some(r);
        }
        if !alive {
            let mut r = self.report("session_ended", None);
            r.session_alive = Some(false);
            return Some(r);
        }
        match outcome {
            // A damaged line after the cursor ends nothing early: a later interrupt record still decides.
            Outcome::Unconfirmed("unreadable_record") if !expired => None,
            Outcome::Unconfirmed(why) => {
                let mut r = self.report("unconfirmed", Some(why));
                r.exit = 3;
                Some(r)
            }
            Outcome::Finished { .. } if expired => {
                let mut r = self.report("already_finished", None);
                (r.active_turn_id, r.active_turn_running) = (Some(self.requested.clone()), Some(false));
                Some(r)
            }
            Outcome::Open { new_records } if expired => {
                let mut r = if new_records { self.report("still_running", None) } else { self.report("unconfirmed", Some("no_new_records")) };
                r.exit = EXIT_TIMED_OUT;
                (r.active_turn_id, r.active_turn_running) = (Some(self.requested.clone()), new_records.then_some(true));
                Some(r)
            }
            _ => None,
        }
    }
}
