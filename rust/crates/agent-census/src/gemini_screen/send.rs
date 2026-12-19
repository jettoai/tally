//! One line typed into an idle Gemini window and submitted, judged from the screen at every step.
//!
//! ORDER (every read is a fresh, trusted one, see `gate::observe`): refuse unless the window is idle
//! with an empty input box (`gate::ready`) -> type the line -> read the box back and compare it with the
//! line -> read it AGAIN right before Return -> press Return as a separate request -> read until the
//! box has emptied. Return is pressed only when the second read still shows exactly the typed line, no
//! menu, no working or permission reading. Nothing is ever cleared, retyped or pressed twice: what is
//! left in the window is reported as it is.
//!
//! WHAT IT REPORTS: how much of the line the box shows (`Typed`), whether Return went out (`Enter`)
//! and whether the screen shows the line submitted (`End`). `Submitted` is the only success, and it is
//! never a receipt from Gemini: the screen emptied, nothing more.
//!
//! The pause between the line and Return is none: on 0.35.3 Return pressed at once and Return pressed
//! 250 ms later both submitted (tests/fixtures/gemini-0.35.3/after-enter-working, herdr-tui pane-send-bytes).
//! The recheck read in between takes one round trip anyway.

use super::compose::{self, check_line, ReadBack};
use super::gate::{observe, ready, Installed, Refusal};
use super::{herdr_where, own_socket, Herdr, Screens};
use crate::proc::Probe;
use crate::Agent;
use session_provider::State;
use std::path::Path;
use std::time::{Duration, Instant};
use tally_terminal_host::herdr_core::REAL;
use tally_terminal_host::herdr_write::{self, WriteError};

/// The whole send, from the first read to the last.
pub const TOTAL: Duration = Duration::from_secs(5);
/// How often the screen is read after Return while it still shows the line.
const POLL: Duration = Duration::from_millis(150);

/// What reaches the window; the real one asks herdr, tests hand in a recording.
pub trait Typing {
    fn text(&self, socket: &Path, tty: &str, hint: Option<&str>, pid: u32, text: &str, deadline: Instant) -> Result<(), WriteError>;
    fn keys(&self, socket: &Path, tty: &str, hint: Option<&str>, pid: u32, keys: &[&str], deadline: Instant) -> Result<(), WriteError>;
}

impl Typing for Herdr {
    fn text(&self, socket: &Path, tty: &str, hint: Option<&str>, pid: u32, text: &str, deadline: Instant) -> Result<(), WriteError> {
        if !own_socket(socket) {
            return Err(WriteError::NotSent("the herdr socket is not one this user owns".into()));
        }
        herdr_write::send_text(socket, tty, hint, pid, text, &REAL, deadline)
    }

    fn keys(&self, socket: &Path, tty: &str, hint: Option<&str>, pid: u32, keys: &[&str], deadline: Instant) -> Result<(), WriteError> {
        if !own_socket(socket) {
            return Err(WriteError::NotSent("the herdr socket is not one this user owns".into()));
        }
        herdr_write::send_keys(socket, tty, hint, pid, keys, &REAL, deadline)
    }
}

pub struct Env<'a> {
    pub probe: &'a dyn Probe,
    pub screens: &'a dyn Screens,
    pub typing: &'a dyn Typing,
    pub installed: &'a dyn Installed,
    pub clock: &'a dyn Fn() -> Instant,
    pub sleep: &'a dyn Fn(Duration),
}

/// How much of the line the input box shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Typed {
    Nothing,
    /// This many leading bytes.
    Partial(usize),
    Whole,
    /// The request went out (or was answered) and the screen could not say.
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Enter {
    NotPressed,
    Pressed,
    /// The request went out and no usable answer came back.
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    /// The screen shows the line submitted.
    Submitted,
    /// The line is, or was left, in the box: not submitted.
    NotSubmitted,
    /// Return may have submitted it; the screen could not say.
    Unconfirmed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub typed: Typed,
    pub enter: Enter,
    pub end: End,
    /// Empty when submitted; otherwise the code `sentence` explains.
    pub reason: &'static str,
    pub detail: Option<String>,
}

impl Outcome {
    fn refused(code: &'static str) -> Self {
        Outcome { typed: Typed::Nothing, enter: Enter::NotPressed, end: End::NotSubmitted, reason: code, detail: None }
    }

    fn stopped(typed: Typed, reason: &'static str) -> Self {
        Outcome { typed, enter: Enter::NotPressed, end: if typed == Typed::Unknown { End::Unconfirmed } else { End::NotSubmitted }, reason, detail: None }
    }

    /// Nothing reached the window.
    pub fn nothing_typed(&self) -> bool {
        self.typed == Typed::Nothing
    }

    /// One line a person can act on.
    pub fn sentence(&self) -> String {
        let n = match self.typed {
            Typed::Partial(n) => n,
            _ => 0,
        };
        let left = "the text is still in Gemini's input box";
        match (self.end, self.reason) {
            (End::Submitted, _) => "typed the whole line and pressed Return; the screen shows it submitted (Gemini gave no receipt)".into(),
            (_, "write_refused") => format!("nothing was typed: herdr refused the write ({})", self.detail.as_deref().unwrap_or("no reason given")),
            (_, "partial_text") => format!("typed only the first {n} bytes of the line; Return was not pressed; {left}"),
            (_, "menu_open") => format!("typed the whole line but a menu is open under the box, so Return was not pressed (it would pick from the menu); {left}"),
            (_, "state_changed") => format!("typed the whole line but Gemini started working or asked for permission, so Return was not pressed; {left}"),
            (_, "changed_before_return") => format!("typed the line but the box changed before Return, so Return was not pressed; {left}"),
            (_, "cannot_recheck") => format!("typed the whole line but could not read the screen again before Return, so Return was not pressed; {left}"),
            (_, "deadline") if self.typed != Typed::Nothing => format!("typed the line but the time ran out before Return, so Return was not pressed; {left}"),
            (_, "enter_refused") => format!("typed the whole line but herdr refused Return ({}); {left}", self.detail.as_deref().unwrap_or("no reason given")),
            (_, "return_had_no_effect") => format!("typed the whole line and pressed Return but the box still holds it: not submitted; {left}"),
            (_, "return_unknown") => "typed the whole line and pressed Return but herdr gave no answer: the line may have been submitted; check the window (not retried)".into(),
            (_, "box_changed_after_return") => "typed the line and pressed Return but the box then showed something else: whether it was submitted is unknown (not retried)".into(),
            (_, "cannot_read_back_after_return") => "typed the whole line and pressed Return but the screen could not be read afterwards: whether it was submitted is unknown (not retried)".into(),
            (_, "cannot_read_back") => "herdr accepted the line but the screen could not be read to see it: what is in the box is unknown; Return was not pressed".into(),
            (_, "line_not_in_box") => "herdr accepted the line but the box does not show it: Return was not pressed".into(),
            (_, "box_differs") => "herdr accepted the line but the box shows other text: Return was not pressed".into(),
            (_, "box_unreadable") => "herdr accepted the line but the box could not be read: Return was not pressed".into(),
            (_, code) => Refusal(code).sentence().into(),
        }
    }
}

/// What the screen shows of the box now: its reading, whether a menu is open, whether Gemini works or asks.
struct Peek {
    back: ReadBack,
    menu: bool,
    busy: bool,
}

fn peek(env: &Env, a: &Agent, line: &str) -> Result<Peek, Refusal> {
    let seen = observe(env.probe, env.screens, env.installed, env.clock, a)?;
    Ok(Peek { back: compose::read_back(&seen.text, line), menu: compose::menu_open(&seen.text), busy: matches!(seen.state, State::Working | State::Blocked) })
}

fn typed_of(back: ReadBack) -> Typed {
    match back {
        ReadBack::Whole => Typed::Whole,
        ReadBack::Prefix(n) => Typed::Partial(n),
        ReadBack::Empty => Typed::Nothing,
        ReadBack::Other | ReadBack::Unreadable => Typed::Unknown,
    }
}

/// Types `line` into `a` and submits it, or says why not. Exactly one Return, never retried.
pub fn run(env: &Env, a: &Agent, line: &str) -> Outcome {
    let end_by = (env.clock)() + TOTAL;
    let late = || (env.clock)() >= end_by;
    if let Err(code) = check_line(line) {
        return Outcome::refused(code);
    }
    if let Err(r) = ready(env.probe, env.screens, env.installed, env.clock, a) {
        return Outcome::refused(r.0);
    }
    let (socket, tty, hint) = match herdr_where(env.probe, a) {
        Ok(w) => w,
        Err(code) => return Outcome::refused(code),
    };
    if late() {
        return Outcome::refused("deadline");
    }
    let socket = Path::new(&socket);
    let sent_unknown = match env.typing.text(socket, &tty, hint.as_deref(), a.pid, line, end_by) {
        Ok(()) => false,
        Err(WriteError::NotSent(why)) => return Outcome { detail: Some(why), ..Outcome::refused("write_refused") },
        Err(WriteError::Unknown(_)) => true,
    };
    // Read the box back: it has to hold exactly the line.
    let first = match peek(env, a, line) {
        Ok(p) => p,
        Err(r) => return Outcome { detail: Some(r.0.into()), ..Outcome::stopped(Typed::Unknown, "cannot_read_back") },
    };
    let typed = match first.back {
        ReadBack::Empty if sent_unknown => Typed::Nothing,
        // herdr said ok, yet the box is empty: what reached the window is unknown.
        ReadBack::Empty => Typed::Unknown,
        back => typed_of(back),
    };
    match first.back {
        ReadBack::Whole => {}
        ReadBack::Prefix(_) => return Outcome::stopped(typed, "partial_text"),
        ReadBack::Empty => return Outcome::stopped(typed, "line_not_in_box"),
        ReadBack::Other => return Outcome::stopped(typed, "box_differs"),
        ReadBack::Unreadable => return Outcome::stopped(typed, "box_unreadable"),
    }
    if first.busy {
        return Outcome::stopped(Typed::Whole, "state_changed");
    }
    if first.menu {
        return Outcome::stopped(Typed::Whole, "menu_open");
    }
    // The last look before Return.
    match peek(env, a, line) {
        Ok(p) if p.back == ReadBack::Whole && !p.menu && !p.busy => {}
        Ok(p) if p.busy => return Outcome::stopped(Typed::Whole, "state_changed"),
        Ok(p) if p.menu && p.back == ReadBack::Whole => return Outcome::stopped(Typed::Whole, "menu_open"),
        Ok(p) => return Outcome::stopped(typed_of(p.back), "changed_before_return"),
        Err(_) => return Outcome::stopped(Typed::Whole, "cannot_recheck"),
    }
    if late() {
        return Outcome::stopped(Typed::Whole, "deadline");
    }
    let enter = match env.typing.keys(socket, &tty, hint.as_deref(), a.pid, &["enter"], end_by) {
        Ok(()) => Enter::Pressed,
        Err(WriteError::NotSent(why)) => return Outcome { detail: Some(why), ..Outcome::stopped(Typed::Whole, "enter_refused") },
        Err(WriteError::Unknown(_)) => Enter::Unknown,
    };
    // Return went out (or may have): read until the box has emptied.
    let mut last = "cannot_read_back_after_return";
    while !late() {
        match peek(env, a, line) {
            Ok(p) if p.back == ReadBack::Empty => return Outcome { typed: Typed::Whole, enter, end: End::Submitted, reason: "", detail: None },
            Ok(p) if p.back == ReadBack::Whole => last = if enter == Enter::Pressed { "return_had_no_effect" } else { "return_unknown" },
            Ok(_) => return Outcome { typed: Typed::Whole, enter, end: End::Unconfirmed, reason: "box_changed_after_return", detail: None },
            Err(_) => last = "cannot_read_back_after_return",
        }
        (env.sleep)(POLL);
    }
    let end = if last == "return_had_no_effect" { End::NotSubmitted } else { End::Unconfirmed };
    Outcome { typed: Typed::Whole, enter, end, reason: last, detail: None }
}
