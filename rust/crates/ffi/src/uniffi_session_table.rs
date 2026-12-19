//! UniFFI surface of `session-send::panel_table`: the Sessions page as a two-column table. Swift hands
//! over the rows of the last panel snapshot plus each account's quota readings and draws what comes back;
//! the lead state of a cell, the live counts, the tightest percent and the row order are decided in Rust.
use crate::uniffi_session_panel::{row_in, row_out, tone_in, window_in, FfiPanelRow, FfiPanelWindow, FfiQuotaTone};
use tally_session_send::panel::Seats;
use tally_session_send::panel_table as t;

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiCellState {
    Empty,
    Ended,
    Waiting,
    Running,
    Asleep,
    Idle,
    Unknown,
}

#[derive(uniffi::Record)]
pub struct FfiPanelCell {
    pub state: FfiCellState,
    pub count: u32,
    pub accounts: Vec<String>,
    pub windows: Vec<FfiPanelWindow>,
}

#[derive(uniffi::Record)]
pub struct FfiTableRow {
    pub directory: Option<String>,
    pub name: String,
    pub claude: FfiPanelCell,
    pub codex: FfiPanelCell,
}

/// One account's percent left per window, as the usage page reads them; Rust picks the tightest.
#[derive(uniffi::Record)]
pub struct FfiAccountQuota {
    pub id: String,
    pub provider: String,
    pub remaining: Vec<f64>,
}

#[derive(uniffi::Record)]
pub struct FfiAccountLoad {
    /// None: windows on an id no account matches.
    pub id: Option<String>,
    pub provider: String,
    pub windows: u32,
    pub waiting: u32,
    pub remaining: Option<f64>,
    pub tone: FfiQuotaTone,
}

#[derive(uniffi::Record)]
pub struct FfiPanelTable {
    pub rows: Vec<FfiTableRow>,
    pub accounts: Vec<FfiAccountLoad>,
    /// Live windows in the rows.
    pub windows: u32,
}

fn cell_state(s: t::CellState) -> FfiCellState {
    match s {
        t::CellState::Empty => FfiCellState::Empty,
        t::CellState::Ended => FfiCellState::Ended,
        t::CellState::Waiting => FfiCellState::Waiting,
        t::CellState::Running => FfiCellState::Running,
        t::CellState::Asleep => FfiCellState::Asleep,
        t::CellState::Idle => FfiCellState::Idle,
        t::CellState::Unknown => FfiCellState::Unknown,
    }
}

fn cell_in(c: t::Cell) -> FfiPanelCell {
    FfiPanelCell { state: cell_state(c.state), count: c.count, accounts: c.accounts, windows: c.windows.into_iter().map(window_in).collect() }
}

/// The whole table for `FfiPanel::rows` (what the search keeps) and the accounts' quota readings.
#[uniffi::export]
pub fn session_panel_table(rows: Vec<FfiPanelRow>, quotas: Vec<FfiAccountQuota>, sort_by_state: bool) -> FfiPanelTable {
    let rows: Vec<_> = rows.into_iter().map(row_out).collect();
    let quotas: Vec<_> = quotas.into_iter().map(|q| t::AccountQuota { id: q.id, provider: q.provider, remaining: q.remaining }).collect();
    let table = t::table(&rows, &quotas, sort_by_state);
    FfiPanelTable {
        rows: table.rows.into_iter().map(|r| FfiTableRow { directory: r.directory, name: r.name, claude: cell_in(r.claude), codex: cell_in(r.codex) }).collect(),
        accounts: table
            .accounts
            .into_iter()
            .map(|a| FfiAccountLoad { id: a.id, provider: a.provider, windows: a.windows, waiting: a.waiting, remaining: a.remaining, tone: tone_in(a.tone) })
            .collect(),
        windows: table.windows,
    }
}

/// What one window reads as in the table (a menu item, a hover line): the same rule the cells use.
#[uniffi::export]
pub fn session_window_shown(window: FfiPanelWindow) -> FfiCellState {
    cell_state(t::shown(&crate::uniffi_session_panel::window_out(window)))
}

/// `FfiPanel::seats` in the saved project order (directories); rows the order does not name keep their order at the end.
#[uniffi::export]
pub fn session_panel_reorder(seats: Vec<FfiPanelRow>, order: Vec<String>) -> Vec<FfiPanelRow> {
    let seats = Seats(seats.into_iter().map(row_out).collect());
    t::reorder(&seats, &order).0.into_iter().map(row_in).collect()
}

/// One window's or one project's leftover load, as the sampler read it.
#[derive(uniffi::Record)]
pub struct FfiLoadPart {
    pub processes: u32,
    pub cpu: Option<f64>,
    pub memory: u64,
    pub nested: bool,
}

#[derive(uniffi::Record)]
pub struct FfiMachineTotal {
    pub processes: u32,
    pub cpu: Option<f64>,
    pub memory: u64,
}

/// The "This Mac" total: every window's load once (nested ones add nothing) plus every leftover.
#[uniffi::export]
pub fn session_machine_total(windows: Vec<FfiLoadPart>, strays: Vec<FfiLoadPart>) -> FfiMachineTotal {
    let part = |p: FfiLoadPart| t::LoadPart { processes: p.processes, cpu: p.cpu, memory: p.memory, nested: p.nested };
    let total = t::machine_total(&windows.into_iter().map(part).collect::<Vec<_>>(), &strays.into_iter().map(part).collect::<Vec<_>>());
    FfiMachineTotal { processes: total.processes, cpu: total.cpu, memory: total.memory }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::uniffi_session_panel::session_panel_demo;

    fn demo_table() -> FfiPanelTable {
        session_panel_table(session_panel_demo(vec![], String::new()).rows, vec![], false)
    }

    #[test]
    fn the_demo_table_has_14_rows_and_both_waiting_cells() {
        let t = demo_table();
        assert_eq!((t.rows.len(), t.windows), (14, 24));
        let waiting: Vec<(&str, &str)> = t
            .rows
            .iter()
            .flat_map(|r| [("claude", &r.claude), ("codex", &r.codex)].into_iter().filter(|(_, c)| c.state == FfiCellState::Waiting).map(|(p, _)| (r.name.as_str(), p)))
            .collect();
        assert_eq!(waiting, [("atlas", "claude"), ("dune", "codex")]);
        assert_eq!(t.accounts.iter().map(|a| a.windows).sum::<u32>(), t.windows, "the account lines add up to the table");
        let two_window_cells = t.rows.iter().flat_map(|r| [&r.claude, &r.codex]).filter(|c| c.count == 2).count();
        assert_eq!(two_window_cells, 2);
    }

    #[test]
    fn asleep_crosses_the_ffi() {
        let t = demo_table();
        let ledger = t.rows.iter().find(|r| r.name == "ledger").unwrap();
        assert_eq!(ledger.codex.state, FfiCellState::Asleep, "a sleeping window that finished a turn reads asleep, not idle");
        assert!(ledger.codex.windows[0].asleep);
        assert_eq!(ledger.claude.state, FfiCellState::Empty);
        assert_eq!(session_window_shown(ledger.codex.windows[0].clone()), FfiCellState::Asleep, "one window reads as its cell does");
    }

    #[test]
    fn reorder_crosses_the_ffi_and_leaves_the_rest_in_place() {
        let seats = session_panel_demo(vec![], String::new()).seats;
        let names = |s: &[FfiPanelRow]| s.iter().map(|r| r.name.clone()).collect::<Vec<_>>();
        let order = ["/Users/you/workspace/dune".to_string()];
        let moved = session_panel_reorder(seats.clone(), order.to_vec());
        let mut rest = names(&seats);
        rest.retain(|n| n != "dune");
        assert_eq!(names(&moved)[0], "dune");
        assert_eq!(names(&moved)[1..], rest[..]);
    }
}

#[derive(uniffi::Record)]
pub struct FfiPickerSession {
    pub id: String,
    pub directory: Option<String>,
    pub provider: Option<String>,
    pub state: crate::uniffi_session_panel::FfiPanelState,
    pub since_ms: Option<i64>,
    pub activity_ms: Option<i64>,
    pub included: bool,
}

#[derive(uniffi::Record)]
pub struct FfiPickerProject {
    pub key: String,
    pub cells: std::collections::HashMap<String, Vec<String>>,
}

#[derive(uniffi::Record)]
pub struct FfiPickerColumn {
    pub id: String,
    pub count: u32,
}

#[derive(uniffi::Record)]
pub struct FfiProjectPicker {
    pub rows: Vec<FfiPickerProject>,
    pub projects: u32,
    pub sessions: u32,
    pub columns: Vec<FfiPickerColumn>,
    pub waiting: u32,
    pub running: u32,
}

#[uniffi::export]
pub fn session_project_picker(sessions: Vec<FfiPickerSession>) -> FfiProjectPicker {
    let picker = t::picker(sessions.into_iter().map(|s| t::PickerSession {
        id: s.id,
        directory: s.directory,
        provider: s.provider,
        state: crate::uniffi_session_panel::state_out(s.state),
        since_ms: s.since_ms,
        activity_ms: s.activity_ms,
        included: s.included,
    }).collect());
    FfiProjectPicker {
        rows: picker.rows.into_iter().map(|r| FfiPickerProject {
            key: r.key, cells: r.cells,
        }).collect(),
        projects: picker.projects,
        sessions: picker.sessions,
        columns: picker.columns.into_iter().map(|(id, count)| FfiPickerColumn { id, count }).collect(),
        waiting: picker.waiting,
        running: picker.running,
    }
}
