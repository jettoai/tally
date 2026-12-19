//! The two-column table (`panel_table`): one cell per project and provider, the load per account, the saved row order.
mod common;
use claude_state::NativeTurnEnd;
use std::path::Path;
use tally_session_send::listing::ListRow;
use tally_session_send::panel::{build, ProjectRow, QuotaTone, ScanRow, Seats, State, Window};
use tally_session_send::panel_table::{accounts, cell, machine_total, reorder, shown, table, AccountQuota, CellState, LoadPart};
use tally_session_send::progress::commit;
use tally_session_send::registry::{self, Record};
use tally_session_send::resolve::Candidate;

const START: &str = "1796648400000000";

fn win(key: &str, provider: &str, state: State, account: Option<&str>) -> Window {
    Window {
        key: key.into(),
        number: None,
        label: key.into(),
        provider: provider.into(),
        project: "p".into(),
        directory: Some("/w/p".into()),
        state,
        account: account.map(Into::into),
        since: None,
        reason: None,
        done_at: None,
        asleep: false,
        gone: false,
    }
}

fn gone(mut w: Window) -> Window {
    w.gone = true;
    w
}

fn row(name: &str, claude: Vec<Window>, codex: Vec<Window>) -> ProjectRow {
    ProjectRow { directory: Some(format!("/w/{name}")), name: name.into(), claude, codex }
}

fn quota(id: &str, remaining: &[f64]) -> AccountQuota {
    AccountQuota { id: id.into(), provider: id.split(':').next().unwrap().into(), remaining: remaining.to_vec() }
}

fn keys(ws: &[Window]) -> Vec<&str> {
    ws.iter().map(|w| w.key.as_str()).collect()
}

/// A scanned window of supervisor `sup`; its sidecar is written so the window carries a number.
fn scan(state_dir: &Path, sup: u32, dir: &str, provider: &str, state: &str, account: Option<&str>) -> ScanRow {
    let rec = Record {
        version: registry::VERSION,
        address: format!("t{sup}"),
        supervisor_pid: sup,
        supervisor_start: START.into(),
        provider: provider.into(),
        checkout: None,
        phase: "idle".into(),
        child_pid: None,
        child_start: None,
        conversation_id: None,
        binding_id: "B".into(),
        exact: true,
        interrupt: false,
    };
    std::fs::write(registry::path(state_dir, sup), serde_json::to_vec(&rec).unwrap()).unwrap();
    ScanRow {
        row: ListRow {
            candidate: Candidate {
                pid: Some(sup + 1),
                supervisor_pid: Some(sup),
                directory: Some(dir.into()),
                provider: Some(provider.into()),
                state: Some(state.into()),
                supervisor_start: Some(START.into()),
                ..Default::default()
            },
            ..Default::default()
        },
        account: account.map(Into::into),
        since: None,
        reason: None,
    }
}

#[test]
fn empty_side_is_empty_and_all_gone_is_ended() {
    let empty = cell(&[]);
    assert_eq!((empty.state, empty.count, empty.accounts.len(), empty.windows.len()), (CellState::Empty, 0, 0, 0));
    let ended = cell(&[gone(win("a", "claude", State::Running, Some("claude:x")))]);
    assert_eq!((ended.state, ended.count, ended.accounts.len(), ended.windows.len()), (CellState::Ended, 0, 0, 0));
}

#[test]
fn waiting_beats_running_beats_asleep_beats_idle_beats_unknown() {
    let by_urgency = [State::Waiting, State::Running, State::Sleeping, State::Idle, State::Unknown];
    let expected = [CellState::Waiting, CellState::Running, CellState::Asleep, CellState::Idle, CellState::Unknown];
    for i in 0..by_urgency.len() {
        // The lead state sits last in seat order, so seat order alone would not put it first.
        let ws: Vec<Window> = by_urgency[i..].iter().rev().enumerate().map(|(n, s)| win(&format!("w{n}"), "claude", *s, None)).collect();
        let c = cell(&ws);
        assert_eq!(c.state, expected[i], "lead of {:?}", &by_urgency[i..]);
        assert_eq!(c.count as usize, ws.len());
    }
}

#[test]
fn unseen_reads_as_idle_awake_and_asleep_when_sleeping() {
    let dir = common::scratch("unseen");
    let rows = [
        scan(&dir, 10, "/w/awake", "claude", "idle", None),
        scan(&dir, 11, "/w/dozing", "claude", "sleeping", None),
        scan(&dir, 12, "/w/plain", "claude", "idle", None),
    ];
    commit(&dir, 10, START, &[NativeTurnEnd { conversation_id: "c".into(), turn_id: "t1".into(), at: "2026-12-12T10:00:01.000Z".into(), outcome: "completed".into() }]).unwrap();
    commit(&dir, 11, START, &[NativeTurnEnd { conversation_id: "c".into(), turn_id: "t1".into(), at: "2026-12-12T10:00:01.000Z".into(), outcome: "completed".into() }]).unwrap();
    let panel = build(&rows, &dir, &[], &Seats::default(), "");
    let state_of = |name: &str| panel.rows.iter().find(|r| r.name == name).unwrap().claude[0].state;
    assert_eq!((state_of("awake"), state_of("dozing"), state_of("plain")), (State::Unseen, State::Unseen, State::Idle), "precondition: both finished turns are unseen");
    let t = table(&panel.rows, &[], false);
    let cell_of = |name: &str| t.rows.iter().find(|r| r.name == name).unwrap().claude.state;
    assert_eq!((cell_of("awake"), cell_of("dozing"), cell_of("plain")), (CellState::Idle, CellState::Asleep, CellState::Idle));
}

#[test]
fn a_window_shows_as_one_of_six_words_and_unseen_follows_asleep() {
    let w = |state, asleep| Window { asleep, ..win("w", "claude", state, None) };
    let got: Vec<CellState> = [
        w(State::Waiting, false),
        w(State::Running, false),
        w(State::Sleeping, false),
        w(State::Idle, false),
        w(State::Unknown, false),
        w(State::Unseen, false),
        w(State::Unseen, true),
    ]
    .iter()
    .map(shown)
    .collect();
    let expected = [CellState::Waiting, CellState::Running, CellState::Asleep, CellState::Idle, CellState::Unknown, CellState::Idle, CellState::Asleep];
    assert_eq!(got, expected);
}

#[test]
fn gone_windows_count_toward_nothing() {
    let w = |k, a| win(k, "claude", State::Idle, Some(a));
    let c = cell(&[w("live", "claude:a"), gone(w("old", "claude:b"))]);
    assert_eq!((c.count, c.accounts.clone(), keys(&c.windows)), (1, vec!["claude:a".to_string()], vec!["live"]));
    let rows = [row("p", vec![w("live", "claude:a"), gone(w("old", "claude:b")), gone(w("older", "claude:b"))], vec![])];
    let loads = accounts(&rows, &[quota("claude:a", &[50.0]), quota("claude:b", &[50.0])]);
    assert_eq!(loads.iter().map(|l| (l.id.clone().unwrap(), l.windows)).collect::<Vec<_>>(), [("claude:a".to_string(), 1)], "the account with only gone windows has no line");
    assert_eq!(table(&rows, &[], false).windows, 1);
}

#[test]
fn cell_windows_put_the_lead_first_then_seat_order() {
    let ws = [
        win("idle1", "claude", State::Idle, None),
        win("run1", "claude", State::Running, None),
        win("idle2", "claude", State::Idle, None),
        win("wait1", "claude", State::Waiting, None),
        win("run2", "claude", State::Running, None),
    ];
    assert_eq!(keys(&cell(&ws).windows), ["wait1", "run1", "run2", "idle1", "idle2"]);
}

#[test]
fn accounts_sum_to_the_table_windows() {
    let dir = common::scratch("sum");
    let scanned = [
        scan(&dir, 10, "/w/a", "claude", "working", Some("claude:one")),
        scan(&dir, 11, "/w/a", "codex", "idle", Some("codex:two")),
        scan(&dir, 12, "/w/b", "claude", "blocked", Some("claude:one")),
        scan(&dir, 13, "/w/b", "claude", "idle", None),
        scan(&dir, 14, "/w/c", "codex", "idle", Some("codex:nobody")),
    ];
    let quotas = [quota("claude:one", &[40.0]), quota("codex:two", &[90.0])];
    let first = build(&scanned, &dir, &[], &Seats::default(), "");
    let t = table(&first.rows, &quotas, false);
    let sum = |t: &tally_session_send::panel_table::Table| t.accounts.iter().map(|l| l.windows).sum::<u32>();
    assert_eq!((sum(&t), t.windows, first.windows), (5, 5, 5));
    assert_eq!(t.accounts.iter().filter(|l| l.id.is_none()).map(|l| l.windows).sum::<u32>(), 2, "no account and an unmatched one");
    // One window leaves: its seat stays (gone), and every count drops with it.
    let second = build(&scanned[..4], &dir, &[], &first.seats, "");
    let rows_with_gone: usize = second.rows.iter().map(|r| r.claude.len() + r.codex.len()).sum();
    let t2 = table(&second.rows, &quotas, false);
    assert_eq!((rows_with_gone, sum(&t2), t2.windows, second.windows), (5, 4, 4, 4));
}

#[test]
fn account_remaining_is_the_tightest_window_and_nan_is_dropped() {
    let rows = [row("p", vec![win("a", "claude", State::Idle, Some("claude:x"))], vec![])];
    let at = |r: &[f64]| accounts(&rows, &[quota("claude:x", r)])[0].remaining;
    assert_eq!(at(&[80.0, f64::NAN, 35.0, -5.0, 60.0]), Some(35.0));
    assert_eq!(at(&[f64::NAN, 70.0]), Some(70.0));
    // Two readings of the same id are one account: the tightest of all of them.
    let two = accounts(&rows, &[quota("claude:x", &[90.0]), quota("claude:x", &[12.0])]);
    assert_eq!((two.len(), two[0].remaining, two[0].tone), (1, Some(12.0), QuotaTone::Red));
}

#[test]
fn account_without_reading_is_gray_with_no_percent() {
    let rows = [row("p", vec![win("a", "claude", State::Idle, Some("claude:x"))], vec![])];
    for r in [vec![], vec![f64::NAN], vec![-1.0]] {
        let l = &accounts(&rows, &[quota("claude:x", &r)])[0];
        assert_eq!((l.remaining, l.tone), (None, QuotaTone::Gray), "readings {r:?}");
    }
    let zero = &accounts(&rows, &[quota("claude:x", &[0.0])])[0];
    assert_eq!((zero.remaining, zero.tone), (Some(0.0), QuotaTone::Gray), "a real zero is a reading, shown as 0");
}

#[test]
fn accounts_order_claude_first_then_most_windows_then_id() {
    let w = |k: &str, p: &str, a: &str| win(k, p, State::Idle, Some(a));
    let claude = vec![w("1", "claude", "claude:a"), w("2", "claude", "claude:a"), w("3", "claude", "claude:c"), w("4", "claude", "claude:c"), w("5", "claude", "claude:c"), w("6", "claude", "claude:b"), w("7", "claude", "claude:b"), w("8", "claude", "claude:b")];
    let codex = (0..5).map(|i| w(&format!("x{i}"), "codex", "codex:z")).collect();
    let loads = accounts(&[row("p", claude, codex)], &[quota("claude:a", &[1.0]), quota("claude:b", &[1.0]), quota("claude:c", &[1.0]), quota("codex:z", &[1.0])]);
    let order: Vec<_> = loads.iter().map(|l| (l.id.clone().unwrap(), l.windows)).collect();
    assert_eq!(order, [("claude:b".to_string(), 3), ("claude:c".to_string(), 3), ("claude:a".to_string(), 2), ("codex:z".to_string(), 5)]);
}

#[test]
fn an_id_no_account_matches_is_one_unknown_line_per_provider() {
    let w = |k: &str, p: &str, a: Option<&str>| win(k, p, State::Waiting, a);
    let rows = [row("p", vec![w("1", "claude", Some("claude:gone")), w("2", "claude", None), w("3", "claude", Some("claude:known"))], vec![w("4", "codex", Some("codex:gone"))])];
    let loads = accounts(&rows, &[quota("claude:known", &[75.0])]);
    let shape: Vec<_> = loads.iter().map(|l| (l.provider.as_str(), l.id.as_deref(), l.windows, l.waiting, l.remaining)).collect();
    assert_eq!(shape, [("claude", None, 2, 2, None), ("claude", Some("claude:known"), 1, 1, Some(75.0)), ("codex", None, 1, 1, None)], "most windows first: the two unmatched ones lead the known one");
}

fn dirs(seats: &Seats) -> Vec<Option<&str>> {
    seats.0.iter().map(|r| r.directory.as_deref()).collect()
}

fn seats_of(names: &[&str]) -> Seats {
    Seats(names.iter().map(|n| if *n == "?" { ProjectRow { directory: None, name: "?".into(), claude: vec![], codex: vec![] } } else { row(n, vec![], vec![]) }).collect())
}

#[test]
fn reorder_follows_the_saved_order_and_keeps_unnamed_rows_at_the_end_in_place() {
    let seats = seats_of(&["a", "b", "?", "c", "d"]);
    let order = ["/w/c".to_string(), "/w/zzz".to_string(), "/w/a".to_string()];
    assert_eq!(dirs(&reorder(&seats, &order)), [Some("/w/c"), Some("/w/a"), Some("/w/b"), None, Some("/w/d")]);
    assert_eq!(reorder(&seats, &[]), seats, "no saved order moves nothing");
}

#[test]
fn reorder_then_build_keeps_the_new_order() {
    let dir = common::scratch("reorder");
    let scanned = [scan(&dir, 10, "/w/a", "claude", "idle", None), scan(&dir, 11, "/w/b", "claude", "idle", None), scan(&dir, 12, "/w/c", "claude", "idle", None)];
    let first = build(&scanned, &dir, &[], &Seats::default(), "");
    assert_eq!(dirs(&first.seats), [Some("/w/a"), Some("/w/b"), Some("/w/c")], "precondition: name order on a first open");
    let moved = reorder(&first.seats, &["/w/c".to_string(), "/w/a".to_string(), "/w/b".to_string()]);
    let more = [&scanned[..], &[scan(&dir, 13, "/w/0new", "claude", "idle", None)]].concat();
    let again = build(&more, &dir, &[], &moved, "");
    assert_eq!(dirs(&again.seats), [Some("/w/c"), Some("/w/a"), Some("/w/b"), Some("/w/0new")], "the moved order holds and a new project goes last");
}

fn field<'a>(v: &'a serde_json::Value, k: &str) -> Option<&'a str> {
    v.get(k).and_then(|x| x.as_str())
}

/// `TALLY_PANEL_REPLAY=<file written by tally status --json>`: today's real roster through `build` and `table`.
#[test]
#[ignore]
fn replay_live_status() {
    let path = std::env::var("TALLY_PANEL_REPLAY").expect("set TALLY_PANEL_REPLAY to a tally status --json file");
    let json: serde_json::Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let sessions = json["sessions"].as_array().unwrap();
    let scanned: Vec<ScanRow> = sessions
        .iter()
        .map(|s| ScanRow {
            row: ListRow {
                candidate: Candidate {
                    supervisor_pid: s["supervisorPid"].as_u64().map(|p| p as u32),
                    directory: field(s, "directory").map(Into::into),
                    provider: field(s, "provider").map(Into::into),
                    state: field(s, "state").map(Into::into),
                    ..Default::default()
                },
                ..Default::default()
            },
            account: field(s, "accountID").map(Into::into),
            since: field(s, "stateSince").map(Into::into),
            reason: None,
        })
        .collect();
    let quotas: Vec<AccountQuota> = json["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|a| AccountQuota {
            id: field(a, "id").unwrap().into(),
            provider: field(a, "provider").unwrap().into(),
            remaining: ["weeklyRemaining", "modelRemaining", "sessionRemaining"].iter().filter_map(|k| a[*k].as_f64()).collect(),
        })
        .collect();
    let dir = common::scratch("replay");
    let panel = build(&scanned, &dir, &[], &Seats::default(), "");
    let t = table(&panel.rows, &quotas, false);

    let mut distinct: Vec<&str> = sessions.iter().filter_map(|s| field(s, "directory")).collect();
    distinct.sort();
    distinct.dedup();
    assert_eq!(t.rows.len(), distinct.len(), "one row per checkout directory");
    assert_eq!(t.windows as usize, sessions.len(), "one live window per session");
    for l in &t.accounts {
        let want = sessions.iter().filter(|s| field(s, "accountID") == l.id.as_deref()).count();
        assert_eq!(l.windows as usize, want, "windows on {:?}", l.id);
    }
    assert_eq!(t.accounts.iter().map(|l| l.windows).sum::<u32>(), t.windows);
    let waiting = sessions.iter().filter(|s| field(s, "state") == Some("blocked")).count();
    assert_eq!(t.accounts.iter().map(|l| l.waiting).sum::<u32>() as usize, waiting);
    assert_eq!(t.rows.iter().filter(|r| r.claude.state == CellState::Waiting || r.codex.state == CellState::Waiting).count(), waiting.min(t.rows.len()));

    let word = |c: &tally_session_send::panel_table::Cell| match c.state {
        CellState::Empty => "-".to_string(),
        s => format!("{s:?} x{} {}", c.count, c.accounts.join("+")),
    };
    println!("rows {} windows {} unconfirmed {}", t.rows.len(), t.windows, panel.unconfirmed);
    for r in &t.rows {
        println!("{:<14} | {:<34} | {}", r.name, word(&r.claude), word(&r.codex));
    }
    for l in &t.accounts {
        println!("{:<7} {:<18} windows {:>2} waiting {} left {:?} {:?}", l.provider, l.id.as_deref().unwrap_or("(unknown)"), l.windows, l.waiting, l.remaining, l.tone);
    }
}

#[test]
fn sort_by_state_puts_the_rows_asking_for_somebody_first_and_keeps_ties_in_order() {
    let rows = [
        row("idle-a", vec![win("a", "claude", State::Idle, None)], vec![]),
        row("empty", vec![], vec![]),
        row("running", vec![win("b", "claude", State::Idle, None)], vec![win("c", "codex", State::Running, None)]),
        row("idle-b", vec![], vec![win("d", "codex", State::Idle, None)]),
        row("waiting", vec![win("e", "claude", State::Running, None)], vec![win("f", "codex", State::Waiting, None)]),
        row("asleep", vec![win("g", "claude", State::Sleeping, None)], vec![]),
        row("unknown", vec![win("h", "claude", State::Unknown, None)], vec![]),
    ];
    let names = |t: &tally_session_send::panel_table::Table| t.rows.iter().map(|r| r.name.clone()).collect::<Vec<_>>();
    assert_eq!(names(&table(&rows, &[], false)), ["idle-a", "empty", "running", "idle-b", "waiting", "asleep", "unknown"], "off: the given order");
    assert_eq!(names(&table(&rows, &[], true)), ["waiting", "running", "asleep", "idle-a", "idle-b", "unknown", "empty"], "on: most urgent cell first, ties in their order");
}

fn part(processes: u32, cpu: Option<f64>, mb: u64, nested: bool) -> LoadPart {
    LoadPart { processes, cpu, memory: mb << 20, nested }
}

#[test]
fn the_machine_total_counts_a_nested_window_once_and_every_leftover() {
    let outer_and_inner = machine_total(&[part(3, Some(80.0), 512, false), part(2, Some(60.0), 256, true)], &[]);
    assert_eq!((outer_and_inner.processes, outer_and_inner.cpu, outer_and_inner.memory), (3, Some(80.0), 512 << 20), "the inner window's processes are the outer window's");
    let only_strays = machine_total(&[], &[part(4, Some(120.0), 300, false)]);
    assert_eq!((only_strays.processes, only_strays.cpu, only_strays.memory), (4, Some(120.0), 300 << 20), "a machine with no window still has its leftovers");
    let both = machine_total(&[part(3, Some(80.0), 512, false)], &[part(4, Some(120.0), 300, false), part(1, Some(5.0), 10, false)]);
    assert_eq!((both.processes, both.cpu, both.memory), (8, Some(205.0), 822 << 20));
}

#[test]
fn the_machine_total_has_no_cpu_until_something_was_read_and_adds_only_what_was() {
    assert_eq!(machine_total(&[part(3, None, 512, false)], &[part(1, None, 1, false)]).cpu, None, "nothing read twice yet is not 0%");
    assert_eq!(machine_total(&[], &[]).cpu, None);
    let mixed = machine_total(&[part(3, None, 512, false), part(1, Some(40.0), 1, false)], &[part(2, None, 1, false)]);
    assert_eq!((mixed.processes, mixed.cpu), (6, Some(40.0)), "an absent reading adds nothing and does not hide the others");
    let nested_only_reading = machine_total(&[part(3, None, 512, false), part(1, Some(40.0), 1, true)], &[]);
    assert_eq!(nested_only_reading.cpu, None, "a nested window's reading is not a reading of the total");
}

fn pick(id: &str, dir: &str, provider: &str, state: State, time: i64) -> tally_session_send::panel_table::PickerSession {
    tally_session_send::panel_table::PickerSession {
        id: id.into(), directory: Some(dir.into()), provider: Some(provider.into()), state,
        since_ms: Some(time), activity_ms: Some(time), included: true,
    }
}

#[test]
fn picker_counts_sessions_and_groups_by_checkout_not_display_name() {
    use tally_session_send::panel_table::picker;
    let view = picker(vec![
        pick("1", "/a/site", "claude", State::Running, 20),
        pick("2", "/a/site", "codex", State::Idle, 10),
        pick("3", "/a/site", "claude", State::Waiting, 30),
        pick("4", "/b/site", "codex", State::Waiting, 15),
    ]);
    assert_eq!((view.sessions, view.projects, view.columns[0].1, view.columns[1].1, view.waiting, view.running), (4, 2, 2, 2, 2, 1));
    assert_eq!(view.rows[0].cells["codex"], ["4"]);
    assert_eq!(view.rows[1].cells["claude"], ["3", "1"]);
    assert_eq!(view.rows[1].cells["codex"], ["2"]);
}

#[test]
fn picker_orders_waits_oldest_first_then_recent_runs_before_idle_and_sleeping() {
    use tally_session_send::panel_table::picker;
    let mut unknown = pick("6", "/f", "codex", State::Waiting, 0);
    unknown.since_ms = None;
    let view = picker(vec![
        pick("4", "/d", "codex", State::Sleeping, 99),
        pick("1", "/a", "codex", State::Running, 11),
        pick("3", "/c", "codex", State::Idle, 80),
        pick("2", "/b", "codex", State::Running, 17),
        unknown,
        pick("5", "/e", "codex", State::Waiting, 3),
        pick("7", "/g", "codex", State::Waiting, 1),
    ]);
    assert_eq!(view.rows.iter().map(|r| r.cells["codex"][0].as_str()).collect::<Vec<_>>(), ["7", "5", "6", "2", "1", "3", "4"]);
}

#[test]
fn picker_keeps_unfiltered_counts_and_never_guesses_unknown_windows() {
    use tally_session_send::panel_table::picker;
    let mut hidden = pick("a", "/p", "codex", State::Running, 2);
    hidden.included = false;
    let mut other = pick("b", "", "new", State::Idle, 1);
    other.directory = None;
    let view = picker(vec![hidden, other, pick("c", "", "new", State::Unknown, 3)]);
    assert_eq!((view.sessions, view.projects, view.columns[0].1, view.columns[1].1, view.running), (3, 3, 1, 2, 1));
    assert_eq!(view.rows.len(), 2);
    assert_eq!(view.rows[0].cells["new"], ["b"]);
    assert_eq!(view.rows[1].cells["new"], ["c"]);
    assert_eq!(picker(vec![]).projects, 0);
}

#[test]
fn picker_widens_one_project_for_every_provider_and_stacks_only_siblings() {
    use tally_session_send::panel_table::picker;
    let view = picker(vec![
        pick("1", "/p", "zeta", State::Running, 1),
        pick("2", "/p", "claude", State::Running, 3),
        pick("3", "/p", "codex", State::Idle, 4),
        pick("4", "/p", "zeta", State::Waiting, 2),
        pick("5", "/p", "alpha", State::Idle, 5),
        pick("6", "/p", "", State::Unknown, 6),
    ]);
    assert_eq!((view.rows.len(), view.projects, view.sessions), (1, 1, 6));
    assert_eq!(view.columns.iter().map(|(id, count)| (id.as_str(), *count)).collect::<Vec<_>>(),
               [("claude", 1), ("codex", 1), ("alpha", 1), ("zeta", 2), ("", 1)]);
    assert_eq!(view.rows[0].cells["zeta"], ["4", "1"]);
}
