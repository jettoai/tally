//! Idle sleep: may this supervised Claude window be put to sleep now? (idle-sleep pack A)
//!
//! `evaluate` is a pure function over one round of readings; the supervisor reads, Rust decides, and
//! nothing here touches a file, a clock or a process. The answer is one of three:
//! - `Eligible`: every item below holds, with the token that names the window it held for;
//! - `Refused`: the evidence says the window is in use (too young, running, a dialog, a draft...);
//! - `Deferred`: the evidence is missing, unreadable, stale or another window's. Unknown is never
//!   read as quiet: a gate that cannot be read defers, so a gap can only keep a window awake.
//!
//! The reason is a code for logs and the shadow run; the FIRST failing gate in the order below names it.
//!
//! Two traps the shape of the input closes on purpose:
//! - There is no modification-time input to the clock. The conversation instant comes from the
//!   transcript's own lines (`ConversationClock`); `transcript_modified_at` is carried for the log
//!   only and no gate reads it, because Tally's own injections, a resume and a model switch all
//!   move it without anybody talking.
//! - "No roll call yet" is `Background::Unknown`, not zero. Only a roll call that proved zero
//!   (`Background::None` with `background_count == Some(0)`) satisfies the background gate.

use crate::{Background, Card, Foreground, Snapshot};

/// A verdict from an earlier tick no longer speaks for the window.
pub const VERDICT_MAX_AGE: f64 = 10.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WindowClass {
    /// A worktree line (an orchestrator-opened or hand-opened parallel window).
    Line,
    /// A main checkout window.
    Main,
    /// The checkout could not be classified: defer.
    Unresolved,
}

/// What a caller-verified fact reads as. `Unknown` always defers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Gate {
    Clear,
    Blocked,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Policy {
    pub enabled: bool,
    pub line_hours: f64,
    pub main_hours: f64,
    /// Keep the PM window awake.
    pub exclude_pm: bool,
}

/// The window verdict the sleep decision is allowed to read, taken from one `Snapshot`.
#[derive(Clone, Debug, PartialEq)]
pub struct WindowFacts {
    pub observed_at: f64,
    pub child_pid: u32,
    pub proc_start: Option<String>,
    pub conversation_id: Option<String>,
    pub window_generation: u64,
    pub conversation_generation: u64,
    pub foreground: Foreground,
    pub background: Background,
    pub background_count: Option<u32>,
    pub card: Card,
    pub waiting_on_person: bool,
    pub dialog_possible: bool,
}

impl WindowFacts {
    pub fn from_snapshot(s: &Snapshot, observed_at: f64) -> WindowFacts {
        WindowFacts {
            observed_at,
            child_pid: s.child_pid,
            proc_start: s.proc_start.clone(),
            conversation_id: s.conversation_id.clone(),
            window_generation: s.window_generation,
            conversation_generation: s.conversation_generation,
            foreground: s.foreground.value,
            background: s.background.value,
            background_count: s.background_count,
            card: s.card,
            waiting_on_person: s.waiting_on_person,
            dialog_possible: s.dialog_possible,
        }
    }
}

#[derive(Clone, Debug)]
pub struct IdleSleepInput {
    /// Epoch seconds on the caller's clock.
    pub now: f64,
    pub policy: Policy,
    pub window_class: WindowClass,
    /// `Blocked` means this is the PM window.
    pub pm_window: Gate,
    /// The child this round was read for, and the conversation it is bound to.
    pub child_pid: Option<u32>,
    pub child_start: Option<String>,
    pub session_id: Option<String>,
    /// Supervisor and child pids with their start times, and the terminal, all verified this round.
    pub identity: Gate,
    /// `ConversationClock::last_at` of the bound conversation.
    pub conversation_at: Option<f64>,
    pub transcript_readable: bool,
    /// The existing short-lived quiet gate (it is the one reader of the file's modification time).
    pub transcript_quiet: bool,
    /// For the log only; no gate reads it.
    pub transcript_modified_at: Option<f64>,
    pub window: Option<WindowFacts>,
    /// `Blocked`: a dev server, a test run or a descendant that cannot be recognised.
    pub descendants: Gate,
    /// `Blocked`: a key was pressed lately.
    pub keyboard: Gate,
    /// `Blocked`: the composer may hold an unsent draft.
    pub draft: Gate,
    /// `Blocked`: a send, a relaunch or a handoff is queued.
    pub pending_action: Gate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    Disabled,
    PmWindow,
    WindowClass,
    Identity,
    ConversationClock,
    ClockInFuture,
    AgeBelowThreshold,
    TranscriptUnreadable,
    NotQuiet,
    NoWindowVerdict,
    StaleWindowVerdict,
    VerdictOfAnotherWindow,
    ForegroundRunning,
    ForegroundUnknown,
    BackgroundPresent,
    BackgroundUnknown,
    WaitingOnPerson,
    DialogPossible,
    CardNotIdle,
    Descendants,
    Keyboard,
    Draft,
    PendingAction,
}

impl Reason {
    /// The stable spelling written to logs.
    pub fn code(self) -> &'static str {
        match self {
            Reason::Disabled => "disabled",
            Reason::PmWindow => "pm_window",
            Reason::WindowClass => "window_class",
            Reason::Identity => "identity",
            Reason::ConversationClock => "conversation_clock",
            Reason::ClockInFuture => "clock_in_future",
            Reason::AgeBelowThreshold => "age_below_threshold",
            Reason::TranscriptUnreadable => "transcript_unreadable",
            Reason::NotQuiet => "not_quiet",
            Reason::NoWindowVerdict => "no_window_verdict",
            Reason::StaleWindowVerdict => "stale_window_verdict",
            Reason::VerdictOfAnotherWindow => "verdict_of_another_window",
            Reason::ForegroundRunning => "foreground_running",
            Reason::ForegroundUnknown => "foreground_unknown",
            Reason::BackgroundPresent => "background_present",
            Reason::BackgroundUnknown => "background_unknown",
            Reason::WaitingOnPerson => "waiting_on_person",
            Reason::DialogPossible => "dialog_possible",
            Reason::CardNotIdle => "card_not_idle",
            Reason::Descendants => "descendants",
            Reason::Keyboard => "keyboard",
            Reason::Draft => "draft",
            Reason::PendingAction => "pending_action",
        }
    }
}

/// Names the window and conversation an `Eligible` verdict held for. The caller evaluates again
/// right before it signals and signals only when the two tokens are equal.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Token {
    pub child_pid: u32,
    pub child_start: String,
    pub session_id: String,
    pub window_generation: u64,
    pub conversation_generation: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Verdict {
    Eligible(Token),
    Refused(Reason),
    Deferred(Reason),
}

impl Verdict {
    pub fn is_eligible(&self) -> bool {
        matches!(self, Verdict::Eligible(_))
    }
}

fn gate(g: Gate, reason: Reason) -> Option<Verdict> {
    match g {
        Gate::Clear => None,
        Gate::Blocked => Some(Verdict::Refused(reason)),
        Gate::Unknown => Some(Verdict::Deferred(reason)),
    }
}

pub fn evaluate(i: &IdleSleepInput) -> Verdict {
    use Verdict::{Deferred, Refused};
    if !i.policy.enabled {
        return Refused(Reason::Disabled);
    }
    if i.policy.exclude_pm {
        if let Some(v) = gate(i.pm_window, Reason::PmWindow) {
            return v;
        }
    }
    let hours = match i.window_class {
        WindowClass::Line => i.policy.line_hours,
        WindowClass::Main => i.policy.main_hours,
        WindowClass::Unresolved => return Deferred(Reason::WindowClass),
    };
    let (Some(child_pid), Some(child_start), Some(session_id)) = (i.child_pid, &i.child_start, &i.session_id) else {
        return Deferred(Reason::Identity);
    };
    if let Some(v) = gate(i.identity, Reason::Identity) {
        return v;
    }
    let Some(last) = i.conversation_at else { return Deferred(Reason::ConversationClock) };
    if last > i.now {
        return Deferred(Reason::ClockInFuture);
    }
    if i.now - last < hours * 3600.0 {
        return Refused(Reason::AgeBelowThreshold);
    }
    if !i.transcript_readable {
        return Deferred(Reason::TranscriptUnreadable);
    }
    if !i.transcript_quiet {
        return Refused(Reason::NotQuiet);
    }
    let Some(w) = &i.window else { return Deferred(Reason::NoWindowVerdict) };
    if w.observed_at > i.now || i.now - w.observed_at > VERDICT_MAX_AGE {
        return Deferred(Reason::StaleWindowVerdict);
    }
    let same_window = w.child_pid == child_pid
        && w.proc_start.as_ref() == Some(child_start)
        && w.conversation_id.as_ref() == Some(session_id);
    if !same_window {
        return Deferred(Reason::VerdictOfAnotherWindow);
    }
    match w.foreground {
        Foreground::Idle => {}
        Foreground::Running => return Refused(Reason::ForegroundRunning),
        Foreground::Unknown => return Deferred(Reason::ForegroundUnknown),
    }
    match (w.background, w.background_count) {
        (Background::None, Some(0)) => {}
        (Background::Present, _) => return Refused(Reason::BackgroundPresent),
        _ => return Deferred(Reason::BackgroundUnknown),
    }
    if w.waiting_on_person {
        return Refused(Reason::WaitingOnPerson);
    }
    if w.dialog_possible {
        return Deferred(Reason::DialogPossible);
    }
    if w.card != Card::IdleReady {
        return Deferred(Reason::CardNotIdle);
    }
    for (g, reason) in [
        (i.descendants, Reason::Descendants),
        (i.keyboard, Reason::Keyboard),
        (i.draft, Reason::Draft),
        (i.pending_action, Reason::PendingAction),
    ] {
        if let Some(v) = gate(g, reason) {
            return v;
        }
    }
    Verdict::Eligible(Token {
        child_pid,
        child_start: child_start.clone(),
        session_id: session_id.clone(),
        window_generation: w.window_generation,
        conversation_generation: w.conversation_generation,
    })
}
