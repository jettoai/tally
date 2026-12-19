//! UniFFI surface of `session-send::resolve` and `label`: the one window a selector names, chosen once. Split
//! from uniffi_sessionsend.rs, which keeps the roster rows, the pin and the result documents.
use crate::uniffi_sendpreflight::FfiSendRefusal;
use crate::uniffi_sessionsend::{rows, FfiMatchKind, FfiSendCandidate, FfiSendPin, FfiSendTarget};
use tally_session_send as ss;

/// The one window `send_resolve_*` chose. Swift holds it and reads every fact about the window off it
/// (address, supervisor, pin, conversation); nothing looks the window up again.
#[derive(uniffi::Object)]
pub struct FfiResolvedWindow(ss::resolve::ResolvedWindow);

#[uniffi::export]
impl FfiResolvedWindow {
    pub fn supervisor_pid(&self) -> u32 {
        self.0.supervisor_key().pid
    }

    pub fn supervisor_start(&self) -> String {
        self.0.supervisor_key().start
    }

    pub fn conversation_id(&self) -> Option<String> {
        self.0.conversation_id().map(str::to_string)
    }

    /// The window as the `--json` document reports its target.
    pub fn target(&self) -> FfiSendTarget {
        let t = self.0.target_info();
        FfiSendTarget { address: t.address, provider: t.provider, binding_id: t.binding_id, listed: None }
    }

    /// The window as a dry run reports it: its name, address and whether it is the caller's own window,
    /// read from the same roster the window was chosen from (so the values are `tally session list --json`'s).
    pub fn listed_target(&self, candidates: Vec<FfiSendCandidate>, self_supervisor: Option<u32>) -> FfiSendTarget {
        let Some(view) = ss::listing::window_view(&rows(candidates), self.0.row(), self_supervisor) else {
            return self.target();
        };
        FfiSendTarget {
            address: view.address,
            listed: Some(crate::uniffi_sessionsend::FfiListedWindow { label: view.label, is_self: view.is_self }),
            ..self.target()
        }
    }

    /// The pin for this very binding (nil when the supervisor never claimed pinned requests).
    pub fn pin(&self, now_ms: i64, life_ms: i64) -> Option<FfiSendPin> {
        self.0.pin(now_ms, life_ms).map(Into::into)
    }
}

/// The verb a refusal is worded for: `tally type` queues a line, `tally message` writes a native frame.
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiSendSurface {
    Type,
    Message,
}

impl From<FfiSendSurface> for ss::refusal::Surface {
    fn from(s: FfiSendSurface) -> Self {
        match s {
            FfiSendSurface::Type => ss::refusal::Surface::Type,
            FfiSendSurface::Message => ss::refusal::Surface::Message,
        }
    }
}

/// The one window a send is addressed to, or why none was chosen: exactly one of the two.
#[derive(uniffi::Enum)]
pub enum FfiResolveAnswer {
    Window {
        window: std::sync::Arc<FfiResolvedWindow>,
    },
    /// Worded for the verb (kind, exit code, sentence), with the roster rows it lists (`refusal::lists_rows`): the
    /// match's own, or none for a directory that named nothing.
    Refused { refusal: FfiSendRefusal, listed: Vec<u32> },
}

/// The question every `send_resolve_*` asks: how it was written, for which verb, and what to say.
struct Ask<'a> {
    subject: ss::refusal::Subject<'a>,
    surface: FfiSendSurface,
    acting: Option<String>,
}

fn resolved(
    candidates: Vec<FfiSendCandidate>,
    selector: ss::resolve::Selector,
    provider: Option<String>,
    observe: bool,
    state_dir: String,
    ask: Ask,
) -> FfiResolveAnswer {
    use ss::resolve::{Op, ResolveRefusal};
    let op = if observe { Op::Observe } else { Op::Send };
    let rows = rows(candidates);
    let r = match ss::resolve::resolve(&rows, selector, provider.as_deref(), op, state_dir.as_ref()) {
        Ok(w) => return FfiResolveAnswer::Window { window: std::sync::Arc::new(FfiResolvedWindow(w)) },
        Err(r) => r,
    };
    let said = ss::refusal::from_resolve(&r, ask.subject, ask.surface.into(), provider.as_deref(), !observe, ask.acting.as_deref(), &rows);
    let indices: Vec<u32> = match r {
        ResolveRefusal::NoMatch(o) => o.indices.into_iter().map(|i| i as u32).collect(),
        ResolveRefusal::Stale(_, row) | ResolveRefusal::Unsupported(row) => vec![row as u32],
    };
    let listed = if ss::refusal::lists_rows(ask.subject, said.kind) { indices } else { vec![] };
    FfiResolveAnswer::Refused { refusal: said.into(), listed }
}

/// Resolve `--target <text>`: the one window it names, a window name (`checkout/provider[#suffix]`) or a
/// short address (`resolve::named_selector` says which), checked against its sidecar. `observe` is for
/// attach/read/wait-text, which need no pin and may look at a sleeping window.
#[uniffi::export]
pub fn send_resolve_named_target(
    candidates: Vec<FfiSendCandidate>,
    text: String,
    provider: Option<String>,
    observe: bool,
    state_dir: String,
    surface: FfiSendSurface,
    acting: Option<String>,
) -> FfiResolveAnswer {
    use ss::resolve::Selector;
    let selector = ss::resolve::named_selector(&text);
    let subject = match selector {
        Selector::Label(_) => ss::refusal::Subject::Label(&text),
        _ => ss::refusal::Subject::Address(&text),
    };
    resolved(candidates, selector, provider, observe, state_dir, Ask { subject, surface, acting })
}

/// Resolve `--project`: the one live window launched in `directory`, checked against its sidecar.
#[uniffi::export]
pub fn send_resolve_directory(
    candidates: Vec<FfiSendCandidate>,
    directory: String,
    provider: Option<String>,
    state_dir: String,
    surface: FfiSendSurface,
    acting: Option<String>,
) -> FfiResolveAnswer {
    let ask = Ask { subject: ss::refusal::Subject::Directory(&directory), surface, acting };
    resolved(candidates, ss::resolve::Selector::Directory(&directory), provider, false, state_dir, ask)
}

/// Resolve `--session` or the session this process descends from: the window whose supervisor is
/// `supervisor_pid`, checked against its sidecar. The pid is the supervisor Swift already worked out
/// (a numeric pid, leading zeros, a monitoring-only supervisor and the trusted ancestor are its rules).
#[uniffi::export]
pub fn send_resolve_session(
    candidates: Vec<FfiSendCandidate>,
    supervisor_pid: u32,
    provider: Option<String>,
    state_dir: String,
    surface: FfiSendSurface,
    acting: Option<String>,
) -> FfiResolveAnswer {
    let key = supervisor_pid.to_string();
    let ask = Ask { subject: ss::refusal::Subject::Session(&key), surface, acting };
    resolved(candidates, ss::resolve::Selector::Session(supervisor_pid), provider, false, state_dir, ask)
}

fn match_kind(kind: FfiMatchKind) -> ss::resolve::Kind {
    use ss::resolve::Kind;
    match kind {
        FfiMatchKind::One => Kind::One,
        FfiMatchKind::NotFound => Kind::NotFound,
        FfiMatchKind::NoneOfProvider => Kind::NoneOfProvider,
        FfiMatchKind::Unaddressable => Kind::Unaddressable,
        FfiMatchKind::Ambiguous => Kind::Ambiguous,
        FfiMatchKind::Asleep => Kind::Asleep,
        FfiMatchKind::ProviderMismatch => Kind::ProviderMismatch,
    }
}

/// The window found is the other provider's, as the refusal a send ends with (kind, exit code and sentence); nil when it is not.
#[uniffi::export]
pub fn send_provider_mismatch_refusal(surface: FfiSendSurface, selector: String, found: String, wanted: String) -> Option<FfiSendRefusal> {
    ss::refusal::provider_mismatch_refusal(surface.into(), &selector, &found, &wanted).map(Into::into)
}

/// Why a checkout named no window, for an outcome the caller already holds (`send_match_directory`).
#[uniffi::export]
pub fn send_directory_refusal(
    candidates: Vec<FfiSendCandidate>,
    directory: String,
    provider: Option<String>,
    kind: FfiMatchKind,
    indices: Vec<u32>,
    surface: FfiSendSurface,
) -> FfiSendRefusal {
    let outcome = ss::resolve::Outcome { kind: match_kind(kind), indices: indices.into_iter().map(|i| i as usize).collect() };
    ss::refusal::from_outcome(ss::refusal::Subject::Directory(&directory), surface.into(), provider.as_deref(), &rows(candidates), &outcome)
        .into()
}

/// A `--target` value that is neither an address nor a name, found before the roster is read.
#[uniffi::export]
pub fn send_target_problem(value: String) -> Option<FfiSendRefusal> {
    ss::refusal::target_problem(&value).map(Into::into)
}

#[uniffi::export]
pub fn send_project_needs_directory(surface: FfiSendSurface) -> FfiSendRefusal {
    ss::refusal::project_needs_directory(surface.into()).into()
}

#[uniffi::export]
pub fn send_sleeping_refusal() -> String {
    ss::refusal::SLEEPING_REFUSAL.to_string()
}

/// What a bare `--project <name>` named: the one directory ending in it, or why not (none or several)
/// with the roster rows the refusal lists.
#[derive(uniffi::Enum)]
pub enum FfiProjectDirectory {
    Directory { path: String },
    Refused { refusal: FfiSendRefusal, indices: Vec<u32> },
}

#[uniffi::export]
pub fn send_project_directory(candidates: Vec<FfiSendCandidate>, name: String, surface: FfiSendSurface) -> FfiProjectDirectory {
    use ss::resolve::ProjectDirectory;
    match ss::resolve::project_directory(&rows(candidates), &name, surface.into()) {
        ProjectDirectory::Directory(path) => FfiProjectDirectory::Directory { path },
        ProjectDirectory::Refused { refusal, indices } => {
            FfiProjectDirectory::Refused { refusal: refusal.into(), indices: indices.into_iter().map(|i| i as u32).collect() }
        }
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiSessionSelector {
    NotRunning,
    NotSupervised,
    NotMarked,
    Several,
}

/// Why `--session <pid>` (or the caller's own descent) named no supervisor.
#[uniffi::export]
pub fn send_session_selector_refusal(selector: FfiSessionSelector, pid: String, pids: Vec<String>) -> String {
    use ss::refusal::SessionSelector;
    let case = match selector {
        FfiSessionSelector::NotRunning => SessionSelector::NotRunning,
        FfiSessionSelector::NotSupervised => SessionSelector::NotSupervised,
        FfiSessionSelector::NotMarked => SessionSelector::NotMarked,
        FfiSessionSelector::Several => SessionSelector::Several,
    };
    ss::refusal::session_selector(case, &pid, &pids)
}
