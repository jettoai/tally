//! Why a selector named no window, in the words a caller is told. The decision is `resolve`'s
//! (`Outcome`, `ResolveRefusal`); this renders it once for every verb that names a window by address, name,
//! directory or pid (`type`, `message`, `interrupt`, `attach`, `read`, `session ...`), so the Swift CLI prints a
//! `Refusal` and words nothing of its own. What `switch`, `model` and a Codex hand-off say when they cannot tell
//! which session is meant (marker and directory, no selector) is `control`'s, and a native message's own
//! refusals are `native`'s.
//!
//! TRANSPORT-AWARE. `Surface` is the verb the caller typed: `tally type` queues a line, `tally
//! message` writes a native frame, and the way out of "that window is the other provider" differs
//! (both providers take a named native message, so each verb points at itself for the other kind).

use crate::label::{self, labels};
use crate::resolve::{Candidate, Kind, NameMatch, Outcome, ResolveRefusal};
use crate::result::{ErrorKind, Refusal};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Surface {
    Type,
    Message,
}

impl Surface {
    /// "Nothing was queued." or "Nothing was sent."
    fn nothing(self) -> &'static str {
        match self {
            Surface::Type => "Nothing was queued.",
            Surface::Message => "Nothing was sent.",
        }
    }

    fn nothing_lower(self) -> &'static str {
        match self {
            Surface::Type => "nothing was queued",
            Surface::Message => "nothing was sent",
        }
    }
}

/// What the caller wrote to name a window.
#[derive(Clone, Copy, Debug)]
pub enum Subject<'a> {
    Address(&'a str),
    Label(&'a str),
    Directory(&'a str),
    /// The supervisor pid, as text.
    Session(&'a str),
}

/// A written value as one line: control characters are escaped, never printed.
fn shown(value: &str) -> String {
    if value.chars().any(char::is_control) {
        value.escape_default().to_string()
    } else {
        value.to_string()
    }
}

fn refusal(kind: ErrorKind, message: impl Into<String>) -> Refusal {
    Refusal::new(kind, kind.exit_code(), message)
}

fn capital(provider: &str) -> String {
    let mut c = provider.chars();
    c.next().map(|f| f.to_uppercase().chain(c).collect()).unwrap_or_default()
}

/// The sentence a window that is asleep is refused with.
pub const SLEEPING_REFUSAL: &str = "This window is asleep. Press Enter in it to resume.";

/// A `--target` value that is neither a short address nor a window name, found before the roster is read.
pub fn target_problem(value: &str) -> Option<Refusal> {
    if crate::address::parse(value).is_some() || label::valid(value) {
        return None;
    }
    Some(refusal(
        ErrorKind::Usage,
        format!(
            "Invalid --target value {}. Use a short address such as t7 or a window name such as crm/claude. \
             Run tally session list to see the available selectors.",
            shown(value)
        ),
    ))
}

/// The window the selector identified is the other provider's. `selector` is how it was written.
pub fn provider_mismatch(surface: Surface, selector: &str, found: &str, wanted: &str) -> String {
    let (verb, does) = match surface {
        Surface::Type => ("type", format!("types into {} windows", capital(wanted))),
        Surface::Message => ("message", format!("sends to {} windows", capital(wanted))),
    };
    // Both providers have a named native transport now: the verb the caller used reaches the other kind too.
    let reach = format!("tally {verb} {found} \"<text>\"");
    format!(
        "{} identifies a {} window. tally {verb} {wanted} {does}. {} To reach this window, run tally session \
         list and use its REACH selector with {reach}.",
        shown(selector),
        capital(found),
        surface.nothing()
    )
}

/// The refusal of a window that turned out to be the other provider's, found after it was named (a pid); none when
/// it is the provider that was asked for.
pub fn provider_mismatch_refusal(surface: Surface, selector: &str, found: &str, wanted: &str) -> Option<Refusal> {
    (found != wanted).then(|| refusal(ErrorKind::ProviderMismatch, provider_mismatch(surface, selector, found, wanted)))
}

/// The selector named a window of the other provider: the outcome's first row is that window.
fn mismatch(surface: Surface, selector: &str, wanted: Option<&str>, cands: &[Candidate], o: &Outcome) -> Refusal {
    let found = o.indices.first().and_then(|&i| cands[i].provider.as_deref()).unwrap_or("other");
    refusal(ErrorKind::ProviderMismatch, provider_mismatch(surface, selector, found, wanted.unwrap_or("other")))
}

fn asleep(surface: Surface) -> Refusal {
    refusal(ErrorKind::Asleep, format!("{SLEEPING_REFUSAL} {}", surface.nothing()))
}

/// Why a name (`label::refusal` before) named no window.
fn label_refusal(surface: Surface, text: &str, wanted: Option<&str>, cands: &[Candidate], o: &Outcome) -> Refusal {
    match o.kind {
        Kind::Ambiguous => {
            let names = labels(cands);
            let each: Vec<String> = o
                .indices
                .iter()
                .map(|&i| {
                    let c = &cands[i];
                    let pid = c.pid.map_or("no pid published".into(), |p| format!("pid {p}"));
                    let state = c.state.as_deref().unwrap_or("state unpublished");
                    format!("{} ({}, {pid}, {state})", names[i].shown, c.address.as_deref().unwrap_or("no address"))
                })
                .collect();
            refusal(
                ErrorKind::AmbiguousTarget,
                format!(
                    "{} windows answer to {}, so the name cannot tell which one you mean and {}: {}. Name one \
                     by its address with --target <address>",
                    o.indices.len(),
                    shown(text),
                    surface.nothing_lower(),
                    each.join(", ")
                ),
            )
        }
        Kind::ProviderMismatch => mismatch(surface, text, wanted, cands, o),
        Kind::One | Kind::Unaddressable => refusal(
            ErrorKind::TargetUnavailable,
            format!(
                "the window named {} publishes no supervisor to send through, so {}",
                shown(text),
                surface.nothing_lower()
            ),
        ),
        Kind::Asleep => asleep(surface),
        Kind::NotFound | Kind::NoneOfProvider => refusal(
            ErrorKind::NotFound,
            format!(
                "No supervised window is named {}. {} Run tally session list and copy the window's REACH \
                 selector. Window names use <checkout>/<provider>, with #<address> added when a name is shared.",
                shown(text),
                surface.nothing()
            ),
        ),
    }
}

fn address_refusal(surface: Surface, address: &str, wanted: Option<&str>, cands: &[Candidate], o: &Outcome) -> Refusal {
    match o.kind {
        Kind::One | Kind::Unaddressable => refusal(
            ErrorKind::TargetUnavailable,
            format!(
                "the window at {} publishes no supervisor to send through, so {}",
                shown(address),
                surface.nothing_lower()
            ),
        ),
        Kind::Asleep => asleep(surface),
        Kind::ProviderMismatch => mismatch(surface, address, wanted, cands, o),
        Kind::Ambiguous => refusal(
            ErrorKind::AmbiguousTarget,
            format!(
                "more than one window holds the address {}, which should not happen; {}. Name one by --session <pid>",
                shown(address),
                surface.nothing_lower()
            ),
        ),
        Kind::NotFound | Kind::NoneOfProvider => refusal(
            ErrorKind::NotFound,
            format!(
                "No supervised window has the address {}. {} Run tally session list to find its current name and \
                 address.",
                shown(address),
                surface.nothing()
            ),
        ),
    }
}

fn describe(c: &Candidate) -> String {
    let pid = c.pid.map_or("no pid published".to_string(), |p| p.to_string());
    let named = c.address.as_ref().map_or(pid.clone(), |a| format!("{a}, pid {pid}"));
    format!(
        "{named} ({}, {})",
        c.provider.as_deref().unwrap_or("provider unpublished"),
        c.state.as_deref().unwrap_or("state unpublished")
    )
}

/// The candidates in the order a reader can scan: by pid, then provider.
fn listed(cands: &[&Candidate]) -> String {
    let mut sorted: Vec<&&Candidate> = cands.iter().collect();
    sorted.sort_by(|a, b| (a.pid.unwrap_or(0), a.provider.as_deref().unwrap_or("")).cmp(&(b.pid.unwrap_or(0), b.provider.as_deref().unwrap_or(""))));
    sorted.into_iter().map(|c| describe(c)).collect::<Vec<_>>().join(", ")
}

fn sessions(n: usize) -> String {
    format!("{n} supervised session{}", if n == 1 { "" } else { "s" })
}

fn directory_refusal(surface: Surface, directory: &str, provider: Option<&str>, cands: &[Candidate], o: &Outcome) -> Refusal {
    let rows: Vec<&Candidate> = o.indices.iter().map(|&i| &cands[i]).collect();
    match o.kind {
        Kind::NotFound | Kind::ProviderMismatch | Kind::One => refusal(
            ErrorKind::NotFound,
            format!(
                "no supervised session was launched in {directory}, so nothing there could be typed into and {}. \
                 `tally session list` lists the sessions this machine supervises and the directory each one is in; \
                 a parallel line of a repository keeps its own directory, so a worktree is not addressed by the \
                 trunk's path or the other way round",
                surface.nothing_lower()
            ),
        ),
        Kind::NoneOfProvider => refusal(
            ErrorKind::NotFound,
            format!(
                "no supervised {} session was launched in {directory}, so {}. What is running there: {}. Drop \
                 --provider, or name the one you mean with --session <pid>",
                provider.unwrap_or("that provider"),
                surface.nothing_lower(),
                listed(&rows)
            ),
        ),
        Kind::Asleep => asleep(surface),
        Kind::Unaddressable => refusal(
            ErrorKind::TargetUnavailable,
            format!(
                "{} in {directory} publish no provider pid, so there is no process there this command can type \
                 into and {}. That pid is published at spawn and read back only while the process is alive and \
                 still that supervisor's child, so a supervisor too old to publish one is reached by restarting \
                 the session once (exit, then `tally claude`)",
                sessions(rows.len()),
                surface.nothing_lower()
            ),
        ),
        Kind::Ambiguous => {
            let narrowable = provider.is_none() && {
                let mut kinds: Vec<Option<&str>> = rows.iter().map(|c| c.provider.as_deref()).collect();
                kinds.sort();
                kinds.dedup();
                kinds.len() > 1
            };
            let unnamed = rows.iter().any(|c| c.pid.is_none());
            let by_address = rows.iter().any(|c| c.address.is_some());
            refusal(
                ErrorKind::AmbiguousTarget,
                format!(
                    "{} are running in {directory}, so --project cannot tell which one you mean and {}: {}. Name \
                     one with {}--session <pid>{}{}",
                    sessions(rows.len()),
                    surface.nothing_lower(),
                    listed(&rows),
                    if by_address { "--target <address> or " } else { "" },
                    if unnamed { " (one of these publishes none yet and cannot be named until it does)" } else { "" },
                    if narrowable { ", or narrow it with --provider claude|codex" } else { "" }
                ),
            )
        }
    }
}

fn session_refusal(surface: Surface, key: &str, wanted: Option<&str>, cands: &[Candidate], o: &Outcome) -> Refusal {
    match o.kind {
        Kind::ProviderMismatch => mismatch(surface, &format!("session {key}"), wanted, cands, o),
        Kind::Asleep => asleep(surface),
        _ => refusal(
            ErrorKind::TargetUnavailable,
            format!(
                "session {key} is running but is not listed as a window this machine can address, so {}. \
                 `tally session list` lists the ones that are",
                surface.nothing_lower()
            ),
        ),
    }
}

/// Why `resolve` named no window for `subject`. `pinned` is a send (false: a look, `attach`/`read`);
/// `acting` replaces what a stale refusal says was not done ("pressed", ...).
pub fn from_resolve(
    r: &ResolveRefusal,
    subject: Subject,
    surface: Surface,
    wanted: Option<&str>,
    pinned: bool,
    acting: Option<&str>,
    cands: &[Candidate],
) -> Refusal {
    let name = match subject {
        Subject::Address(s) | Subject::Label(s) | Subject::Directory(s) => shown(s),
        Subject::Session(k) => format!("session {k}"),
    };
    match r {
        ResolveRefusal::Stale(what, _) => refusal(
            ErrorKind::StaleTarget,
            format!(
                "stale: the window at {name} changed since it was listed ({what}), so nothing was {}",
                acting.unwrap_or(if pinned { "queued and nothing was sent anywhere else" } else { "read from it" })
            ),
        ),
        ResolveRefusal::Unsupported(_) => refusal(
            ErrorKind::UnsupportedTransport,
            format!(
                "the window at {name} predates pinned sends and cannot check that a line still reaches the window \
                 it was addressed to, so {}. Restart that session once (exit, then launch again), and `--target` \
                 works from then on",
                surface.nothing_lower()
            ),
        ),
        ResolveRefusal::NoMatch(o) => match subject {
            Subject::Address(a) => address_refusal(surface, a, wanted, cands, o),
            Subject::Label(l) => label_refusal(surface, l, wanted, cands, o),
            Subject::Directory(d) => directory_refusal(surface, d, wanted, cands, o),
            Subject::Session(k) => session_refusal(surface, k, wanted, cands, o),
        },
    }
}

/// The refusal for an outcome the caller already holds (a directory or a name matched on its own).
pub fn from_outcome(subject: Subject, surface: Surface, wanted: Option<&str>, cands: &[Candidate], o: &Outcome) -> Refusal {
    from_resolve(&ResolveRefusal::NoMatch(o.clone()), subject, surface, wanted, true, None, cands)
}

/// Why `--project <name>` named no directory: none ends in it, or several do. None when exactly one does.
pub fn project_name(surface: Surface, name: &str, m: &NameMatch, cands: &[Candidate]) -> Option<Refusal> {
    match m {
        NameMatch::Directory(_) => None,
        NameMatch::NoDirectory => Some(refusal(
            ErrorKind::NotFound,
            format!(
                "no supervised session is running in a directory called {name}, so {}. A name is matched against \
                 the LAST component of the directory a session was launched in, exactly and with its case; pass a \
                 full path to --project to name a checkout precisely. `tally session list` lists every session and \
                 the directory it is in",
                surface.nothing_lower()
            ),
        )),
        NameMatch::Several(dirs) => {
            let each: Vec<String> = dirs
                .iter()
                .map(|d| {
                    let here: Vec<&Candidate> = cands.iter().filter(|c| c.directory.as_deref() == Some(d)).collect();
                    format!("{d} ({})", listed(&here))
                })
                .collect();
            Some(refusal(
                ErrorKind::AmbiguousTarget,
                format!(
                    "{} directories are called {name} and a session is running in each, so the name cannot tell \
                     which one you mean and {}: {}. Pass the full path of the one you mean to --project",
                    dirs.len(),
                    surface.nothing_lower(),
                    each.join(", ")
                ),
            ))
        }
    }
}

/// `--project` given a path that does not name a directory.
pub fn project_needs_directory(surface: Surface) -> Refusal {
    refusal(
        ErrorKind::Usage,
        format!("--project needs a directory to look a session up by; {}", surface.nothing_lower()),
    )
}

/// What a native Claude message could not be addressed with.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum NativeMissing {
    /// No socket of the window's Claude Code is there to dial.
    Socket,
    /// The socket is there but no conversation UUID is bound to this child.
    Conversation,
}

/// A Claude window whose native address is not whole: the sentence names which half is missing.
pub fn native_address_missing(session_key: &str, missing: NativeMissing) -> String {
    let what = match missing {
        NativeMissing::Socket => "no verified Claude native socket",
        NativeMissing::Conversation => "no verified conversation UUID bound to its Claude native socket",
    };
    format!("Session {session_key} has {what}. Nothing was sent. Run tally session list to see the window's state.")
}

/// Why `--session <pid>`, or this command's own descent, named no supervisor (the process-table facts are
/// Swift's; the words are here).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SessionSelector {
    /// No process at that pid.
    NotRunning,
    /// A live process this machine never supervised.
    NotSupervised,
    /// The caller is not inside a supervised session.
    NotMarked,
    /// Several supervised sessions share the caller's directory.
    Several,
}

pub fn session_selector(case: SessionSelector, pid: &str, pids: &[String]) -> String {
    match case {
        SessionSelector::NotRunning => format!(
            "no supervisor is running as pid {pid}. `tally session list` lists the sessions this machine is supervising"
        ),
        // Named apart from the case above: one is a pid that has gone, the other a live process this machine
        // never supervised, and a request written to the second would leave somebody's text addressed to a stranger.
        SessionSelector::NotSupervised => format!(
            "pid {pid} is running, but it is not a session this machine supervises, so nothing there would ever read \
             the request. `tally session list` lists the ones that would; a session supervised by a build too old to \
             register is refused here too, and one restart (exit, then `tally claude`) is what fixes that"
        ),
        SessionSelector::NotMarked => "this session is not supervised, so nothing here can send into it: it was launched \
             bare, with --no-handoff, or with an --account pin. Sessions started with `tally claude` can be typed into."
            .to_string(),
        SessionSelector::Several => format!(
            "{} supervised sessions are running in this directory, so this command cannot tell which one you mean (pids \
             {}). Run it inside the session you mean, or name it with --session <pid>.",
            pids.len(),
            pids.join(", ")
        ),
    }
}

/// Whether a refusal lists the roster rows it is about. A directory that names nothing does not: what
/// is running there is already in its sentence.
pub fn lists_rows(subject: Subject, kind: ErrorKind) -> bool {
    !(matches!(subject, Subject::Directory(_)) && kind == ErrorKind::NotFound)
}
