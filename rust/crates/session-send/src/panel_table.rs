//! The two-column table behind the Sessions page: one cell per project and provider, the load each
//! account carries, and the saved row order. Pure over `panel::build`'s rows; Swift only draws.

use crate::panel::{quota_tone, ProjectRow, QuotaTone, Seats, State, Window};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CellState {
    Empty,
    Ended,
    Waiting,
    Running,
    Asleep,
    Idle,
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cell {
    pub state: CellState,
    /// Live windows only (gone ones excluded).
    pub count: u32,
    /// Distinct account ids of the live windows, in seat order.
    pub accounts: Vec<String>,
    /// Live windows, the lead state first, then seat order: the menu a multi-window click opens.
    pub windows: Vec<Window>,
}

/// What a window reads as in a cell: a done-and-unseen turn is not shown, so it reads as the window itself is.
pub fn shown(w: &Window) -> CellState {
    match w.state {
        State::Waiting => CellState::Waiting,
        State::Running => CellState::Running,
        State::Sleeping => CellState::Asleep,
        State::Unseen if w.asleep => CellState::Asleep,
        State::Unseen | State::Idle => CellState::Idle,
        State::Unknown => CellState::Unknown,
    }
}

/// Most urgent first; `Empty` and `Ended` never come from a live window.
fn urgency(s: CellState) -> u8 {
    match s {
        CellState::Waiting => 0,
        CellState::Running => 1,
        CellState::Asleep => 2,
        CellState::Idle => 3,
        CellState::Unknown => 4,
        CellState::Empty | CellState::Ended => 5,
    }
}

pub fn cell(windows: &[Window]) -> Cell {
    let mut live: Vec<Window> = windows.iter().filter(|w| !w.gone).cloned().collect();
    live.sort_by_key(|w| urgency(shown(w))); // stable: equal urgency keeps seat order
    let mut accounts: Vec<String> = vec![];
    for a in windows.iter().filter(|w| !w.gone).filter_map(|w| w.account.as_ref()) {
        if !accounts.contains(a) {
            accounts.push(a.clone());
        }
    }
    let state = match live.first() {
        Some(lead) => shown(lead),
        None if windows.is_empty() => CellState::Empty,
        None => CellState::Ended,
    };
    Cell { state, count: live.len() as u32, accounts, windows: live }
}

/// One account's quota readings: every window's percent left (the fleet's own numbers, not picked here).
#[derive(Clone, Debug, PartialEq)]
pub struct AccountQuota {
    pub id: String,
    pub provider: String,
    pub remaining: Vec<f64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct AccountLoad {
    /// None = windows on an id no account matches.
    pub id: Option<String>,
    pub provider: String,
    pub windows: u32,
    pub waiting: u32,
    /// The tightest window's percent left; None when no reading.
    pub remaining: Option<f64>,
    pub tone: QuotaTone,
}

/// Claude before Codex, then most windows first, then id (the unmatched line last among equals).
pub fn accounts(rows: &[ProjectRow], quotas: &[AccountQuota]) -> Vec<AccountLoad> {
    let mut loads: Vec<AccountLoad> = vec![];
    for w in rows.iter().flat_map(|r| r.claude.iter().chain(&r.codex)).filter(|w| !w.gone) {
        let id = w.account.as_ref().filter(|a| quotas.iter().any(|q| &q.id == *a)).cloned();
        let at = match loads.iter().position(|l| l.id == id && l.provider == w.provider) {
            Some(i) => i,
            None => {
                let remaining = id.as_ref().and_then(|id| {
                    quotas.iter().filter(|q| &q.id == id).flat_map(|q| q.remaining.iter().copied()).filter(|p| p.is_finite() && *p >= 0.0).reduce(f64::min)
                });
                loads.push(AccountLoad { id, provider: w.provider.clone(), windows: 0, waiting: 0, remaining, tone: remaining.map_or(QuotaTone::Gray, quota_tone) });
                loads.len() - 1
            }
        };
        loads[at].windows += 1;
        loads[at].waiting += u32::from(w.state == State::Waiting);
    }
    loads.sort_by(|a, b| {
        (a.provider != "claude", std::cmp::Reverse(a.windows), a.id.is_none(), &a.id).cmp(&(b.provider != "claude", std::cmp::Reverse(b.windows), b.id.is_none(), &b.id))
    });
    loads
}

/// Seats in the saved project order; rows it does not name (or without a directory) keep their relative order at the end.
pub fn reorder(seats: &Seats, order: &[String]) -> Seats {
    let mut rows = seats.0.clone();
    rows.sort_by_key(|r| r.directory.as_ref().and_then(|d| order.iter().position(|o| o == d)).unwrap_or(usize::MAX));
    Seats(rows)
}

#[derive(Clone, Debug, PartialEq)]
pub struct TableRow {
    pub directory: Option<String>,
    pub name: String,
    pub claude: Cell,
    pub codex: Cell,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Table {
    pub rows: Vec<TableRow>,
    pub accounts: Vec<AccountLoad>,
    /// Live windows in the rows.
    pub windows: u32,
}

/// The whole table for the rows `panel::build` kept. With `sort_by_state` the rows go by their most
/// urgent cell, the ones asking for somebody first; rows of equal urgency keep their order.
pub fn table(rows: &[ProjectRow], quotas: &[AccountQuota], sort_by_state: bool) -> Table {
    let mut rows_out: Vec<TableRow> = rows.iter().map(|r| TableRow { directory: r.directory.clone(), name: r.name.clone(), claude: cell(&r.claude), codex: cell(&r.codex) }).collect();
    if sort_by_state {
        rows_out.sort_by_key(|r| urgency(r.claude.state).min(urgency(r.codex.state)));
    }
    let windows = rows_out.iter().map(|r| r.claude.count + r.codex.count).sum();
    Table { rows: rows_out, accounts: accounts(rows, quotas), windows }
}

/// One window's load, or one project's leftovers, as the sampler read them.
#[derive(Clone, Debug, PartialEq)]
pub struct LoadPart {
    pub processes: u32,
    /// None until the sampler has read it twice.
    pub cpu: Option<f64>,
    pub memory: u64,
    /// A window whose processes an outer window already counts: its own figures are not added again.
    pub nested: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MachineTotal {
    pub processes: u32,
    /// None when no part has a reading; otherwise the sum of the parts that have one.
    pub cpu: Option<f64>,
    pub memory: u64,
}

/// What the supervised windows and the work no window accounts for cost the machine together: each
/// process once (a nested window adds nothing), every leftover included.
pub fn machine_total(windows: &[LoadPart], strays: &[LoadPart]) -> MachineTotal {
    let parts: Vec<&LoadPart> = windows.iter().filter(|w| !w.nested).chain(strays).collect();
    let readings: Vec<f64> = parts.iter().filter_map(|p| p.cpu).collect();
    MachineTotal {
        processes: parts.iter().map(|p| p.processes).sum(),
        cpu: (!readings.is_empty()).then(|| readings.iter().sum()),
        memory: parts.iter().map(|p| p.memory).sum(),
    }
}

/// The edge picker uses the same checkout identity as the session table. Keep
/// unrecognised providers accessible without attributing them to either column.
pub struct PickerSession {
    pub id: String,
    pub directory: Option<String>,
    pub provider: Option<String>,
    pub state: State,
    pub since_ms: Option<i64>,
    pub activity_ms: Option<i64>,
    pub included: bool,
}

#[derive(Default)]
pub struct PickerProject {
    pub key: String,
    pub cells: std::collections::HashMap<String, Vec<String>>,
}

#[derive(Default)]
pub struct Picker {
    pub rows: Vec<PickerProject>,
    pub projects: u32,
    pub sessions: u32,
    pub columns: Vec<(String, u32)>,
    pub waiting: u32,
    pub running: u32,
}

/// Count the full roster before filtering. The first visible session encountered
/// determines the project's priority, including the oldest unanswered request.
pub fn picker(mut sessions: Vec<PickerSession>) -> Picker {
    use std::collections::{HashMap, HashSet};
    let mut result = Picker::default();
    let mut projects = HashSet::new();
    let mut positions = HashMap::new();
    let mut counts = HashMap::new();
    sessions.sort_by_key(|s| {
        let recent = s.activity_ms.or(s.since_ms).map_or(i64::MAX, i64::saturating_neg);
        match s.state {
            State::Waiting => (0, s.since_ms.unwrap_or(i64::MAX)),
            State::Running => (1, recent),
            State::Idle | State::Unseen => (2, recent),
            State::Sleeping => (3, recent),
            State::Unknown => (4, recent),
        }
    });
    for s in sessions {
        let key = match s.directory.filter(|d| !d.is_empty()) {
            Some(dir) => format!("dir:{dir}"),
            None => format!("session:{}", s.id),
        };
        projects.insert(key.clone());
        result.sessions += 1;
        let provider = s.provider.unwrap_or_default();
        *counts.entry(provider.clone()).or_insert(0u32) += 1;
        result.waiting += u32::from(s.state == State::Waiting);
        result.running += u32::from(s.state == State::Running);
        if !s.included {
            continue;
        }
        let index = positions.entry(key.clone()).or_insert_with(|| {
            result.rows.push(PickerProject { key, ..Default::default() });
            result.rows.len() - 1
        });
        result.rows[*index].cells.entry(provider).or_default().push(s.id);
    }
    // Keep the familiar pair first. New providers get their own stable column.
    result.columns = counts.into_iter().collect();
    result.columns.sort_by(|(a, _), (b, _)| {
        let rank = |id: &str| match id {
            "claude" => 0,
            "codex" => 1,
            "" => 3,
            _ => 2,
        };
        (rank(a), a).cmp(&(rank(b), b))
    });
    result.projects = projects.len() as u32;
    result
}
