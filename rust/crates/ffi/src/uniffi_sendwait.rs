//! UniFFI surface of `--wait` (rust/crates/session-send/src/wait.rs): open a turn wait, hand it the
//! receipt and the window's state card, poll it, and print the document it ends in. Split from
//! uniffi_sessionsend.rs to stay under the file limit; no name moved.
use crate::uniffi_lineend::FfiLineEnd;
use crate::uniffi_sessionsend::{FfiSendCompletion, FfiSendPin};
use tally_session_send as ss;

/// What the supervisor wrote about one pinned `--wait` request (TallyCLI SessionWaitEvidence), as the
/// CLI read it off the receipt. Swift only carries it: whether it fits the request is `send_wait_attach`'s.
#[derive(uniffi::Record, Clone)]
pub struct FfiWaitReceipt {
    pub version: u32,
    pub request_id: String,
    pub child_pid: u32,
    pub child_start: String,
    pub released_by: String,
    pub return_at_ms: i64,
    pub turn_id: Option<String>,
}

/// A turn wait: the provider's own record, followed from before the line was queued.
#[derive(uniffi::Object)]
pub struct FfiSendWait(std::sync::Mutex<ss::wait::Wait>);

/// Feed `path` from its first byte and mark the cursor. nil when the record cannot be read or the
/// provider is unknown. Open it BEFORE the line is queued: the deadline starts here.
#[uniffi::export]
pub fn send_wait_open(provider: String, path: String, text: String, timeout_secs: u32) -> Option<std::sync::Arc<FfiSendWait>> {
    let secs = u64::from(timeout_secs).clamp(1, ss::wait::MAX_TIMEOUT_SECS);
    ss::wait::Wait::open(&provider, path.as_ref(), &text, std::time::Duration::from_secs(secs))
        .ok()
        .map(|w| std::sync::Arc::new(FfiSendWait(std::sync::Mutex::new(w))))
}

#[uniffi::export]
impl FfiSendWait {
    /// The one deadline as wall-clock milliseconds since the unix epoch, so the line queued for this wait
    /// carries the same instant the wait ends at and nothing is re-derived from rounded seconds.
    pub fn deadline_ms(&self) -> i64 {
        let left = self.0.lock().map(|w| w.remaining()).unwrap_or_default();
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
        i64::try_from(now.saturating_add(left.as_millis())).unwrap_or(i64::MAX)
    }

    /// A typed line's wait to its end (`wait_run::await_typed`): the receipt's evidence first (none ends
    /// `unconfirmed` at once), then each round the window's card, the record's verdict, the window's absence.
    pub fn await_typed(&self, pin: FfiSendPin, receipt: Option<FfiWaitReceipt>, around: std::sync::Arc<dyn FfiTurnAround>) -> std::sync::Arc<FfiSendCompletion> {
        let done = self.0.lock().map(|mut w| ss::wait_run::await_typed(&mut w, &pin.into(), receipt.map(Into::into), &Around(around)));
        std::sync::Arc::new(FfiSendCompletion(done.unwrap_or_else(|_| ss::result::Completion::not_requested())))
    }

    /// `--result-text`: a `completed` document carries the answer of the turn it judged.
    pub fn want_result_text(&self) {
        if let Ok(mut w) = self.0.lock() {
            w.want_result_text();
        }
    }

    /// How a line ended when its time ran out (`send_after_line` said `Expired`: the caller took it back, or
    /// the supervisor refused it as expired or never reporting): `timed_out`, reason `not_typed` only when
    /// nothing was written; any other `written` (a contradictory answer) is `unconfirmed`, reason
    /// `no_wait_evidence`, so the document never says both "partly typed" and "never typed".
    pub fn line_end(&self, end: FfiLineEnd) -> std::sync::Arc<FfiSendCompletion> {
        let nothing = ss::line_end::LineEnd::from(end).written() == ss::result::Written::Known(ss::permit::WriteState::Nothing);
        self.end(if nothing { ss::wait::End::NotTyped } else { ss::wait::End::NoEvidence })
    }
}

#[derive(uniffi::Enum)]
pub enum FfiNext {
    Expired,
    Finish { exit_code: i32 },
    Await,
}

#[derive(uniffi::Record)]
pub struct FfiAfterLine {
    pub next: FfiNext,
    pub native_prompt_seen: bool,
}

/// What a waiting send does once its line was queued with `rc` (`wait_run::after_line`).
#[uniffi::export]
pub fn send_after_line(end: FfiLineEnd, rc: i32, answered_outcome: Option<String>) -> FfiAfterLine {
    use ss::wait_run::Next;
    let a = ss::wait_run::after_line(&end.into(), rc, answered_outcome.as_deref());
    let next = match a.next {
        Next::Expired => FfiNext::Expired,
        Next::Finish(exit_code) => FfiNext::Finish { exit_code },
        Next::Await => FfiNext::Await,
    };
    FfiAfterLine { next, native_prompt_seen: a.native_prompt_seen }
}

impl From<FfiWaitReceipt> for ss::wait::Receipt {
    fn from(r: FfiWaitReceipt) -> Self {
        Self {
            version: r.version,
            request_id: r.request_id,
            child_pid: r.child_pid,
            child_start: r.child_start,
            released_by: r.released_by,
            return_at_ms: r.return_at_ms,
            turn_id: r.turn_id,
        }
    }
}

/// The window's state record as a typed wait reads it each round.
#[derive(uniffi::Record)]
pub struct FfiWindowCard {
    pub card: Option<String>,
    pub child_pid: Option<u32>,
}

/// What Swift reads while a typed wait runs: the window's state record, whether its supervisor is gone, a sleep.
#[uniffi::export(with_foreign)]
pub trait FfiTurnAround: Send + Sync {
    fn window(&self) -> FfiWindowCard;
    fn abandoned(&self) -> bool;
    fn sleep(&self);
}

struct Around(std::sync::Arc<dyn FfiTurnAround>);

impl ss::wait_run::Around for Around {
    fn window(&self) -> (Option<String>, Option<u32>) {
        let w = self.0.window();
        (w.card, w.child_pid)
    }
    fn abandoned(&self) -> bool {
        self.0.abandoned()
    }
    fn sleep(&self) {
        self.0.sleep();
    }
}

/// The window's one wait slot, held while this object lives.
#[derive(uniffi::Object)]
pub struct FfiWaitSlot(#[allow(dead_code)] ss::wait_run::Slot);

#[derive(uniffi::Enum)]
pub enum FfiSlotTake {
    Held { slot: std::sync::Arc<FfiWaitSlot> },
    Busy,
    Failed,
}

#[uniffi::export]
pub fn send_wait_slot_take(dir: String, session_key: String) -> FfiSlotTake {
    match ss::wait_run::take_slot(dir.as_ref(), &session_key) {
        ss::wait_run::Take::Held(s) => FfiSlotTake::Held { slot: std::sync::Arc::new(FfiWaitSlot(s)) },
        ss::wait_run::Take::Busy => FfiSlotTake::Busy,
        ss::wait_run::Take::Failed => FfiSlotTake::Failed,
    }
}

/// The file suffix of the slot, which the state sweeper keys on.
#[uniffi::export]
pub fn send_wait_slot_suffix() -> String {
    ss::wait_run::SLOT_SUFFIX.to_string()
}

/// What the CLI read about where a window's conversation is written (`wait_run::RecordFacts`).
#[derive(uniffi::Record)]
pub struct FfiRecordFacts {
    pub provider: String,
    pub claude_id: Option<String>,
    pub claude_path: Option<String>,
    pub pinned_conversation: Option<String>,
    pub codex_thread: Option<String>,
    pub codex_binding: Option<String>,
    pub codex_rollout: Option<String>,
}

/// The record a wait may follow (`path`), or the sentence for why none (`why`).
#[derive(uniffi::Record)]
pub struct FfiWaitRecord {
    pub path: Option<String>,
    pub why: String,
}

#[uniffi::export]
pub fn send_wait_record_path(facts: FfiRecordFacts) -> FfiWaitRecord {
    let f = ss::wait_run::RecordFacts {
        provider: &facts.provider,
        claude_id: facts.claude_id.as_deref(),
        claude_path: facts.claude_path.as_deref(),
        pinned_conversation: facts.pinned_conversation.as_deref(),
        codex_thread: facts.codex_thread.as_deref(),
        codex_binding: facts.codex_binding.as_deref(),
        codex_rollout: facts.codex_rollout.as_deref(),
    };
    match ss::wait_run::record_path(&f) {
        Ok(path) => FfiWaitRecord { path: Some(path), why: String::new() },
        Err(why) => FfiWaitRecord { path: None, why: why.to_string() },
    }
}

impl FfiSendWait {
    fn end(&self, how: ss::wait::End) -> std::sync::Arc<FfiSendCompletion> {
        let c = self.0.lock().map(|w| w.end(how));
        std::sync::Arc::new(FfiSendCompletion(c.unwrap_or_else(|_| ss::result::Completion::not_requested())))
    }
}
