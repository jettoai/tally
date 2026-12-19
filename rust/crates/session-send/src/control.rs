//! Which window a control verb acts on, and what it says when it cannot be told: `tally switch`, `tally
//! model`, `tally account --session` (Codex) and `tally interrupt`. Swift reads the evidence (the session
//! marker it adopted, the supervisors in the directory, who owns a pid, what the roster resolved) and
//! prints the refusal returned here; the sentence, the kind and the exit code are decided once, below.
//!
//! These verbs never type a line, so none of their refusals has a public `--json` kind except
//! `tally interrupt`, whose kinds and exit codes are the ones its report document publishes.

use crate::result::{ErrorKind, Refusal};

/// The verb whose wording a refusal borrows.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ControlVerb {
    Switch,
    Model,
}

/// Which session a command belongs to.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Lookup {
    /// The supervisor pid to address the request to.
    Session(String),
    /// Nothing supervised is running here.
    Nobody,
    /// Several sessions share the directory and the command came from outside all of them.
    Ambiguous(Vec<String>),
}

/// The marker the supervisor stamped into the session wins whenever it is present (it names the session
/// the command ran in); otherwise a lone supervisor in the directory is the answer.
pub fn lookup(marker: Option<&str>, here: &[String]) -> Lookup {
    if let Some(marker) = marker {
        return Lookup::Session(marker.to_string());
    }
    match here {
        [] => Lookup::Nobody,
        [only] => Lookup::Session(only.clone()),
        _ => Lookup::Ambiguous(here.to_vec()),
    }
}

/// The refusal of a control verb: exit 1, which is what `tally switch` and `tally model` always ended with.
fn refused(kind: ErrorKind, message: String) -> Refusal {
    Refusal::new(kind, 1, message)
}

/// The supervisor pid a control verb acts on, or why none.
pub fn session(verb: ControlVerb, found: &Lookup) -> Result<String, Refusal> {
    let (nothing, done, mean) = match verb {
        ControlVerb::Switch => ("there is nothing here to move it", "switched", "move"),
        ControlVerb::Model => ("nothing here can change what it runs", "changed", "change"),
    };
    match found {
        Lookup::Session(key) => Ok(key.clone()),
        Lookup::Nobody => Err(refused(
            ErrorKind::TargetUnavailable,
            format!(
                "this session is not supervised, so {nothing}: it was launched bare, with --no-handoff, or with an \
                 --account pin. Sessions started with `tally claude` can be {done}."
            ),
        )),
        Lookup::Ambiguous(pids) => Err(refused(
            ErrorKind::AmbiguousTarget,
            format!(
                "{} supervised sessions are running in this directory, so this command cannot tell which one you mean \
                 (pids {}). Run it inside the session you want to {mean} - or ask the agent in that session to run it.",
                pids.len(),
                pids.join(", ")
            ),
        )),
    }
}

/// Where a prompt came from and what the session marker it carried names, for the one refusal that
/// can say more than "not supervised": the marker names a live supervisor, but the lookup dropped it
/// because this Claude Code was not started by it (a `claude` launched from a shell inside that session).
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct RefusalOrigin {
    /// The directory the prompt came from.
    pub prompt_cwd: String,
    /// The supervisor pid the marker names.
    pub marker: String,
    /// The directory that supervisor was launched in, when it published one.
    pub marker_cwd: Option<String>,
    /// The words the user typed after the command (account name, or model and effort), when known.
    pub arguments: Vec<String>,
}

/// A word safe to paste into a shell: left bare when it has only plain characters, otherwise in single quotes.
fn shell_quote(word: &str) -> String {
    if !word.is_empty() && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"_@%+=:,./-".contains(&b)) {
        word.to_string()
    } else {
        format!("'{}'", word.replace('\'', r"'\''"))
    }
}

/// `session`, but a lookup that found nobody while the marker named a supervisor says which one and what to run.
pub fn session_from(verb: ControlVerb, found: &Lookup, origin: Option<&RefusalOrigin>) -> Result<String, Refusal> {
    let (Lookup::Nobody, Some(o)) = (found, origin) else { return session(verb, found) };
    let (opening, mean, placeholder) = match verb {
        ControlVerb::Switch => ("there is nothing here to move it", "move", "<name>"),
        ControlVerb::Model => ("nothing here can change what it runs", "change", "<model>"),
    };
    let marker = &o.marker;
    let launched = o.marker_cwd.as_ref().map(|c| format!(" (launched in {c})")).unwrap_or_default();
    let words = if o.arguments.is_empty() {
        placeholder.to_string()
    } else {
        o.arguments.iter().map(|a| shell_quote(a)).collect::<Vec<_>>().join(" ")
    };
    let run = match (verb, &o.marker_cwd) {
        (ControlVerb::Switch, _) => format!("run `tally account {words} --session {marker}` from any shell"),
        (ControlVerb::Model, Some(cwd)) => format!("run `cd {} && tally model {words}` in a shell there", shell_quote(cwd)),
        (ControlVerb::Model, None) => format!("run `tally model {words}` inside session {marker}"),
    };
    Err(refused(
        ErrorKind::TargetUnavailable,
        format!(
            "this session is not supervised, so {opening}. The prompt came from {}, which no supervisor was launched in. \
             The session marker names supervisor {marker}{launched}, but this Claude Code was not started by it, so it is \
             probably a session started from a shell inside {marker}. To {mean} session {marker} instead, {run}.",
            o.prompt_cwd
        ),
    ))
}

/// What `tally account` addressed.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum CodexAddress {
    Codex(String),
    /// Nothing Codex: the Claude path carries on.
    NotCodex,
    Refused(Refusal),
}

/// `explicit` is `--session <pid>`; `owner` the supervisor that pid (or, without it, this command's own
/// descent) belongs to, and `provider` the one that supervisor published. Only a Codex window answers `Codex`.
pub fn codex_handoff(explicit: bool, owner: Option<&str>, provider: Option<&str>) -> CodexAddress {
    match (owner, provider == Some("codex")) {
        (Some(key), true) => CodexAddress::Codex(key.to_string()),
        (Some(_), false) if explicit => CodexAddress::Refused(refused(
            ErrorKind::ProviderMismatch,
            "--session moves Codex windows only; run `tally account <name>` inside that Claude session instead".into(),
        )),
        (None, _) if explicit => CodexAddress::Refused(refused(
            ErrorKind::TargetUnavailable,
            "that pid is not a session this machine supervises".into(),
        )),
        _ => CodexAddress::NotCodex,
    }
}

/// Why `tally interrupt` has no window to press in, though the address was well formed.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum InterruptGap {
    /// The resolver named neither a window nor a refusal.
    NoWindow,
    /// The window never claimed pinned requests, so there is nothing to check which window it is.
    NoPin,
}

pub fn interrupt_gap(address: &str, gap: InterruptGap) -> Refusal {
    let (kind, message) = match gap {
        InterruptGap::NoWindow => (ErrorKind::NotFound, format!("no supervised window has the address {address}")),
        InterruptGap::NoPin => (
            ErrorKind::UnsupportedTransport,
            format!(
                "the window at {address} predates pinned requests and cannot check which window it is, so nothing was \
                 pressed. Restart that session once"
            ),
        ),
    };
    Refusal::new(kind, kind.exit_code(), message)
}
