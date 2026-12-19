//! What a Codex rollout (the session's JSONL log) says about turns, read from the bytes the caller
//! already pulled out of the bound file. The caller owns the file (identity, offset, truncation);
//! this owns only the lines: a partial line waits for its newline, and only structural fields are
//! read, never conversation text. A turn record stamped before `since` (this launch) is a previous
//! process's: a resumed conversation's crashed turn must not read as open forever.

use super::turn::terminal_outcome;
use crate::turn::TurnState;
use crate::{parse_timestamp, NativeTurnEnd};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};

/// Longest line parsed. A longer one is not parsed: only the fields before its big value are read
/// (`HEAD` bytes from the line's start: type, turn id, tool name, call id), the value is skipped.
const MAX_LINE: usize = 1 << 20;
const HEAD: usize = 4096;

/// Calls that start work the rollout never reports the end of. A call Codex refuses starts nothing:
/// see `background_call_seen`.
const BACKGROUND_CALLS: &[&str] = &["spawn_agent"];

/// Calls whose answer may say the process they started is still alive: `exec_command` called
/// directly, and `exec` (code mode, where the tool runs inside a script).
const EXEC_CALLS: &[&str] = &["exec_command", "exec"];

#[derive(Default, serde::Serialize, serde::Deserialize)]
pub struct Rollout {
    since: f64,
    pending: Vec<u8>,
    skipping: bool,
    open: BTreeSet<String>,
    turn_seen: bool,
    /// An exec answered with its process alive, or a start call could not be matched to its answer.
    background: bool,
    /// How many spawn calls Codex accepted; each one should show up as a `started` activity.
    spawned: u32,
    /// The thread this file belongs to: the one its first turn record names.
    own_thread: Option<String>,
    /// Direct subagents the parent rollout says started and have not completed, by their thread id.
    agents: BTreeMap<String, AgentEdge>,
    started: BTreeSet<String>,
    /// An activity this reader cannot place (a completion with no start, an unknown kind, no thread).
    agent_gap: bool,
    /// Calls to `BACKGROUND_CALLS` whose answer is not read yet: they may have started something.
    unanswered: BTreeSet<String>,
    /// Calls to `EXEC_CALLS` whose answer is not read yet: only their answers are asked "still alive?".
    execs: BTreeSet<String>,
    broken: bool,
    /// Root turns whose start was read, with the thread id that start named (None: it named none).
    roots: BTreeMap<String, Option<String>>,
    /// The prompt Tally itself injected at launch; the turn it opened is Tally's, not the person's.
    init_prompt: Option<String>,
    init_turns: BTreeSet<String>,
    /// Ends of root turns not yet handed out by `root_turn_ends`.
    #[serde(skip)]
    ends: Vec<RawEnd>,
}

/// One subagent the rollout's `SubAgentActivity` records say is running.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct AgentEdge {
    pub thread_id: String,
    /// The turn of this rollout the agent was started in.
    pub origin_turn: Option<String>,
    pub path: Option<String>,
    pub started_at: String,
}

struct RawEnd {
    turn: String,
    thread: Option<String>,
    at: String,
    outcome: &'static str,
}

impl Rollout {
    pub fn snapshot_ready(&self) -> bool { self.ends.is_empty() }

    /// `since`: epoch seconds this launch began; older turn records are ignored.
    pub fn new(since: f64) -> Self {
        Self { since, ..Self::default() }
    }

    /// `prompt`: what Tally typed into a resumed window at launch, if it did.
    pub fn with_initialization(self, prompt: Option<String>) -> Self {
        Self { init_prompt: prompt, ..self }
    }

    /// The root turns that ended since the last call, once each record is whole: a root turn is one
    /// whose own `task_started` was read in this file (an explicit `root_turn_id` must be its own
    /// `turn_id`; a record naming a thread other than `conversation` is another thread's). A record
    /// too big to read, a turn with no start, and the initialization turn Tally typed never count.
    /// A half-read line holds everything back; the caller says whether the file is verified and read
    /// to its end (`Window::turn_ends`).
    pub fn root_turn_ends(&mut self, conversation: &str) -> Vec<NativeTurnEnd> {
        if !self.pending.is_empty() || self.skipping {
            return vec![];
        }
        let mine = |t: &Option<String>| t.as_deref().is_none_or(|t| t == conversation);
        std::mem::take(&mut self.ends)
            .into_iter()
            .filter(|e| mine(&e.thread) && self.roots.get(&e.turn).is_some_and(mine))
            .map(|e| NativeTurnEnd { conversation_id: conversation.into(), turn_id: e.turn, at: e.at, outcome: e.outcome.into() })
            .collect()
    }

    pub fn feed(&mut self, bytes: &[u8]) {
        let mut rest = bytes;
        while !rest.is_empty() {
            let (chunk, ended) = match rest.iter().position(|&b| b == b'\n') {
                Some(i) => (&rest[..i], true),
                None => (rest, false),
            };
            rest = if ended { &rest[chunk.len() + 1..] } else { &[] };
            if self.skipping {
                self.skipping = !ended;
                continue;
            }
            if self.pending.len() + chunk.len() > MAX_LINE {
                let mut head = std::mem::take(&mut self.pending);
                head.extend_from_slice(&chunk[..chunk.len().min(HEAD)]);
                head.truncate(HEAD);
                self.big_line(&head);
                self.skipping = !ended;
                continue;
            }
            self.pending.extend_from_slice(chunk);
            if ended {
                let line = std::mem::take(&mut self.pending);
                self.line(&line);
            }
        }
    }

    /// A line too long to parse: its leading fields stand in for it. Only a response item, a
    /// compaction snapshot or a turn record may be big; any other record's big value is a gap.
    fn big_line(&mut self, head: &[u8]) {
        let h = String::from_utf8_lossy(head);
        let Some((outer, p)) = field(&h, 0, "type") else {
            self.broken = true;
            return;
        };
        let (kind, p) = field(&h, p, "type").unwrap_or(("", p));
        if !(matches!(outer, "response_item" | "compacted")
            || (outer == "event_msg" && matches!(kind, "task_started" | "task_complete" | "turn_aborted")))
        {
            self.broken = true;
            return;
        }
        let mut payload = json!({ "type": kind, "output": h.replace("\\\"", "\"") });
        for key in ["turn_id", "name", "call_id"] {
            if let Some((val, _)) = field(&h, p, key) {
                payload[key] = val.into();
            }
        }
        self.apply(&json!({ "timestamp": field(&h, 0, "timestamp").map(|t| t.0), "type": outer, "payload": payload }), true);
    }

    fn line(&mut self, line: &[u8]) {
        if !contains(line, b"event_msg") && !contains(line, b"_call") && !(self.own_thread.is_none() && contains(line, b"session_meta")) {
            return;
        }
        let Ok(v) = serde_json::from_slice::<Value>(line) else {
            self.broken = true;
            return;
        };
        self.apply(&v, false);
    }

    /// `big`: the record is only its head (see `big_line`), so what it says of an end is not known.
    fn apply(&mut self, v: &Value, big: bool) {
        let payload = &v["payload"];
        let at = v["timestamp"].as_str().and_then(parse_timestamp);
        let current = at.is_some_and(|at| at >= self.since);
        match (v["type"].as_str(), payload["type"].as_str()) {
            // The thread this file is the log of (real turn records of 0.177.3 do not name it).
            (Some("session_meta"), _) => {
                if self.own_thread.is_none() {
                    self.own_thread = payload["id"].as_str().map(str::to_string);
                }
            }
            (Some("event_msg"), Some(kind @ ("task_started" | "task_complete" | "turn_aborted"))) => {
                let (Some(turn), Some(at)) = (payload["turn_id"].as_str(), at) else {
                    self.broken = true;
                    return;
                };
                if at < self.since {
                    return;
                }
                self.turn_seen = true;
                if self.own_thread.is_none() {
                    self.own_thread = payload["thread_id"].as_str().map(str::to_string);
                }
                let root = payload["root_turn_id"].as_str().is_none_or(|r| r == turn) && !big;
                let thread = payload["thread_id"].as_str().map(str::to_string);
                if kind == "task_started" {
                    self.open.insert(turn.to_string());
                    if root {
                        self.roots.insert(turn.to_string(), thread);
                    }
                } else {
                    self.open.remove(turn);
                    if root && self.roots.contains_key(turn) && !self.init_turns.contains(turn) {
                        let outcome = match terminal_outcome(kind, payload["error"].is_null()).0 {
                            TurnState::Interrupted => "interrupted",
                            TurnState::Failed => "failed",
                            _ => "completed",
                        };
                        let at = v["timestamp"].as_str().unwrap_or_default().to_string();
                        self.ends.push(RawEnd { turn: turn.to_string(), thread, at, outcome });
                    }
                }
            }
            (Some("event_msg"), Some("item_completed")) if payload["item"]["type"] == "UserMessage" => {
                if let (Some(want), Some(turn)) = (&self.init_prompt, payload["turn_id"].as_str()) {
                    let text: String = payload["item"]["content"].as_array().into_iter().flatten().filter_map(|c| c["text"].as_str()).collect();
                    if text.trim() == want.trim() {
                        self.init_turns.insert(turn.to_string());
                    }
                }
            }
            (Some("event_msg"), Some("item_completed")) if payload["item"]["type"] == "SubAgentActivity" => self.sub_agent(v, current),
            (Some("response_item"), Some("function_call" | "custom_tool_call")) if current => {
                let name = payload["name"].as_str().unwrap_or_default();
                // An MCP server's tool that shares a name with a Codex one is not that one.
                if name.starts_with("mcp__") || payload["namespace"].as_str().is_some_and(|n| n.starts_with("mcp__")) {
                    return;
                }
                let calls = if BACKGROUND_CALLS.contains(&name) {
                    &mut self.unanswered
                } else if EXEC_CALLS.contains(&name) {
                    &mut self.execs
                } else {
                    return;
                };
                match payload["call_id"].as_str() {
                    Some(id) => {
                        calls.insert(id.to_string());
                    }
                    // Too big to carry its id past the arguments: its answer can never be matched.
                    None => self.background = true,
                }
            }
            (Some("response_item"), Some("function_call_output" | "custom_tool_call_output")) => {
                let id = payload["call_id"].as_str().unwrap_or_default();
                let results = output_texts(&payload["output"]);
                if self.unanswered.remove(id) {
                    // shortcut: any JSON object counts as a launch (the same version answers with
                    // `{"task_name":..}` or `{"agent_id":..}`); only plain text or a JSON array is a
                    // refusal. Wrong toward "launched" costs a wait, wrong toward "refused" lets a
                    // busy window be typed into. Recheck on a Codex bump.
                    if results.iter().any(|t| spawn_accepted(t)) {
                        self.spawned += 1;
                    }
                } else if self.execs.remove(id) && still_running(&results) {
                    // shortcut: a later poll that sees the process exit is not paired back to its
                    // session id, so the window stays unknown until the child ends.
                    self.background = true;
                }
            }
            _ => {}
        }
    }

    /// A subagent started or finished in this rollout's own thread. A record of another thread (a
    /// child's own activity) is not this window's.
    fn sub_agent(&mut self, v: &Value, current: bool) {
        let p = &v["payload"];
        if !current {
            return;
        }
        match (p["thread_id"].as_str(), self.own_thread.as_deref()) {
            (Some(t), Some(own)) if t != own => return,
            (Some(_), Some(_)) => {}
            _ => return self.agent_gap = true,
        }
        let item = &p["item"];
        let Some(id) = item["agent_thread_id"].as_str() else { return self.agent_gap = true };
        match item["kind"].as_str() {
            Some("started") => {
                self.started.insert(id.to_string());
                let edge = AgentEdge {
                    thread_id: id.to_string(),
                    origin_turn: p["turn_id"].as_str().map(str::to_string),
                    path: item["agent_path"].as_str().map(str::to_string),
                    started_at: v["timestamp"].as_str().unwrap_or_default().to_string(),
                };
                self.agents.insert(id.to_string(), edge);
            }
            Some("completed") => self.agent_gap |= self.agents.remove(id).is_none(),
            Some("interacted") => {}
            _ => self.agent_gap = true,
        }
    }

    /// The direct subagents still running, when this rollout can stand behind the list: read whole,
    /// every activity placed, every accepted spawn matched to a start, and no other work (an exec
    /// answered alive, a call whose answer is unread) that this log would not show the end of.
    /// None is "unknown", never "none".
    pub fn agents(&self) -> Option<Vec<AgentEdge>> {
        let sure = !self.incomplete()
            && !self.agent_gap
            && !self.background
            && self.unanswered.is_empty()
            && self.execs.is_empty()
            && self.spawned as usize <= self.started.len();
        sure.then(|| self.agents.values().cloned().collect())
    }

    /// A root turn has started and not ended.
    pub fn turn_open(&self) -> bool {
        !self.open.is_empty()
    }

    /// Any turn record has been read.
    pub fn turn_seen(&self) -> bool {
        self.turn_seen
    }

    /// The conversation may have started work whose end this log does not record.
    pub fn background_call_seen(&self) -> bool {
        self.background || self.spawned > 0 || !self.unanswered.is_empty()
    }

    /// An exec call is still waiting for its answer: its process may be running past this file.
    pub fn exec_unanswered(&self) -> bool {
        !self.execs.is_empty()
    }

    /// A line is half read, or one the reader could not make sense of: what it holds is not yet
    /// (or never) known, so nothing may be concluded from its absence.
    pub fn incomplete(&self) -> bool {
        !self.pending.is_empty() || self.skipping || self.broken
    }
}

pub(super) fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

/// The first `"key":"value"` at or after `from` in `h`, and where its value ends.
fn field<'a>(h: &'a str, from: usize, key: &str) -> Option<(&'a str, usize)> {
    let pat = format!("\"{key}\":\"");
    let start = from + h[from..].find(&pat)? + pat.len();
    let len = h[start..].find('"')?;
    Some((&h[start..start + len], start + len))
}

/// A tool answer's results: a plain string is one, each `text` item of a content array is one.
fn output_texts(output: &Value) -> Vec<String> {
    match output {
        Value::String(s) => vec![s.clone()],
        Value::Array(items) => items.iter().filter_map(|i| i["text"].as_str().map(String::from)).collect(),
        _ => Vec::new(),
    }
}

/// A spawn_agent answer that parses as a JSON object; plain text and arrays are refusals.
fn spawn_accepted(text: &str) -> bool {
    serde_json::from_str::<Value>(text).is_ok_and(|v| v.is_object())
}

/// An exec answer that says a process still runs, judged per result: Codex's plain header ("Process
/// running with session ID N" before `Output:`, so a finished command's stdout cannot say it), or
/// code mode's JSON objects (a `session_id` and no `exit_code`). A running object whose id an
/// exited object repeats has ended. Both read off 0.174.0.
/// shortcut: an exit object that carries no `session_id` cannot be paired, so its sibling stays running.
fn still_running(results: &[String]) -> bool {
    let (mut running, mut exited) = (Vec::new(), Vec::new());
    for text in results {
        if !text.trim_start().starts_with('{') {
            if text.split("Output:").next().is_some_and(|h| h.contains("Process running with session ID")) {
                return true;
            }
            continue;
        }
        for obj in serde_json::Deserializer::from_str(text).into_iter::<Value>() {
            let Ok(obj) = obj else {
                // shortcut: a line too long to parse reaches here as a cut head, so it is judged as a whole by words.
                if text.contains("Process running with session ID") || (text.contains("\"session_id\":") && !text.contains("\"exit_code\":")) {
                    return true;
                }
                break;
            };
            let id = &obj["session_id"];
            if obj.get("exit_code").is_some() {
                exited.push(id.clone());
            } else if !id.is_null() {
                running.push(id.clone());
            }
        }
    }
    running.iter().any(|id| !exited.contains(id))
}
