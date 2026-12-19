//! `WritePermit::write` through a scripted clock: every syscall is preceded by a gate (deadline, bound,
//! deadline), whatever the op, however the bytes are split, and the Return's lower bound is taken after
//! the last check and before the syscall. `Clock::scripted(now, k)` expires the permit at its k-th gate.
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Arc;
use tally_session_send::permit::{Clock, End, Op, Sink, WritePermit, WriteState, Wrote};

const T: i64 = 1_000;
const WINDOW: i64 = 10_000;
const EAGAIN: i32 = if cfg!(target_os = "macos") { 35 } else { 11 };

struct Spy {
    log: RefCell<Vec<u8>>,
    calls: Cell<u32>,
    /// Most bytes one syscall accepts.
    accept: usize,
    /// Syscall number (1-based) -> errno it fails with.
    fail: HashMap<u32, i32>,
    bound: Box<dyn Fn(u64) -> bool>,
    on_write: Box<dyn Fn(u32)>,
    on_wait: Box<dyn Fn()>,
    /// What `wait_writable` answers after running `on_wait`.
    writable: bool,
}

impl Spy {
    fn new(accept: usize) -> Spy {
        Spy { log: RefCell::default(), calls: Cell::new(0), accept, fail: HashMap::new(), bound: Box::new(|_| true), on_write: Box::new(|_| {}), on_wait: Box::new(|| {}), writable: true }
    }
    fn bytes(&self) -> Vec<u8> {
        self.log.borrow().clone()
    }
}

impl Sink for Spy {
    fn bound(&self, written: u64) -> bool {
        (self.bound)(written)
    }
    fn write(&self, bytes: &[u8]) -> Result<u64, i32> {
        let n = self.calls.get() + 1;
        self.calls.set(n);
        (self.on_write)(n);
        if let Some(e) = self.fail.get(&n) {
            return Err(*e);
        }
        let take = bytes.len().min(self.accept);
        self.log.borrow_mut().extend_from_slice(&bytes[..take]);
        Ok(take as u64)
    }
    fn wait_writable(&self, _max_ms: i64) -> bool {
        (self.on_wait)();
        self.writable
    }
}

fn clock() -> Arc<AtomicI64> {
    Arc::new(AtomicI64::new(T))
}

fn permit(t: &Arc<AtomicI64>, expire_at_gate: u32) -> WritePermit {
    WritePermit::in_process(&Clock::scripted(t.clone(), expire_at_gate), WINDOW)
}

/// What a Claude send does: m stash keys, the paste one byte at a time, then Return. Stops at the first
/// op that does not complete, like `runSessionInputPlan`.
fn claude_plan(p: &WritePermit, spy: &Spy) -> Vec<Wrote> {
    let ops: [(Op, &[u8]); 6] = [(Op::Key, b"\x01"), (Op::Key, b"\x02"), (Op::Paste, b"h"), (Op::Paste, b"i"), (Op::Paste, b"!"), (Op::Return, b"\r")];
    let mut out = vec![];
    for (op, b) in ops {
        let w = p.write(op, b, spy);
        out.push(w);
        if w.end != End::Complete {
            break;
        }
    }
    out
}

/// What a Codex send does: one paste of 10 bytes (the sink takes `accept` per syscall), then Return.
fn codex_plan(p: &WritePermit, spy: &Spy) -> Vec<Wrote> {
    let w = p.write(Op::Paste, b"0123456789", spy);
    if w.end != End::Complete {
        return vec![w];
    }
    vec![w, p.write(Op::Return, b"\r", spy)]
}

#[test]
fn a_claude_send_is_stopped_before_the_first_stash_key_the_first_paste_byte_and_the_return() {
    let m = 2u32;
    let n = 6u32;
    for (k, want_bytes, want_end, ops_run) in [
        (1, b"".to_vec(), End::Expired, 1),
        (m + 1, b"\x01\x02".to_vec(), End::Expired, 3),
        (n, b"\x01\x02hi!".to_vec(), End::Expired, 6),
    ] {
        let (t, spy) = (clock(), Spy::new(1));
        let p = permit(&t, k);
        let ran = claude_plan(&p, &spy);
        assert_eq!(ran.len(), ops_run, "k={k}");
        assert_eq!(ran.last().unwrap().end, want_end, "k={k}");
        assert_eq!(spy.bytes(), want_bytes, "k={k}: nothing after the expiry reaches the sink");
        assert_eq!(spy.calls.get() as usize, want_bytes.len(), "k={k}: one syscall per accepted byte, none after");
        assert_eq!(p.bytes_out() as usize, want_bytes.len(), "k={k}");
        assert_eq!(p.return_at_ms(), None, "k={k}: no Return went out");
    }
    // Control: deadline-1 never expires, the Return goes out once and its bound is published.
    let (t, spy) = (clock(), Spy::new(1));
    let p = permit(&t, 0);
    assert_eq!(claude_plan(&p, &spy).last().unwrap().end, End::Complete);
    assert_eq!(spy.bytes(), b"\x01\x02hi!\r");
    assert_eq!(p.return_at_ms(), Some(T));
}

#[test]
fn a_claude_send_whose_window_was_replaced_midway_writes_nothing_more() {
    let m = 2u64;
    let t = clock();
    let mut spy = Spy::new(1);
    spy.bound = Box::new(move |written| written < m);
    let p = permit(&t, 0);
    let ran = claude_plan(&p, &spy);
    assert_eq!(ran.last().unwrap().end, End::Unbound);
    assert_eq!(spy.bytes(), b"\x01\x02", "the third gate saw a different target");
    assert_eq!(p.return_at_ms(), None);
    // Replaced before the first byte: nothing is written and nothing was written.
    let (t, mut spy) = (clock(), Spy::new(1));
    spy.bound = Box::new(|_| false);
    let p = permit(&t, 0);
    assert_eq!(claude_plan(&p, &spy)[0], Wrote { bytes: 0, end: End::Unbound, state: WriteState::Nothing });
    assert_eq!(spy.calls.get(), 0);
    assert_eq!(p.bytes_out(), 0);
}

#[test]
fn a_codex_send_is_stopped_before_the_first_segment_a_later_segment_and_the_return() {
    // accept 4 of 10: syscalls 4 + 4 + 2, so gates 1..3 are paste, gate 4 is the Return.
    for (k, want_bytes, last) in [
        (1, 0usize, Wrote { bytes: 0, end: End::Expired, state: WriteState::Nothing }),
        (2, 4, Wrote { bytes: 4, end: End::Expired, state: WriteState::Partial }),
        (3, 8, Wrote { bytes: 8, end: End::Expired, state: WriteState::Partial }),
        (4, 10, Wrote { bytes: 0, end: End::Expired, state: WriteState::Partial }),
    ] {
        let (t, spy) = (clock(), Spy::new(4));
        let p = permit(&t, k);
        let ran = codex_plan(&p, &spy);
        assert_eq!(*ran.last().unwrap(), last, "k={k}");
        assert_eq!(spy.bytes(), b"0123456789"[..want_bytes], "k={k}");
        assert_eq!(spy.calls.get() as usize, want_bytes.div_ceil(4), "k={k}: no syscall after the expiry");
        assert_eq!(p.return_at_ms(), None, "k={k}");
    }
    let (t, spy) = (clock(), Spy::new(4));
    let p = permit(&t, 0);
    assert_eq!(codex_plan(&p, &spy).last().unwrap().end, End::Complete);
    assert_eq!(spy.bytes(), b"0123456789\r");
    assert_eq!(p.return_at_ms(), Some(T));
}

#[test]
fn an_esc_and_a_native_frame_are_gated_like_everything_else() {
    let (t, spy) = (clock(), Spy::new(1));
    assert_eq!(permit(&t, 1).write(Op::Esc, b"\x1b", &spy), Wrote { bytes: 0, end: End::Expired, state: WriteState::Nothing });
    assert_eq!(spy.calls.get(), 0);
    // A frame that went partway: the first chunk is out, the rest is not, and the permit knows.
    let (t, spy) = (clock(), Spy::new(3));
    let p = permit(&t, 2);
    assert_eq!(p.write(Op::Frame, b"0123456789", &spy), Wrote { bytes: 3, end: End::Expired, state: WriteState::Partial });
    assert_eq!((spy.bytes(), spy.calls.get(), p.bytes_out()), (b"012".to_vec(), 1, 3));
    let (t, spy) = (clock(), Spy::new(1));
    assert_eq!(permit(&t, 0).write(Op::Esc, b"\x1b", &spy).end, End::Complete);
}

#[test]
fn a_wait_for_a_writable_target_ends_in_a_fresh_gate_not_in_a_write() {
    let (t, mut spy) = (clock(), Spy::new(4));
    spy.fail.insert(2, EAGAIN);
    let now = t.clone();
    spy.on_wait = Box::new(move || now.store(T + WINDOW, Ordering::SeqCst)); // the poll ran out the deadline
    let p = permit(&t, 0);
    let w = p.write(Op::Paste, b"0123456789", &spy);
    assert_eq!(w, Wrote { bytes: 4, end: End::Expired, state: WriteState::Partial });
    assert_eq!(spy.calls.get(), 2, "the syscall after the poll was never made");
    // A wait that ends in time continues, and EINTR does too.
    let (t, mut spy) = (clock(), Spy::new(4));
    spy.fail.insert(1, EAGAIN);
    spy.fail.insert(3, 4);
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Paste, b"0123456789", &spy), Wrote { bytes: 10, end: End::Complete, state: WriteState::Partial });
    // Any other errno ends the write and is carried.
    let (t, mut spy) = (clock(), Spy::new(4));
    spy.fail.insert(2, 5);
    assert_eq!(permit(&t, 0).write(Op::Paste, b"0123456789", &spy), Wrote { bytes: 4, end: End::Failed(5), state: WriteState::Partial });
}

#[test]
fn the_returns_lower_bound_is_taken_before_the_syscall_and_only_a_whole_return_publishes_it() {
    let (t, mut spy) = (clock(), Spy::new(1));
    let now = t.clone();
    spy.on_write = Box::new(move |_| now.store(T + 100, Ordering::SeqCst)); // the syscall returned late
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Return, b"\r", &spy).end, End::Complete);
    assert_eq!(p.return_at_ms(), Some(T), "read before the byte, not after");
    // A Return that failed has no bound.
    let (t, mut spy) = (clock(), Spy::new(1));
    spy.fail.insert(1, 5);
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Return, b"\r", &spy).end, End::Failed(5));
    assert_eq!(p.return_at_ms(), None);
    // A permit made earlier (the request waited in a queue) still takes the bound at the Return.
    let t = Arc::new(AtomicI64::new(T - 100));
    let p = permit(&t, 0);
    t.store(T, Ordering::SeqCst);
    assert_eq!(p.write(Op::Return, b"\r", &Spy::new(1)).end, End::Complete);
    assert_eq!(p.return_at_ms(), Some(T));
    // An interrupted Return that is tried again takes the reading of the try that went out.
    let (t, mut spy) = (clock(), Spy::new(1));
    spy.fail.insert(1, 4);
    let now = t.clone();
    spy.on_write = Box::new(move |n| now.store(T + 50 * i64::from(n), Ordering::SeqCst));
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Return, b"\r", &spy).end, End::Complete);
    assert_eq!(p.return_at_ms(), Some(T + 50));
    // An expired Return gate, and a replaced target, publish nothing.
    let t = clock();
    let p = permit(&t, 1);
    assert_eq!(p.write(Op::Return, b"\r", &Spy::new(1)).end, End::Expired);
    assert_eq!(p.return_at_ms(), None);
}

#[test]
fn only_a_write_gate_counts_and_an_empty_write_makes_no_syscall() {
    let (t, spy) = (clock(), Spy::new(1));
    let p = permit(&t, 1);
    for _ in 0..3 {
        assert!(p.check());
        assert!(p.remaining_ms() > 0);
    }
    assert_eq!(p.write(Op::Key, b"", &spy), Wrote { bytes: 0, end: End::Complete, state: WriteState::Nothing });
    assert_eq!(spy.calls.get(), 0);
    assert_eq!(p.write(Op::Key, b"x", &spy).end, End::Expired, "the first write gate is still the first");
    let (t, spy) = (clock(), Spy::new(8));
    let p = permit(&t, 0);
    p.write(Op::Key, b"ab", &spy);
    p.write(Op::Paste, b"cde", &spy);
    assert_eq!(p.bytes_out(), 5);
}

#[test]
fn a_return_that_waited_for_writable_takes_its_bound_at_the_successful_attempt() {
    let (t, mut spy) = (clock(), Spy::new(1));
    spy.fail.insert(1, EAGAIN);
    let now = t.clone();
    spy.on_wait = Box::new(move || now.store(4500, Ordering::SeqCst)); // the poll took 3.5 seconds
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Return, b"\r", &spy), Wrote { bytes: 1, end: End::Complete, state: WriteState::Whole });
    assert_eq!(spy.calls.get(), 2);
    let bound = p.return_at_ms().unwrap();
    assert_eq!(bound, 4500);
    // The prompt the Return caused, stamped at 4500, is inside [bound - 1, bound + 3000] (wait_evidence.rs:27-29).
    assert!(4500 >= bound - 1 && 4500 <= bound + 3000);
    // Controls: one stamped between the first try and the successful one is somebody else's; one past the window too.
    assert!(2000 < bound - 1);
    assert!(4500 + 3001 > bound + 3000);
    // No retry: the bound is still the single reading.
    let (t, spy) = (clock(), Spy::new(1));
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Return, b"\r", &spy).end, End::Complete);
    assert_eq!(p.return_at_ms(), Some(T));
}

#[test]
fn a_wait_for_writable_that_runs_out_the_deadline_ends_expired() {
    for writable in [false, true] {
        let (t, mut spy) = (clock(), Spy::new(1));
        spy.fail.insert(1, EAGAIN);
        spy.writable = writable;
        let now = t.clone();
        spy.on_wait = Box::new(move || now.store(T + WINDOW, Ordering::SeqCst));
        let w = permit(&t, 0).write(Op::Paste, b"x", &spy);
        assert_eq!(w, Wrote { bytes: 0, end: End::Expired, state: WriteState::Nothing }, "writable={writable}");
        assert_eq!(spy.calls.get(), 1, "writable={writable}");
    }
    // Deadline not reached and the poll gave up (the Claude sink never waits): still the errno.
    let (t, mut spy) = (clock(), Spy::new(1));
    spy.fail.insert(1, EAGAIN);
    spy.writable = false;
    assert_eq!(permit(&t, 0).write(Op::Paste, b"x", &spy), Wrote { bytes: 0, end: End::Failed(EAGAIN), state: WriteState::Nothing });
}

// The write state: what the request has left in the target, one value per permit, settled once per `write`.

#[test]
fn a_first_gate_refusal_or_an_empty_write_leaves_nothing_and_a_later_empty_call_changes_nothing() {
    let (t, spy) = (clock(), Spy::new(1));
    for (k, bound) in [(1u32, true), (0, false)] {
        let mut spy = Spy::new(1);
        spy.bound = Box::new(move |_| bound);
        let p = permit(&t, k);
        let w = p.write(Op::Return, b"\r", &spy);
        assert_eq!((w.bytes, w.state, p.state()), (0, WriteState::Nothing, WriteState::Nothing), "k={k} bound={bound}");
    }
    // An empty committing write "completes" without a byte: still nothing.
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Return, b"", &spy).state, WriteState::Nothing);
    assert_eq!(p.write(Op::Frame, b"", &spy).state, WriteState::Nothing);
    // Whole stays Whole through a call that was refused before its first byte.
    assert_eq!(p.write(Op::Return, b"\r", &spy).state, WriteState::Whole);
    let refused = Spy { bound: Box::new(|_| false), ..Spy::new(1) };
    let w = p.write(Op::Key, b"x", &refused);
    assert_eq!((w.end, w.bytes, w.state, p.state()), (End::Unbound, 0, WriteState::Whole, WriteState::Whole));
}

#[test]
fn only_a_complete_committing_write_makes_the_state_whole() {
    // Keys and paste build up to the commit: complete, yet only Partial.
    for op in [Op::Key, Op::Paste] {
        let (t, spy) = (clock(), Spy::new(1));
        let p = permit(&t, 0);
        assert_eq!(p.write(op, b"ab", &spy).state, WriteState::Partial, "{op:?}");
    }
    // Return, Frame and Esc complete: Whole.
    for (op, bytes) in [(Op::Return, &b"\r"[..]), (Op::Frame, b"0123456789"), (Op::Esc, b"\x1b")] {
        let (t, spy) = (clock(), Spy::new(3));
        let p = permit(&t, 0);
        assert_eq!(p.write(op, bytes, &spy).state, WriteState::Whole, "{op:?}");
        assert_eq!(p.state(), WriteState::Whole);
    }
    // Cut after the first byte: Partial, whichever op.
    for (op, bytes) in [(Op::Return, &b"\r\r"[..]), (Op::Frame, b"0123456789"), (Op::Esc, b"\x1b\x1b")] {
        let (t, mut spy) = (clock(), Spy::new(1));
        spy.bound = Box::new(|written| written < 1);
        let p = permit(&t, 0);
        let w = p.write(op, bytes, &spy);
        assert_eq!((w.end, w.state), (End::Unbound, WriteState::Partial), "{op:?}");
    }
    // The Claude and Codex plans: cut before the Return is Partial, the Return itself makes it Whole.
    let (t, spy) = (clock(), Spy::new(1));
    let p = permit(&t, 6);
    let ran = claude_plan(&p, &spy);
    assert_eq!((ran.last().unwrap().end, p.state()), (End::Expired, WriteState::Partial));
    let (t, spy) = (clock(), Spy::new(4));
    let p = permit(&t, 0);
    let ran = codex_plan(&p, &spy);
    assert_eq!((ran[0].state, ran[1].state), (WriteState::Partial, WriteState::Whole));
}

#[test]
fn after_the_commit_a_whole_key_stays_whole_and_a_cut_key_drops_to_partial() {
    // A model menu walk: "/model" Return, then arrow keys of three bytes each.
    let (t, spy) = (clock(), Spy::new(1));
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Return, b"\r", &spy).state, WriteState::Whole);
    assert_eq!(p.write(Op::Key, b"\x1b[B", &spy).state, WriteState::Whole);
    // The next key is cut after its first byte (the permit has had 4 bytes accepted by then).
    let mut cut = Spy::new(1);
    cut.bound = Box::new(|written| written < 5);
    let w = p.write(Op::Key, b"\x1b[B", &cut);
    assert_eq!((w.bytes, w.end, w.state, p.state()), (1, End::Unbound, WriteState::Partial, WriteState::Partial));
    // A complete key does not climb back to Whole.
    assert_eq!(p.write(Op::Key, b"\x1b[B", &spy).state, WriteState::Partial);
}

#[test]
fn a_claude_socket_frame_that_got_8192_bytes_out_before_the_peer_check_refused_is_partial() {
    // c017fe25's line: the frame was sent in 8192-byte syscalls, the peer had received 8192, and the
    // second gate (the peer pin check) refused. Not "nothing sent".
    let frame = vec![b'f'; 8192 + 100];
    let (t, mut spy) = (clock(), Spy::new(8192));
    spy.bound = Box::new(|written| written < 8192);
    let p = permit(&t, 0);
    let w = p.write(Op::Frame, &frame, &spy);
    assert_eq!((w.bytes, w.end, w.state), (8192, End::Unbound, WriteState::Partial));
    assert_eq!((spy.bytes().len(), p.bytes_out(), p.state()), (8192, 8192, WriteState::Partial));
    // Control: refused at the first gate, before any byte.
    let (t, mut spy) = (clock(), Spy::new(8192));
    spy.bound = Box::new(|_| false);
    let p = permit(&t, 0);
    let w = p.write(Op::Frame, &frame, &spy);
    assert_eq!((w.bytes, w.end, w.state, p.bytes_out()), (0, End::Unbound, WriteState::Nothing, 0));
    // Control: the same frame going out whole.
    let (t, spy) = (clock(), Spy::new(8192));
    let p = permit(&t, 0);
    assert_eq!(p.write(Op::Frame, &frame, &spy).state, WriteState::Whole);
}
