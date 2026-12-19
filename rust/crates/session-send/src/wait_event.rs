//! Wait events: what a tick believes is standing (`open_request`), what changed since the last tick
//! (`reconcile`), and why a request that stopped standing is closed (`claude_close`, `codex_close`).
//! Lives here because this crate already hashes (`sha2`) and claude-state does not. Swift reads the
//! clock and the files, hands the readings over, and spells the result on the wire; ids and keys are
//! the same bytes the Swift code produced, so a consumer's dedupe survives the move.
use crate::approval::{Adapter, Signal};
use claude_state::notice::{class, Class};
use sha2::{Digest, Sha256};

/// Claude Code's registry name for the structured question dialog.
const QUESTION_DIALOG: &str = "input needed";
const STARTUP_SCREEN: &str = "startup-screen";

fn hex16(input: &str) -> String {
    Sha256::digest(input.as_bytes())[..8].iter().map(|b| format!("{b:02x}")).collect()
}

/// `clock` is the instant spelled as on the wire (millisecond ISO 8601), so the hash sees what a consumer sees.
pub fn request_id(session_key: &str, kind: &str, notice_type: Option<&str>, clock: &str) -> String {
    hex16(&format!("{session_key}|{kind}|{}|{clock}", notice_type.unwrap_or("-")))
}

/// Keyed off the result of an event, never off anything that varies between retries; only a
/// `wait.updated` carries the spool's `seq`, so a second update is not mistaken for the first.
pub fn idempotency_key(request_id: Option<&str>, session_key: &str, kind: &str, resolution: Option<&str>, seq: Option<i64>) -> String {
    let base = format!("{}|{kind}|{}", request_id.unwrap_or(session_key), resolution.unwrap_or("-"));
    hex16(&match seq {
        Some(s) => format!("{base}|{s}"),
        None => base,
    })
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    pub id: String,
    pub kind: &'static str,
    pub confidence: &'static str,
    pub clock: String,
    pub notice_type: Option<String>,
    pub tool: Option<String>,
    pub summary: Option<String>,
}

/// A request the caller held from an earlier tick; only the fields `reconcile` compares matter.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Held {
    pub id: String,
    pub kind: String,
    pub confidence: String,
    pub tool: Option<String>,
    pub summary: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct Notice {
    pub kind: Option<String>,
    pub clock: String,
    pub summary: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct Facts {
    pub session_key: String,
    pub notice: Option<Notice>,
    pub waiting: bool,
    /// A transcript question and when it began, as the caller's clock string.
    pub question: Option<String>,
    pub question_clock: Option<String>,
    pub question_summary: Option<String>,
    pub ask_summary: Option<String>,
    pub permission_tool: Option<String>,
    pub dialog_waiting_for: Option<String>,
    /// The judge confirmed a dialog and the notice only lends its instant and sentence (its own type
    /// is not read): the dialog is a permission, and while the registry names one, no transcript question counts.
    pub confirmed_dialog: bool,
}

fn build(key: &str, kind: &'static str, confidence: &'static str, id_kind: &str, id_type: Option<&str>, clock: &str) -> Request {
    Request { id: request_id(key, id_kind, id_type, clock), kind, confidence, clock: clock.into(), notice_type: None, tool: None, summary: None }
}

/// The Claude request this tick believes is standing, or None: a transcript question outranks any notice.
pub fn open_request(f: &Facts) -> Option<Request> {
    let confirmed = Adapter::Claude.confidence(Signal::ClaudeNotice);
    let registry_dialog = f.confirmed_dialog && f.dialog_waiting_for.is_some();
    if let (Some(q), Some(clock), false) = (&f.question, &f.question_clock, registry_dialog) {
        return Some(Request { tool: Some(q.clone()), summary: f.question_summary.clone(), ..build(&f.session_key, "question", confirmed, "question", None, clock) });
    }
    let mut n = f.notice.clone().filter(|_| f.waiting)?;
    if f.confirmed_dialog {
        n.kind = Some("permission_prompt".into());
    }
    let kind = n.kind.as_deref();
    let from_notice = |k: &'static str, tool: Option<String>| Request {
        notice_type: n.kind.clone(), tool, summary: n.summary.clone(), ..build(&f.session_key, k, confirmed, k, kind, &n.clock)
    };
    // A structured question is keyed as the permission it would otherwise be: a registry read a tick
    // late upgrades the same wait (`wait.updated`) instead of superseding it.
    if kind == Some("permission_prompt") && f.dialog_waiting_for.as_deref() == Some(QUESTION_DIALOG) {
        let mut r = from_notice("question", Some("AskUserQuestion".into()));
        r.summary = f.ask_summary.clone();
        r.id = request_id(&f.session_key, "permission", kind, &n.clock);
        return Some(r);
    }
    match kind.and_then(class) {
        Some(Class::Permission) => Some(from_notice("permission", f.permission_tool.clone())),
        Some(Class::Question) => Some(from_notice("question", None)),
        // `idle_prompt` says the floor is free, which a finished turn and an idle window both produce.
        _ => None,
    }
}

/// One thing Codex reported standing: when it began (wire spelling), the tool it names, a sentence,
/// and the id a later outcome is matched against (a permission's turn, a question's call).
#[derive(Clone, Debug, Default)]
pub struct Source {
    pub clock: String,
    pub tool: Option<String>,
    pub summary: Option<String>,
    pub id: Option<String>,
    /// When the source itself reported (epoch ms), for a hook compared against an OSC dialog's close.
    pub at_ms: Option<i64>,
}

/// Approval dialog number `ordinal` of the launch `nonce`, first heard at `since_ms` (epoch ms); the wire clock is spelled here.
pub fn approval_source(nonce: &str, ordinal: u32, since_ms: i64) -> Source {
    Source { clock: crate::tasks::iso8601(since_ms as f64 / 1000.0), id: Some(format!("osc/{nonce}/{ordinal}")), ..Source::default() }
}

/// What a tick believes stands after each dialog edge Codex's terminal reported, in order, with the
/// instant (epoch ms) the request began. `held` is the id standing before the first edge. An open
/// replaces what stood; a close counts only for the dialog standing (any other is dropped); a request
/// that opened and closed in the same read still yields both steps.
pub fn approval_steps(key: &str, nonce: &str, held: Option<&str>, edges: &[claude_state::codex::Approval]) -> Vec<(Option<Request>, i64)> {
    let mut standing = held.map(str::to_string);
    let mut steps = vec![];
    for e in edges {
        let src = CodexSources { approval: Some(approval_source(nonce, e.ordinal, e.since_ms)), ..CodexSources::default() };
        let request = open_codex(key, &src).expect("an approval source always opens").request;
        if e.open {
            standing = Some(request.id.clone());
            steps.push((Some(request), e.since_ms));
        } else if standing.as_deref() == Some(&request.id) {
            standing = None;
            steps.push((None, e.since_ms));
        }
    }
    steps
}

#[derive(Clone, Debug, Default)]
pub struct CodexSources {
    /// An approval dialog Codex itself reported on its terminal (OSC): the only source that is `confirmed`.
    /// Its `id` is `osc/<launch nonce>/<ordinal>`, so two dialogs never share an id.
    pub approval: Option<Source>,
    /// When the last OSC dialog closed (epoch ms): a hook at or before it was that dialog's own and counts for nothing.
    pub approval_closed_ms: Option<i64>,
    pub permission: Option<Source>,
    pub question: Option<Source>,
    /// A launch stuck before its prompt, with the screen's own title.
    pub startup: Option<(Source, Option<String>)>,
}

/// The request this tick believes is standing and the source it came from (`permission`, `question`
/// or `startup`), with that source's own id, so the caller can recover its instant and what a later
/// outcome must match without comparing clocks (two sources may begin in the same millisecond).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CodexOpen {
    pub request: Request,
    pub source: &'static str,
    pub id: Option<String>,
}

/// A native dialog outranks the tentative hook, question and startup signals.
pub fn open_codex(key: &str, s: &CodexSources) -> Option<CodexOpen> {
    let from = |src: &Source, source: &'static str, kind: &'static str, tool: Option<String>, id_type: Option<&str>| CodexOpen {
        request: Request { tool, summary: src.summary.clone(), ..build(key, kind,
            Adapter::Codex.confidence(if source == "permission" { Signal::Hook } else { Signal::Unverified }),
            kind, id_type, &src.clock) },
        source,
        id: src.id.clone(),
    };
    if let Some(a) = &s.approval {
        // The id's type is the dialog's own tag, so a hook's request for the same prompt is another request that this one supersedes.
        let request = build(key, "permission", Adapter::Codex.confidence(Signal::CodexOsc), "permission", a.id.as_deref(), &a.clock);
        return Some(CodexOpen { request, source: "approval", id: a.id.clone() });
    }
    let stale = |p: &Source| p.at_ms.zip(s.approval_closed_ms).is_some_and(|(at, closed)| at <= closed);
    if let Some(p) = s.permission.as_ref().filter(|p| !stale(p)) {
        return Some(from(p, "permission", "permission", p.tool.clone(), None));
    }
    if let Some(q) = &s.question {
        return Some(from(q, "question", "question", q.tool.clone(), None));
    }
    // One request per screen: every screen of a launch shares its start, so the title is the id's type.
    s.startup.as_ref().map(|(src, title)| from(src, "startup", "unknown", Some(STARTUP_SCREEN.into()), title.as_deref()))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Step {
    pub kind: &'static str,
    /// The event is about the current request (else the previous one).
    pub current: bool,
    pub resolution: Option<&'static str>,
}

fn known(resolution: Option<&str>) -> &'static str {
    ["answered", "denied", "superseded", "session-ended"].into_iter().find(|r| Some(*r) == resolution).unwrap_or("unknown")
}

/// The events between the belief the last tick published and this one. `resolution` explains a
/// request going away; a caller that forgot it gets `unknown`, never an invented answer.
pub fn reconcile(previous: Option<&Held>, current: Option<&Held>, resolution: Option<&str>) -> Vec<Step> {
    let step = |kind, current, resolution| Step { kind, current, resolution };
    match (previous, current) {
        (None, None) => vec![],
        (None, Some(_)) => vec![step("wait.opened", true, None)],
        (Some(_), None) => vec![step("wait.resolved", false, Some(known(resolution)))],
        (Some(p), Some(c)) if p.id == c.id => {
            let changed = (&p.kind, &p.confidence, &p.tool, &p.summary) != (&c.kind, &c.confidence, &c.tool, &c.summary);
            if changed { vec![step("wait.updated", true, None)] } else { vec![] }
        }
        // Two different requests back to back: the old one's true outcome is unknowable.
        (Some(_), Some(_)) => vec![step("wait.resolved", false, Some("superseded")), step("wait.opened", true, None)],
    }
}

/// A Claude request that goes away was answered (only a person closes a dialog), unless its window was
/// replaced meanwhile. A request recovered from a seed has no generation: same supervisor, same child.
pub fn claude_close(open_generation: Option<u64>, generation: u64) -> &'static str {
    if open_generation.is_none_or(|g| g == generation) { "answered" } else { "unknown" }
}

#[derive(Clone, Debug, Default)]
pub struct CodexClose {
    pub standing_tool: Option<String>,
    pub standing_is_question: bool,
    pub open_turn_id: Option<String>,
    pub open_call_id: Option<String>,
    /// (call id, reason) of the last question outcome the rollout reported.
    pub question_outcome: Option<(String, String)>,
    /// (turn id, reason) of the last permission outcome.
    pub permission_outcome: Option<(String, String)>,
}

/// Why a Codex request is gone. Only a question's own output landing says a person answered; a
/// transcript replaced or truncated ends the session; everything else is the turn moving on.
pub fn codex_close(c: &CodexClose) -> &'static str {
    if c.standing_tool.as_deref() == Some(STARTUP_SCREEN) {
        return "unknown";
    }
    if c.standing_is_question {
        return match &c.question_outcome {
            Some((call, reason)) if Some(call) == c.open_call_id.as_ref() => match reason.as_str() {
                "answered" => "answered",
                "invalidated" => "session-ended",
                _ => "unknown",
            },
            _ => "unknown",
        };
    }
    match &c.permission_outcome {
        Some((turn, reason)) if Some(turn) == c.open_turn_id.as_ref() && reason == "invalidated" => "session-ended",
        _ => "unknown",
    }
}

#[cfg(test)]
#[path = "wait_event_tests.rs"]
mod tests;
