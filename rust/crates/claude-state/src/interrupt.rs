//! Esc-stop evidence for a Claude window, judged from its own transcript. Pure: bytes in, a verdict out.
//! The caller owns the file (identity, truncation, deadline) and the one `0x1B` write; this owns only
//! the lines.
//!
//! TWO QUESTIONS. `active_turn` (before the key): which main-chain turn is running right now, if exactly
//! one is. `Watch` (after the key): did THAT turn get stopped. Writing the key proves nothing; only an
//! interrupt marker written after the cursor and chained (`parentUuid`) to a turn counts.
//!
//! WHAT AN INTERRUPT IS (read off real transcripts, Claude Code 2.1.33x, both forms): `type:user`, not
//! a sidechain, `rowSource:"harness"`, a string `interruptedMessageId`, ONE text block that is exactly
//! `[Request interrupted by user]` or `[Request interrupted by user for tool use]`. The same text typed
//! by a person is an ordinary prompt (no `rowSource`), so it starts a turn instead of ending one.
//! `system/turn_duration` is the natural close; a Stop alone is neither.
//!
//! NAMED BLIND SPOTS. A turn counts as running only once it has an assistant record, so a prompt
//! submitted a moment ago reads as idle (zero write, safe side). A window that never writes
//! `turn_duration` (sdk-cli) leaves its last turn open for ever; the supervisor's own busy reading is
//! the second gate for that.

use crate::turn::{user_text, Lines};
use serde_json::Value;
use std::collections::HashMap;

const MARKERS: [&str; 2] = ["[Request interrupted by user]", "[Request interrupted by user for tool use]"];

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum End {
    Closed,
    Interrupted,
}

struct Root {
    id: String,
    at: usize,
    session: String,
    assistant: bool,
    end: Option<(End, usize)>,
}

enum Kind {
    Prompt,
    Interrupt,
    Close,
    Assistant,
    Other,
}

fn is_interrupt_marker(v: &Value) -> bool {
    let one_marker = match &v["message"]["content"] {
        Value::Array(blocks) => {
            blocks.len() == 1 && blocks[0]["type"] == "text" && blocks[0]["text"].as_str().is_some_and(|t| MARKERS.contains(&t))
        }
        _ => false,
    };
    one_marker && v["rowSource"] == "harness" && v["interruptedMessageId"].is_string()
}

fn classify(v: &Value) -> Kind {
    match v["type"].as_str() {
        Some("user") if is_interrupt_marker(v) => Kind::Interrupt,
        Some("user") => {
            let (_, tool) = user_text(v);
            if tool || v["isMeta"].as_bool() == Some(true) {
                Kind::Other
            } else {
                Kind::Prompt
            }
        }
        Some("assistant") => Kind::Assistant,
        Some("system") if v["subtype"] == "turn_duration" => Kind::Close,
        _ => Kind::Other,
    }
}

/// The transcript as far as it was fed: every main-chain turn root and how each one ended.
#[derive(Default)]
struct Scan {
    lines: Lines,
    roots: Vec<Root>,
    of: HashMap<String, usize>,
    /// Records at or after this offset are "after the key". `usize::MAX` while reading history only.
    cursor: usize,
    new_records: bool,
    gap_after: bool,
}

impl Scan {
    fn new(cursor: usize) -> Self {
        Scan { cursor, ..Scan::default() }
    }

    fn feed(&mut self, bytes: &[u8]) {
        let Scan { lines, roots, of, cursor, new_records, gap_after } = self;
        lines.feed(bytes, &mut |at, raw| {
            let after = at >= *cursor;
            let Some(v) = raw.and_then(|b| serde_json::from_slice::<Value>(b).ok()) else {
                *gap_after |= after;
                return;
            };
            *new_records |= after;
            let Some(uuid) = v["uuid"].as_str() else { return };
            if v["isSidechain"].as_bool() == Some(true) {
                return;
            }
            let session = v["sessionId"].as_str().unwrap_or_default();
            match classify(&v) {
                Kind::Prompt => {
                    of.insert(uuid.to_string(), roots.len());
                    roots.push(Root { id: uuid.to_string(), at, session: session.to_string(), assistant: false, end: None });
                }
                kind => {
                    let Some(&idx) = v["parentUuid"].as_str().and_then(|p| of.get(p)) else { return };
                    of.insert(uuid.to_string(), idx);
                    let root = &mut roots[idx];
                    // A record of another conversation sharing the file is never this turn's.
                    if root.session != session {
                        return;
                    }
                    match kind {
                        Kind::Assistant => root.assistant = true,
                        Kind::Close if root.end.is_none() => root.end = Some((End::Closed, at)),
                        Kind::Interrupt if root.end.is_none() => root.end = Some((End::Interrupted, at)),
                        _ => {}
                    }
                }
            }
        });
    }
}

/// What the transcript says about the window right now.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Active {
    /// No turn is open.
    Idle,
    /// Exactly one main-chain turn is open and it is the latest. `cursor` is the end of the last complete
    /// record: everything the key can cause is written at or after it.
    Running { turn_id: String, cursor: usize },
    /// A turn may be open but cannot be named: the tail is mid-record, or more than one turn is open.
    Unknown(&'static str),
}

pub fn active_turn(record: &[u8]) -> Active {
    let mut scan = Scan::new(usize::MAX);
    scan.feed(record);
    if !scan.lines.at_record_boundary() {
        return Active::Unknown("partial_record_at_tail");
    }
    let open: Vec<usize> = (0..scan.roots.len()).filter(|&i| scan.roots[i].assistant && scan.roots[i].end.is_none()).collect();
    match open.as_slice() {
        [] => Active::Idle,
        [i] if *i + 1 == scan.roots.len() => Active::Running { turn_id: scan.roots[*i].id.clone(), cursor: scan.lines.record_start() },
        _ => Active::Unknown("ambiguous_open_turns"),
    }
}

/// How the watched turn stands, from the records written after the cursor.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// An interrupt marker chained to `turn_id`. `successor` is true when that is a turn that began
    /// after the cursor rather than the one asked for.
    Stopped { turn_id: String, offset: usize, successor: bool },
    /// The asked-for turn closed on its own (`turn_duration`); an interrupt for it may still not follow.
    Finished { turn_id: String, offset: usize },
    /// Still open. `new_records`: something was written after the cursor at all.
    Open { new_records: bool },
    Unconfirmed(&'static str),
}

pub struct Watch {
    scan: Scan,
    requested: String,
}

impl Watch {
    /// `requested` is the turn the key was meant for, `cursor` the byte offset `active_turn` gave. Feed
    /// the file from its first byte: the chain back to the turn's prompt is history.
    pub fn new(requested: &str, cursor: usize) -> Self {
        Watch { scan: Scan::new(cursor), requested: requested.to_string() }
    }

    pub fn feed(&mut self, bytes: &[u8]) {
        self.scan.feed(bytes);
    }

    pub fn outcome(&self) -> Outcome {
        let s = &self.scan;
        let Some(a) = s.roots.iter().find(|r| r.id == self.requested && r.at < s.cursor) else {
            return Outcome::Unconfirmed("requested_turn_not_in_record");
        };
        if let Some((End::Interrupted, at)) = a.end.filter(|&(_, at)| at >= s.cursor) {
            return Outcome::Stopped { turn_id: a.id.clone(), offset: at, successor: false };
        }
        let successor = s.roots.iter().filter(|r| r.at >= s.cursor).find_map(|r| match r.end {
            Some((End::Interrupted, at)) if at >= s.cursor => Some((r.id.clone(), at)),
            _ => None,
        });
        if let Some((turn_id, offset)) = successor {
            return Outcome::Stopped { turn_id, offset, successor: true };
        }
        match a.end {
            Some((End::Closed, at)) if at >= s.cursor => Outcome::Finished { turn_id: a.id.clone(), offset: at },
            _ if s.gap_after => Outcome::Unconfirmed("unreadable_record"),
            _ => Outcome::Open { new_records: s.new_records },
        }
    }
}
