//! Esc-stop evidence for a Codex window, judged from its rollout (twin of `crate::interrupt`, which reads
//! a Claude transcript). Pure: bytes in, a verdict out. The caller owns the file and the one `0x1B`.
//!
//! WHAT IS RUNNING (`active_turn`): the one ROOT turn that has a `task_started` and no end, proven a
//! foreground turn by an `item_completed(UserMessage)` of the SAME `turn_id` stamped with THIS thread's
//! id. Both, or nothing: a turn lacking either (no turn id, only a `root_turn_id`, a legacy
//! `user_message`, a sub-agent's turn whose `turn_id` differs from its `root_turn_id`) is not named.
//! The file must open with this thread's `session_meta`, a top-level (string) `source`, and a Codex
//! 0.174.x `cli_version` (the build whose interrupt key and record shapes were read).
//!
//! WHAT STOPPED IT (`Watch`): only a `turn_aborted` with `reason == "interrupted"` and the SAME `turn_id`,
//! written at or after the cursor. A `task_complete` without `error` of that id is a natural finish; any
//! other abort reason, a failed completion, two ends that disagree, or an end from before the cursor is
//! never `Stopped`. A root turn that began after the cursor and was interrupted is reported as the
//! successor, never credited to the one asked for.
//!
//! NAMED BLIND SPOT: the version here is the one the rollout's `session_meta` was written by; a conversation
//! resumed under a newer build keeps its old head. The second gate is the supervisor's, in
//! TallyCLI/CodexInterruptServe.swift: `codexRunningVersion` reads the version of the executable the child
//! is running now, and both must say 0.174.x.

use super::rollout::contains;
use crate::interrupt::{Active, Outcome};
use crate::turn::Lines;
use serde_json::Value;
use std::collections::HashMap;

/// The Codex build whose records and interrupt key were checked (rust-v0.174.0).
pub(super) const VERSION_PREFIX: &str = "0.174.";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum End {
    Complete,
    /// `task_complete` carrying an `error`.
    Failed,
    Interrupted,
    /// `turn_aborted` for any other reason (replaced, review ended, ...).
    OtherAbort,
}

struct Turn {
    id: String,
    at: usize,
    user: bool,
    end: Option<(End, usize)>,
    /// A later end of this turn disagreed with the first one.
    conflict: bool,
}

#[derive(Default)]
struct Scan {
    lines: Lines,
    thread: String,
    turns: Vec<Turn>,
    of: HashMap<String, usize>,
    cursor: usize,
    new_records: bool,
    gap_after: bool,
    saw_meta: bool,
    bad: Option<&'static str>,
}

impl Scan {
    fn new(cursor: usize, thread: &str) -> Self {
        Scan { cursor, thread: thread.to_string(), ..Scan::default() }
    }

    fn meta(&mut self, p: &Value) {
        let verdict = if !p["id"].as_str().is_some_and(|id| id.eq_ignore_ascii_case(&self.thread)) {
            Some(if self.saw_meta { "session_replaced" } else { "thread_mismatch" })
        } else if !p["source"].is_string() {
            Some("subagent_rollout")
        } else if !p["cli_version"].as_str().is_some_and(|v| v.starts_with(VERSION_PREFIX)) {
            Some("codex_version_unverified")
        } else {
            None
        };
        self.saw_meta = true;
        self.bad = self.bad.or(verdict);
    }

    fn end(&mut self, p: &Value, kind: &str, at: usize) {
        let Some(&i) = p["turn_id"].as_str().and_then(|t| self.of.get(t)) else { return };
        let end = match (kind, p["reason"].as_str(), p["error"].is_null()) {
            ("turn_aborted", Some("interrupted"), _) => End::Interrupted,
            ("turn_aborted", _, _) => End::OtherAbort,
            (_, _, false) => End::Failed,
            _ => End::Complete,
        };
        let turn = &mut self.turns[i];
        match turn.end {
            None => turn.end = Some((end, at)),
            Some((first, _)) if first != end => turn.conflict = true,
            _ => {}
        }
    }

    fn feed(&mut self, bytes: &[u8]) {
        let mut lines = std::mem::take(&mut self.lines);
        lines.feed(bytes, &mut |at, raw| {
            let after = at >= self.cursor;
            if raw.is_some_and(|l| !contains(l, b"event_msg") && !contains(l, b"session_meta")) {
                return;
            }
            let Some(v) = raw.and_then(|b| serde_json::from_slice::<Value>(b).ok()) else {
                self.gap_after |= after;
                return;
            };
            self.new_records |= after;
            let p = &v["payload"];
            match (v["type"].as_str(), p["type"].as_str()) {
                (Some("session_meta"), _) => self.meta(p),
                (Some("event_msg"), Some("task_started")) => {
                    // A sub-agent's turn names its parent's turn as root; only a root turn is a window's.
                    let root = p["root_turn_id"].as_str().is_none_or(|r| Some(r) == p["turn_id"].as_str());
                    if let Some(id) = p["turn_id"].as_str().filter(|_| root) {
                        if !self.of.contains_key(id) {
                            self.of.insert(id.to_string(), self.turns.len());
                            self.turns.push(Turn { id: id.to_string(), at, user: false, end: None, conflict: false });
                        }
                    }
                }
                (Some("event_msg"), Some("item_completed")) if p["item"]["type"] == "UserMessage" => {
                    let proven = p["thread_id"].as_str().is_some_and(|t| t.eq_ignore_ascii_case(&self.thread));
                    if let (true, Some(&i)) = (proven, p["turn_id"].as_str().and_then(|t| self.of.get(t))) {
                        self.turns[i].user = true;
                    }
                }
                (Some("event_msg"), Some(kind @ ("task_complete" | "turn_aborted"))) => self.end(p, kind, at),
                _ => {}
            }
        });
        self.lines = lines;
    }

    /// Why this file cannot speak for the window, if it cannot.
    fn refusal(&self) -> Option<&'static str> {
        self.bad.or(if self.saw_meta { None } else { Some("session_meta_missing") })
    }
}

/// What the rollout says about the window right now. `thread` is the conversation the window is pinned to.
pub fn active_turn(record: &[u8], thread: &str) -> Active {
    let mut scan = Scan::new(usize::MAX, thread);
    scan.feed(record);
    if let Some(why) = scan.refusal() {
        return Active::Unknown(why);
    }
    if !scan.lines.at_record_boundary() {
        return Active::Unknown("partial_record_at_tail");
    }
    let open: Vec<usize> = (0..scan.turns.len()).filter(|&i| scan.turns[i].end.is_none()).collect();
    match open.as_slice() {
        [] => Active::Idle,
        [i] if *i + 1 == scan.turns.len() && scan.turns[*i].user => {
            Active::Running { turn_id: scan.turns[*i].id.clone(), cursor: scan.lines.record_start() }
        }
        [i] if *i + 1 == scan.turns.len() => Active::Unknown("user_message_missing"),
        _ => Active::Unknown("ambiguous_open_turns"),
    }
}

pub struct Watch {
    scan: Scan,
    requested: String,
}

impl Watch {
    /// `requested` is the turn the key was meant for, `cursor` the byte offset `active_turn` gave. Feed
    /// the file from its first byte: the turn's start and the file's head are history.
    pub fn new(requested: &str, cursor: usize, thread: &str) -> Self {
        Watch { scan: Scan::new(cursor, thread), requested: requested.to_string() }
    }

    pub fn feed(&mut self, bytes: &[u8]) {
        self.scan.feed(bytes);
    }

    pub fn outcome(&self) -> Outcome {
        let s = &self.scan;
        if let Some(why) = s.refusal() {
            return Outcome::Unconfirmed(why);
        }
        let Some(a) = s.turns.iter().find(|t| t.id == self.requested && t.at < s.cursor) else {
            return Outcome::Unconfirmed("requested_turn_not_in_record");
        };
        if a.conflict {
            return Outcome::Unconfirmed("conflicting_end");
        }
        if let Some((End::Interrupted, at)) = a.end.filter(|&(_, at)| at >= s.cursor) {
            return Outcome::Stopped { turn_id: a.id.clone(), offset: at, successor: false };
        }
        let successor = s.turns.iter().filter(|t| t.at >= s.cursor && !t.conflict).find_map(|t| match t.end {
            Some((End::Interrupted, at)) if at >= s.cursor => Some((t.id.clone(), at)),
            _ => None,
        });
        if let Some((turn_id, offset)) = successor {
            return Outcome::Stopped { turn_id, offset, successor: true };
        }
        match a.end {
            Some((End::Complete, at)) if at >= s.cursor => Outcome::Finished { turn_id: a.id.clone(), offset: at },
            Some((_, at)) if at < s.cursor => Outcome::Unconfirmed("requested_turn_ended_before_cursor"),
            Some(_) => Outcome::Unconfirmed("turn_ended_but_not_interrupted"),
            None if s.gap_after => Outcome::Unconfirmed("unreadable_record"),
            None => Outcome::Open { new_records: s.new_records },
        }
    }
}
