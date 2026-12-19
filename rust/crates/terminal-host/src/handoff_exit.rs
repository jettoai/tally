//! A conversation Tally resumed on another account whose provider then ended within two minutes
//! (issue #29): whether the supervisor says so, in which words, what the two audit lines record, and
//! the one command that reopens the same conversation on the account it was moved to.
//!
//! Swift supplies what only it can read (the reaped wait status, a monotonic clock, the transcript
//! file, the saved pin, the account matcher's answer) and prints what comes back; every decision is here.
//!
//! THE WINDOW IS 120 SECONDS, inclusive. It covers the roughly one minute the reporter saw plus the
//! two second poll that notices a dead child (the elapsed time it measures runs a little long). A
//! normal exit inside it is reported with its real exit code rather than called a crash.

use crate::launch::shell_quote;
use serde::{Deserialize, Serialize};

/// The longest a resumed child may live and still be reported.
pub const WINDOW_MS: u64 = 120_000;

/// What the supervisor knows when the last child of a pass is gone (or never started).
pub struct Facts<'a> {
    /// `claude` or `codex`.
    pub provider: &'a str,
    /// The account the conversation moved from, empty when the child was not started by a move.
    pub from_account: &'a str,
    pub to_account: &'a str,
    pub to_label: &'a str,
    /// The full id of the conversation in the argv the child actually ran with.
    pub resume_id: Option<&'a str>,
    /// The child resumed a FORK of the conversation (another window still holds it).
    pub forked: bool,
    pub elapsed_ms: u64,
    /// Whether `waitpid` really returned this child, and its raw status when it did.
    pub reaped: bool,
    pub status: i32,
    /// This supervisor was told to stop (TERM, HUP): the child died with it.
    pub terminated: bool,
    /// Tally ended this child on purpose (reopen as another provider).
    pub deliberate: bool,
    /// The account the SAVED pin of this conversation names (the store, not the live pin).
    pub saved_pin: Option<&'a str>,
    /// The pin file exists and cannot be read.
    pub pin_unreadable: bool,
    /// The conversation can be read where the target account resumes it (Claude: its transcript in
    /// the target's projects folder; Codex: shared history and a valid rollout).
    pub transcript_readable: bool,
    /// Another window writes this conversation now.
    pub other_writer: bool,
    /// Names that the account matcher resolves to the target alone, best first (Codex).
    pub names: &'a [String],
    pub supervisor_pid: u32,
    pub child_pid: u32,
    pub cwd: &'a str,
    /// The audit lines' time stamp (ISO 8601, UTC).
    pub stamp: &'a str,
}

pub struct Report {
    /// Lines for the pane: what happened, then (when there is a command) how to run it.
    pub lines: Vec<String>,
    /// The retry command, to print alone on its own line so it can be copied as is.
    pub command: Option<String>,
    /// One `handoff.log` line, newline included (the long-standing format).
    pub log: String,
    /// One `logs/handoff-resume-exit.log` line, newline included: no folder, no address, no argv.
    pub audit: String,
}

fn name(provider: &str) -> &'static str {
    if provider == "codex" { "Codex" } else { "Claude Code" }
}

/// How the child ended, as the pane and the logs say it.
fn ending(f: &Facts) -> (String, String) {
    if !f.reaped {
        return ("exit status unavailable".into(), "status=unavailable".into());
    }
    let signal = f.status & 0x7f;
    if signal == 0 {
        let code = (f.status >> 8) & 0xff;
        (format!("exit code {code}"), format!("exit={code}"))
    } else {
        (format!("signal {signal}"), format!("signal={signal}"))
    }
}

fn plain(s: &str) -> bool {
    !s.is_empty() && !s.chars().any(char::is_control)
}

/// A value of the one-line audit record: no control characters, no spaces.
fn token(s: &str) -> String {
    if s.is_empty() {
        return "-".into();
    }
    s.chars().map(|c| if c.is_control() || c.is_whitespace() { '_' } else { c }).collect()
}

fn label(s: &str) -> String {
    s.chars().filter(|c| !c.is_control()).collect()
}

fn short(id: &str) -> String {
    id.chars().filter(|c| !c.is_control() && !c.is_whitespace()).take(8).collect()
}

/// The retry command, or nothing when it could name the wrong account or conversation.
fn command(f: &Facts) -> Option<String> {
    let id = f.resume_id.filter(|id| plain(id))?;
    if f.forked || f.other_writer || !f.transcript_readable || !plain(f.to_account) {
        return None;
    }
    // The strict pair makes the launch refuse rather than land on another account or open a new
    // conversation (TallyCLI/main.swift); the launch is supervised, and the saved pin (Claude) keeps it on the account.
    let strict = format!("TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT={}", shell_quote(f.to_account));
    if f.provider == "codex" {
        let account = f.names.iter().find(|n| plain(n))?;
        let cwd = shell_quote("tui.resume_cwd=\"session\"");
        return Some(format!("{strict} tally codex --account {} resume {} -c {cwd}", shell_quote(account), shell_quote(id)));
    }
    (f.saved_pin == Some(f.to_account) && !f.pin_unreadable).then(|| format!("{strict} tally claude --resume {}", shell_quote(id)))
}

/// Whether this is the case the report exists for: a resume after a move to another account that
/// nobody ended on purpose.
fn applies<'a>(f: &Facts<'a>) -> Option<&'a str> {
    let id = f.resume_id?;
    let moved = !f.from_account.is_empty() && f.from_account != f.to_account;
    (moved && !f.terminated && !f.deliberate).then_some(id)
}

fn pin_field(f: &Facts) -> &'static str {
    if f.provider == "codex" {
        "n/a"
    } else if f.pin_unreadable {
        "unreadable"
    } else {
        match f.saved_pin {
            Some(p) if p == f.to_account => "saved",
            Some(_) => "other",
            None => "none",
        }
    }
}

fn records(f: &Facts, id: &str, field: &str) -> (String, String) {
    let short = short(id);
    let cwd: String = f.cwd.chars().map(|c| if c.is_control() { '?' } else { c }).collect();
    // `cwd` last, the one field that can hold a space (TallyCLI/SupervisorRuntime.swift).
    let log = format!("{} session={short} pid={} handoff-resume-exit child={} elapsed={}ms {field} cwd={cwd}\n", f.stamp, f.supervisor_pid, f.child_pid, f.elapsed_ms);
    let audit = format!(
        "{} provider={} session={short} pid={} child={} from={} to={} elapsed={}ms {field} pin={}\n",
        f.stamp, token(f.provider), f.supervisor_pid, f.child_pid, token(f.from_account), token(f.to_account), f.elapsed_ms, pin_field(f)
    );
    (log, audit)
}

/// What to say about this child, or nothing when it is not the case this exists for: a resume after
/// a move to another account, ended on its own within the window.
pub fn report(f: &Facts) -> Option<Report> {
    let id = applies(f)?;
    if f.elapsed_ms > WINDOW_MS {
        return None;
    }
    let (said, field) = ending(f);
    let (who, to, short_id) = (name(f.provider), label(f.to_label), short(id));
    let first = if f.reaped {
        format!("{who} exited {:.1}s after resuming conversation {short_id} on {to} ({said}).", f.elapsed_ms as f64 / 1000.0)
    } else {
        format!("{who} ended after resuming conversation {short_id} on {to} ({said}).")
    };
    let mut lines = vec![first];
    let command = command(f);
    if command.is_some() {
        lines.push(if f.provider == "codex" {
            format!("Run this command from the same directory to resume on {to}.")
        } else {
            format!("The conversation is pinned to {to}. Run this command from the same directory to retry.")
        });
    }
    let (log, audit) = records(f, id, &field);
    Some(Report { lines, command, log, audit })
}

/// The exec, the monitor registration or the spawn of the resumed child failed: it never ran.
pub fn launch_failure(f: &Facts) -> Option<Report> {
    let id = applies(f)?;
    let line = format!("Could not start {} on {} to resume conversation {}.", name(f.provider), label(f.to_label), short(id));
    let (log, audit) = records(f, id, "status=launch-failed");
    Some(Report { lines: vec![line], command: None, log, audit })
}

/// What an image that continues a move hands the next one, so the end of the child it starts can be
/// reported: the move's two accounts, the conversation and the folder it was resumed in.
#[derive(Serialize, Deserialize)]
struct Carried {
    from: String,
    to: String,
    resume: String,
    cwd: String,
}

pub fn carry(from: &str, to: &str, resume: &str, cwd: &str) -> String {
    let c = Carried { from: from.into(), to: to.into(), resume: resume.into(), cwd: cwd.into() };
    serde_json::to_string(&c).unwrap_or_default()
}

/// The account the move left, once, and only when the child about to start is the one the move
/// described: the same account, the same conversation in its argv, the same folder.
pub fn claim(token: &str, to: &str, resume: Option<&str>, cwd: &str) -> Option<String> {
    let c: Carried = serde_json::from_str(token).ok()?;
    (!c.from.is_empty() && c.from != c.to && c.to == to && Some(c.resume.as_str()) == resume && c.cwd == cwd).then_some(c.from)
}

/// The refusal of a strict resume (the retry command) whose conversation is not readable where the
/// launch landed: another folder, or a transcript that is gone. Nothing is started.
pub fn strict_resume_refusal(label_text: &str, conversation: &str, transcript_readable: bool) -> Option<String> {
    (!transcript_readable).then(|| {
        format!("Conversation {} is not available on {} in this folder, so nothing was started. Run the command from the folder it was running in.", short(conversation), label(label_text))
    })
}
