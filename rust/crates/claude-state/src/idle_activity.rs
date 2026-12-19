//! The conversation clock: when a person last talked to this window.
//!
//! Idle sleep needs "how long since anybody talked to it", and the file's modification time is the
//! wrong answer: Tally's own injections, a resume, a background notification and a model switch all
//! write the transcript without anybody talking. So the clock is folded off the lines themselves:
//! - a user line counts when it is a typed prompt (`origin.kind` `human`, or no origin on a prompt
//!   that no other rule excludes). Tool results, meta lines, slash-command echoes, system reminders,
//!   task notifications and peer messages do not;
//! - an assistant line counts only while the turn a person started is still running. A background
//!   notification or a peer message starts a turn of its own, whose replies are not conversation
//!   (a person is not in it) until the next typed prompt;
//! - a subagent's (sidechain) lines are not the conversation.
//!
//! Fed in file order, the fold is exact once one typed prompt has been seen: every assistant line
//! before that prompt is older than it. `last_at` is therefore `None` until a prompt is proven, and
//! `None` is "cannot say", never "long ago".
//!
//! Named blind spot: a prompt Tally typed on its own (an orchestrator's instruction, a switch command) carries
//! `origin.kind` `human` as well and counts here. That errs toward "recent", the safe side.

use crate::ingest::parse_timestamp;
use serde_json::Value;

/// `origin.kind` values that mark a user line nobody typed.
const INJECTED_ORIGINS: [&str; 2] = ["task-notification", "peer"];
/// Content openers of user lines that are not prompts, for transcripts that predate `origin`.
const NON_PROMPT_OPENERS: [&str; 6] =
    ["<task-notification", "<system-reminder", "<local-command", "<command-name>", "<command-message>", "Caveat:"];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Line {
    /// A typed prompt at this time.
    Prompt(f64),
    /// A user line that starts a turn nobody typed (background notification, peer message).
    Injected,
    /// An assistant line of the main chain at this time.
    Reply(f64),
    Other,
}

fn first_text(content: &Value) -> Option<&str> {
    match content {
        Value::String(s) => Some(s),
        Value::Array(blocks) => blocks.iter().find_map(|b| b.get("text").and_then(Value::as_str)),
        _ => None,
    }
}

fn classify(line: &str) -> Line {
    let Ok(o) = serde_json::from_str::<Value>(line) else { return Line::Other };
    let Some(at) = o.get("timestamp").and_then(Value::as_str).and_then(parse_timestamp) else { return Line::Other };
    if o.get("isSidechain").and_then(Value::as_bool) == Some(true) {
        return Line::Other;
    }
    match o.get("type").and_then(Value::as_str) {
        Some("assistant") => Line::Reply(at),
        Some("user") => {
            let text = first_text(o.pointer("/message/content").unwrap_or(&Value::Null));
            let origin = o.pointer("/origin/kind").and_then(Value::as_str);
            let notification = origin.is_some_and(|k| INJECTED_ORIGINS.contains(&k))
                || text.is_some_and(|t| t.starts_with("<task-notification"));
            // A tool result is a line carrying `toolUseResult`. One that only holds `tool_result` blocks
            // has no text block and falls out below; a text block beside one is read as typed (safe side).
            let tool_result = o.get("toolUseResult").is_some();
            let meta = o.get("isMeta").and_then(Value::as_bool) == Some(true)
                || text.is_some_and(|t| NON_PROMPT_OPENERS.iter().any(|p| t.starts_with(p)));
            if notification {
                Line::Injected
            } else if tool_result || meta || text.is_none() {
                Line::Other
            } else {
                Line::Prompt(at)
            }
        }
        _ => Line::Other,
    }
}

#[derive(Clone, Debug, Default)]
pub struct ConversationClock {
    last_at: Option<f64>,
    /// A person's turn is the one running now.
    in_prompted_turn: bool,
}

impl ConversationClock {
    pub fn feed(&mut self, line: &str) {
        let mut note = |at: f64| self.last_at = Some(self.last_at.map_or(at, |t| t.max(at)));
        match classify(line) {
            Line::Prompt(at) => {
                note(at);
                self.in_prompted_turn = true;
            }
            Line::Injected => self.in_prompted_turn = false,
            Line::Reply(at) if self.in_prompted_turn => note(at),
            Line::Reply(_) | Line::Other => {}
        }
    }

    /// The newest conversation instant folded so far; `None` until a typed prompt has been seen.
    pub fn last_at(&self) -> Option<f64> {
        self.last_at
    }
}
