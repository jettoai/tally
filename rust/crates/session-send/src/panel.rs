//! The merged Sessions page: an inbox (windows asking for someone, windows done and not looked at) and
//! a project directory (one row per full checkout path, Claude on the left, Codex on the right).
//!
//! Pure over what the caller scanned. Window numbers and the done-unseen rule are read through the
//! same `registry::read` / `seen::Ledger` the list uses, so the panel and `tally session list` cannot
//! disagree. SEATS: the rows of the previous call (`Seats`) are the layout; a window whose state
//! changed is swapped in place, a new project or window goes to the end, one that is gone stays,
//! marked `gone`. Passing `Seats::default()` is how a reopened panel tidies up.

use crate::label;
use crate::listing::ListRow;
use crate::registry;
use crate::resolve::Candidate;
use crate::seen::Ledger;
use std::path::Path;

/// One scanned window: the list's row plus what only the page shows.
#[derive(Clone, Debug, Default)]
pub struct ScanRow {
    pub row: ListRow,
    pub account: Option<String>,
    /// When the window entered its current state, and why it waits (ISO 8601, as the supervisor wrote them).
    pub since: Option<String>,
    pub reason: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Waiting,
    Running,
    Idle,
    /// A turn ended that nobody looked at or took, and the window is idle or asleep.
    Unseen,
    Sleeping,
    Unknown,
}

impl State {
    /// The word search matches the state by.
    pub fn name(self) -> &'static str {
        match self {
            State::Waiting => "waiting",
            State::Running => "running",
            State::Idle => "idle",
            State::Unseen => "unseen",
            State::Sleeping => "sleeping",
            State::Unknown => "unknown",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Window {
    /// `<supervisor pid>:<supervisor start>`: one window of one supervisor generation.
    pub key: String,
    /// The short address (`t1w`); None for a window that published none, or whose sidecar is another generation's.
    pub number: Option<String>,
    pub label: String,
    pub provider: String,
    pub project: String,
    pub directory: Option<String>,
    pub state: State,
    pub account: Option<String>,
    pub since: Option<String>,
    pub reason: Option<String>,
    /// When the last turn ended (`State::Unseen` windows).
    pub done_at: Option<String>,
    /// The window itself reported sleeping (`State::Unseen` hides it behind the done-unseen state).
    pub asleep: bool,
    /// Seen on an earlier call and not on this one: keeps its seat, cannot be acted on.
    pub gone: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProjectRow {
    pub directory: Option<String>,
    pub name: String,
    pub claude: Vec<Window>,
    pub codex: Vec<Window>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Seats(pub Vec<ProjectRow>);

#[derive(Debug)]
pub struct Panel {
    /// The whole machine, whatever the query says: longest wait first / latest finish first.
    pub waiting: Vec<Window>,
    pub unseen: Vec<Window>,
    /// The seats the query keeps (all of them without one).
    pub rows: Vec<ProjectRow>,
    /// Every seat; hand it back on the next call.
    pub seats: Seats,
    /// Windows whose tool is not Claude or Codex: counted, in no column and not in the inbox.
    pub unconfirmed: usize,
    /// Windows in the columns now (gone ones excluded).
    pub windows: usize,
}

fn key_of(c: &Candidate, i: usize) -> String {
    match (c.supervisor_pid, c.supervisor_start.as_deref(), c.pid) {
        (Some(p), Some(s), _) => format!("{p}:{s}"),
        (Some(p), None, _) => format!("{p}:"),
        (None, _, Some(p)) => format!("p{p}:"),
        _ => format!("row{i}:"),
    }
}

fn state_of(raw: Option<&str>, unseen: bool) -> State {
    match raw {
        Some("blocked") => State::Waiting,
        _ if unseen => State::Unseen,
        Some("working") => State::Running,
        Some("idle") => State::Idle,
        Some("sleeping") => State::Sleeping,
        _ => State::Unknown,
    }
}

fn project_name(dir: Option<&str>) -> &str {
    dir.and_then(label::checkout_name).unwrap_or("?")
}

/// Swap fresh windows into their old seats and append the new ones in a fixed order (`build` marked every old one `gone`).
fn merge(old: &mut Vec<Window>, mut fresh: Vec<Window>) {
    for o in old.iter_mut() {
        if let Some(i) = fresh.iter().position(|f| f.key == o.key) {
            *o = fresh.remove(i);
        }
    }
    fresh.sort_by(|a, b| (&a.label, &a.key).cmp(&(&b.label, &b.key)));
    old.extend(fresh);
}

fn matches(row: &ProjectRow, terms: &[String]) -> bool {
    let mut text = row.name.to_lowercase();
    for w in row.claude.iter().chain(&row.codex).filter(|w| !w.gone) {
        for part in [w.number.as_deref(), Some(w.label.as_str()), Some(w.provider.as_str()), w.account.as_deref(), Some(w.state.name())].into_iter().flatten() {
            text.push('\n');
            text.push_str(&part.to_lowercase());
        }
    }
    terms.iter().all(|t| text.contains(t.as_str()))
}

/// `scan` is every supervised window; `saved_order` the project directories in the user's saved order
/// (it places a first open only); `prev` the seats of the last call; `query` the search box.
pub fn build(scan: &[ScanRow], state_dir: &Path, saved_order: &[String], prev: &Seats, query: &str) -> Panel {
    // The number is the one the window's own supervisor generation published, never the caller's guess.
    let cands: Vec<Candidate> = scan
        .iter()
        .map(|s| {
            let mut c = s.row.candidate.clone();
            c.address = match (c.supervisor_pid, c.supervisor_start.as_deref()) {
                (Some(p), Some(start)) => registry::read(state_dir, p, start).map(|r| r.address),
                _ => None,
            };
            c
        })
        .collect();
    let labels = label::labels(&cands);
    let mut fresh: Vec<Window> = vec![];
    let mut unconfirmed = 0;
    for (i, (s, c)) in scan.iter().zip(&cands).enumerate() {
        let Some(provider @ ("claude" | "codex")) = c.provider.as_deref() else {
            unconfirmed += 1;
            continue;
        };
        let ledger = Ledger::read(state_dir, c.provider.as_deref(), c.supervisor_pid, c.supervisor_start.as_deref());
        let state = state_of(c.state.as_deref(), ledger.done_unseen(c.state.as_deref()));
        fresh.push(Window {
            key: key_of(c, i),
            number: c.address.clone(),
            label: labels[i].shown.clone(),
            provider: provider.into(),
            project: project_name(c.directory.as_deref()).into(),
            directory: c.directory.clone(),
            state,
            account: s.account.clone(),
            since: s.since.clone(),
            reason: s.reason.clone(),
            done_at: (state == State::Unseen).then(|| ledger.progress.map(|p| p.last_turn.ended_at)).flatten(),
            asleep: c.state.as_deref() == Some("sleeping"),
            gone: false,
        });
    }

    let mut waiting: Vec<Window> = fresh.iter().filter(|w| w.state == State::Waiting).cloned().collect();
    waiting.sort_by(|a, b| a.since.is_none().cmp(&b.since.is_none()).then(a.since.cmp(&b.since)).then(a.label.cmp(&b.label)));
    let mut unseen: Vec<Window> = fresh.iter().filter(|w| w.state == State::Unseen).cloned().collect();
    unseen.sort_by(|a, b| b.done_at.cmp(&a.done_at).then(a.label.cmp(&b.label)));
    let windows = fresh.len();

    let mut seats = prev.0.clone();
    for r in &mut seats {
        r.claude.iter_mut().chain(&mut r.codex).for_each(|w| w.gone = true);
    }
    let mut dirs: Vec<Option<String>> = vec![];
    for w in &fresh {
        if !dirs.contains(&w.directory) {
            dirs.push(w.directory.clone());
        }
    }
    let rank = |d: &Option<String>| (d.as_ref().and_then(|d| saved_order.iter().position(|s| s == d)).unwrap_or(usize::MAX), project_name(d.as_deref()).to_lowercase(), d.clone());
    dirs.sort_by_key(rank);
    for dir in dirs {
        let at = match seats.iter().position(|r| r.directory == dir) {
            Some(i) => i,
            None => {
                seats.push(ProjectRow { name: project_name(dir.as_deref()).into(), directory: dir.clone(), claude: vec![], codex: vec![] });
                seats.len() - 1
            }
        };
        let (claude, codex): (Vec<Window>, Vec<Window>) = fresh.iter().filter(|w| w.directory == dir).cloned().partition(|w| w.provider == "claude");
        merge(&mut seats[at].claude, claude);
        merge(&mut seats[at].codex, codex);
    }

    let terms: Vec<String> = query.split_whitespace().map(str::to_lowercase).collect();
    let rows = if terms.is_empty() { seats.clone() } else { seats.iter().filter(|r| matches(r, &terms)).cloned().collect() };
    Panel { waiting, unseen, rows, seats: Seats(seats), unconfirmed, windows }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QuotaTone {
    Gray,
    Red,
    Orange,
    Green,
}

/// The footer ring's colour for the percent that remains: 0 gray, under 20 red, under 50 orange, else green.
/// A number that is not above zero (including NaN) is gray, never green.
pub fn quota_tone(remaining_percent: f64) -> QuotaTone {
    if remaining_percent.is_nan() || remaining_percent <= 0.0 {
        QuotaTone::Gray
    } else if remaining_percent < 20.0 {
        QuotaTone::Red
    } else if remaining_percent < 50.0 {
        QuotaTone::Orange
    } else {
        QuotaTone::Green
    }
}
