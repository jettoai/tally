//! Which window a selector names. Pure: the caller reads the roster, this decides.
//!
//! AMBIGUITY IS AN ANSWER, NOT A TIE TO BREAK. Two windows in one checkout come back as
//! `Kind::Ambiguous` with every candidate, and no rule here prefers one of them: a caller that picked
//! for the user would type into a conversation nobody aimed at. A sleeping window never makes a live
//! neighbour ambiguous in a directory (`match_directory`); a bare window name two windows share is
//! ambiguous even when one sleeps, and an exact address that lands on a sleeper is refused as asleep.
//!
//! `resolve` is the one entry every verb that names a window goes through: it picks the row, checks it
//! against the sidecar once, and hands back a `ResolvedWindow` everything else is read off.

use crate::label;
use crate::refusal::{self, Surface};
use crate::registry::{self, Record};
use crate::request::Pin;
use crate::result::{Refusal, TargetInfo};
use std::path::Path;

/// One roster row as the resolver sees it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Candidate {
    pub address: Option<String>,
    /// The provider process (the pid `--project` has always handed on).
    pub pid: Option<u32>,
    pub supervisor_pid: Option<u32>,
    /// The checkout, fully resolved.
    pub directory: Option<String>,
    pub provider: Option<String>,
    pub state: Option<String>,
    /// The supervisor's kernel start time and the sidecar's binding id, both read when the roster was
    /// taken: `resolve` checks the window against them, so a window replaced since is stale.
    pub supervisor_start: Option<String>,
    pub binding_id: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    /// `indices` holds exactly the one row.
    One,
    /// Nothing there at all (an empty roster slice is a trustworthy "not found").
    NotFound,
    /// Rows are there but none of the provider asked for; `indices` lists what is there.
    NoneOfProvider,
    /// Matching rows exist and none can be written to (no pid, no supervisor).
    Unaddressable,
    /// More than one live match; `indices` lists them all.
    Ambiguous,
    /// Every match is asleep.
    Asleep,
    /// An exact address named a window of the other provider.
    ProviderMismatch,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Outcome {
    pub kind: Kind,
    pub indices: Vec<usize>,
}

pub const SLEEPING: &str = "sleeping";

fn outcome(kind: Kind, indices: Vec<usize>) -> Outcome {
    Outcome { kind, indices }
}

fn asleep(c: &Candidate) -> bool {
    c.state.as_deref() == Some(SLEEPING)
}

/// The windows launched in `directory`, optionally narrowed to one provider.
pub fn match_directory(cands: &[Candidate], directory: &str, provider: Option<&str>) -> Outcome {
    let here: Vec<usize> = (0..cands.len()).filter(|&i| cands[i].directory.as_deref() == Some(directory)).collect();
    if here.is_empty() {
        return outcome(Kind::NotFound, vec![]);
    }
    narrow(cands, here, provider)
}

/// From the rows a selector matched (non-empty) to one: provider, then sleep, then addressability,
/// then ambiguity. Shared by `match_directory` and a name without a suffix.
fn narrow(cands: &[Candidate], here: Vec<usize>, provider: Option<&str>) -> Outcome {
    let named: Vec<usize> = match provider {
        Some(p) => here.iter().copied().filter(|&i| cands[i].provider.as_deref() == Some(p)).collect(),
        None => here.clone(),
    };
    if named.is_empty() {
        return outcome(Kind::NoneOfProvider, here);
    }
    let wanted: Vec<usize> = named.iter().copied().filter(|&i| !asleep(&cands[i])).collect();
    if wanted.is_empty() {
        return outcome(Kind::Asleep, named);
    }
    // "Can anything here be named?" before "is there more than one?": a pidless row still counts
    // toward the second question, so two matches never narrow to one by one of them having no pid.
    if !wanted.iter().any(|&i| cands[i].pid.is_some()) {
        return outcome(Kind::Unaddressable, wanted);
    }
    if wanted.len() != 1 {
        return outcome(Kind::Ambiguous, wanted);
    }
    outcome(Kind::One, wanted)
}

/// The one window holding `address`, checked against the provider the verb named.
pub fn match_target(cands: &[Candidate], address: &str, provider: Option<&str>) -> Outcome {
    let hits: Vec<usize> = (0..cands.len()).filter(|&i| cands[i].address.as_deref() == Some(address)).collect();
    let [i] = hits[..] else {
        // Two rows with one address would be a corrupt roster: refuse rather than choose.
        return if hits.is_empty() { outcome(Kind::NotFound, vec![]) } else { outcome(Kind::Ambiguous, hits) };
    };
    judge(cands, i, provider)
}

/// The one row an exact selector landed on, checked: provider, sleep, supervisor.
fn judge(cands: &[Candidate], i: usize, provider: Option<&str>) -> Outcome {
    let c = &cands[i];
    if provider.is_some_and(|p| c.provider.as_deref() != Some(p)) {
        return outcome(Kind::ProviderMismatch, vec![i]);
    }
    if asleep(c) {
        return outcome(Kind::Asleep, vec![i]);
    }
    if c.supervisor_pid.is_none() {
        return outcome(Kind::Unaddressable, vec![i]);
    }
    outcome(Kind::One, vec![i])
}

/// The window a name (`label.rs`) names. With a suffix the suffix must land on a row of that very
/// base, then it is checked like an address; without one, every row of the base (a row with no
/// directory has no base to be named by) narrows the way a checkout does.
pub fn match_label(cands: &[Candidate], text: &str, provider: Option<&str>) -> Outcome {
    let Some(written) = label::parse(text) else { return outcome(Kind::NotFound, vec![]) };
    let base = written.base();
    let names = label::labels(cands);
    let hits: Vec<usize> = (0..cands.len())
        .filter(|&i| names[i].base == base)
        .filter(|&i| match &written.suffix {
            Some(s) => label::answers_to(&cands[i], s),
            None => cands[i].directory.is_some(),
        })
        .collect();
    if hits.is_empty() {
        return outcome(Kind::NotFound, vec![]);
    }
    if written.suffix.is_some() {
        let [i] = hits[..] else { return outcome(Kind::Ambiguous, hits) };
        return judge(cands, i, provider);
    }
    if provider.is_some_and(|p| p != written.provider) {
        return outcome(Kind::ProviderMismatch, hits);
    }
    // A name two windows share is ambiguous even when one of them sleeps: the bare name is nobody's
    // shown label (both rows carry `#<address>`), so picking the awake one would aim a line at a window
    // the caller never named.
    if hits.len() > 1 {
        return outcome(Kind::Ambiguous, hits);
    }
    narrow(cands, hits, provider)
}

/// What a bare project name (`--project <name>`) names: the directories whose last component it is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NameMatch {
    Directory(String),
    NoDirectory,
    /// Two or more different directories, sorted.
    Several(Vec<String>),
}

/// Directories rather than windows: a trunk holding a Claude and a Codex is one answer to the name,
/// and how many windows are in it is `match_directory`'s question.
pub fn match_project_name(cands: &[Candidate], name: &str) -> NameMatch {
    let dirs: std::collections::BTreeSet<&str> = cands
        .iter()
        .filter_map(|c| c.directory.as_deref())
        .filter(|d| label::checkout_name(d) == Some(name))
        .collect();
    let mut dirs: Vec<String> = dirs.into_iter().map(Into::into).collect();
    match dirs.len() {
        0 => NameMatch::NoDirectory,
        1 => NameMatch::Directory(dirs.remove(0)),
        _ => NameMatch::Several(dirs),
    }
}

/// The one window whose supervisor is `pid`: what `--session <pid>` and the trusted current session name
/// once the caller has turned the pid it was given into its supervisor (a process fact Swift reads).
pub fn match_session(cands: &[Candidate], pid: u32, provider: Option<&str>) -> Outcome {
    let hits: Vec<usize> = (0..cands.len()).filter(|&i| cands[i].supervisor_pid == Some(pid)).collect();
    let [i] = hits[..] else {
        return if hits.is_empty() { outcome(Kind::NotFound, vec![]) } else { outcome(Kind::Ambiguous, hits) };
    };
    let c = &cands[i];
    if provider.is_some_and(|p| c.provider.as_deref() != Some(p)) {
        return outcome(Kind::ProviderMismatch, vec![i]);
    }
    if asleep(c) {
        return outcome(Kind::Asleep, vec![i]);
    }
    outcome(Kind::One, vec![i])
}

/// What the caller wants to do with the window, which decides what the resolver may skip.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Op {
    /// Type or write into it: an asleep window is refused and a supervisor that cannot check a pin is
    /// `Unsupported`, never reached by a bare pid.
    Send,
    /// Look at it (`attach`, `read`, `wait-text`): a lone sleeping window still has a screen, and no
    /// pin is needed.
    Observe,
}

#[derive(Clone, Copy, Debug)]
pub enum Selector<'a> {
    Target(&'a str),
    Directory(&'a str),
    /// A window's name, `<checkout>/<provider>[#<suffix>]` (label.rs).
    Label(&'a str),
    /// A supervisor pid (`--session`, or the session this process descends from).
    Session(u32),
}

/// The process a window is addressed through: the supervisor pid and its kernel start time.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct SupervisorKey {
    pub pid: u32,
    pub start: String,
}

/// Why `resolve` named no window.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum ResolveRefusal {
    /// The matcher found none or too many (see `Kind`); `indices` point into the roster.
    NoMatch(Outcome),
    /// The window the roster listed is no longer that window: what moved, and which roster row it was.
    Stale(&'static str, usize),
    /// The window publishes no pinned-send claim (or no sidecar at all), so a line to it could not be
    /// checked against the window it was addressed to. The roster row it was.
    Unsupported(usize),
}

/// ONE WINDOW, CHOSEN ONCE. Everything a send, a wait, a native frame or a host lookup needs is read
/// off this value, which holds the sidecar record as it was when the roster row was checked against
/// it; nothing downstream looks a window up by pid again. Fields are private so the only way to
/// have one is `resolve`.
#[derive(Clone, Debug)]
pub struct ResolvedWindow {
    record: Record,
    row: usize,
}

impl ResolvedWindow {
    pub fn address(&self) -> &str {
        &self.record.address
    }

    pub fn provider(&self) -> &str {
        &self.record.provider
    }

    /// Which roster row it was chosen from.
    pub fn row(&self) -> usize {
        self.row
    }

    pub fn supervisor_key(&self) -> SupervisorKey {
        SupervisorKey { pid: self.record.supervisor_pid, start: self.record.supervisor_start.clone() }
    }

    pub fn binding_id(&self) -> &str {
        &self.record.binding_id
    }

    /// The conversation the window held when it was resolved: the one a native frame is about.
    pub fn conversation_id(&self) -> Option<&str> {
        self.record.conversation_id.as_deref()
    }

    pub fn child_pid(&self) -> Option<u32> {
        self.record.child_pid
    }

    pub fn target_info(&self) -> TargetInfo {
        TargetInfo::local(
            Some(self.record.address.clone()),
            Some(self.record.provider.clone()),
            Some(self.record.binding_id.clone()),
        )
    }

    /// The pin for this very binding, or None when the supervisor never claimed pinned requests.
    pub fn pin(&self, now_ms: i64, life_ms: i64) -> Option<Pin> {
        self.record.exact.then(|| Pin::of(&self.record, now_ms, life_ms))
    }
}

/// THE ONE WAY TO NAME A WINDOW. `rows` is the roster as the caller read it, `state_dir` where the
/// sidecars live. The matcher picks a row; then the sidecar of that row's supervisor is read ONCE and
/// must still say what the roster said (address, provider, supervisor start, binding). Whatever it
/// says later is the pin's business, which can only refuse, never choose another window.
pub fn resolve(
    rows: &[Candidate],
    selector: Selector,
    provider: Option<&str>,
    op: Op,
    state_dir: &Path,
) -> Result<ResolvedWindow, ResolveRefusal> {
    let found = match selector {
        Selector::Target(address) => match_target(rows, address, provider),
        Selector::Directory(directory) => match_directory(rows, directory, provider),
        Selector::Label(text) => match_label(rows, text, provider),
        Selector::Session(pid) => match_session(rows, pid, provider),
    };
    let index = match (found.kind, op, found.indices.as_slice(), selector) {
        (Kind::One, _, [i], _) => *i,
        (Kind::Asleep, Op::Observe, [i], Selector::Target(_) | Selector::Label(_) | Selector::Session(_)) => *i,
        _ => return Err(ResolveRefusal::NoMatch(found)),
    };
    let row = &rows[index];
    let (Some(pid), Some(start), Some(binding)) =
        (row.supervisor_pid, row.supervisor_start.as_deref(), row.binding_id.as_deref())
    else {
        return Err(ResolveRefusal::Unsupported(index));
    };
    let record = registry::read(state_dir, pid, start).ok_or(ResolveRefusal::Stale("window", index))?;
    if row.address.as_deref().is_some_and(|a| a != record.address) {
        return Err(ResolveRefusal::Stale("address", index));
    }
    if row.provider.as_deref().is_some_and(|p| p != record.provider) {
        return Err(ResolveRefusal::Stale("provider", index));
    }
    if record.binding_id != binding {
        return Err(ResolveRefusal::Stale("binding", index));
    }
    if op == Op::Send && !record.exact {
        return Err(ResolveRefusal::Unsupported(index));
    }
    Ok(ResolvedWindow { record, row: index })
}

/// `--target <text>` is a window's name (`label.rs`) when it is written as one, a short address otherwise.
pub fn named_selector(text: &str) -> Selector<'_> {
    if label::valid(text) { Selector::Label(text) } else { Selector::Target(text) }
}

/// What a bare `--project <name>` turned into: the one directory, or the refusal and the roster rows it lists.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProjectDirectory {
    Directory(String),
    /// `indices` are roster rows in roster order: every row in one of the directories that share the
    /// name, none when no directory has it.
    Refused { refusal: Refusal, indices: Vec<usize> },
}

pub fn project_directory(cands: &[Candidate], name: &str, surface: Surface) -> ProjectDirectory {
    let named = match_project_name(cands, name);
    let indices = match &named {
        NameMatch::Directory(path) => return ProjectDirectory::Directory(path.clone()),
        NameMatch::Several(dirs) => (0..cands.len()).filter(|&i| cands[i].directory.as_ref().is_some_and(|d| dirs.contains(d))).collect(),
        NameMatch::NoDirectory => vec![],
    };
    let refusal = refusal::project_name(surface, name, &named, cands).expect("every name that is not one directory is refused");
    ProjectDirectory::Refused { refusal, indices }
}
