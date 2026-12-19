//! UniFFI surface of the request slots (rust/crates/session-send/src/store.rs): enqueue, withdraw, claim,
//! begin_write and report, and the permit every terminal write asks. Swift never builds a slot name,
//! renames a slot or looks one up again after a decision; it holds a claim and a permit and hands them back.
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicI64, Ordering};
use tally_session_send::permit::{boot_wall_ms, End, Op, Sink, WriteState};
use tally_session_send::store::{self, BeginRefusal, Clock, Kind, Reported};

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiSlotKind {
    Plain,
    Exact,
    Interrupt,
    FirstPrompt,
}

impl From<FfiSlotKind> for Kind {
    fn from(k: FfiSlotKind) -> Self {
        match k {
            FfiSlotKind::Plain => Kind::Plain,
            FfiSlotKind::Exact => Kind::Exact,
            FfiSlotKind::Interrupt => Kind::Interrupt,
            FfiSlotKind::FirstPrompt => Kind::FirstPrompt,
        }
    }
}

/// The file a window's slot of this kind is, relative to the request directory.
#[uniffi::export]
pub fn send_slot_name(kind: FfiSlotKind, supervisor_key: String) -> String {
    Kind::from(kind).slot_name(&supervisor_key)
}

/// The answer files of a request: for a pinned one its own file first, then the shared file an older CLI
/// still reads; a plain line's shared file; an interrupt's own file.
#[uniffi::export]
pub fn send_answer_names(kind: FfiSlotKind, supervisor_key: String, request_id: String) -> Vec<String> {
    store::answer_names(kind.into(), &supervisor_key, &request_id)
}

/// Publish a request stamped with this boot (see `store::enqueue_with`): a pinned or interrupt request is
/// refused while a live one holds the slot, a plain line replaces.
#[uniffi::export]
pub fn send_slot_enqueue(
    dir: String,
    kind: FfiSlotKind,
    supervisor_key: String,
    bytes: Vec<u8>,
    now_ms: i64,
    max_age_ms: i64,
) -> crate::uniffi_sessionsend::FfiSlotResult {
    use crate::uniffi_sessionsend::FfiSlotResult;
    match store::enqueue_with(dir.as_ref(), kind.into(), &supervisor_key, &bytes, now_ms, max_age_ms, &Clock::system()) {
        Ok(()) => FfiSlotResult::Written,
        Err(tally_session_send::Error::Busy) => FfiSlotResult::Busy,
        Err(_) => FfiSlotResult::Failed,
    }
}

/// `send_slot_enqueue` for a line that must not replace anything: refused with `busy` and the sentence
/// `busy_message` while a request or an uncollectable-yet answer stands at the address (`store::enqueue_vacant`).
#[derive(uniffi::Record)]
pub struct FfiEnqueue {
    pub result: crate::uniffi_sessionsend::FfiSlotResult,
    pub busy_message: Option<String>,
}

#[uniffi::export]
pub fn send_slot_enqueue_vacant(
    dir: String,
    kind: FfiSlotKind,
    supervisor_key: String,
    bytes: Vec<u8>,
    now_ms: i64,
    queued_life: f64,
    default_answer_wait: f64,
) -> FfiEnqueue {
    use crate::uniffi_sessionsend::FfiSlotResult;
    let done = |result, busy_message| FfiEnqueue { result, busy_message };
    match store::enqueue_vacant(dir.as_ref(), kind.into(), &supervisor_key, &bytes, now_ms, queued_life, default_answer_wait, &Clock::system()) {
        Ok(()) => done(FfiSlotResult::Written, None),
        Err(store::Vacancy::Occupied(_, refusal)) => done(FfiSlotResult::Busy, Some(refusal.message)),
        Err(store::Vacancy::Failed(tally_session_send::Error::Busy)) => done(FfiSlotResult::Busy, None),
        Err(store::Vacancy::Failed(_)) => done(FfiSlotResult::Failed, None),
    }
}

/// Remove the shared answer only while it is the one stamped `epoch_ms`. True only when this call removed it.
#[uniffi::export]
pub fn send_answer_clear_shared(dir: String, supervisor_key: String, epoch_ms: i64) -> bool {
    store::clear_shared_answer(dir.as_ref(), &supervisor_key, epoch_ms)
}

/// Take back a request that has not begun writing. True only when this call removed it.
#[uniffi::export]
pub fn send_slot_withdraw(dir: String, kind: FfiSlotKind, supervisor_key: String, expected: Vec<u8>) -> bool {
    store::withdraw(dir.as_ref(), kind.into(), &supervisor_key, &expected)
}

/// The answer to a pinned request: its own file, or the shared `<pid>.result` of a supervisor that
/// predates the per-request file when that one carries the same `epoch`.
#[uniffi::export]
pub fn send_exact_answer_read(dir: String, supervisor_key: String, request_id: String, epoch: i64) -> Option<Vec<u8>> {
    let own = |b: &[u8]| {
        serde_json::from_slice::<serde_json::Value>(b)
            .ok()
            .and_then(|v| v.get("epoch").and_then(serde_json::Value::as_i64))
            == Some(epoch)
    };
    store::read_exact_answer(dir.as_ref(), &supervisor_key, &request_id, own)
}

#[uniffi::export]
pub fn send_exact_answer_clear(dir: String, request_id: String) {
    store::clear_exact_answer(dir.as_ref(), &request_id);
}

/// The suffix of a pinned request's own answer file, for the sweep of answers nobody collected.
#[uniffi::export]
pub fn send_exact_answer_suffix() -> String {
    store::exact_answer_suffix().to_string()
}

/// The suffix of the marker a writing request leaves beside its slot.
#[uniffi::export]
pub fn send_slot_marker_suffix() -> String {
    store::marker_suffix().to_string()
}

/// A marker a writing request left in an earlier boot, and that request, are removed and never typed
/// again (`store::sweep_marker_from_earlier_boot`). False for any other name and when nothing was removed.
#[uniffi::export]
pub fn send_slot_marker_sweep(dir: String, marker_name: String) -> bool {
    marker_name
        .strip_suffix(store::marker_suffix())
        .is_some_and(|slot| store::sweep_marker_from_earlier_boot(dir.as_ref(), slot, boot_wall_ms()))
}

/// A request read from its slot and the right to answer exactly that one. Opaque to Swift.
#[derive(uniffi::Object)]
pub struct FfiSlotClaim(Mutex<Option<store::Claim>>);

/// Read a slot once. nil when it is empty or its request was already handed to a writer.
#[uniffi::export]
pub fn send_slot_claim(dir: String, kind: FfiSlotKind, supervisor_key: String) -> Option<Arc<FfiSlotClaim>> {
    store::claim(dir.as_ref(), kind.into(), &supervisor_key).map(|c| Arc::new(FfiSlotClaim(Mutex::new(Some(c)))))
}

/// `permit` is set when writing may begin; otherwise `refusal` is `expired`, `withdrawn` or `io`.
#[derive(uniffi::Record)]
pub struct FfiBeginWrite {
    pub permit: Option<Arc<FfiWritePermit>>,
    pub refusal: Option<String>,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiReported {
    Done,
    /// Withdrawn or replaced before anything was written: no answer was published.
    Lost,
    Failed,
}

#[uniffi::export]
impl FfiSlotClaim {
    pub fn bytes(&self) -> Vec<u8> {
        self.0.lock().ok().and_then(|g| g.as_ref().map(|c| c.bytes().to_vec())).unwrap_or_default()
    }

    /// End withdrawal and get the permit (`store::Claim::begin_write_at`). `deadline_ms` is wall-clock and
    /// `now_ms` is the caller's own reading of the wall clock, which the deadline and the request's boot
    /// stamp are measured against (a tick that was handed a clock by a suite judges with it; production
    /// passes the real one).
    pub fn begin_write(&self, deadline_ms: i64, now_ms: i64) -> FfiBeginWrite {
        let none = |why: &str| FfiBeginWrite { permit: None, refusal: Some(why.into()) };
        let Ok(guard) = self.0.lock() else { return none("io") };
        let Some(claim) = guard.as_ref() else { return none("withdrawn") };
        let clock = Clock::system();
        match claim.begin_write_at(&clock, now_ms, deadline_ms) {
            Ok(p) => FfiBeginWrite { permit: Some(Arc::new(FfiWritePermit(p))), refusal: None },
            Err(BeginRefusal::Expired) => none("expired"),
            Err(BeginRefusal::Withdrawn) => none("withdrawn"),
            Err(BeginRefusal::Io(_)) => none("io"),
        }
    }

    /// A writer that wrote nothing gives the permit back (`store::Claim::abort_write`).
    pub fn abort_write(&self) {
        if let Some(c) = self.0.lock().ok().as_ref().and_then(|g| g.as_ref()) {
            c.abort_write();
        }
    }

    /// Publish the answer, then remove exactly this request. A claim is reported once.
    pub fn report(&self, answer: Vec<u8>, wrote: bool) -> FfiReported {
        let Some(claim) = self.0.lock().ok().and_then(|mut g| g.take()) else { return FfiReported::Failed };
        match claim.report(&answer, wrote) {
            Ok(Reported::Done) => FfiReported::Done,
            Ok(Reported::Lost) => FfiReported::Lost,
            Err(_) => FfiReported::Failed,
        }
    }
}

/// The right to write for one request, valid until its deadline.
#[derive(uniffi::Object)]
pub struct FfiWritePermit(store::WritePermit);

/// A permit for a write whose request lives only in the caller (an addressed native message): good for
/// `window_ms` from now, on the same sleep-counting clock the slot permits use.
#[uniffi::export]
pub fn send_native_permit(window_ms: u32) -> Arc<FfiWritePermit> {
    Arc::new(FfiWritePermit(store::WritePermit::in_process(&Clock::system(), i64::from(window_ms))))
}

#[uniffi::export]
impl FfiWritePermit {
    /// Milliseconds left on the deadline (0 once it is reached).
    pub fn remaining_ms(&self) -> i64 {
        self.0.remaining_ms()
    }

    /// False once `now >= deadline`. Asked immediately before every write.
    pub fn check(&self) -> bool {
        self.0.check()
    }

    /// Bytes any write of this permit got accepted. Above 0 the terminal or socket may hold them.
    pub fn bytes_out(&self) -> u64 {
        self.0.bytes_out()
    }

    /// Write `bytes` for `op` through `sink`: the permit runs the whole partial-write loop and gates every
    /// syscall (deadline, `sink.bound`, deadline). Swift cannot write for a request any other way, and
    /// cannot publish the Return's lower bound itself.
    pub fn write(&self, op: FfiWriteOp, bytes: Vec<u8>, sink: Arc<dyn FfiWriteSink>) -> FfiWrote {
        let w = self.0.write(op.into(), &bytes, &ForeignSink(sink));
        FfiWrote { bytes: w.bytes, end: w.end.into(), state: w.state.into() }
    }

    /// True when a first prompt's paste went out whole (`payload` bytes) and its Return did not.
    pub fn pasted_whole_not_returned(&self, payload: u64) -> bool {
        self.0.pasted_whole_not_returned(payload)
    }

    /// What this permit's writes have left so far; the only reading of "was anything typed" Swift may use.
    pub fn state(&self) -> FfiWriteState {
        self.0.state().into()
    }

    /// The lower bound of a Return that went out whole, else nil.
    pub fn return_at_ms(&self) -> Option<i64> {
        self.0.return_at_ms()
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiWriteOp {
    Key,
    Paste,
    Return,
    Esc,
    Frame,
}

impl From<FfiWriteOp> for Op {
    fn from(o: FfiWriteOp) -> Self {
        match o {
            FfiWriteOp::Key => Op::Key,
            FfiWriteOp::Paste => Op::Paste,
            FfiWriteOp::Return => Op::Return,
            FfiWriteOp::Esc => Op::Esc,
            FfiWriteOp::Frame => Op::Frame,
        }
    }
}

/// Why a write stopped. `Failed` carries the errno of the syscall.
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiWriteEnd {
    Complete,
    Expired,
    Unbound,
    Failed { errno: i32 },
}

impl From<End> for FfiWriteEnd {
    fn from(e: End) -> Self {
        match e {
            End::Complete => FfiWriteEnd::Complete,
            End::Expired => FfiWriteEnd::Expired,
            End::Unbound => FfiWriteEnd::Unbound,
            End::Failed(errno) => FfiWriteEnd::Failed { errno },
        }
    }
}

/// What a request's writes have left in the terminal or socket (not `None`: Swift's `.none` collides with `Optional`).
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiWriteState {
    Nothing,
    Partial,
    Whole,
}

impl From<WriteState> for FfiWriteState {
    fn from(s: WriteState) -> Self {
        match s {
            WriteState::Nothing => FfiWriteState::Nothing,
            WriteState::Partial => FfiWriteState::Partial,
            WriteState::Whole => FfiWriteState::Whole,
        }
    }
}

/// `bytes` is what this call got accepted, which may be part of what was offered. `state` is the permit's
/// running state after this call, over every call so far.
#[derive(uniffi::Record, Clone, Copy, PartialEq, Eq, Debug)]
pub struct FfiWrote {
    pub bytes: u64,
    pub end: FfiWriteEnd,
    pub state: FfiWriteState,
}

/// The caller's side of one write: exactly one syscall, and the proof the target is still the bound one.
#[uniffi::export(with_foreign)]
pub trait FfiWriteSink: Send + Sync {
    /// True while the target is still the one the request was bound to. `written` is the bytes this
    /// permit has had accepted so far. Asked inside every gate.
    fn bound(&self, written: u64) -> bool;
    /// One syscall: the bytes accepted (0 or more), or minus the errno.
    fn write(&self, bytes: Vec<u8>) -> i64;
    /// Block until writable or `max_ms` passes.
    fn wait_writable(&self, max_ms: i64) -> bool;
}

const OFFER_MAX: usize = 64 * 1024;

struct ForeignSink(Arc<dyn FfiWriteSink>);

impl Sink for ForeignSink {
    fn bound(&self, written: u64) -> bool {
        self.0.bound(written)
    }

    fn write(&self, bytes: &[u8]) -> Result<u64, i32> {
        // One syscall takes at most this much, so the copy handed across the FFI is bounded: a 4 MB frame
        // is not copied whole on every partial write. The permit loops, and each part has its own gate.
        let r = self.0.write(bytes[..bytes.len().min(OFFER_MAX)].to_vec());
        if r >= 0 {
            Ok(r.unsigned_abs())
        } else {
            Err(i32::try_from(r.unsigned_abs()).unwrap_or(5))
        }
    }

    fn wait_writable(&self, max_ms: i64) -> bool {
        self.0.wait_writable(max_ms)
    }
}

/// A hand-driven clock for the supervisor suite. Only a build with `--features test-clock` has one:
/// `send_test_clock` answers nil in every shipped build, so nothing outside a suite can hold this.
#[derive(uniffi::Object)]
pub struct FfiTestClock {
    now: Arc<AtomicI64>,
}

#[uniffi::export]
pub fn send_test_clock(start_ms: i64) -> Option<Arc<FfiTestClock>> {
    cfg!(feature = "test-clock").then(|| Arc::new(FfiTestClock { now: Arc::new(AtomicI64::new(start_ms)) }))
}

#[uniffi::export]
impl FfiTestClock {
    pub fn set_ms(&self, ms: i64) {
        self.now.store(ms, Ordering::SeqCst);
    }

    pub fn now_ms(&self) -> i64 {
        self.now.load(Ordering::SeqCst)
    }

    /// An in-process permit on this clock, the same `WritePermit` a production writer gets. The
    /// `expire_at_gate`-th write gate of it moves the clock to the deadline first (0: never).
    pub fn permit(&self, window_ms: i64, expire_at_gate: u32) -> Arc<FfiWritePermit> {
        #[cfg(feature = "test-clock")]
        let clock = Clock::scripted(self.now.clone(), expire_at_gate);
        #[cfg(not(feature = "test-clock"))]
        let clock = {
            let _ = expire_at_gate;
            Clock::system()
        };
        // Without the feature no clock can be scripted: the permit is born expired (fail closed).
        let window_ms = if cfg!(feature = "test-clock") { window_ms } else { 0 };
        Arc::new(FfiWritePermit(store::WritePermit::in_process(&clock, window_ms)))
    }
}
