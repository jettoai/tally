//! Which Codex turn answered one typed request, judged from the rollout (Claude twin: `crate::turn`).
//!
//! Codex names its turns. The request binds to the ONE `item_completed(UserMessage)` after the submit
//! cursor whose text equals what was typed (a second one, legacy or modern, anywhere up to the
//! snapshot leaves the answer ambiguous); that record's `turn_id` is the turn, it must be the turn the
//! supervisor's receipt names and stamped inside the receipt's window (`WaitEvidence`), and only a
//! `task_complete` / `turn_aborted` carrying the SAME id ends it. Shapes (Codex 0.174.0 rollouts):
//! - `task_started{turn_id}` then `item_completed{turn_id, item:{type:UserMessage, content:[{text}]}}`
//!   for a fresh turn. A UserMessage whose turn was already open at the cursor is a steer: the text
//!   reached a turn that was running, so the end of that turn says nothing about this request.
//! - `task_complete` with an `error` object is a failed turn; `turn_aborted` is an interrupted one.
//! - turns are matched by `turn_id` alone: a spawned agent's turns carry other ids (and a thread id
//!   other than the file's), and `root_turn_id` names a parent thread's turn in an agent's own rollout.
//! - older builds write `user_message{message}` with no turn id: received, never attributable.

use super::rollout::contains;
use crate::turn::{cursor_refusal, Lines, TurnEvidence, TurnState, TurnVerdict};
use crate::wait_evidence::{time_refusal, timestamp_ms, WaitEvidence};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

enum Match {
    Bound,
    Steer,
    /// The turn had already ended (or started and ended) before the cursor.
    NotNew,
    /// A legacy `user_message`, or an item with no turn id.
    NoTurnId,
}

struct Bind {
    how: Match,
    turn: Option<String>,
    at: usize,
    ts: Option<i64>,
}

#[derive(Default)]
struct St {
    sent: String,
    armed: bool,
    sealed: bool,
    session: Option<String>,
    open: BTreeSet<String>,
    /// Every root turn a record named before the cursor.
    seen_before: BTreeSet<String>,
    open_at_cursor: BTreeSet<String>,
    started_after: BTreeMap<String, usize>,
    ended_after: BTreeMap<String, (TurnState, &'static str, usize)>,
    /// `last_agent_message` of the first end each turn wrote (capped), taken from that same record.
    answers: BTreeMap<String, (String, bool)>,
    /// A turn wrote two ends that disagree.
    conflict: bool,
    bind: Option<Bind>,
    /// How many prompts of the typed text were written after the cursor (legacy ones included).
    matches: u32,
    evidence: Option<WaitEvidence>,
    unreadable: bool,
    invalid: Option<&'static str>,
}

/// Same shape as `ClaudeTurn`: feed the rollout from its start, `submit` at the cursor, read `verdict`.
pub struct CodexTurn {
    lines: Lines,
    st: St,
}

impl CodexTurn {
    pub fn new(sent: &str) -> Self {
        Self { lines: Lines::default(), st: St { sent: sent.trim().to_string(), ..St::default() } }
    }

    pub fn feed(&mut self, bytes: &[u8]) {
        let Self { lines, st } = self;
        lines.feed(bytes, &mut |at, line| st.line(at, line));
    }

    pub fn submit(&mut self) {
        if !self.lines.at_record_boundary() {
            self.st.invalidate("cursor_not_on_record_boundary");
            return;
        }
        self.st.armed = true;
        self.st.open_at_cursor = self.st.open.clone();
    }

    pub fn invalidate(&mut self, reason: &'static str) {
        self.st.invalidate(reason);
    }

    /// The receipt the supervisor wrote for this request. Without one nothing is ever `Completed`.
    pub fn set_evidence(&mut self, evidence: WaitEvidence) {
        self.st.evidence = Some(evidence);
    }

    /// The caller has read everything up to its fixed snapshot: later records and invalidations no
    /// longer change the answer.
    pub fn seal(&mut self) {
        self.st.sealed = true;
    }

    /// The bound turn has an end that is held but not sealed: read to the snapshot, then `seal`.
    pub fn candidate(&self) -> bool {
        !self.st.settled() && self.st.end().is_some()
    }

    /// What the bound turn's own `task_complete` said, only once its verdict is `Completed`.
    pub fn result_text(&self) -> Option<crate::ResultText> {
        let turn = self.st.bind.as_ref()?.turn.as_ref()?;
        let (text, truncated) = self.st.answers.get(turn).cloned().unwrap_or_default();
        (self.st.verdict().state == TurnState::Completed).then_some(crate::ResultText { text, source: "codex_rollout", truncated })
    }

    pub fn verdict(&self) -> TurnVerdict {
        self.st.verdict()
    }

    /// True once nothing fed later can change the verdict. A held end is NOT settled until sealed:
    /// a second prompt of the same text may still follow it.
    pub fn settled(&self) -> bool {
        self.st.settled()
    }
}

pub fn judge_codex_turn(record: &[u8], cursor: usize, sent: &str, evidence: Option<WaitEvidence>) -> TurnVerdict {
    if let Some(refused) = cursor_refusal(record, cursor) {
        return refused;
    }
    let mut t = CodexTurn::new(sent);
    t.feed(&record[..cursor]);
    t.submit();
    t.feed(&record[cursor..]);
    if let Some(e) = evidence {
        t.set_evidence(e);
    }
    t.seal();
    t.verdict()
}

/// How a turn ended, from its terminal record: `turn_aborted` is an interruption, a `task_complete`
/// carrying an `error` object is a failure. The one rule both the `--wait` judge and the window's
/// turn count read (`rollout::Rollout::root_turn_ends`).
pub(super) fn terminal_outcome(kind: &str, error_is_null: bool) -> (TurnState, &'static str) {
    match (kind, error_is_null) {
        ("turn_aborted", _) => (TurnState::Interrupted, "turn_aborted"),
        (_, false) => (TurnState::Failed, "task_error"),
        _ => (TurnState::Completed, "task_complete"),
    }
}

fn item_text(p: &Value) -> Option<String> {
    let parts = p["item"]["content"].as_array()?;
    Some(parts.iter().filter(|c| c["type"] == "text").filter_map(|c| c["text"].as_str()).collect::<String>())
}

impl St {
    /// Nothing fed later changes the verdict: sealed, failed, ambiguous (two prompts of the text), a
    /// prompt that is not this request's to wait on (a steer, an old turn, no turn id), or a receipt
    /// that does not fit it.
    fn settled(&self) -> bool {
        self.sealed
            || self.invalid.is_some()
            || self.conflict
            || self.matches > 1
            || self.bind.as_ref().is_some_and(|b| !matches!(b.how, Match::Bound))
            || self.refusal().is_some()
    }

    fn invalidate(&mut self, reason: &'static str) {
        // A settled request keeps its verdict.
        if !self.settled() {
            self.invalid = Some(reason);
        }
    }

    /// Why the bound prompt cannot be attributed to the supervisor's Return, from the receipt.
    fn refusal(&self) -> Option<&'static str> {
        let (e, b) = (self.evidence.as_ref()?, self.bind.as_ref()?);
        if !matches!(b.how, Match::Bound) {
            return None;
        }
        if e.turn_id.is_none() || e.turn_id != b.turn {
            return Some("turn_id_mismatch");
        }
        time_refusal(b.ts, e)
    }

    fn line(&mut self, at: usize, raw: Option<&[u8]>) {
        // A sealed or failed request stays as it is. A prompt that is not this request's (a steer, a
        // legacy line) is still read on, so a second prompt of the text is counted.
        if self.sealed || self.invalid.is_some() {
            return;
        }
        // A line too big to hold cannot be skipped by its words: it is read as unreadable.
        if raw.is_some_and(|l| !contains(l, b"event_msg") && !contains(l, b"session_meta")) {
            return;
        }
        let Some(v) = raw.and_then(|b| serde_json::from_slice::<Value>(b).ok()) else {
            self.unreadable |= self.armed;
            return;
        };
        let p = &v["payload"];
        match (v["type"].as_str(), p["type"].as_str()) {
            (Some("session_meta"), _) => {
                if self.armed {
                    // A request that already ended keeps its end when the file is replaced after it.
                    if self.end().is_none() {
                        self.invalidate("session_replaced");
                    }
                } else {
                    self.session = p["id"].as_str().map(str::to_string);
                }
            }
            (Some("event_msg"), Some("task_started")) => {
                let Some(turn) = p["turn_id"].as_str() else { return };
                if self.armed {
                    self.started_after.entry(turn.to_string()).or_insert(at);
                } else {
                    self.seen_before.insert(turn.to_string());
                }
                self.open.insert(turn.to_string());
            }
            (Some("event_msg"), Some(kind @ ("task_complete" | "turn_aborted"))) => {
                let Some(turn) = p["turn_id"].as_str() else { return };
                self.open.remove(turn);
                if !self.armed {
                    self.seen_before.insert(turn.to_string());
                    return;
                }
                let (state, reason) = terminal_outcome(kind, p["error"].is_null());
                let ended = (state, reason, at);
                match self.ended_after.get(turn) {
                    // Two ends for one turn that disagree cannot say how it ended; the first is the candidate.
                    Some(first) => self.conflict |= first.0 != ended.0,
                    None => {
                        self.answers.insert(turn.to_string(), crate::answer::cap(p["last_agent_message"].as_str().unwrap_or("")));
                        self.ended_after.insert(turn.to_string(), ended);
                    }
                }
            }
            (Some("event_msg"), Some("user_message")) if self.armed => {
                if p["message"].as_str().map(str::trim) == Some(self.sent.as_str()) {
                    self.matches += 1;
                    self.bind.get_or_insert(Bind { how: Match::NoTurnId, turn: None, at, ts: None });
                }
            }
            (Some("event_msg"), Some("item_completed")) if self.armed && p["item"]["type"] == "UserMessage" => {
                // A child thread's own prompts share the file's turn ids but not its thread id.
                let foreign = matches!((&self.session, p["thread_id"].as_str()), (Some(s), Some(t)) if s != t);
                if foreign || item_text(p).as_deref().map(str::trim) != Some(self.sent.as_str()) {
                    return;
                }
                self.matches += 1;
                if self.bind.is_some() {
                    return;
                }
                let ts = timestamp_ms(&v);
                let Some(turn) = p["turn_id"].as_str() else {
                    self.bind = Some(Bind { how: Match::NoTurnId, turn: None, at, ts });
                    return;
                };
                let how = if self.open_at_cursor.contains(turn) {
                    Match::Steer
                } else if self.seen_before.contains(turn) {
                    Match::NotNew
                } else {
                    Match::Bound
                };
                self.bind = Some(Bind { how, turn: Some(turn.to_string()), at, ts });
            }
            _ => {}
        }
    }

    /// The bound turn's own end, if the rollout already holds it. Read at judgement time: the first
    /// end a turn wrote is the candidate, and a missing start makes it unconfirmed.
    fn end(&self) -> Option<(TurnState, &'static str, usize)> {
        let Some(Bind { how: Match::Bound, turn: Some(turn), .. }) = &self.bind else { return None };
        let &(state, reason, at) = self.ended_after.get(turn)?;
        Some(if self.started_after.contains_key(turn) { (state, reason, at) } else { (TurnState::Unconfirmed, "turn_start_missing", at) })
    }

    fn verdict(&self) -> TurnVerdict {
        let mut v = TurnVerdict::new(TurnState::Pending, Some("prompt_not_seen"));
        if let Some(b) = &self.bind {
            v.turn_id = b.turn.clone();
            v.evidence.push(TurnEvidence { kind: "user_message", id: b.turn.clone(), offset: b.at });
            let (state, reason) = match b.how {
                Match::Bound => (TurnState::Pending, "turn_running"),
                Match::Steer => (TurnState::Unconfirmed, "steer"),
                Match::NotNew => (TurnState::Unconfirmed, "turn_not_new"),
                Match::NoTurnId => (TurnState::Unconfirmed, "no_turn_id"),
            };
            v.state = state;
            v.reason = Some(reason);
            if let Some(&at) = b.turn.as_ref().and_then(|t| self.started_after.get(t)) {
                v.evidence.push(TurnEvidence { kind: "task_started", id: b.turn.clone(), offset: at });
            }
        }
        let held = self.end();
        if let Some((state, _, at)) = held {
            let kind = match state {
                TurnState::Completed => "task_complete",
                TurnState::Interrupted => "turn_aborted",
                TurnState::Failed => "task_complete_error",
                _ => "task_end",
            };
            v.evidence.push(TurnEvidence { kind, id: v.turn_id.clone(), offset: at });
        }
        if let Some(reason) = self.invalid {
            v.state = TurnState::Invalidated;
            v.reason = Some(reason);
        } else if self.matches > 1 {
            (v.state, v.reason) = (TurnState::Unconfirmed, Some("same_text_twice"));
        } else if self.conflict && self.bind.is_some() {
            (v.state, v.reason) = (TurnState::Unconfirmed, Some("conflicting_end"));
        } else if let Some(reason) = self.refusal() {
            (v.state, v.reason) = (TurnState::Unconfirmed, Some(reason));
        } else if let Some((state, reason, _)) = held {
            (v.state, v.reason) = if self.evidence.is_none() {
                (TurnState::Unconfirmed, Some("no_wait_evidence"))
            } else if self.unreadable && state == TurnState::Completed {
                (TurnState::Unconfirmed, Some("unreadable_record"))
            } else {
                (state, Some(reason))
            };
        } else if self.unreadable {
            v.state = TurnState::Unconfirmed;
            v.reason = Some("unreadable_record");
        }
        v
    }
}
