//! Routine self-update: may a Claude window whose supervisor is OLDER than the installed build (but not
//! below the floor) be restarted onto the new one now? (`TallyCLI/SelfUpdateRoutine.swift`)
//!
//! A floor release replaces a supervisor at the next quiet moment because it must. A routine release
//! has no such need, so this is the stricter question: the restart is taken only when every reading
//! says nobody is there and nothing the restart would end is running. `evaluate` is pure: the
//! supervisor reads, this decides, and the answer is `Allow` or `Hold` with the FIRST failing gate's
//! word. An input that could not be read is its own refusal, never a pass: a missing roster, an
//! unreadable terminal or an unreadable settings file leaves the window as it is until the next
//! restart another reason is already making carries the update (`selfUpdateFold`).
//!
//! There is no timeout in here. The floor path gives up waiting for background work after an hour;
//! this one does not, because it is the path whose whole promise is that it never ends running work.

use crate::idle_sleep::Gate;

/// How long the keyboard and the transcript must both have been silent: far past the 120 seconds a
/// floor restart takes, because nothing here is urgent and a person at a desk who stopped to think is
/// not gone.
pub const ROUTINE_IDLE_SECONDS: f64 = 900.0;

/// What the child's agent roster says, read for THIS child (a roster written before the child started
/// is not about it) and only when the Claude Code behind it reports reliably.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Roster {
    /// A current, believable roll call: everything it names that is still running, subagents included.
    Current { running: u32 },
    /// None, a previous child's, or one this build will not vouch for.
    Missing,
}

/// What the window's own screen says about its composer, where there is a screen to read (a tmux pane
/// or a herdr terminal). Another terminal has none, and that is not a refusal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Composer {
    NoScreen,
    Empty,
    /// Anything but a whole frame with an empty prompt: text typed, a turn running, a menu.
    NotEmpty,
    /// A screen that should have been readable and was not.
    Unreadable,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RoutineInput {
    /// `~/.tally/self-update.json` `routine`.
    pub enabled: bool,
    /// `excludePM` is on: keep the PM window (cwd `~/.claude`) on its own restarts.
    pub exclude_pm: bool,
    pub pm_window: Gate,
    /// The transcript silent for `ROUTINE_IDLE_SECONDS`, no unresolved fork, no subagent writing.
    pub transcript_quiet: bool,
    pub working: bool,
    /// An unanswered tool call anywhere in the last turn, whatever its age; `None` when the transcript
    /// could not be read.
    pub open_tool_call: Option<bool>,
    /// Seconds since a key last reached the terminal; `None` when there is no terminal to ask.
    pub keyboard_idle_secs: Option<f64>,
    /// A run of keystrokes since the last prompt that nothing this supervisor typed accounts for,
    /// with no expiry.
    pub draft_since_send: bool,
    pub composer: Composer,
    /// A dialog is open, or may be (an unreadable registry counts).
    pub dialog_held: bool,
    pub roster: Roster,
    /// The child has run at least one turn since it started.
    pub ran_turn: bool,
    /// The transcript was read to its end.
    pub caught_up: bool,
    pub live_tasks: bool,
    pub live_cron: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Hold {
    Disabled,
    Pm,
    Transcript,
    Working,
    OpenTool,
    Keyboard,
    Draft,
    Composer,
    Dialog,
    RosterUnknown,
    Background,
    CatchingUp,
    Task,
    Cron,
}

impl Hold {
    /// The word the log line carries.
    pub fn word(self) -> &'static str {
        match self {
            Hold::Disabled => "disabled",
            Hold::Pm => "pm",
            Hold::Transcript => "transcript",
            Hold::Working => "working",
            Hold::OpenTool => "open-tool",
            Hold::Keyboard => "keyboard",
            Hold::Draft => "draft",
            Hold::Composer => "composer",
            Hold::Dialog => "dialog",
            Hold::RosterUnknown => "roster-unknown",
            Hold::Background => "background",
            Hold::CatchingUp => "catching-up",
            Hold::Task => "task",
            Hold::Cron => "cron",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    Allow,
    Hold(Hold),
}

pub fn evaluate(i: &RoutineInput) -> Verdict {
    use Verdict::Hold as H;
    if !i.enabled {
        return H(Hold::Disabled);
    }
    // The PM window is kept out unless the setting says otherwise; a window whose cwd could not be
    // classified is kept out too (an unknown is never a pass).
    if i.exclude_pm && i.pm_window != Gate::Clear {
        return H(Hold::Pm);
    }
    if !i.transcript_quiet {
        return H(Hold::Transcript);
    }
    if i.working {
        return H(Hold::Working);
    }
    // No ceiling on an open call's age: the 600 seconds the floor path honours exists so a killed
    // child's orphaned call cannot wedge a floor update forever, and this path may simply wait.
    if i.open_tool_call != Some(false) {
        return H(Hold::OpenTool);
    }
    if !i.keyboard_idle_secs.is_some_and(|s| s >= ROUTINE_IDLE_SECONDS) {
        return H(Hold::Keyboard);
    }
    if i.draft_since_send {
        return H(Hold::Draft);
    }
    if matches!(i.composer, Composer::NotEmpty | Composer::Unreadable) {
        return H(Hold::Composer);
    }
    if i.dialog_held {
        return H(Hold::Dialog);
    }
    // A transcript not read to its end cannot say what is running in it.
    if !i.caught_up {
        return H(Hold::CatchingUp);
    }
    if i.live_tasks {
        return H(Hold::Task);
    }
    if i.live_cron {
        return H(Hold::Cron);
    }
    match i.roster {
        Roster::Current { running } if running > 0 => H(Hold::Background),
        Roster::Current { .. } => Verdict::Allow,
        // Every background task is started by a tool call, so a child that never ran a turn started
        // none and has no roster to read: the one place a missing roster passes.
        Roster::Missing if !i.ran_turn => Verdict::Allow,
        Roster::Missing => H(Hold::RosterUnknown),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn idle() -> RoutineInput {
        RoutineInput {
            enabled: true,
            exclude_pm: true,
            pm_window: Gate::Clear,
            transcript_quiet: true,
            working: false,
            open_tool_call: Some(false),
            keyboard_idle_secs: Some(ROUTINE_IDLE_SECONDS),
            draft_since_send: false,
            composer: Composer::NoScreen,
            dialog_held: false,
            roster: Roster::Current { running: 0 },
            ran_turn: true,
            caught_up: true,
            live_tasks: false,
            live_cron: false,
        }
    }

    fn hold(edit: impl FnOnce(&mut RoutineInput)) -> Verdict {
        let mut i = idle();
        edit(&mut i);
        evaluate(&i)
    }

    #[test]
    fn a_window_nobody_is_in_and_nothing_is_running_in_is_allowed() {
        assert_eq!(evaluate(&idle()), Verdict::Allow);
        assert_eq!(hold(|i| i.composer = Composer::Empty), Verdict::Allow);
    }

    /// One row per refusal of the design table: the input that trips it, and the word it logs.
    #[test]
    fn every_gate_refuses_with_its_own_word() {
        use Hold::*;
        let rows: Vec<(Hold, Verdict)> = vec![
            (Disabled, hold(|i| i.enabled = false)),
            (Pm, hold(|i| i.pm_window = Gate::Blocked)),
            (Transcript, hold(|i| i.transcript_quiet = false)),
            (Working, hold(|i| i.working = true)),
            (OpenTool, hold(|i| i.open_tool_call = Some(true))),
            (Keyboard, hold(|i| i.keyboard_idle_secs = Some(ROUTINE_IDLE_SECONDS - 0.1))),
            (Draft, hold(|i| i.draft_since_send = true)),
            (Composer, hold(|i| i.composer = super::Composer::NotEmpty)),
            (Dialog, hold(|i| i.dialog_held = true)),
            (RosterUnknown, hold(|i| i.roster = Roster::Missing)),
            (Background, hold(|i| i.roster = Roster::Current { running: 2 })),
            (CatchingUp, hold(|i| i.caught_up = false)),
            (Task, hold(|i| i.live_tasks = true)),
            (Cron, hold(|i| i.live_cron = true)),
        ];
        for (gate, verdict) in rows {
            assert_eq!(verdict, Verdict::Hold(gate), "{}", gate.word());
        }
    }

    /// One row per input that could not be read: each is a refusal, never a pass.
    #[test]
    fn an_input_that_could_not_be_read_is_a_refusal() {
        use Hold::*;
        assert_eq!(hold(|i| i.pm_window = Gate::Unknown), Verdict::Hold(Pm));
        assert_eq!(hold(|i| i.open_tool_call = None), Verdict::Hold(OpenTool));
        assert_eq!(hold(|i| i.keyboard_idle_secs = None), Verdict::Hold(Keyboard));
        assert_eq!(hold(|i| i.composer = super::Composer::Unreadable), Verdict::Hold(Composer));
        assert_eq!(hold(|i| i.roster = Roster::Missing), Verdict::Hold(RosterUnknown));
    }

    #[test]
    fn the_pm_window_passes_only_when_the_setting_lets_it() {
        assert_eq!(hold(|i| { i.exclude_pm = false; i.pm_window = Gate::Blocked }), Verdict::Allow);
        assert_eq!(hold(|i| { i.exclude_pm = false; i.pm_window = Gate::Unknown }), Verdict::Allow);
    }

    #[test]
    fn a_child_that_never_ran_a_turn_has_no_roster_and_needs_none() {
        assert_eq!(hold(|i| { i.roster = Roster::Missing; i.ran_turn = false }), Verdict::Allow);
        // But it still has to be quiet, and a live task or cron in its transcript still holds.
        assert_eq!(hold(|i| { i.roster = Roster::Missing; i.ran_turn = false; i.live_tasks = true }), Verdict::Hold(Hold::Task));
    }

    #[test]
    fn the_keyboard_bar_is_inclusive_and_a_long_silence_passes() {
        assert_eq!(hold(|i| i.keyboard_idle_secs = Some(ROUTINE_IDLE_SECONDS)), Verdict::Allow);
        assert_eq!(hold(|i| i.keyboard_idle_secs = Some(86_400.0)), Verdict::Allow);
        assert_eq!(hold(|i| i.keyboard_idle_secs = Some(f64::NAN)), Verdict::Hold(Hold::Keyboard));
    }

    #[test]
    fn the_first_failing_gate_names_the_refusal() {
        let v = hold(|i| { i.dialog_held = true; i.live_cron = true; i.draft_since_send = true });
        assert_eq!(v, Verdict::Hold(Hold::Draft));
    }
}
