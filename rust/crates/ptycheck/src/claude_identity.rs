//! `tally-ptycheck claude-identity <tally binary> [case|all]`: the conversation a supervised Claude Code is in,
//! as the supervisor learns it from the SessionStart hook it injected (package 1B, plan 9.4), end to end.
//!
//! Every case runs the real `tally claude` on a real pty over isolated homes A and B, supervising a stand-in
//! Claude (`fakeclaude.rs`, `fake_hook_control.rs`) that runs the real hook command out of its own
//! `--settings` argument and nothing else: it never tells the supervisor which conversation it is in, and a
//! case never writes an adoption. Expected outcomes come from the plan (6.1, 6.5, 9.3, 9.4), not from the code
//! under test. Two shapes of outcome are asserted case by case (identity_rig.rs):
//! - W, the window waits: the supervisor met the stimulus, refused for lack of a verified conversation
//!   (`wait=identity` in handoff.log), asked again at least twice more, and touched nothing;
//! - S(X), the window moves with conversation X: B starts once with `--resume X`, B reports and is bound as a
//!   new generation, the request is consumed once, and nothing is typed except what the operation says.

use crate::handoffexit::{Case, Outcome};
use std::time::Instant;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum IdCase {
    HookStartupSwitch,
    HookHandoff,
    HookCap,
    HookPanel,
    HookResume,
    HookPicker,
    HookEarlyPid,
    HookLateFile,
    HookClearTwice,
    HookClearOldRequest,
    HookClearNewRequest,
    HookFreshOldRequest,
    HookFork,
    HookBackgroundFork,
    HookCompact,
    HookOldGeneration,
    HookOtherChild,
    HookDisabled,
    HookManagedOnly,
    HookSettingsInline,
    HookSettingsPath,
    HookSettingsUnsafe,
    HookStatuslineCoexist,
    HookConflict,
    HookInvalidReport,
    HookLastLook,
}

pub const ALL: [IdCase; 26] = [
    IdCase::HookStartupSwitch, IdCase::HookHandoff, IdCase::HookCap, IdCase::HookPanel, IdCase::HookResume, IdCase::HookPicker,
    IdCase::HookEarlyPid, IdCase::HookLateFile, IdCase::HookClearTwice, IdCase::HookClearOldRequest, IdCase::HookClearNewRequest, IdCase::HookFreshOldRequest, IdCase::HookFork,
    IdCase::HookBackgroundFork, IdCase::HookCompact, IdCase::HookOldGeneration, IdCase::HookOtherChild, IdCase::HookDisabled,
    IdCase::HookManagedOnly, IdCase::HookSettingsInline, IdCase::HookSettingsPath, IdCase::HookSettingsUnsafe,
    IdCase::HookStatuslineCoexist, IdCase::HookConflict, IdCase::HookInvalidReport, IdCase::HookLastLook,
];

pub const NAMES: [&str; 26] = [
    "hook-startup-switch", "hook-handoff", "hook-cap", "hook-panel", "hook-resume", "hook-picker", "hook-early-pid", "hook-late-file",
    "hook-clear-twice", "hook-clear-old-request", "hook-clear-new-request", "hook-fresh-old-request", "hook-fork", "hook-background-fork", "hook-compact", "hook-old-generation",
    "hook-other-child", "hook-disabled", "hook-managed-only", "hook-settings-inline", "hook-settings-path", "hook-settings-unsafe",
    "hook-statusline-coexist", "hook-conflict", "hook-invalid-report", "hook-last-look",
];

pub fn parse(name: &str) -> Option<IdCase> {
    NAMES.iter().position(|n| *n == name).map(|i| ALL[i])
}

pub struct IdOutcome {
    pub case: IdCase,
    pub failures: Vec<String>,
    pub notes: Vec<String>,
}

/// The shape the shared window helpers (handoffunknown.rs) report into; its case word is never printed.
pub(crate) fn shell() -> Outcome {
    Outcome { case: Case::HookBind, failures: vec![], notes: vec![] }
}

pub(crate) fn run(tally: &str, case: IdCase) -> IdOutcome {
    let out = match case {
        IdCase::HookStartupSwitch | IdCase::HookHandoff | IdCase::HookCap | IdCase::HookPanel | IdCase::HookResume | IdCase::HookPicker | IdCase::HookEarlyPid | IdCase::HookLateFile => crate::identity_moves::run(tally, case),
        IdCase::HookClearTwice | IdCase::HookClearOldRequest | IdCase::HookClearNewRequest | IdCase::HookFork | IdCase::HookBackgroundFork | IdCase::HookCompact | IdCase::HookConflict | IdCase::HookLastLook => crate::identity_transitions::run(tally, case),
        IdCase::HookFreshOldRequest => crate::identity_fresh::old_request(tally),
        IdCase::HookOldGeneration | IdCase::HookOtherChild | IdCase::HookInvalidReport | IdCase::HookDisabled | IdCase::HookManagedOnly => crate::identity_reject::run(tally, case),
        IdCase::HookSettingsInline | IdCase::HookSettingsPath | IdCase::HookSettingsUnsafe | IdCase::HookStatuslineCoexist => crate::identity_settings::run(tally, case),
    };
    IdOutcome { case, failures: out.failures, notes: out.notes }
}

/// The cases run in parallel (each has its own root, HOME and cwd); one line per case, 0 only if every case passed.
pub fn cli(tally: &str, which: &str) -> i32 {
    let cases: Vec<IdCase> = if which == "all" { ALL.to_vec() } else { parse(which).into_iter().collect() };
    if cases.is_empty() {
        eprintln!("unknown case {which}");
        return 2;
    }
    let started = Instant::now();
    // Several cases open multiple terminals themselves. Avoid a burst of 30+
    // forkpty calls on a Mac that is already hosting the user's terminals.
    let mut bad = 0;
    for batch in cases.chunks(6) {
        std::thread::scope(|scope| {
            let handles: Vec<_> = batch.iter().map(|&c| scope.spawn(move || run(tally, c))).collect();
            for h in handles {
                let o = h.join().expect("case panicked");
                println!("{} {:?}", if o.failures.is_empty() { "PASS" } else { "FAIL" }, o.case);
                o.notes.iter().for_each(|n| println!("    note: {n}"));
                o.failures.iter().for_each(|f| println!("    FAIL: {f}"));
                bad += o.failures.len();
            }
        });
    }
    println!("claude-identity: {} failure(s) in {:.0}s", bad, started.elapsed().as_secs_f64());
    i32::from(bad != 0)
}
