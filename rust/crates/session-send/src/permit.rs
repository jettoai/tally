//! The clock a write is judged by and the permit that owns every write for one request.
//!
//! `WritePermit::write` is how every typed line, interrupt Esc and native frame of a request reaches its
//! terminal or socket (a model pick's keys, TallyCLI/SessionModelPick.swift, still use an unrequested
//! permit): it runs the
//! whole partial-write loop, and before EVERY syscall it asks the deadline, then the caller's proof
//! that the target is still the one the request was bound to, then the deadline again. The caller
//! supplies a `Sink` holding exactly one syscall, so no write can be added that skips the check, and
//! the receipt's Return lower bound is taken and published here, never by the caller.

use std::sync::atomic::{AtomicU32, AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Mutex};

#[cfg(target_os = "macos")]
const EAGAIN: i32 = 35;
#[cfg(not(target_os = "macos"))]
const EAGAIN: i32 = 11;
const EINTR: i32 = 4;
const EIO: i32 = 5;

/// The two readings of time a permit needs. `mono` keeps counting while the machine sleeps.
#[derive(Clone)]
pub struct Clock {
    mono: Arc<dyn Fn() -> i64 + Send + Sync>,
    wall: Arc<dyn Fn() -> i64 + Send + Sync>,
    /// The boot this clock belongs to (`kern.bootsessionuuid`); None when it cannot be read.
    boot: Option<Arc<str>>,
    /// Called with (gate number, deadline) before the first check of every write gate.
    #[cfg(any(test, feature = "test-clock"))]
    gate_hook: Option<Arc<dyn Fn(u32, i64) + Send + Sync>>,
}

impl Clock {
    pub fn system() -> Clock {
        Clock {
            mono: Arc::new(system_mono_ms),
            wall: Arc::new(|| {
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
            }),
            boot: boot_session().map(Arc::from),
            #[cfg(any(test, feature = "test-clock"))]
            gate_hook: None,
        }
    }

    pub fn wall_ms(&self) -> i64 {
        (self.wall)()
    }

    /// The boot this clock belongs to, which a request's stamp must name for the sleep-counting clock to judge it.
    pub fn boot(&self) -> Option<&str> {
        self.boot.as_deref()
    }

    pub fn mono_ms(&self) -> i64 {
        (self.mono)()
    }

    #[cfg(any(test, feature = "test-clock"))]
    fn on_gate(&self, k: u32, deadline: i64) {
        if let Some(hook) = &self.gate_hook {
            hook(k, deadline);
        }
    }

    #[cfg(not(any(test, feature = "test-clock")))]
    fn on_gate(&self, _k: u32, _deadline: i64) {}
}

/// Test builds only (feature `test-clock`; no shipped build enables it).
#[cfg(any(test, feature = "test-clock"))]
impl Clock {
    /// One shared counter standing for both clocks, which a test advances by hand.
    pub fn fake(now_ms: Arc<std::sync::atomic::AtomicI64>) -> Clock {
        Clock::scripted(now_ms, 0)
    }

    /// `fake`, plus: the `expire_at_gate`-th write gate of a permit made from this clock first moves the
    /// counter to that permit's deadline, so its first check sees `now == deadline`. 0 never expires.
    pub fn scripted(now_ms: Arc<std::sync::atomic::AtomicI64>, expire_at_gate: u32) -> Clock {
        let (a, b, c) = (now_ms.clone(), now_ms.clone(), now_ms);
        Clock {
            mono: Arc::new(move || a.load(Ordering::SeqCst)),
            wall: Arc::new(move || b.load(Ordering::SeqCst)),
            boot: Some(Arc::from("test-boot")),
            gate_hook: Some(Arc::new(move |k, deadline| {
                if expire_at_gate != 0 && k == expire_at_gate {
                    c.store(deadline, Ordering::SeqCst);
                }
            })),
        }
    }

    /// A test clock whose two readings move apart: `mono` and `wall` are separate counters. Boot "test-boot".
    pub fn fake_split(mono: Arc<std::sync::atomic::AtomicI64>, wall: Arc<std::sync::atomic::AtomicI64>) -> Clock {
        Clock {
            mono: Arc::new(move || mono.load(Ordering::SeqCst)),
            wall: Arc::new(move || wall.load(Ordering::SeqCst)),
            boot: Some(Arc::from("test-boot")),
            gate_hook: None,
        }
    }

    /// The same clock in another boot (`Some`), or on a machine whose boot cannot be read (`None`).
    pub fn with_boot(mut self, boot: Option<&str>) -> Clock {
        self.boot = boot.map(Arc::from);
        self
    }
}

#[cfg(target_os = "macos")]
fn system_mono_ms() -> i64 {
    #[repr(C)]
    struct Timebase {
        numer: u32,
        denom: u32,
    }
    extern "C" {
        fn mach_continuous_time() -> u64;
        fn mach_timebase_info(info: *mut Timebase) -> i32;
    }
    // The ratio never changes while the machine runs: read it once.
    static TIMEBASE: std::sync::OnceLock<Option<(u32, u32)>> = std::sync::OnceLock::new();
    let base = TIMEBASE.get_or_init(|| {
        let mut tb = Timebase { numer: 0, denom: 0 };
        // SAFETY: a libSystem call that only writes the struct passed to it.
        let ok = unsafe { mach_timebase_info(&mut tb) == 0 && tb.denom != 0 };
        ok.then_some((tb.numer, tb.denom))
    });
    // SAFETY: a libSystem call with no arguments.
    let ticks = unsafe { mach_continuous_time() };
    let ns = base.map_or(u128::from(ticks), |(n, d)| u128::from(ticks) * u128::from(n) / u128::from(d));
    i64::try_from(ns / 1_000_000).unwrap_or(i64::MAX)
}

#[cfg(not(target_os = "macos"))]
fn system_mono_ms() -> i64 {
    static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    i64::try_from(START.get_or_init(std::time::Instant::now).elapsed().as_millis()).unwrap_or(i64::MAX)
}

#[cfg(target_os = "macos")]
fn sysctl_into(name: &std::ffi::CStr, buf: &mut [u8]) -> Option<usize> {
    extern "C" {
        fn sysctlbyname(
            name: *const std::ffi::c_char,
            oldp: *mut std::ffi::c_void,
            oldlenp: *mut usize,
            newp: *mut std::ffi::c_void,
            newlen: usize,
        ) -> std::ffi::c_int;
    }
    let mut len = buf.len();
    // SAFETY: a libSystem call that writes at most `len` bytes into `buf` and the count it wrote into `len`.
    let rc = unsafe { sysctlbyname(name.as_ptr(), buf.as_mut_ptr().cast(), &mut len, std::ptr::null_mut(), 0) };
    (rc == 0).then_some(len)
}

/// This boot's identity (`kern.bootsessionuuid`), read once. None off macOS or when it cannot be read.
#[cfg(target_os = "macos")]
pub fn boot_session() -> Option<String> {
    static BOOT: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    BOOT.get_or_init(|| {
        let mut buf = [0u8; 64];
        let len = sysctl_into(c"kern.bootsessionuuid", &mut buf)?;
        let text = String::from_utf8_lossy(&buf[..len.min(buf.len())]);
        let text = text.trim_end_matches('\0');
        (!text.is_empty()).then(|| text.to_string())
    })
    .clone()
}

#[cfg(not(target_os = "macos"))]
pub fn boot_session() -> Option<String> {
    None
}

/// When this boot began, wall-clock ms (`kern.boottime`, a `struct timeval`: i64 seconds then i32
/// microseconds). Not cached: the system moves it when the wall clock is set.
#[cfg(target_os = "macos")]
pub fn boot_wall_ms() -> Option<i64> {
    let mut buf = [0u8; 16];
    let len = sysctl_into(c"kern.boottime", &mut buf)?;
    if len < 12 {
        return None;
    }
    let sec = i64::from_ne_bytes(buf[0..8].try_into().ok()?);
    let usec = i32::from_ne_bytes(buf[8..12].try_into().ok()?);
    Some(sec.saturating_mul(1000).saturating_add(i64::from(usec) / 1000))
}

#[cfg(not(target_os = "macos"))]
pub fn boot_wall_ms() -> Option<i64> {
    None
}

/// What a write is: the kind decides only how the receipt is kept (a Return carries the lower bound).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Op {
    Key,
    Paste,
    Return,
    Esc,
    Frame,
}

/// The caller's side of one write: one syscall, and the proof the target is still the bound one.
pub trait Sink {
    /// True while the target is still the one the request was bound to (pin, child generation, socket
    /// peer). `written` is how many bytes this permit has had accepted so far. Asked inside every gate.
    fn bound(&self, written: u64) -> bool;
    /// One syscall. Ok(n): bytes accepted (possibly fewer than offered). Err(errno).
    fn write(&self, bytes: &[u8]) -> Result<u64, i32>;
    /// Block until the target is writable or `max_ms` passes.
    fn wait_writable(&self, max_ms: i64) -> bool;
}

/// Why a `write` stopped.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum End {
    Complete,
    /// `now >= deadline` at a gate.
    Expired,
    /// `Sink::bound` said the target is no longer the bound one.
    Unbound,
    Failed(i32),
}

/// What a request's writes have left in the terminal or socket, as far as this permit knows. Not `None`:
/// UniFFI turns that into Swift's `.none`, which an `Optional` comparison silently matches.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum WriteState {
    /// No byte was accepted.
    Nothing,
    /// Some byte was accepted but the request was not committed whole (a cut line, frame or key).
    Partial,
    /// A committing write (Return, native frame, Esc) went out whole, and nothing since has been cut.
    Whole,
}

impl WriteState {
    fn from_u8(v: u8) -> WriteState {
        match v {
            1 => WriteState::Partial,
            2 => WriteState::Whole,
            _ => WriteState::Nothing,
        }
    }
}

/// The ops whose complete write finishes the request; the others (keys, paste) only build up to it.
fn commits(op: Op) -> bool {
    matches!(op, Op::Return | Op::Frame | Op::Esc)
}

/// `bytes` is what this call got accepted (it may be part of what was offered). `state` is the permit's
/// running state once the call has ended, over every call so far.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Wrote {
    pub bytes: u64,
    pub end: End,
    pub state: WriteState,
}

/// The right to write for one request, valid until its deadline.
pub struct WritePermit {
    clock: Clock,
    deadline_mono_ms: i64,
    /// When the Return was about to be written (wall ms), and whether it then went out whole.
    returned: Mutex<(Option<i64>, bool)>,
    /// Write gates run so far (1-based in the test hook).
    gates: AtomicU32,
    bytes_out: AtomicU64,
    /// `WriteState` as a u8, stored once before every `write` returns.
    state: AtomicU8,
}

impl WritePermit {
    pub(crate) fn new(clock: Clock, deadline_mono_ms: i64) -> WritePermit {
        WritePermit { clock, deadline_mono_ms, returned: Mutex::new((None, false)), gates: AtomicU32::new(0), bytes_out: AtomicU64::new(0), state: AtomicU8::new(0) }
    }

    /// A permit that is not backed by a slot: a write whose request lives only in the caller (an addressed
    /// native message), good for `window_ms` from now on the sleep-counting clock.
    pub fn in_process(clock: &Clock, window_ms: i64) -> WritePermit {
        WritePermit::new(clock.clone(), clock.mono_ms().saturating_add(window_ms))
    }

    /// Milliseconds left before `now >= deadline` (0 once it has).
    pub fn remaining_ms(&self) -> i64 {
        (self.deadline_mono_ms - self.clock.mono_ms()).max(0)
    }

    /// False once `now >= deadline`. A read, not a write gate.
    pub fn check(&self) -> bool {
        self.clock.mono_ms() < self.deadline_mono_ms
    }

    /// The deadline, then the caller's own check of the window it is writing into, then the deadline
    /// again: `ok` may block, and a write after the deadline is never allowed.
    pub fn check_with(&self, ok: impl FnOnce() -> bool) -> bool {
        self.check() && ok() && self.check()
    }

    /// Bytes any syscall of this permit got accepted. Above 0 the terminal or socket may hold them.
    pub fn bytes_out(&self) -> u64 {
        self.bytes_out.load(Ordering::SeqCst)
    }

    /// A first prompt's paste went out whole (`payload` bytes in all) and its Return did not: the text is a draft.
    pub fn pasted_whole_not_returned(&self, payload: u64) -> bool {
        self.bytes_out() == payload && self.state() != WriteState::Whole
    }

    /// What this permit's writes have left so far. Swift reads this, never `bytes_out`, to say what was written.
    pub fn state(&self) -> WriteState {
        WriteState::from_u8(self.state.load(Ordering::SeqCst))
    }

    /// Write `bytes` through `sink`, one gate before every syscall: deadline, `sink.bound`, deadline.
    /// An interrupted or would-block syscall loops back to a fresh gate, so the last look before a
    /// byte always follows the last wait. The state is settled once, whichever way the call ends.
    pub fn write(&self, op: Op, bytes: &[u8], sink: &dyn Sink) -> Wrote {
        let (accepted, end) = self.run(op, bytes, sink);
        // A call that got nothing accepted changes nothing, even an empty one that "completed".
        if accepted > 0 {
            let whole = end == End::Complete && (commits(op) || self.state() == WriteState::Whole);
            self.state.store(if whole { WriteState::Whole } else { WriteState::Partial } as u8, Ordering::SeqCst);
        }
        Wrote { bytes: accepted, end, state: self.state() }
    }

    fn run(&self, op: Op, bytes: &[u8], sink: &dyn Sink) -> (u64, End) {
        let mut off = 0usize;
        while off < bytes.len() {
            let k = self.gates.fetch_add(1, Ordering::SeqCst) + 1;
            self.clock.on_gate(k, self.deadline_mono_ms);
            if !self.check() {
                return (off as u64, End::Expired);
            }
            if !sink.bound(self.bytes_out()) {
                return (off as u64, End::Unbound);
            }
            if !self.check() {
                return (off as u64, End::Expired);
            }
            // The Return's lower bound: after the last check, before the syscall that sends its byte. A try
            // that sent nothing (EINTR, EAGAIN) is read again on the next gate: the bound is the one that went out.
            if op == Op::Return && off == 0 {
                if let Ok(mut r) = self.returned.lock() {
                    *r = (Some(self.clock.wall_ms()), false);
                }
            }
            match sink.write(&bytes[off..]) {
                Ok(0) => return (off as u64, End::Failed(EIO)),
                Ok(n) => {
                    let n = n.min((bytes.len() - off) as u64);
                    off += n as usize;
                    self.bytes_out.fetch_add(n, Ordering::SeqCst);
                }
                Err(EINTR) => {}
                Err(EAGAIN) => {
                    if !sink.wait_writable(self.remaining_ms()) {
                        let end = if self.check() { End::Failed(EAGAIN) } else { End::Expired };
                        return (off as u64, end);
                    }
                }
                Err(e) => return (off as u64, End::Failed(e)),
            }
        }
        // The lower bound becomes publishable only once the whole Return went out.
        if op == Op::Return {
            if let Ok(mut r) = self.returned.lock() {
                r.1 = r.0.is_some();
            }
        }
        (off as u64, End::Complete)
    }

    /// The wall-clock lower bound taken before a Return that was written whole; None otherwise.
    pub fn return_at_ms(&self) -> Option<i64> {
        self.returned.lock().ok().and_then(|r| r.0.filter(|_| r.1))
    }
}
