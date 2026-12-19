//! UniFFI surface of the command-line grammar (rust/crates/session-send/src/grammar.rs): the Swift
//! verbs hand over their argv and act on what comes back; no flag is recognised on the Swift side.
use crate::uniffi_sendpreflight::FfiSendRefusal;
use tally_session_send::grammar as g;

#[derive(uniffi::Enum)]
pub enum FfiGrammarVerb {
    Session,
    Provider,
    Message,
    Model,
}

impl From<FfiGrammarVerb> for g::Verb {
    fn from(v: FfiGrammarVerb) -> Self {
        match v {
            FfiGrammarVerb::Session => g::Verb::Session,
            FfiGrammarVerb::Provider => g::Verb::Provider,
            FfiGrammarVerb::Message => g::Verb::Message,
            FfiGrammarVerb::Model => g::Verb::Model,
        }
    }
}

/// One accepted command line (`grammar::Parsed`).
#[derive(uniffi::Record)]
pub struct FfiGrammarLine {
    pub lead: Option<String>,
    pub word: Option<String>,
    pub session: Option<String>,
    pub project: Option<String>,
    pub provider: Option<String>,
    pub target: Option<String>,
    pub file: Option<String>,
    pub effort: Option<String>,
    pub wait_secs: Option<u32>,
    pub json: bool,
    pub no_queue: bool,
    pub composer_only: bool,
    pub result_text: bool,
    pub dry_run: bool,
}

/// What a refused command line ends with (`grammar::Fault`).
#[derive(uniffi::Record)]
pub struct FfiGrammarFault {
    pub target_problem: Option<FfiSendRefusal>,
    pub json: bool,
}

/// The line as `verb` reads it, or nil when it asks for something no such verb can act on.
#[uniffi::export]
pub fn send_grammar_parse(verb: FfiGrammarVerb, args: Vec<String>) -> Option<FfiGrammarLine> {
    let p = g::parse(verb.into(), &args).ok()?;
    Some(FfiGrammarLine {
        lead: p.lead,
        word: p.word,
        session: p.session,
        project: p.project,
        provider: p.provider,
        target: p.target,
        file: p.file,
        effort: p.effort,
        wait_secs: p.wait_secs,
        json: p.json,
        no_queue: p.no_queue,
        composer_only: p.composer_only,
        result_text: p.result_text,
        dry_run: p.dry_run,
    })
}

/// Why a line is not one: the `--target` value that is the cause, if one is, and whether `--json` came first.
#[uniffi::export]
pub fn send_grammar_fault(verb: FfiGrammarVerb, args: Vec<String>) -> FfiGrammarFault {
    let f = g::fault(verb.into(), &args);
    FfiGrammarFault { target_problem: f.target_problem.map(Into::into), json: f.json }
}

/// How `--project <typed>` is spelled: a path or a bare name (`grammar::project_kind`).
#[derive(uniffi::Enum)]
pub enum FfiProjectKind {
    Path,
    Name,
}

#[uniffi::export]
pub fn send_project_kind(typed: String) -> FfiProjectKind {
    match g::project_kind(&typed) {
        g::ProjectKind::Path => FfiProjectKind::Path,
        g::ProjectKind::Name => FfiProjectKind::Name,
    }
}

/// Which grammar a `tally message <provider>` line is written in (`grammar::message_route`).
#[derive(uniffi::Enum)]
pub enum FfiMessageRoute {
    Usage,
    Explicit,
    Addressed,
    AddressedCodex,
}

#[uniffi::export]
pub fn send_message_route(args: Vec<String>) -> FfiMessageRoute {
    match g::message_route(&args) {
        g::Route::Usage => FfiMessageRoute::Usage,
        g::Route::Explicit => FfiMessageRoute::Explicit,
        g::Route::Addressed => FfiMessageRoute::Addressed,
        g::Route::AddressedCodex => FfiMessageRoute::AddressedCodex,
    }
}
