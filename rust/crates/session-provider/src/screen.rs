//! Read-only screen sampling as pure functions with an injected clock: a per-window budget
//! (one in flight, 2 s cadence, 4 s after a failure, 1 s deadline), capture validation (64 KiB,
//! 200 lines, no truncated / copy-mode / unconfirmed buffers) and a 6 s freshness window.
//! Nothing here reads the system clock or starts a process.

use std::time::{Duration, Instant};

pub const MAX_SCREEN_BYTES: usize = 64 * 1024;
pub const MAX_SCREEN_LINES: usize = 200;
pub const SAMPLE_INTERVAL: Duration = Duration::from_secs(2);
pub const FAILED_SAMPLE_INTERVAL: Duration = Duration::from_secs(4);
pub const SAMPLE_DEADLINE: Duration = Duration::from_secs(1);
pub const SAMPLE_TTL: Duration = Duration::from_secs(6);

/// Identity of one pane and child incarnation; the adapter decides what bumps it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WindowGeneration(pub u64);

/// Which buffer the capture came from; only a buffer the adapter confirmed is trusted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActiveBuffer {
    Primary,
    /// A stable alt-screen, read from its own live buffer.
    Alt,
    Unconfirmed,
}

/// What the adapter hands back for one attempt: the already cross-checked visible buffer.
#[derive(Debug, Clone, Copy)]
pub struct CapturedScreen<'a> {
    pub text: &'a str,
    /// Line count the adapter claims; must equal the lines in `text`.
    pub lines: usize,
    pub truncated: bool,
    pub copy_mode: bool,
    pub active_buffer: ActiveBuffer,
    pub captured_at: Instant,
    pub generation: WindowGeneration,
    /// `None` = not obtained, `Some("")` = observed empty.
    pub osc_title: Option<&'a str>,
    pub osc_progress: Option<&'a str>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rejection {
    NoReply,
    DeadlineExceeded,
    GenerationMismatch,
    BadTimestamp,
    Truncated,
    CopyMode,
    UnconfirmedBuffer,
    LineCountMismatch,
    TooManyLines,
    TooLarge,
    NotLf,
}

/// A capture that passed validation. Only `ScreenSample::from_capture` builds one.
#[derive(Debug, Clone, Copy)]
pub struct ScreenSample<'a> {
    pub(crate) text: &'a str,
    pub(crate) osc_title: Option<&'a str>,
    pub(crate) osc_progress: Option<&'a str>,
    pub(crate) captured_at: Instant,
    pub(crate) generation: WindowGeneration,
}

impl<'a> ScreenSample<'a> {
    pub fn from_capture(c: CapturedScreen<'a>) -> Result<Self, Rejection> {
        if c.truncated {
            return Err(Rejection::Truncated);
        }
        if c.copy_mode {
            return Err(Rejection::CopyMode);
        }
        if c.active_buffer == ActiveBuffer::Unconfirmed {
            return Err(Rejection::UnconfirmedBuffer);
        }
        if c.text.contains('\r') {
            return Err(Rejection::NotLf);
        }
        let actual = c.text.lines().count();
        if actual != c.lines {
            return Err(Rejection::LineCountMismatch);
        }
        if actual > MAX_SCREEN_LINES {
            return Err(Rejection::TooManyLines);
        }
        let bytes =
            c.text.len() + c.osc_title.map_or(0, str::len) + c.osc_progress.map_or(0, str::len);
        if bytes > MAX_SCREEN_BYTES {
            return Err(Rejection::TooLarge);
        }
        Ok(Self {
            text: c.text,
            osc_title: c.osc_title,
            osc_progress: c.osc_progress,
            captured_at: c.captured_at,
            generation: c.generation,
        })
    }

    /// True while the sample may still drive a verdict for `generation` at `now`: same
    /// incarnation, taken at or before `now`, and younger than 6 s.
    pub(crate) fn is_fresh(&self, generation: WindowGeneration, now: Instant) -> bool {
        self.generation == generation
            && now
                .checked_duration_since(self.captured_at)
                .is_some_and(|age| age < SAMPLE_TTL)
    }
}

#[derive(Debug, Clone, Copy)]
struct InFlight {
    seq: u64,
    generation: WindowGeneration,
    started_at: Instant,
}

/// One per window. Passed in and returned by value so the caller owns all state.
#[derive(Debug, Clone, Copy, Default)]
pub struct SampleBudget {
    next_seq: u64,
    in_flight: Option<InFlight>,
    next_allowed: Option<Instant>,
}

/// Ticket for one started sample.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Attempt {
    seq: u64,
    generation: WindowGeneration,
    started_at: Instant,
    pub deadline: Instant,
}

#[derive(Debug)]
pub enum SampleOutcome<'a> {
    Accepted(ScreenSample<'a>),
    /// The current attempt failed; the caller drops any earlier verdict of this generation.
    Rejected(Rejection),
    /// A stale or already-finished ticket; nothing changed.
    Ignored,
}

pub fn begin_sample(
    mut budget: SampleBudget,
    generation: WindowGeneration,
    now: Instant,
) -> (SampleBudget, Option<Attempt>) {
    if let Some(f) = budget.in_flight {
        if f.generation != generation {
            budget = SampleBudget {
                next_seq: budget.next_seq,
                ..SampleBudget::default()
            };
        } else if now < f.started_at + SAMPLE_DEADLINE {
            return (budget, None);
        } else {
            // The adapter never reported back: count it as a failed attempt.
            budget.in_flight = None;
            budget.next_allowed = Some(f.started_at + FAILED_SAMPLE_INTERVAL);
        }
    }
    if budget.next_allowed.is_some_and(|t| now < t) {
        return (budget, None);
    }
    budget.next_seq += 1;
    let f = InFlight {
        seq: budget.next_seq,
        generation,
        started_at: now,
    };
    budget.in_flight = Some(f);
    let attempt = Attempt {
        seq: f.seq,
        generation,
        started_at: now,
        deadline: now + SAMPLE_DEADLINE,
    };
    (budget, Some(attempt))
}

pub fn finish_sample<'a>(
    mut budget: SampleBudget,
    attempt: Attempt,
    generation: WindowGeneration,
    now: Instant,
    capture: Option<CapturedScreen<'a>>,
) -> (SampleBudget, SampleOutcome<'a>) {
    let current = budget.in_flight.is_some_and(|f| f.seq == attempt.seq);
    if !current || attempt.generation != generation {
        return (budget, SampleOutcome::Ignored);
    }
    budget.in_flight = None;
    let result = if now >= attempt.deadline {
        Err(Rejection::DeadlineExceeded)
    } else {
        capture.ok_or(Rejection::NoReply).and_then(|c| {
            if c.generation != attempt.generation {
                Err(Rejection::GenerationMismatch)
            } else if c.captured_at < attempt.started_at || c.captured_at > now {
                Err(Rejection::BadTimestamp)
            } else {
                ScreenSample::from_capture(c)
            }
        })
    };
    let interval = if result.is_ok() {
        SAMPLE_INTERVAL
    } else {
        FAILED_SAMPLE_INTERVAL
    };
    budget.next_allowed = Some(attempt.started_at + interval);
    match result {
        Ok(sample) => (budget, SampleOutcome::Accepted(sample)),
        Err(r) => (budget, SampleOutcome::Rejected(r)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const G1: WindowGeneration = WindowGeneration(1);
    const G2: WindowGeneration = WindowGeneration(2);

    fn ms(n: u64) -> Duration {
        Duration::from_millis(n)
    }

    fn cap(text: &str, at: Instant, g: WindowGeneration) -> CapturedScreen<'_> {
        CapturedScreen {
            text,
            lines: text.lines().count(),
            truncated: false,
            copy_mode: false,
            active_buffer: ActiveBuffer::Primary,
            captured_at: at,
            generation: g,
            osc_title: None,
            osc_progress: None,
        }
    }

    fn rejection(r: SampleOutcome<'_>) -> Rejection {
        match r {
            SampleOutcome::Rejected(r) => r,
            other => panic!("expected Rejected, got {other:?}"),
        }
    }

    #[test]
    fn sample_limits_reject_untrusted_input() {
        let t0 = Instant::now();
        fn ok(c: CapturedScreen<'_>) -> Result<ScreenSample<'_>, Rejection> {
            ScreenSample::from_capture(c)
        }
        // Boundaries: exactly 64 KiB (one line) and exactly 200 lines are accepted.
        let big = "x".repeat(MAX_SCREEN_BYTES);
        assert!(ok(cap(&big, t0, G1)).is_ok());
        let lines200 = "a\n".repeat(200);
        assert!(ok(cap(&lines200, t0, G1)).is_ok());
        // One past each limit.
        let big1 = "x".repeat(MAX_SCREEN_BYTES + 1);
        assert_eq!(ok(cap(&big1, t0, G1)).unwrap_err(), Rejection::TooLarge);
        let lines201 = "a\n".repeat(201);
        assert_eq!(
            ok(cap(&lines201, t0, G1)).unwrap_err(),
            Rejection::TooManyLines
        );
        // The claimed line count must match the text.
        let mut c = cap("a\nb\n", t0, G1);
        c.lines = 3;
        assert_eq!(ok(c).unwrap_err(), Rejection::LineCountMismatch);
        // OSC text counts toward the byte cap.
        let near = "x".repeat(MAX_SCREEN_BYTES - 3);
        let mut c = cap(&near, t0, G1);
        c.osc_title = Some("ab");
        c.osc_progress = Some("cd");
        assert_eq!(ok(c).unwrap_err(), Rejection::TooLarge);
        // A truncated capture is rejected even when it carries a Gemini marker.
        let mut c = cap("esc to cancel\n", t0, G1);
        c.truncated = true;
        assert_eq!(ok(c).unwrap_err(), Rejection::Truncated);
        // CR would break the LF-only offsets the regions rely on.
        assert_eq!(ok(cap("a\r\nb\n", t0, G1)).unwrap_err(), Rejection::NotLf);
    }

    #[test]
    fn copy_mode_and_unconfirmed_buffers_are_rejected_but_alt_screen_is_trusted() {
        let t0 = Instant::now();
        let mut c = cap("esc to cancel\n", t0, G1);
        c.active_buffer = ActiveBuffer::Alt;
        assert!(ScreenSample::from_capture(c).is_ok());
        c.copy_mode = true;
        assert_eq!(
            ScreenSample::from_capture(c).unwrap_err(),
            Rejection::CopyMode
        );
        c.copy_mode = false;
        c.active_buffer = ActiveBuffer::Unconfirmed;
        assert_eq!(
            ScreenSample::from_capture(c).unwrap_err(),
            Rejection::UnconfirmedBuffer
        );
    }

    #[test]
    fn sampling_cadence_and_deadline_are_enforced() {
        let t0 = Instant::now();
        // Reply at +999 ms is accepted; the same reply at +1 s is rejected.
        let (b, a) = begin_sample(SampleBudget::default(), G1, t0);
        let a = a.unwrap();
        assert_eq!(a.deadline, t0 + SAMPLE_DEADLINE);
        let (_, r) = finish_sample(b, a, G1, t0 + ms(999), Some(cap("x\n", t0 + ms(500), G1)));
        assert!(matches!(r, SampleOutcome::Accepted(_)));
        let (_, r) = finish_sample(b, a, G1, t0 + ms(1000), Some(cap("x\n", t0 + ms(500), G1)));
        assert_eq!(rejection(r), Rejection::DeadlineExceeded);
        // No reply by the deadline: the adapter reports None, also rejected.
        let (_, r) = finish_sample(b, a, G1, t0 + ms(1000), None);
        assert_eq!(rejection(r), Rejection::DeadlineExceeded);
        let (_, r) = finish_sample(b, a, G1, t0 + ms(10), None);
        assert_eq!(rejection(r), Rejection::NoReply);

        // After a success the next sample opens at +2 s, not before.
        let (b2, _) = finish_sample(b, a, G1, t0 + ms(100), Some(cap("x\n", t0 + ms(50), G1)));
        assert!(begin_sample(b2, G1, t0 + ms(1999)).1.is_none());
        assert!(begin_sample(b2, G1, t0 + ms(2000)).1.is_some());

        // After a failure it is throttled to +4 s.
        let (b3, _) = finish_sample(b, a, G1, t0 + ms(100), None);
        assert!(begin_sample(b3, G1, t0 + ms(2000)).1.is_none());
        assert!(begin_sample(b3, G1, t0 + ms(3999)).1.is_none());
        assert!(begin_sample(b3, G1, t0 + ms(4000)).1.is_some());

        // One in flight per window; a different window has its own budget.
        assert!(begin_sample(b, G1, t0 + ms(500)).1.is_none());
        assert!(begin_sample(SampleBudget::default(), G1, t0 + ms(500))
            .1
            .is_some());

        // An attempt nobody reports back on counts as failed once its deadline passed.
        assert!(begin_sample(b, G1, t0 + ms(1000)).1.is_none());
        assert!(begin_sample(b, G1, t0 + ms(4000)).1.is_some());
    }

    #[test]
    fn capture_must_belong_to_the_attempt() {
        let t0 = Instant::now();
        let (b, a) = begin_sample(SampleBudget::default(), G1, t0 + ms(10));
        let a = a.unwrap();
        let now = t0 + ms(200);
        for (c, want) in [
            (cap("x\n", t0, G1), Rejection::BadTimestamp),
            (cap("x\n", now + ms(1), G1), Rejection::BadTimestamp),
            (cap("x\n", t0 + ms(100), G2), Rejection::GenerationMismatch),
        ] {
            let (_, r) = finish_sample(b, a, G1, now, Some(c));
            assert_eq!(rejection(r), want);
        }
    }

    #[test]
    fn sample_is_fresh_for_under_six_seconds_in_its_own_generation_only() {
        let t0 = Instant::now();
        let s = ScreenSample::from_capture(cap("x\n", t0, G1)).unwrap();
        assert!(s.is_fresh(G1, t0));
        assert!(s.is_fresh(G1, t0 + ms(5999)));
        assert!(!s.is_fresh(G1, t0 + ms(6000)));
        assert!(!s.is_fresh(G2, t0 + ms(1)));
        // A clock that went backwards is not trusted.
        assert!(!s.is_fresh(G1, t0 - ms(1)));
    }

    #[test]
    fn stale_generation_cannot_replace_current_sample() {
        let t0 = Instant::now();
        let (b, a1) = begin_sample(SampleBudget::default(), G1, t0);
        let a1 = a1.unwrap();
        // The window switches to G2 before the G1 reply arrives.
        let (b, a2) = begin_sample(b, G2, t0 + ms(100));
        let a2 = a2.expect("a new incarnation samples at once");
        // The late G1 reply cannot produce a G2 state, and leaves G2's pending attempt alone.
        let (b, r) = finish_sample(b, a1, G2, t0 + ms(200), Some(cap("x\n", t0 + ms(150), G1)));
        assert!(matches!(r, SampleOutcome::Ignored));
        let (b, r) = finish_sample(b, a2, G2, t0 + ms(300), Some(cap("y\n", t0 + ms(250), G2)));
        match r {
            SampleOutcome::Accepted(s) => assert_eq!(s.text, "y\n"),
            other => panic!("{other:?}"),
        }
        // A G1 reply arriving after G2 is accepted is ignored and changes nothing.
        let (b2, r) = finish_sample(b, a1, G2, t0 + ms(400), Some(cap("x\n", t0 + ms(350), G1)));
        assert!(matches!(r, SampleOutcome::Ignored));
        assert_eq!(b2.next_allowed, b.next_allowed);
        // A ticket cannot be finished twice.
        let (_, r) = finish_sample(b2, a2, G2, t0 + ms(500), Some(cap("z\n", t0 + ms(450), G2)));
        assert!(matches!(r, SampleOutcome::Ignored));
    }
}
