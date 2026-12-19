//! Which turn answered one typed request, judged from the provider's own transcript (Claude side;
//! the Codex twin is `codex::turn`). Pure: bytes in, a `TurnVerdict` out. The caller owns the file
//! (identity, offset, truncation, deadline); this owns only the lines.
//!
//! The one rule that holds it together: the end of ANOTHER turn never completes this request. A
//! request is bound to the ONE main-chain prompt after the submit cursor whose text equals what was
//! typed (a second one anywhere up to the snapshot leaves the answer ambiguous), only records whose
//! `parentUuid` chain leads back to that prompt count for it, and the prompt must sit inside the
//! window the supervisor's Return receipt opens (`WaitEvidence`). A close that cannot be traced to
//! the prompt is never taken as its own, whatever else is open.
//!
//! Transcript shapes (read off real transcripts, Claude Code 2.1.3xx, replayed over 7.9k files):
//! - a prompt: `type:user`, not `isMeta`, no `tool_result` block. It starts a turn root; every other
//!   record inherits its parent's root. A `Stop hook feedback:` meta record and a `[Request
//!   interrupted by user...]` marker are continuations of the turn they sit in, not new roots.
//! - `system/stop_hook_summary` is written at every Stop, including one a Stop hook blocked (the model
//!   then continues). `system/turn_duration` is written once, when the Stop hooks let the turn end:
//!   it is the close. A Stop alone never completes a request.
//! - an API failure is an assistant record with `isApiErrorMessage`/`error`/`apiError`; the close follows it.
//! - typed while a turn runs: an `attachment` of type `queued_command` carrying the text, no prompt.

use crate::wait_evidence::{time_refusal, timestamp_ms, WaitEvidence};
use serde::Serialize;
use serde_json::Value;
use std::collections::HashMap;

/// Longest line parsed; a longer one is a gap, not a guess.
const MAX_LINE: usize = 64 << 20;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnState {
    Pending,
    Completed,
    Interrupted,
    Failed,
    /// Received (or could be), but the record cannot prove which turn ended or whether it did.
    Unconfirmed,
    /// The conversation or file the cursor belonged to is gone.
    Invalidated,
}

/// One record that backs a verdict. `offset` is the record's first byte in everything fed so far.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct TurnEvidence {
    pub kind: &'static str,
    pub id: Option<String>,
    pub offset: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct TurnVerdict {
    /// Claude: the prompt's uuid. Codex: the turn id. `None` until the request is seen.
    pub turn_id: Option<String>,
    pub state: TurnState,
    pub reason: Option<&'static str>,
    pub evidence: Vec<TurnEvidence>,
}

impl TurnVerdict {
    pub(crate) fn new(state: TurnState, reason: Option<&'static str>) -> Self {
        Self { turn_id: None, state, reason, evidence: vec![] }
    }
    pub fn invalidated(reason: &'static str) -> Self {
        Self::new(TurnState::Invalidated, Some(reason))
    }
}

/// Splits fed bytes into complete lines at any chunking; a partial line waits for its newline.
#[derive(Default)]
pub(crate) struct Lines {
    pending: Vec<u8>,
    /// Bytes fed so far, and where the line being read began.
    fed: usize,
    line_start: usize,
    skipping: bool,
}

impl Lines {
    /// Whether everything fed so far ends a record: true at the start and after a newline, false
    /// inside a line (partly read, or an oversized one being skipped).
    pub(crate) fn at_record_boundary(&self) -> bool {
        self.fed == self.line_start
    }

    /// Where the line being read began: the end of the last complete record.
    pub(crate) fn record_start(&self) -> usize {
        self.line_start
    }

    /// Calls `each(offset, line)` per complete non-blank line; `None` is a line over `MAX_LINE`.
    pub(crate) fn feed(&mut self, bytes: &[u8], each: &mut dyn FnMut(usize, Option<&[u8]>)) {
        let mut rest = bytes;
        while !rest.is_empty() {
            let (chunk, ended) = match rest.iter().position(|&b| b == b'\n') {
                Some(i) => (&rest[..i], true),
                None => (rest, false),
            };
            rest = if ended { &rest[chunk.len() + 1..] } else { &[] };
            if !self.skipping {
                if self.pending.len() + chunk.len() > MAX_LINE {
                    self.pending.clear();
                    self.skipping = true;
                } else {
                    self.pending.extend_from_slice(chunk);
                }
            }
            self.fed += chunk.len() + usize::from(ended);
            if !ended {
                continue;
            }
            let start = std::mem::replace(&mut self.line_start, self.fed);
            if self.skipping {
                each(start, None);
            } else if !self.pending.iter().all(u8::is_ascii_whitespace) {
                each(start, Some(&self.pending));
            }
            self.skipping = false;
            self.pending.clear();
        }
    }
}

#[derive(Default)]
struct Req {
    idx: u32,
    id: String,
    at: usize,
    /// The prompt's own timestamp (ms), checked against the receipt's Return time.
    ts: Option<i64>,
    assistant: Option<(String, usize)>,
    /// The last text this turn's own assistant records wrote (capped), for `result_text`.
    answer: Option<(String, bool)>,
    feedback: Option<(String, usize)>,
    stop: Option<(String, usize)>,
    /// A close or interrupt marker whose chain could not be followed to this prompt.
    unattributed: bool,
    /// A second prompt of the same text was written after the cursor.
    dup: bool,
    /// Typed while the turn before it was still being kept going by a Stop hook's feedback.
    veto: Option<&'static str>,
    end: Option<(TurnState, &'static str, String, usize)>,
}

#[derive(Default)]
struct St {
    sent: String,
    armed: bool,
    sealed: bool,
    session: Option<String>,
    roots: HashMap<String, u32>,
    next_root: u32,
    /// The root a Stop hook's feedback is keeping going, until it closes, is interrupted, or another
    /// prompt arrives (a stale one must not veto a later request forever).
    feedback_open: Option<u32>,
    req: Option<Req>,
    queued: Option<(String, usize)>,
    evidence: Option<WaitEvidence>,
    unreadable: bool,
    invalid: Option<&'static str>,
}

/// A request the caller typed (`sent`), watched against the transcript as it grows. Feed the file
/// from its start, call `submit` at the cursor (the bytes read when the text was committed), keep
/// feeding, and read `verdict` after each feed. History before the cursor is only used to learn
/// which turns already exist, so a Stop that was written before the cursor can never be this request's.
pub struct ClaudeTurn {
    lines: Lines,
    st: St,
}

impl ClaudeTurn {
    pub fn new(sent: &str) -> Self {
        Self { lines: Lines::default(), st: St { sent: sent.trim().to_string(), ..St::default() } }
    }

    pub fn feed(&mut self, bytes: &[u8]) {
        let Self { lines, st } = self;
        lines.feed(bytes, &mut |at, line| st.line(at, line));
    }

    /// Everything fed so far is before the cursor; everything after is a candidate.
    pub fn submit(&mut self) {
        if !self.lines.at_record_boundary() {
            self.st.invalidate("cursor_not_on_record_boundary");
            return;
        }
        self.st.armed = true;
    }

    /// The caller knows the file was replaced, truncated or its conversation was switched. Ignored
    /// once the answer is sealed.
    pub fn invalidate(&mut self, reason: &'static str) {
        self.st.invalidate(reason);
    }

    /// The receipt the supervisor wrote for this request. Without one nothing is ever `Completed`.
    pub fn set_evidence(&mut self, evidence: WaitEvidence) {
        self.st.evidence = Some(evidence);
    }

    /// The caller has read everything up to its fixed snapshot: later records and later
    /// invalidations no longer change the answer.
    pub fn seal(&mut self) {
        self.st.sealed = true;
    }

    /// An end is held but not sealed: the caller should read to its snapshot, then `seal`.
    pub fn candidate(&self) -> bool {
        !self.settled() && self.st.req.as_ref().is_some_and(|r| r.end.is_some())
    }

    pub fn verdict(&self) -> TurnVerdict {
        self.st.verdict()
    }

    /// What the judged turn answered, only once its verdict is `Completed`.
    pub fn result_text(&self) -> Option<crate::ResultText> {
        let (text, truncated) = self.st.req.as_ref()?.answer.clone().unwrap_or_default();
        (self.st.verdict().state == TurnState::Completed).then_some(crate::ResultText { text, source: "claude_transcript", truncated })
    }

    /// Another prompt was written after this request's own: the window has moved on to a later turn.
    pub fn superseded(&self) -> bool {
        self.st.req.as_ref().is_some_and(|r| self.st.next_root > r.idx + 1)
    }

    /// True once nothing fed later can change the verdict: sealed, invalidated, or ambiguous. A held
    /// end is NOT settled until sealed, because a second prompt of the same text may still follow it.
    pub fn settled(&self) -> bool {
        self.st.sealed || self.st.invalid.is_some() || self.st.refusal().is_some()
    }
}

/// The verdict for a cursor that cannot be a submit point: past the end of `record` (the file
/// shrank) or inside a line (not a record boundary). Shared by both one-shot forms.
pub(crate) fn cursor_refusal(record: &[u8], cursor: usize) -> Option<TurnVerdict> {
    if cursor > record.len() {
        return Some(TurnVerdict::invalidated("cursor_beyond_record"));
    }
    if cursor > 0 && record[cursor - 1] != b'\n' {
        return Some(TurnVerdict::invalidated("cursor_not_on_record_boundary"));
    }
    None
}

/// One-shot form: `record` is the whole snapshot, `cursor` the byte offset of the submit; a bad
/// cursor is invalidated (`cursor_refusal`).
pub fn judge_claude_turn(record: &[u8], cursor: usize, sent: &str, evidence: Option<WaitEvidence>) -> TurnVerdict {
    if let Some(refused) = cursor_refusal(record, cursor) {
        return refused;
    }
    let mut t = ClaudeTurn::new(sent);
    t.feed(&record[..cursor]);
    t.submit();
    t.feed(&record[cursor..]);
    if let Some(e) = evidence {
        t.set_evidence(e);
    }
    t.seal();
    t.verdict()
}

pub(crate) enum Kind {
    Prompt,
    Continuation,
    Feedback,
    Interrupt,
    Assistant,
    ApiError,
    Stop,
    Close,
    Other,
}

pub(crate) fn user_text(v: &Value) -> (Option<String>, bool) {
    match &v["message"]["content"] {
        Value::String(s) => (Some(s.clone()), false),
        Value::Array(blocks) => {
            let tool = blocks.iter().any(|b| b["type"] == "tool_result");
            let text: String = blocks.iter().filter(|b| b["type"] == "text").filter_map(|b| b["text"].as_str()).collect();
            (Some(text), tool)
        }
        _ => (None, false),
    }
}

pub(crate) fn classify(v: &Value) -> (Kind, Option<String>) {
    match v["type"].as_str() {
        Some("user") => {
            let (text, tool) = user_text(v);
            if tool {
                return (Kind::Continuation, None);
            }
            let trimmed = text.as_deref().map(str::trim);
            // A line a person typed carries `promptSource`; the marker Claude writes itself never does.
            if v["promptSource"].is_null() && trimmed.is_some_and(|t| t.starts_with("[Request interrupted by user")) {
                (Kind::Interrupt, None)
            } else if v["isMeta"].as_bool() == Some(true) {
                let feedback = trimmed.is_some_and(|t| t.starts_with("Stop hook feedback"));
                (if feedback { Kind::Feedback } else { Kind::Continuation }, None)
            } else {
                (Kind::Prompt, text)
            }
        }
        Some("assistant") => {
            let failed = v["isApiErrorMessage"].as_bool() == Some(true) || !v["error"].is_null() || !v["apiError"].is_null();
            (if failed { Kind::ApiError } else { Kind::Assistant }, None)
        }
        Some("system") => match v["subtype"].as_str() {
            Some("stop_hook_summary") => (Kind::Stop, None),
            Some("turn_duration") => (Kind::Close, None),
            _ => (Kind::Other, None),
        },
        _ => (Kind::Other, None),
    }
}

impl St {
    fn invalidate(&mut self, reason: &'static str) {
        // A sealed answer keeps itself: what was read up to the snapshot is what was judged.
        if !self.sealed {
            self.invalid.get_or_insert(reason);
        }
    }

    /// Whether this request's end can still be refused or admitted by what is written later. The end
    /// of the request itself does not stop the question: a clear or another conversation after it
    /// leaves it alone, a second prompt of the same text does not.
    fn open(&self) -> bool {
        self.req.as_ref().is_none_or(|r| r.end.is_none())
    }

    fn line(&mut self, at: usize, raw: Option<&[u8]>) {
        let Some(v) = raw.and_then(|b| serde_json::from_slice::<Value>(b).ok()) else {
            self.unreadable |= self.armed;
            return;
        };
        let Some(uuid) = v["uuid"].as_str() else { return };
        if v["isSidechain"].as_bool() == Some(true) {
            return;
        }
        if let Some(sid) = v["sessionId"].as_str() {
            match &self.session {
                Some(s) if s == sid => {}
                // A request that already ended keeps its end when the conversation moves on after it.
                Some(_) if self.armed => {
                    if self.open() {
                        self.invalidate("conversation_changed");
                    }
                }
                _ => self.session = Some(sid.to_string()),
            }
        }
        if self.armed
            && self.open()
            && v["type"] == "system"
            && v["subtype"] == "local_command"
            && v["commandRun"]["command"] == "clear"
        {
            self.invalidate("conversation_cleared");
        }
        // A failed request stays failed: nothing after it, the record that failed it included, counts.
        if self.invalid.is_some() {
            return;
        }
        let (kind, text) = classify(&v);
        let parent = v["parentUuid"].as_str().and_then(|p| self.roots.get(p)).copied();
        if let Kind::Prompt = kind {
            let idx = self.next_root;
            self.next_root += 1;
            self.roots.insert(uuid.to_string(), idx);
            let veto = self.feedback_open.take().map(|_| "typed_during_stop_feedback");
            if self.armed && text.as_deref().map(str::trim) == Some(self.sent.as_str()) {
                match &mut self.req {
                    Some(r) => r.dup = true,
                    None => {
                        self.req = Some(Req { idx, id: uuid.to_string(), at, ts: timestamp_ms(&v), veto, ..Req::default() });
                    }
                }
            }
            return;
        }
        if let Some(root) = parent {
            self.roots.insert(uuid.to_string(), root);
            match kind {
                Kind::Feedback => self.feedback_open = Some(root),
                Kind::Close | Kind::Interrupt if self.feedback_open == Some(root) => self.feedback_open = None,
                _ => {}
            }
        }
        if self.armed && v["attachment"]["type"] == "queued_command" {
            let q = v["attachment"]["prompt"].as_str().map(str::trim);
            if q == Some(self.sent.as_str()) && self.queued.is_none() {
                self.queued = Some((uuid.to_string(), at));
            }
        }
        let Some(r) = self.req.as_mut().filter(|r| r.end.is_none()) else { return };
        let mine = match parent {
            Some(root) => root == r.idx,
            // A close or interrupt whose chain cannot be followed is nobody's: it is never taken as
            // this request's, however few other turns are open.
            None => {
                r.unattributed |= matches!(kind, Kind::Close | Kind::Interrupt);
                false
            }
        };
        if !mine {
            return;
        }
        let id = uuid.to_string();
        match kind {
            Kind::Assistant => {
                if let Some(t) = crate::answer::claude_text(&v) {
                    r.answer = Some(crate::answer::cap(&t));
                }
                r.assistant = Some((id, at));
            }
            Kind::Feedback => {
                r.feedback.get_or_insert((id, at));
            }
            Kind::Stop => r.stop = Some((id, at)),
            Kind::ApiError => r.end = Some((TurnState::Failed, "api_error", id, at)),
            Kind::Interrupt => r.end = Some((TurnState::Interrupted, "user_interrupt", id, at)),
            Kind::Close if r.assistant.is_some() => r.end = Some((TurnState::Completed, "closed", id, at)),
            Kind::Close => r.end = Some((TurnState::Unconfirmed, "close_without_assistant", id, at)),
            Kind::Prompt | Kind::Continuation | Kind::Other => {}
        }
    }

    /// Why the request's turn cannot be attributed to this Return, whatever its records say. Each of
    /// these is permanent: nothing written later undoes it.
    fn refusal(&self) -> Option<&'static str> {
        let r = self.req.as_ref()?;
        if r.dup {
            return Some("same_text_twice");
        }
        if let Some(reason) = r.veto {
            return Some(reason);
        }
        if self.queued.is_some() {
            return Some("queued_same_text");
        }
        self.evidence.as_ref().and_then(|e| time_refusal(r.ts, e))
    }

    fn verdict(&self) -> TurnVerdict {
        let ev = |kind, p: &Option<(String, usize)>| p.as_ref().map(|(id, at)| TurnEvidence { kind, id: Some(id.clone()), offset: *at });
        let Some(r) = &self.req else {
            if let Some(reason) = self.invalid {
                return TurnVerdict::invalidated(reason);
            }
            if let Some((id, at)) = &self.queued {
                let mut v = TurnVerdict::new(TurnState::Unconfirmed, Some("queued_into_running_turn"));
                v.evidence.push(TurnEvidence { kind: "queued_command", id: Some(id.clone()), offset: *at });
                return v;
            }
            return if self.unreadable {
                TurnVerdict::new(TurnState::Unconfirmed, Some("unreadable_record"))
            } else {
                TurnVerdict::new(TurnState::Pending, Some("prompt_not_seen"))
            };
        };
        let mut v = TurnVerdict::new(TurnState::Pending, Some("turn_running"));
        v.turn_id = Some(r.id.clone());
        v.evidence.push(TurnEvidence { kind: "prompt", id: Some(r.id.clone()), offset: r.at });
        v.evidence.extend(ev("assistant", &r.assistant));
        v.evidence.extend(ev("stop_hook_feedback", &r.feedback));
        v.evidence.extend(ev("stop", &r.stop));
        if let Some(reason) = self.invalid {
            v.state = TurnState::Invalidated;
            v.reason = Some(reason);
        } else if let Some(reason) = self.refusal() {
            v.state = TurnState::Unconfirmed;
            v.reason = Some(reason);
        } else if let Some((state, reason, id, at)) = &r.end {
            let kind = match state {
                TurnState::Interrupted => "interrupt",
                TurnState::Failed => "api_error",
                _ => "close",
            };
            v.evidence.push(TurnEvidence { kind, id: Some(id.clone()), offset: *at });
            (v.state, v.reason) = if self.evidence.is_none() {
                (TurnState::Unconfirmed, Some("no_wait_evidence"))
            } else if self.unreadable && *state == TurnState::Completed {
                // A line this reader could not parse may have held the marker that says otherwise.
                (TurnState::Unconfirmed, Some("unreadable_record"))
            } else {
                (*state, Some(*reason))
            };
        } else if self.unreadable {
            v.state = TurnState::Unconfirmed;
            v.reason = Some("unreadable_record");
        } else if r.unattributed {
            v.state = TurnState::Unconfirmed;
            v.reason = Some("close_unattributed");
        }
        v
    }
}
