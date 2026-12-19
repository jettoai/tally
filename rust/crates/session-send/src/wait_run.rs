//! The business around a `--wait` that is not the turn judge's (wait.rs): the window's one slot, whose
//! record a window's wait may follow, and the order a typed wait ends in. The CLI reads the files and
//! the clock and hands them over; every decision is here.
use crate::request::Pin;
use crate::result::Completion;
use crate::wait::{End, Poll, Receipt, Wait};
use std::fs::{File, TryLockError};
use std::path::Path;

/// `<supervisor pid>.send-wait-lock` in the state directory. One name and one `flock`, so a build that
/// still takes the slot the old way and this one exclude each other.
pub const SLOT_SUFFIX: &str = ".send-wait-lock";

/// The window's one wait slot. The kernel drops the lock when the file closes, however the process ends.
pub struct Slot(#[allow(dead_code)] File);

pub enum Take {
    Held(Slot),
    /// Another wait holds it.
    Busy,
    /// The lock file could not be opened or locked for another reason.
    Failed,
}

pub fn take_slot(dir: &Path, session_key: &str) -> Take {
    let _ = std::fs::create_dir_all(dir);
    let Ok(file) = crate::private_options().read(true).write(true).create(true).open(dir.join(format!("{session_key}{SLOT_SUFFIX}"))) else {
        return Take::Failed;
    };
    match file.try_lock() {
        Ok(()) => Take::Held(Slot(file)),
        Err(TryLockError::WouldBlock) => Take::Busy,
        Err(TryLockError::Error(_)) => Take::Failed,
    }
}

pub const NO_RECORD: &str = "this window has not reported where its conversation record is, so a wait cannot follow it";

/// What the CLI read about where a window's conversation is written; `None` is "not reported".
#[derive(Default)]
pub struct RecordFacts<'a> {
    pub provider: &'a str,
    /// Claude: the id and path its own status line reported, and the conversation the address was pinned to.
    pub claude_id: Option<&'a str>,
    pub claude_path: Option<&'a str>,
    pub pinned_conversation: Option<&'a str>,
    /// Codex: the thread its SessionStart hook recorded, the session the binding file names, and the
    /// rollout that binding points at under the home this generation launched on.
    pub codex_thread: Option<&'a str>,
    pub codex_binding: Option<&'a str>,
    pub codex_rollout: Option<&'a str>,
}

/// The record this window's wait may follow. Never guessed from a directory listing: a file not named for
/// its own conversation, a conversation other than the pinned one, or a binding of another thread is refused.
pub fn record_path(f: &RecordFacts) -> Result<String, &'static str> {
    if f.provider == "codex" {
        return match (f.codex_thread, f.codex_binding, f.codex_rollout) {
            (Some(thread), Some(bound), Some(path)) if thread == bound => Ok(path.to_string()),
            _ => Err(NO_RECORD),
        };
    }
    match (f.claude_id, f.claude_path) {
        (Some(id), Some(path)) if Path::new(path).file_stem().is_some_and(|s| s == id) && f.pinned_conversation.is_none_or(|c| c == id) => {
            Ok(path.to_string())
        }
        _ => Err(NO_RECORD),
    }
}

/// What a typed wait reads of the world around it.
pub trait Around {
    /// The window's state record: its card key and the child it is about (nothing when unreadable).
    fn window(&self) -> (Option<String>, Option<u32>);
    /// Whether the window's supervisor went away.
    fn abandoned(&self) -> bool;
    fn sleep(&self);
}

/// The typed half of a wait. A receipt that is missing, or does not name this request and window, ends
/// `unconfirmed` AT ONCE: whatever the record says, nothing ties it to this line. Then each round tells
/// the wait where the window stands, asks whether the record proved the turn ended, and only then whether
/// the window is gone, so a turn the record proved is never reported as a closed window.
pub fn await_typed(wait: &mut Wait, pin: &Pin, receipt: Option<Receipt>, around: &dyn Around) -> Completion {
    if !receipt.is_some_and(|r| wait.attach(pin, r).is_ok()) {
        return wait.end(End::NoEvidence);
    }
    loop {
        let (card, child) = around.window();
        wait.note_window(card.as_deref(), child);
        if let Poll::Done(done) = wait.poll() {
            return done;
        }
        if around.abandoned() {
            return wait.end(End::WindowClosed);
        }
        around.sleep();
    }
}

/// What a waiting send does once its line has been queued.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Next {
    /// The line's time ran out: report the wait's expired ending.
    Expired,
    /// Not typed (refused, abandoned, unconfirmed): print the document a plain send gives and exit with this code.
    Finish(i32),
    /// Typed: hold until the record, or the window going away, ends the wait.
    Await,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AfterLine {
    pub next: Next,
    /// Whether the document says the provider's native prompt was read back. A line that was not typed never saw it.
    pub native_prompt_seen: bool,
}

/// The order a waiting send ends in once queueing returned `rc`: the clock first (whoever noticed it), then whether
/// the supervisor's answer, not the exit code alone, says the line was delivered. A line refused before a write
/// ends with its kind's own exit code, whatever the queueing returned.
pub fn after_line(end: &crate::line_end::LineEnd, rc: i32, answered: Option<&str>) -> AfterLine {
    use crate::line_end::{delivery_outcome, native_prompt_seen};
    let seen = native_prompt_seen(answered);
    if end.expired() {
        return AfterLine { next: Next::Expired, native_prompt_seen: seen };
    }
    if rc == 0 && answered.is_some_and(delivery_outcome) {
        return AfterLine { next: Next::Await, native_prompt_seen: seen };
    }
    AfterLine { next: Next::Finish(end.refusal_exit_code().unwrap_or(rc)), native_prompt_seen: false }
}
