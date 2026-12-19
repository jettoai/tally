//! UniFFI surface of `session-send::panel` and `agent-census::external`: the merged Sessions page's
//! snapshot. Swift hands over the roster it scanned plus the last seats and the search text, and takes
//! back the whole page; grouping, order, unseen and the colour tone are all decided in those crates.
use crate::uniffi_agent_census::{census_supervisors, FfiCensusSupervisor};
use crate::uniffi_sessionsend::{rows as candidate_rows, FfiSendCandidate};
use std::path::Path;
use tally_agent_census as ac;
use tally_session_send::listing::ListRow;
use tally_session_send::panel as p;

#[derive(uniffi::Record)]
pub struct FfiPanelScanRow {
    pub candidate: FfiSendCandidate,
    pub account: Option<String>,
    /// ISO 8601, as the supervisor wrote them.
    pub since: Option<String>,
    pub reason: Option<String>,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiPanelState {
    Waiting,
    Running,
    Idle,
    Unseen,
    Sleeping,
    Unknown,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiPanelWindow {
    pub key: String,
    pub number: Option<String>,
    pub label: String,
    pub provider: String,
    pub project: String,
    pub directory: Option<String>,
    pub state: FfiPanelState,
    pub account: Option<String>,
    pub since: Option<String>,
    pub reason: Option<String>,
    pub done_at: Option<String>,
    pub asleep: bool,
    pub gone: bool,
}

#[derive(uniffi::Record, Clone)]
pub struct FfiPanelRow {
    pub directory: Option<String>,
    pub name: String,
    pub claude: Vec<FfiPanelWindow>,
    pub codex: Vec<FfiPanelWindow>,
}

#[derive(uniffi::Record)]
pub struct FfiPanel {
    pub waiting: Vec<FfiPanelWindow>,
    pub unseen: Vec<FfiPanelWindow>,
    pub rows: Vec<FfiPanelRow>,
    /// Every seat; hand it back on the next call.
    pub seats: Vec<FfiPanelRow>,
    pub unconfirmed: u32,
    pub windows: u32,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiQuotaTone {
    Gray,
    Red,
    Orange,
    Green,
}

#[derive(uniffi::Record)]
pub struct FfiPanelExternal {
    pub pid: u32,
    pub process_start_us: i64,
    pub provider: String,
    pub directory: Option<String>,
    pub terminal: Option<String>,
    pub terminal_host: String,
    pub state: String,
}

#[derive(uniffi::Enum)]
pub enum FfiPanelExternals {
    /// No census taken yet: show nothing.
    NotScanned,
    /// A census was taken; empty means it found none.
    Scanned { windows: Vec<FfiPanelExternal> },
}

fn state_in(s: p::State) -> FfiPanelState {
    match s {
        p::State::Waiting => FfiPanelState::Waiting,
        p::State::Running => FfiPanelState::Running,
        p::State::Idle => FfiPanelState::Idle,
        p::State::Unseen => FfiPanelState::Unseen,
        p::State::Sleeping => FfiPanelState::Sleeping,
        p::State::Unknown => FfiPanelState::Unknown,
    }
}

pub(crate) fn state_out(s: FfiPanelState) -> p::State {
    match s {
        FfiPanelState::Waiting => p::State::Waiting,
        FfiPanelState::Running => p::State::Running,
        FfiPanelState::Idle => p::State::Idle,
        FfiPanelState::Unseen => p::State::Unseen,
        FfiPanelState::Sleeping => p::State::Sleeping,
        FfiPanelState::Unknown => p::State::Unknown,
    }
}

pub(crate) fn window_in(w: p::Window) -> FfiPanelWindow {
    FfiPanelWindow {
        key: w.key,
        number: w.number,
        label: w.label,
        provider: w.provider,
        project: w.project,
        directory: w.directory,
        state: state_in(w.state),
        account: w.account,
        since: w.since,
        reason: w.reason,
        done_at: w.done_at,
        asleep: w.asleep,
        gone: w.gone,
    }
}

pub(crate) fn window_out(w: FfiPanelWindow) -> p::Window {
    p::Window {
        key: w.key,
        number: w.number,
        label: w.label,
        provider: w.provider,
        project: w.project,
        directory: w.directory,
        state: state_out(w.state),
        account: w.account,
        since: w.since,
        reason: w.reason,
        done_at: w.done_at,
        asleep: w.asleep,
        gone: w.gone,
    }
}

pub(crate) fn row_in(r: p::ProjectRow) -> FfiPanelRow {
    FfiPanelRow { directory: r.directory, name: r.name, claude: r.claude.into_iter().map(window_in).collect(), codex: r.codex.into_iter().map(window_in).collect() }
}

pub(crate) fn row_out(r: FfiPanelRow) -> p::ProjectRow {
    p::ProjectRow { directory: r.directory, name: r.name, claude: r.claude.into_iter().map(window_out).collect(), codex: r.codex.into_iter().map(window_out).collect() }
}

fn panel_in(x: p::Panel) -> FfiPanel {
    FfiPanel {
        waiting: x.waiting.into_iter().map(window_in).collect(),
        unseen: x.unseen.into_iter().map(window_in).collect(),
        rows: x.rows.into_iter().map(row_in).collect(),
        seats: x.seats.0.into_iter().map(row_in).collect(),
        unconfirmed: x.unconfirmed as u32,
        windows: x.windows as u32,
    }
}

/// The checkout spelled once: a symlinked path and its target are one project. The panel groups by
/// this string, so it is made here, in front of `build`, rather than trusted from the caller.
fn resolved(dir: String) -> String {
    std::fs::canonicalize(&dir).map(|p| p.to_string_lossy().into_owned()).unwrap_or(dir)
}

/// The page for what Swift scanned. `seats` is `FfiPanel::seats` of the last call (empty = a reopened
/// panel), `saved_order` the saved project directories (places a first open only), `query` the search box.
/// `state_dir` is where the window numbers and the done-and-unseen ledgers are read from.
#[uniffi::export]
pub fn session_panel_build(scan: Vec<FfiPanelScanRow>, state_dir: String, saved_order: Vec<String>, seats: Vec<FfiPanelRow>, query: String) -> FfiPanel {
    let (cands, extra): (Vec<_>, Vec<_>) = scan.into_iter().map(|r| (r.candidate, (r.account, r.since, r.reason))).unzip();
    let rows: Vec<p::ScanRow> = candidate_rows(cands)
        .into_iter()
        .zip(extra)
        .map(|(mut c, (account, since, reason))| {
            c.directory = c.directory.map(resolved);
            p::ScanRow { row: ListRow { candidate: c, ..Default::default() }, account, since, reason }
        })
        .collect();
    let saved: Vec<String> = saved_order.into_iter().map(resolved).collect();
    let prev = p::Seats(seats.into_iter().map(row_out).collect());
    panel_in(p::build(&rows, Path::new(&state_dir), &saved, &prev, &query))
}

/// The footer ring's colour for the percent of quota that remains.
#[uniffi::export]
pub fn session_quota_tone(remaining_percent: f64) -> FfiQuotaTone {
    tone_in(p::quota_tone(remaining_percent))
}

pub(crate) fn tone_in(t: p::QuotaTone) -> FfiQuotaTone {
    match t {
        p::QuotaTone::Gray => FfiQuotaTone::Gray,
        p::QuotaTone::Red => FfiQuotaTone::Red,
        p::QuotaTone::Orange => FfiQuotaTone::Orange,
        p::QuotaTone::Green => FfiQuotaTone::Green,
    }
}

/// The interactive Claude and Codex windows Tally did not start, from a quiet census (no screen is read).
/// Slow next to the roster scan: the caller runs it in the background and keeps the last answer.
#[uniffi::export]
pub fn session_panel_externals(supervisors: Vec<FfiCensusSupervisor>, account_ids: Vec<String>, home: String) -> FfiPanelExternals {
    let census = ac::census_quiet(&census_supervisors(supervisors), &account_ids, &home);
    match ac::external::panel_externals(Some(&census)) {
        ac::external::PanelExternals::NotScanned => FfiPanelExternals::NotScanned,
        ac::external::PanelExternals::Scanned(found) => FfiPanelExternals::Scanned {
            windows: found
                .into_iter()
                .map(|e| FfiPanelExternal {
                    pid: e.pid,
                    process_start_us: e.process_start_us,
                    provider: e.provider.name().into(),
                    directory: e.directory,
                    terminal: e.terminal,
                    terminal_host: e.terminal_host,
                    state: e.state.into(),
                })
                .collect(),
        },
    }
}

/// One demo window: (supervisor pid, number, provider, checkout, state, minutes in it, reason, finished turns, account).
type Demo = (u32, &'static str, &'static str, &'static str, Option<&'static str>, i64, Option<&'static str>, u32, &'static str);

const DEMO_START: &str = "1796648400000000";
const C: &str = "claude:demo-Claude";
const C3: &str = "claude:demo-Claude 3";
const X2: &str = "codex:demo-Codex 2";
const X4: &str = "codex:demo-Codex 4";
const DEMO: [Demo; 24] = [
    (90001, "t1a", "claude", "/Users/you/workspace/atlas", Some("blocked"), 12, Some("Allow this edit to src/search.rs?"), 0, C3),
    (90002, "t1b", "codex", "/Users/you/workspace/atlas", Some("working"), 3, None, 0, X2),
    (90003, "t2a", "claude", "/Users/you/workspace/relay", Some("idle"), 26, None, 1, C3),
    (90004, "t2b", "claude", "/Users/you/workspace/relay", Some("idle"), 40, None, 0, C3),
    (90005, "t3a", "codex", "/Users/you/workspace/ledger", Some("sleeping"), 300, None, 1, X2),
    (90006, "t4a", "claude", "/Users/you/workspace/beacon", Some("working"), 1, None, 0, C3),
    (90007, "t4b", "claude", "/Users/you/workspace/beacon", Some("working"), 5, None, 0, C3),
    (90008, "t4c", "codex", "/Users/you/workspace/beacon", Some("idle"), 9, None, 0, X2),
    (90009, "t5a", "codex", "/Users/you/workspace/dune", Some("blocked"), 3, Some("Run the migration?"), 0, X4),
    (90010, "t6a", "claude", "/Users/you/workspace/cinder", None, 0, None, 0, C),
    (90011, "t7a", "claude", "/Users/you/workspace/harbor", Some("working"), 7, None, 0, C),
    (90012, "t7b", "codex", "/Users/you/workspace/harbor", Some("working"), 2, None, 0, X2),
    (90013, "t8a", "claude", "/Users/you/workspace/quill", Some("idle"), 15, None, 0, C),
    (90014, "t8b", "codex", "/Users/you/workspace/quill", Some("idle"), 22, None, 0, X2),
    (90015, "t9a", "claude", "/Users/you/workspace/ember", Some("working"), 4, None, 0, C3),
    (90016, "t9b", "codex", "/Users/you/workspace/ember", Some("idle"), 31, None, 0, X4),
    (90017, "t10a", "claude", "/Users/you/workspace/forge", Some("idle"), 18, None, 0, C3),
    (90018, "t10b", "codex", "/Users/you/workspace/forge", Some("working"), 6, None, 0, X2),
    (90019, "t11a", "claude", "/Users/you/workspace/grove", Some("working"), 2, None, 0, C),
    (90020, "t12a", "claude", "/Users/you/workspace/inlet", Some("idle"), 50, None, 0, C3),
    (90021, "t12b", "codex", "/Users/you/workspace/inlet", Some("idle"), 12, None, 0, X2),
    (90022, "t13a", "claude", "/Users/you/workspace/knoll", Some("working"), 8, None, 0, C),
    (90023, "t14a", "claude", "/Users/you/workspace/jetty", Some("idle"), 33, None, 0, C),
    (90024, "t14b", "codex", "/Users/you/workspace/jetty", Some("working"), 1, None, 0, X4),
];

/// The page a capture shows: invented windows with invented supervisor pids, their numbers and finished
/// turns written into a scratch folder that is removed again. Nothing here reads this machine.
#[uniffi::export]
pub fn session_panel_demo(seats: Vec<FfiPanelRow>, query: String) -> FfiPanel {
    static CALLS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    // One folder per call: two captures at once must not remove each other's sidecars.
    let dir = std::env::temp_dir().join(format!("tally-panel-demo-{}-{}", std::process::id(), CALLS.fetch_add(1, std::sync::atomic::Ordering::SeqCst)));
    let _ = std::fs::create_dir_all(&dir);
    let now_us = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_micros() as i64);
    let mut scan = vec![];
    for (pid, number, provider, checkout, state, minutes, reason, turns, account) in DEMO {
        let record = tally_session_send::registry::Record {
            version: tally_session_send::registry::VERSION,
            address: number.into(),
            supervisor_pid: pid,
            supervisor_start: DEMO_START.into(),
            provider: provider.into(),
            checkout: None,
            phase: "idle".into(),
            child_pid: None,
            child_start: None,
            conversation_id: None,
            binding_id: "demo".into(),
            exact: true,
            interrupt: false,
        };
        let _ = std::fs::write(tally_session_send::registry::path(&dir, pid), serde_json::to_vec(&record).unwrap_or_default());
        let at = ac::registry::format_iso_utc(now_us - 60_000_000).replace('Z', ".000Z");
        let ends: Vec<_> = (1..=turns)
            .map(|i| claude_state::NativeTurnEnd { conversation_id: "demo".into(), turn_id: format!("t{i}"), at: at.clone(), outcome: "completed".into() })
            .collect();
        if turns > 0 {
            let commit = if provider == "codex" { tally_session_send::progress::commit_codex } else { tally_session_send::progress::commit };
            let _ = commit(&dir, pid, DEMO_START, &ends);
        }
        scan.push(FfiPanelScanRow {
            candidate: FfiSendCandidate {
                address: None,
                pid: None,
                supervisor_pid: Some(pid),
                directory: Some(checkout.into()),
                provider: Some(provider.into()),
                state: state.map(Into::into),
                supervisor_start: Some(DEMO_START.into()),
                binding_id: None,
            },
            account: Some(account.into()),
            since: state.map(|_| ac::registry::format_iso_utc(now_us - minutes * 60_000_000)),
            reason: reason.map(Into::into),
        });
    }
    let panel = session_panel_build(scan, dir.to_string_lossy().into_owned(), vec![], seats, query);
    let _ = std::fs::remove_dir_all(&dir);
    panel
}

#[cfg(test)]
mod tests {
    use super::*;

    fn keys(rows: &[FfiPanelWindow]) -> Vec<String> {
        rows.iter().map(|w| w.key.clone()).collect()
    }

    fn scratch(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("tally-ffi-panel-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn row(sup: u32, start: &str, dir: &str, state: &str) -> FfiPanelScanRow {
        FfiPanelScanRow {
            candidate: FfiSendCandidate {
                address: None,
                pid: None,
                supervisor_pid: Some(sup),
                directory: Some(dir.into()),
                provider: Some("claude".into()),
                state: Some(state.into()),
                supervisor_start: Some(start.into()),
                binding_id: None,
            },
            account: None,
            since: None,
            reason: None,
        }
    }

    #[test]
    fn the_demo_page_has_its_inbox_numbers_and_seats_without_one_live_process() {
        let page = session_panel_demo(vec![], String::new());
        assert_eq!(keys(&page.waiting), ["90001:1796648400000000", "90009:1796648400000000"], "the 12 minute wait leads the 3 minute one");
        assert_eq!(page.unseen.len(), 2, "the idle window and the sleeping one that finished a turn");
        assert_eq!(page.windows, 24);
        assert!(page.rows.iter().flat_map(|r| r.claude.iter().chain(&r.codex)).all(|w| w.number.is_some() && w.key.starts_with("900")));
        // The returned seats go back in and nothing moves.
        let again = session_panel_demo(page.seats.clone(), String::new());
        let names = |p: &FfiPanel| p.rows.iter().map(|r| r.name.clone()).collect::<Vec<_>>();
        assert_eq!(names(&again), names(&page));
    }

    #[test]
    fn a_symlinked_checkout_and_its_target_are_one_row() {
        let d = scratch("symlink");
        let real = d.join("app");
        std::fs::create_dir_all(&real).unwrap();
        let link = d.join("app-link");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let scan = vec![row(10, "1", real.to_str().unwrap(), "idle"), row(11, "1", link.to_str().unwrap(), "idle")];
        let page = session_panel_build(scan, d.to_string_lossy().into(), vec![], vec![], String::new());
        assert_eq!(page.rows.len(), 1);
        assert_eq!(page.rows[0].claude.len(), 2);
    }

    #[test]
    fn a_window_of_another_generation_than_its_ledger_is_neither_numbered_nor_unseen() {
        let d = scratch("stale");
        let end = claude_state::NativeTurnEnd { conversation_id: "c".into(), turn_id: "t1".into(), at: "2026-12-12T10:00:01.000Z".into(), outcome: "completed".into() };
        tally_session_send::progress::commit(&d, 10, "1", &[end]).unwrap();
        let record = tally_session_send::registry::Record {
            version: tally_session_send::registry::VERSION,
            address: "t1a".into(),
            supervisor_pid: 10,
            supervisor_start: "1".into(),
            provider: "claude".into(),
            checkout: None,
            phase: "idle".into(),
            child_pid: None,
            child_start: None,
            conversation_id: None,
            binding_id: "b".into(),
            exact: true,
            interrupt: false,
        };
        std::fs::write(tally_session_send::registry::path(&d, 10), serde_json::to_vec(&record).unwrap()).unwrap();
        let build = |start: &str| session_panel_build(vec![row(10, start, "/w/app", "idle")], d.to_string_lossy().into(), vec![], vec![], String::new());
        let (same, reused) = (build("1"), build("2"));
        assert_eq!((same.unseen.len(), same.rows[0].claude[0].number.as_deref()), (1, Some("t1a")));
        assert!(reused.unseen.is_empty() && reused.rows[0].claude[0].number.is_none(), "a reused pid inherits nothing");
    }

    #[test]
    fn the_tone_follows_the_rust_thresholds() {
        let at = |x| session_quota_tone(x);
        assert_eq!([at(0.0), at(19.9), at(20.0), at(49.9), at(50.0), at(f64::NAN)], [FfiQuotaTone::Gray, FfiQuotaTone::Red, FfiQuotaTone::Orange, FfiQuotaTone::Orange, FfiQuotaTone::Green, FfiQuotaTone::Gray]);
    }
}
