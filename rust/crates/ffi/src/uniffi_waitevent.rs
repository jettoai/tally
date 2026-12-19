//! UniFFI surface of the notice classification (claude-state/src/notice.rs) and the wait events
//! (session-send/src/wait_event.rs). Swift reads the files and the clock and hands the readings over;
//! what a notice means, what stands, what changed and why a request closed is decided there.
//! Instants cross as epoch seconds (compared as given) or as the caller's wire spelling (hashed as given).
use claude_state::notice as n;
use tally_session_send::wait_event as we;

#[uniffi::export]
pub fn notice_is_hard(kind: Option<String>) -> bool {
    n::is_hard(kind.as_deref())
}

#[uniffi::export]
pub fn notice_hook_matcher() -> String {
    n::hook_matcher()
}

/// `ignore`, `loginRenewed` or `record`: what the notification hook does with one event.
#[uniffi::export]
pub fn notice_hook_action(kind: Option<String>, event_session: Option<String>, watching: Option<String>) -> String {
    match n::hook_action(kind.as_deref(), event_session.as_deref(), watching.as_deref()) {
        n::HookAction::Ignore => "ignore",
        n::HookAction::LoginRenewed => "loginRenewed",
        n::HookAction::Record => "record",
    }
    .into()
}

#[uniffi::export]
pub fn notice_install_activity(state: String, kind: Option<String>) -> String {
    n::install_activity(&state, kind.as_deref()).into()
}

#[uniffi::export]
pub fn notice_blocks_limit_reset(state: String, kind: Option<String>) -> bool {
    n::blocks_limit_reset(&state, kind.as_deref())
}

#[uniffi::export]
pub fn notice_replaces(standing: Option<String>, incoming: Option<String>) -> bool {
    n::replaces(standing.as_deref(), incoming.as_deref())
}

#[uniffi::export]
pub fn notice_still_open(at: f64, conversation_moved_at: Option<f64>, keyboard_burst_at: Option<f64>) -> bool {
    n::still_open(at, conversation_moved_at, keyboard_burst_at)
}

#[derive(uniffi::Record, Clone)]
pub struct FfiNoticeFacts {
    pub kind: Option<String>,
    pub at: f64,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiRegistryFacts {
    pub is_waiting: bool,
    pub status_updated_at: Option<f64>,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiNoticeStanding {
    pub hard: bool,
    pub open: bool,
    pub restart_hold: bool,
}

#[uniffi::export]
pub fn notice_standing(
    notice: Option<FfiNoticeFacts>, waiting_on_person: bool, registry: Option<FfiRegistryFacts>,
    conversation_moved_at: Option<f64>, keyboard_burst_at: Option<f64>,
) -> FfiNoticeStanding {
    let registry = registry.map(|r| n::RegistryFacts { is_waiting: r.is_waiting, status_updated_at: r.status_updated_at });
    let s = n::standing(
        notice.as_ref().map(|x| (x.kind.as_deref(), x.at)), waiting_on_person, registry.as_ref(),
        conversation_moved_at, keyboard_burst_at,
    );
    FfiNoticeStanding { hard: s.hard, open: s.open, restart_hold: s.restart_hold }
}

#[derive(uniffi::Record, Clone)]
pub struct FfiWaitNotice {
    pub kind: Option<String>,
    pub clock: String,
    pub summary: Option<String>,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiWaitEventFacts {
    pub session_key: String,
    pub notice: Option<FfiWaitNotice>,
    pub waiting: bool,
    pub question: Option<String>,
    pub question_clock: Option<String>,
    pub question_summary: Option<String>,
    pub ask_summary: Option<String>,
    pub permission_tool: Option<String>,
    pub dialog_waiting_for: Option<String>,
    pub confirmed_dialog: bool,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiWaitRequest {
    pub id: String,
    pub kind: String,
    pub confidence: String,
    pub clock: String,
    pub notice_type: Option<String>,
    pub tool: Option<String>,
    pub summary: Option<String>,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiWaitStep {
    pub kind: String,
    pub current: bool,
    pub resolution: Option<String>,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiCodexClose {
    pub standing_tool: Option<String>,
    pub standing_is_question: bool,
    pub open_turn_id: Option<String>,
    pub open_call_id: Option<String>,
    pub question_call_id: Option<String>,
    pub question_reason: Option<String>,
    pub permission_turn_id: Option<String>,
    pub permission_reason: Option<String>,
}

#[uniffi::export]
pub fn wait_request_id(session_key: String, kind: String, notice_type: Option<String>, clock: String) -> String {
    we::request_id(&session_key, &kind, notice_type.as_deref(), &clock)
}

#[uniffi::export]
pub fn wait_idempotency_key(request_id: Option<String>, session_key: String, kind: String, resolution: Option<String>, seq: Option<i64>) -> String {
    we::idempotency_key(request_id.as_deref(), &session_key, &kind, resolution.as_deref(), seq)
}

#[uniffi::export]
pub fn wait_open_request(facts: FfiWaitEventFacts) -> Option<FfiWaitRequest> {
    let f = we::Facts {
        session_key: facts.session_key, waiting: facts.waiting,
        notice: facts.notice.map(|x| we::Notice { kind: x.kind, clock: x.clock, summary: x.summary }),
        question: facts.question, question_clock: facts.question_clock, question_summary: facts.question_summary,
        ask_summary: facts.ask_summary, permission_tool: facts.permission_tool, dialog_waiting_for: facts.dialog_waiting_for, confirmed_dialog: facts.confirmed_dialog,
    };
    we::open_request(&f).map(request)
}

fn request(r: we::Request) -> FfiWaitRequest {
    FfiWaitRequest {
        id: r.id, kind: r.kind.into(), confidence: r.confidence.into(), clock: r.clock,
        notice_type: r.notice_type, tool: r.tool, summary: r.summary,
    }
}

#[derive(uniffi::Record, Clone)]
pub struct FfiWaitSource {
    pub clock: String,
    pub tool: Option<String>,
    pub summary: Option<String>,
    /// A permission's turn ID or a question's call ID.
    pub id: Option<String>,
    /// When the source itself reported (epoch ms): a hook's time, compared in Rust against an OSC dialog's close.
    pub at_ms: Option<i64>,
}

/// The standing Codex request, which source it came from (`permission`, `question`, `startup`) and that source's `id`.
#[derive(uniffi::Record, Clone)]
pub struct FfiCodexOpen {
    pub request: FfiWaitRequest,
    pub source: String,
    pub id: Option<String>,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiWaitStartup {
    pub source: FfiWaitSource,
    pub title: Option<String>,
}

fn source(s: FfiWaitSource) -> we::Source {
    we::Source { clock: s.clock, tool: s.tool, summary: s.summary, id: s.id, at_ms: s.at_ms }
}

/// An approval dialog Codex reported on its terminal: when it was first heard (epoch ms), its number in this window and the launch's nonce.
#[derive(uniffi::Record, Clone)]
pub struct FfiWaitApproval {
    pub since_ms: i64,
    pub ordinal: u32,
    pub nonce: String,
}

#[uniffi::export]
pub fn wait_open_codex_request(
    session_key: String, approval: Option<FfiWaitApproval>, approval_closed_ms: Option<i64>, permission: Option<FfiWaitSource>,
    question: Option<FfiWaitSource>, startup: Option<FfiWaitStartup>,
) -> Option<FfiCodexOpen> {
    let sources = we::CodexSources {
        approval: approval.map(|a| we::approval_source(&a.nonce, a.ordinal, a.since_ms)), approval_closed_ms,
        permission: permission.map(source), question: question.map(source),
        startup: startup.map(|s| (source(s.source), s.title)),
    };
    we::open_codex(&session_key, &sources)
        .map(|o| FfiCodexOpen { request: request(o.request), source: o.source.into(), id: o.id })
}

/// One belief a tick passes through for a dialog edge: the request standing after it (None: none) and the instant it began (epoch ms).
#[derive(uniffi::Record, Clone)]
pub struct FfiWaitApprovalStep {
    pub request: Option<FfiWaitRequest>,
    pub since_ms: i64,
}

#[uniffi::export]
pub fn wait_approval_steps(session_key: String, nonce: String, held_id: Option<String>, edges: Vec<crate::uniffi_codexstate::FfiCodexApproval>) -> Vec<FfiWaitApprovalStep> {
    let edges: Vec<_> = edges.into_iter().map(|e| claude_state::codex::Approval { ordinal: e.ordinal, since_ms: e.since_ms, open: e.open }).collect();
    we::approval_steps(&session_key, &nonce, held_id.as_deref(), &edges)
        .into_iter()
        .map(|(r, since_ms)| FfiWaitApprovalStep { request: r.map(request), since_ms })
        .collect()
}

fn held(r: FfiWaitRequest) -> we::Held {
    we::Held { id: r.id, kind: r.kind, confidence: r.confidence, tool: r.tool, summary: r.summary }
}

#[uniffi::export]
pub fn wait_reconcile(previous: Option<FfiWaitRequest>, current: Option<FfiWaitRequest>, resolution: Option<String>) -> Vec<FfiWaitStep> {
    let (previous, current) = (previous.map(held), current.map(held));
    we::reconcile(previous.as_ref(), current.as_ref(), resolution.as_deref())
        .into_iter()
        .map(|s| FfiWaitStep { kind: s.kind.into(), current: s.current, resolution: s.resolution.map(Into::into) })
        .collect()
}

#[uniffi::export]
pub fn wait_claude_close(open_generation: Option<u64>, generation: u64) -> String {
    we::claude_close(open_generation, generation).into()
}

#[uniffi::export]
pub fn wait_codex_close(close: FfiCodexClose) -> String {
    let pair = |a: Option<String>, b: Option<String>| a.zip(b);
    we::codex_close(&we::CodexClose {
        standing_tool: close.standing_tool, standing_is_question: close.standing_is_question,
        open_turn_id: close.open_turn_id, open_call_id: close.open_call_id,
        question_outcome: pair(close.question_call_id, close.question_reason),
        permission_outcome: pair(close.permission_turn_id, close.permission_reason),
    })
    .into()
}
