//! Which evidence may name a conversation that Tally then ACTS on, and for which act.
//!
//! A time is a way to ORDER or EXCLUDE candidates, never a key: the newest file here is whatever a
//! sibling session wrote last, a file's birth says when it appeared and not which child made it, and
//! a first binding guessed that way once pinned, copied and resumed a stranger's conversation
//! (jettoai/tally#30; the same root as four fork join-key incidents). Only a witness that knew which
//! conversation it meant may name one, and each witness vouches for less than the next.
//!
//! The evidence words, as the Swift watcher spells them:
//! - `argv`: the launch was told an id. It says which history was EXPECTED, not that the child is in
//!   it, so it may carry that history forward and key a pin, but it publishes nothing and types nothing.
//! - `request`: a request checked against its child, window, cwd, file and other holders.
//! - `fork`: a transcript the scan proved a move of this child's own conversation, followed from a
//!   launch key that was itself vouched for.
//! - `statusline`: the current child reported it on its own channel (pid and start time checked).
//! - `session_start`: the current child reported it from its own SessionStart hook (spawn nonce, pid and start time, and the transcript file checked); it vouches as much as `statusline`.
//! - anything else (`mtime`, `birth`, `pid_slot`, `directory_pointer`, a word nobody knows): nothing.
//!
//! The acts: `carry` (copy the transcript, resume it on the next account), `pin` (key a conversation
//! pin or file an audit line under it), `publish` (the window's address, the directory pointer, the
//! task list), `send` (any line typed on its behalf), `joinkey` (the fixed id a fork chain starts from),
//! `cap` (read a cap line in the bound file as THIS window's wall: raise a recovery, quarantine its
//! account for everyone). A guessed file may be a sibling's, and a wall in a sibling's file is the
//! sibling's account's, so the guess alone never gets to write one down.

const EVIDENCE: [&str; 5] = ["argv", "request", "fork", "statusline", "session_start"];
const ACTS: [&str; 6] = ["carry", "pin", "publish", "send", "joinkey", "cap"];

pub fn permits(evidence: &str, act: &str) -> bool {
    if !EVIDENCE.contains(&evidence) || !ACTS.contains(&act) {
        return false;
    }
    !matches!((evidence, act), ("argv", "publish" | "send") | ("request" | "fork", "joinkey"))
}

/// What a window that is about to be replaced may do with its conversation (c11). One answer for every
/// door that ends a child: a manual or panel switch, a handoff, a cap, a preventive move, a model
/// rescue, a reload, a self-update, a fallback. A prompt saying why does not stand in for it.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Resume {
    /// Resume the named history: a witness vouched for the conversation, its file is readable.
    Carry,
    /// Reopen the conversation menu: a bare `--resume` window nobody has chosen from.
    ReopenPicker,
    /// Start a new conversation: only when the operation itself asked for an empty window.
    Fresh,
    /// Nothing may happen: keep the child, the pin and the request, and look again next tick.
    Wait,
}

/// What the supervisor knows about one window at the moment it would stop the child.
#[derive(Debug, Default, Clone, Copy)]
pub struct Facts {
    /// The operation asked for an empty window (`tally session clear`), nothing else.
    pub fresh: bool,
    /// The relaunch stays on this account and the launch flags (`--continue`, `--resume <id>`)
    /// bring the same conversation back without an id of ours.
    pub flags_keep_conversation: bool,
    /// The window was launched on the bare `--resume` menu.
    pub picker_launch: bool,
    /// Nobody has typed at this window since the child started: the menu is still open. Silence of the
    /// status line says nothing about this; only the keyboard does.
    pub picker_untouched: bool,
    /// A witness (`statusline`, `request`, `fork`, `argv`) vouches for the conversation, for `carry`.
    pub carry_vouched: bool,
    /// The file of that conversation exists and can be read.
    pub file_readable: bool,
    /// The window may have moved to another conversation and nobody has confirmed which (a `/clear`
    /// whose new file is not verified yet, two channels that disagree, a lost report). Independent of
    /// any unresolved-fork hold: a cap may waive that hold, never this one.
    pub identity_blocked: bool,
}

pub fn decide(f: Facts) -> Resume {
    if f.fresh {
        Resume::Fresh
    } else if f.identity_blocked {
        Resume::Wait
    } else if (f.flags_keep_conversation && !f.picker_launch) || (f.carry_vouched && f.file_readable) {
        Resume::Carry
    } else if f.picker_launch && f.picker_untouched && !f.carry_vouched {
        Resume::ReopenPicker
    } else {
        Resume::Wait
    }
}

pub fn resume_word(r: Resume) -> &'static str {
    match r {
        Resume::Carry => "carry",
        Resume::ReopenPicker => "picker",
        Resume::Fresh => "fresh",
        Resume::Wait => "wait",
    }
}
