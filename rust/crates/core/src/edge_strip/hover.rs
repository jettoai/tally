//! A brief dwell filters accidental passes over a closed strip. Once open, the card
//! follows the pointer immediately, including re-entry during the close grace period.

pub const OPEN_AFTER_MS: u32 = 24;
pub const CLOSE_AFTER_MS: u32 = 120;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct State {
    pub shown: Option<u8>,
    pub pinned: Option<u8>,
    pub pending: Option<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Event {
    RingEntered(u8),
    /// The pointer is over the open card or the strip body between rings.
    PointerStays,
    PointerLeft,
    OpenTimerFired,
    CloseTimerFired,
    RingClicked(u8),
    Escape,
}

/// What the caller's single timer does next.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Wait {
    Cancel,
    Open(u32),
    Close(u32),
}

pub fn step(s: State, e: Event) -> (State, Wait) {
    match e {
        Event::RingEntered(k) if s.shown.is_some() => (State { shown: Some(k), pending: None, ..s }, Wait::Cancel),
        Event::RingEntered(k) => (State { pending: Some(k), ..s }, Wait::Open(OPEN_AFTER_MS)),
        Event::PointerStays => (State { pending: None, ..s }, Wait::Cancel),
        Event::PointerLeft => (State { pending: None, ..s }, Wait::Close(CLOSE_AFTER_MS)),
        Event::OpenTimerFired => (State { shown: s.pending.or(s.shown), pending: None, ..s }, Wait::Cancel),
        Event::CloseTimerFired => (State { shown: s.pinned, pending: None, ..s }, Wait::Cancel),
        Event::RingClicked(k) => {
            let pinned = if s.pinned == Some(k) { None } else { Some(k) };
            (State { shown: Some(k), pinned, pending: None }, Wait::Cancel)
        }
        Event::Escape => (State::default(), Wait::Cancel),
    }
}
