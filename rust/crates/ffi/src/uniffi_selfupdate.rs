//! UniFFI surface of the routine self-update decision (claude-state `self_update`). The supervisor
//! reads what only it can read and hands it here as one record; nothing here reads anything.
use crate::uniffi_idlesleep::FfiGate;
use claude_state::self_update as su;
use claude_state::Gate;

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiRoutineComposer {
    NoScreen,
    Empty,
    NotEmpty,
    Unreadable,
}

#[derive(uniffi::Record)]
pub struct FfiRoutineInput {
    pub enabled: bool,
    pub exclude_pm: bool,
    pub pm_window: FfiGate,
    pub transcript_quiet: bool,
    pub working: bool,
    pub open_tool_call: Option<bool>,
    pub keyboard_idle_secs: Option<f64>,
    pub draft_since_send: bool,
    pub composer: FfiRoutineComposer,
    pub dialog_held: bool,
    /// What the current roster says is running; nil when there is no current, believable one.
    pub roster_running: Option<u32>,
    pub ran_turn: bool,
    pub caught_up: bool,
    pub live_tasks: bool,
    pub live_cron: bool,
}

#[derive(uniffi::Record)]
pub struct FfiRoutineVerdict {
    pub allowed: bool,
    /// `idle` when allowed, else the first refusing gate's word.
    pub reason: String,
}

/// How long the keyboard and the transcript must both be silent for a routine restart.
#[uniffi::export]
pub fn self_update_routine_idle_seconds() -> f64 {
    su::ROUTINE_IDLE_SECONDS
}

#[uniffi::export]
pub fn self_update_routine(input: FfiRoutineInput) -> FfiRoutineVerdict {
    let verdict = su::evaluate(&su::RoutineInput {
        enabled: input.enabled,
        exclude_pm: input.exclude_pm,
        pm_window: match input.pm_window {
            FfiGate::Clear => Gate::Clear,
            FfiGate::Blocked => Gate::Blocked,
            FfiGate::Unknown => Gate::Unknown,
        },
        transcript_quiet: input.transcript_quiet,
        working: input.working,
        open_tool_call: input.open_tool_call,
        keyboard_idle_secs: input.keyboard_idle_secs,
        draft_since_send: input.draft_since_send,
        composer: match input.composer {
            FfiRoutineComposer::NoScreen => su::Composer::NoScreen,
            FfiRoutineComposer::Empty => su::Composer::Empty,
            FfiRoutineComposer::NotEmpty => su::Composer::NotEmpty,
            FfiRoutineComposer::Unreadable => su::Composer::Unreadable,
        },
        dialog_held: input.dialog_held,
        roster: input.roster_running.map_or(su::Roster::Missing, |running| su::Roster::Current { running }),
        ran_turn: input.ran_turn,
        caught_up: input.caught_up,
        live_tasks: input.live_tasks,
        live_cron: input.live_cron,
    });
    match verdict {
        su::Verdict::Allow => FfiRoutineVerdict { allowed: true, reason: "idle".into() },
        su::Verdict::Hold(hold) => FfiRoutineVerdict { allowed: false, reason: hold.word().into() },
    }
}

/// Read a bounded transcript tail, returning unknown if its boundary is unclear.
#[uniffi::export]
pub fn last_turn_open_call(tail: String, from_start: bool) -> Option<bool> {
    tally_core::last_turn_call::last_turn_open_call(&tail, from_start)
}
