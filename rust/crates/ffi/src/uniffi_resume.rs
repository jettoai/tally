//! UniFFI surface of resuming a conversation (rust/crates/terminal-host): which conversation a herdr
//! pane gets back, the one-writer lock, and the decisions about a resume that meets a live window.
//! Swift reads the environment and the files; every decision is made in that crate.
use std::path::Path;
use tally_terminal_host as th;
use th::recovery::{AccountChoice, Conflict, Proc};
use th::restore_store::PaneStart;
use th::resume_claim::Outcome;

#[derive(uniffi::Record)]
pub struct FfiPaneStart {
    /// `unbound` (start as usual, the only kind the directory's pointer may fill in), `resume`,
    /// `declined` or `held` (a live window writes the pane's conversation; `reason` names it).
    pub kind: String,
    pub conversation: String,
    pub account: String,
    /// Model and effort flags to replay.
    pub args: Vec<String>,
    /// Why a `declined` pane resumes nothing.
    pub reason: String,
}

/// The conversation the herdr Core pane this process runs in gets back, if it has one.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn terminal_host_pane_start(restore_dir: String, state_dir: String, terminal: String, socket: String, pid: u32, tty: String, cwd: String, resumable: Vec<String>, live: Vec<String>, handoff: bool, args: Vec<String>) -> FfiPaneStart {
    let blank = |kind: &str, reason: String| FfiPaneStart { kind: kind.into(), conversation: String::new(), account: String::new(), args: vec![], reason };
    match th::restore_store::pane_start(Path::new(&restore_dir), Path::new(&state_dir), &terminal, &socket, pid, &tty, &cwd, &resumable, &live, handoff, &args, &th::herdr_core::REAL) {
        PaneStart::Unbound => blank("unbound", String::new()),
        PaneStart::Declined(why) => blank("declined", why),
        PaneStart::Held(conversation) => blank("held", conversation),
        PaneStart::Resume { conversation, account, args } => FfiPaneStart { kind: "resume".into(), conversation, account, args, reason: String::new() },
    }
}

/// The conversation whose one-writer lock this launch takes, or none (resume_claim.rs).
#[uniffi::export]
pub fn terminal_host_lock_conversation(provider: String, handoff: bool, args: Vec<String>) -> Option<String> {
    th::resume_claim::lock_conversation(&provider, handoff, &args)
}

#[derive(uniffi::Record)]
pub struct FfiClaim {
    /// `held`, `join` or `pending`.
    pub kind: String,
    /// The window that holds the conversation, for `join`.
    pub address: String,
    pub reason: String,
}

/// Take the one-writer lock of a conversation for the rest of this process's life.
#[uniffi::export]
pub fn terminal_host_claim_conversation(claims_dir: String, state_dir: String, provider: String, conversation: String, pid: u32, start: String) -> FfiClaim {
    let me = Proc { pid, start };
    let said = |kind: &str, address: String, reason: String| FfiClaim { kind: kind.into(), address, reason };
    match th::resume_claim::claim(Path::new(&claims_dir), Path::new(&state_dir), &provider, &conversation, &me) {
        Outcome::Held(claim) => {
            claim.keep();
            said("held", String::new(), String::new())
        }
        Outcome::Join(address) => said("join", address, String::new()),
        Outcome::Pending(why) => said("pending", String::new(), why),
    }
}

/// The provider process this supervisor spawned for a conversation it holds.
#[uniffi::export]
pub fn terminal_host_claim_note_child(claims_dir: String, provider: String, conversation: String, pid: u32, start: String, child_pid: u32, child_start: String) {
    th::resume_claim::note_child(Path::new(&claims_dir), &provider, &conversation, &Proc { pid, start }, Proc { pid: child_pid, start: child_start });
}

/// What a resume of a conversation does when a live window holds it: `proceed`, `refuse`, `fresh` or `report`.
#[uniffi::export]
pub fn terminal_host_resume_conflict(live_elsewhere: bool, strict: bool, from_pane: bool) -> String {
    match th::recovery::resume_conflict(live_elsewhere, strict, from_pane) {
        Conflict::Proceed => "proceed",
        Conflict::Refuse => "refuse",
        Conflict::Fresh => "fresh",
        Conflict::Report => "report",
    }
    .into()
}

#[derive(uniffi::Record)]
pub struct FfiAccountChoice {
    /// `not_requested`, `original` or `unavailable`.
    pub kind: String,
    /// Index into the accounts handed over, for `original`.
    pub index: u32,
}

/// Which of `available` is the account a reopen was asked to go back to.
#[uniffi::export]
pub fn terminal_host_strict_account_choice(want: Option<String>, available: Vec<String>) -> FfiAccountChoice {
    let (kind, index) = match th::recovery::strict_account_choice(want.as_deref(), &available) {
        AccountChoice::NotRequested => ("not_requested", 0),
        AccountChoice::Original(i) => ("original", i as u32),
        AccountChoice::Unavailable => ("unavailable", 0),
    };
    FfiAccountChoice { kind: kind.into(), index }
}

/// The sentence a reopen ends with when it landed on an account other than the one asked for.
#[uniffi::export]
pub fn terminal_host_strict_account_refusal(want: Option<String>, landed: String) -> Option<String> {
    th::recovery::strict_account_refusal(want.as_deref(), &landed)
}

#[derive(uniffi::Record)]
pub struct FfiRetire {
    pub recovery: bool,
    pub restore: bool,
}

/// Which records a window that ended (by `signal`, 0 for none; or reopening) retires.
#[uniffi::export]
pub fn terminal_host_retire_on_end(signal: i32, reopen: bool) -> FfiRetire {
    let r = th::recovery::retire_on_end(signal, reopen);
    FfiRetire { recovery: r.recovery, restore: r.restore }
}

/// A kept Claude window's recovery record, kept in step with what its supervisor sees; true when written.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn terminal_host_recovery_record_if_eligible(
    recovery_dir: String,
    state_dir: String,
    provider: String,
    address: Option<String>,
    account: Option<String>,
    conversation: Option<String>,
    supervisor_pid: u32,
    supervisor_start: String,
    child_pid: Option<u32>,
    child_start: Option<String>,
) -> bool {
    let Some(boot) = th::recovery::boot_id() else { return false };
    let (dir, state) = (Path::new(&recovery_dir), Path::new(&state_dir));
    let (supervisor, child) = ((supervisor_pid, supervisor_start.as_str()), (child_pid, child_start.as_deref()));
    th::recovery::record_if_eligible(dir, state, &provider, address.as_deref(), account.as_deref(), conversation.as_deref(), supervisor, child, &boot).unwrap_or(false)
}

/// What the supervisor knows when a child it started after a move is gone (rust/crates/terminal-host
/// handoff_exit.rs). An empty `from_account` means the child was not started by a move.
#[derive(uniffi::Record)]
pub struct FfiHandoffExitFacts {
    pub provider: String,
    pub from_account: String,
    pub to_account: String,
    pub to_label: String,
    pub resume_id: Option<String>,
    pub forked: bool,
    pub elapsed_ms: u64,
    pub reaped: bool,
    pub status: i32,
    pub terminated: bool,
    pub deliberate: bool,
    pub saved_pin: Option<String>,
    pub pin_unreadable: bool,
    pub transcript_readable: bool,
    pub other_writer: bool,
    pub names: Vec<String>,
    pub supervisor_pid: u32,
    pub child_pid: u32,
    pub cwd: String,
    pub stamp: String,
}

#[derive(uniffi::Record)]
pub struct FfiHandoffExitReport {
    /// What the pane says.
    pub lines: Vec<String>,
    /// The retry command, printed alone on its own line, or none.
    pub command: Option<String>,
    /// One `handoff.log` line.
    pub log: String,
    /// One `logs/handoff-resume-exit.log` line.
    pub audit: String,
}

fn handoff_exit_facts<'a>(facts: &'a FfiHandoffExitFacts) -> th::handoff_exit::Facts<'a> {
    th::handoff_exit::Facts {
        provider: &facts.provider,
        from_account: &facts.from_account,
        to_account: &facts.to_account,
        to_label: &facts.to_label,
        resume_id: facts.resume_id.as_deref(),
        forked: facts.forked,
        elapsed_ms: facts.elapsed_ms,
        reaped: facts.reaped,
        status: facts.status,
        terminated: facts.terminated,
        deliberate: facts.deliberate,
        saved_pin: facts.saved_pin.as_deref(),
        pin_unreadable: facts.pin_unreadable,
        transcript_readable: facts.transcript_readable,
        other_writer: facts.other_writer,
        names: &facts.names,
        supervisor_pid: facts.supervisor_pid,
        child_pid: facts.child_pid,
        cwd: &facts.cwd,
        stamp: &facts.stamp,
    }
}

fn handoff_exit_report(r: th::handoff_exit::Report) -> FfiHandoffExitReport {
    FfiHandoffExitReport { lines: r.lines, command: r.command, log: r.log, audit: r.audit }
}

/// What to say about a child that ended within two minutes of a move's resume, or nothing.
#[uniffi::export]
pub fn terminal_host_handoff_exit(facts: FfiHandoffExitFacts) -> Option<FfiHandoffExitReport> {
    th::handoff_exit::report(&handoff_exit_facts(&facts)).map(handoff_exit_report)
}

/// What to say about a resumed child that could not be started at all, or nothing.
#[uniffi::export]
pub fn terminal_host_handoff_launch_failure(facts: FfiHandoffExitFacts) -> Option<FfiHandoffExitReport> {
    th::handoff_exit::launch_failure(&handoff_exit_facts(&facts)).map(handoff_exit_report)
}

/// The token an image that continues a move hands the next one (an argv flag, an environment value).
#[uniffi::export]
pub fn terminal_host_handoff_carry(from: String, to: String, resume: String, cwd: String) -> String {
    th::handoff_exit::carry(&from, &to, &resume, &cwd)
}

/// The account the move left, once, when the child about to start is the one the token described.
#[uniffi::export]
pub fn terminal_host_handoff_claim(token: String, to: String, resume: Option<String>, cwd: String) -> Option<String> {
    th::handoff_exit::claim(&token, &to, resume.as_deref(), &cwd)
}

/// Why a strict resume (the retry command) must not start, or none.
#[uniffi::export]
pub fn terminal_host_strict_resume_refusal(label: String, conversation: String, transcript_readable: bool) -> Option<String> {
    th::handoff_exit::strict_resume_refusal(&label, &conversation, transcript_readable)
}
