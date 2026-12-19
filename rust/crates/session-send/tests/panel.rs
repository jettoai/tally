//! The merged Sessions page's data model (`panel`): inbox groups, project rows, stable seats, search, tones.
mod common;
use claude_state::NativeTurnEnd;
use std::path::{Path, PathBuf};
use tally_session_send::listing::{render_json, ListRow};
use tally_session_send::panel::{build, quota_tone, Panel, QuotaTone, ScanRow, Seats, State, Window};
use tally_session_send::progress::commit;
use tally_session_send::registry::{self, Record};
use tally_session_send::resolve::Candidate;
use tally_session_send::seen;

const START: &str = "1796648400000000";

fn end(turn: &str) -> NativeTurnEnd {
    NativeTurnEnd { conversation_id: "c".into(), turn_id: turn.into(), at: format!("2026-12-12T10:00:0{}.000Z", &turn[1..]), outcome: "completed".into() }
}

fn ledger(dir: &Path, sup: u32, turns: u32) {
    let ends: Vec<_> = (1..=turns).map(|i| end(&format!("t{i}"))).collect();
    commit(dir, sup, START, &ends).unwrap();
}

/// A window of supervisor `sup`; `addr` publishes its sidecar (the window number) for generation `START`.
fn scan(state_dir: &Path, sup: u32, addr: Option<&str>, dir: &str, provider: &str, state: Option<&str>) -> ScanRow {
    if let Some(a) = addr {
        let rec = Record {
            version: registry::VERSION,
            address: a.into(),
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
    }
    ScanRow {
        row: ListRow {
            candidate: Candidate {
                pid: Some(sup + 1),
                supervisor_pid: Some(sup),
                directory: Some(dir.into()),
                provider: Some(provider.into()),
                state: state.map(Into::into),
                supervisor_start: Some(START.into()),
                ..Default::default()
            },
            ..Default::default()
        },
        account: Some("work".into()),
        since: Some("2026-12-12T09:00:00Z".into()),
        reason: None,
    }
}

fn run(rows: &[ScanRow], state_dir: &Path, prev: &Seats, query: &str) -> Panel {
    build(rows, state_dir, &[], prev, query)
}

fn state_dir(tag: &str) -> PathBuf {
    common::scratch(tag)
}

fn all(p: &Panel) -> Vec<&Window> {
    p.rows.iter().flat_map(|r| r.claude.iter().chain(&r.codex)).collect()
}

#[test]
fn same_name_in_two_checkouts_gets_two_rows() {
    let d = state_dir("two-paths");
    let rows = [
        scan(&d, 10, Some("ta"), "/Users/a/work/app", "claude", Some("idle")),
        scan(&d, 20, Some("tb"), "/Users/a/other/app", "claude", Some("idle")),
        scan(&d, 30, Some("tc"), "/Users/a/work/app-wt", "claude", Some("idle")),
    ];
    let p = run(&rows, &d, &Seats::default(), "");
    assert_eq!(p.rows.len(), 3, "one row per full checkout path, never per project name");
    let names: Vec<_> = p.rows.iter().map(|r| r.name.as_str()).collect();
    assert_eq!(names.iter().filter(|n| **n == "app").count(), 2);
    let dirs: Vec<_> = p.rows.iter().map(|r| r.directory.clone().unwrap()).collect();
    assert!(dirs.contains(&"/Users/a/work/app".to_string()) && dirs.contains(&"/Users/a/other/app".to_string()));
}

#[test]
fn one_cell_holds_several_windows_and_tools_split_columns() {
    let d = state_dir("cells");
    let rows = [
        scan(&d, 10, Some("ta"), "/w/app", "claude", Some("idle")),
        scan(&d, 20, Some("tb"), "/w/app", "claude", Some("working")),
        scan(&d, 30, Some("tc"), "/w/app", "codex", Some("idle")),
    ];
    let p = run(&rows, &d, &Seats::default(), "");
    assert_eq!(p.rows.len(), 1);
    assert_eq!(p.rows[0].claude.len(), 2);
    assert_eq!(p.rows[0].codex.len(), 1);
    let numbers: Vec<_> = p.rows[0].claude.iter().map(|w| w.number.clone().unwrap()).collect();
    assert_eq!(numbers, ["ta", "tb"], "each window carries its own number from the sidecar");
    assert_eq!(p.rows[0].codex[0].number.as_deref(), Some("tc"));
}

#[test]
fn unknown_asleep_and_unrecognised_tools() {
    let d = state_dir("states");
    let mut rows = vec![
        scan(&d, 10, Some("ta"), "/w/a", "claude", None),
        scan(&d, 20, Some("tb"), "/w/b", "claude", Some("sleeping")),
        scan(&d, 30, Some("tc"), "/w/c", "claude", Some("working")),
        scan(&d, 40, Some("td"), "/w/d", "claude", Some("blocked")),
        scan(&d, 50, Some("te"), "/w/e", "claude", Some("surprise")),
        scan(&d, 60, Some("tf"), "/w/f", "gemini", Some("blocked")),
    ];
    let p = run(&rows, &d, &Seats::default(), "");
    let by = |dir: &str| all(&p).into_iter().find(|w| w.directory.as_deref() == Some(dir)).map(|w| w.state);
    assert_eq!(by("/w/a"), Some(State::Unknown));
    assert_eq!(by("/w/b"), Some(State::Sleeping));
    assert_eq!(by("/w/c"), Some(State::Running));
    assert_eq!(by("/w/d"), Some(State::Waiting));
    assert_eq!(by("/w/e"), Some(State::Unknown), "a state word nobody knows is unknown, not idle");
    assert_eq!(by("/w/f"), None, "an unrecognised tool is in no column");
    assert_eq!(p.unconfirmed, 1);
    assert!(p.waiting.iter().all(|w| w.directory.as_deref() != Some("/w/f")), "nor in the inbox");
    // A sleeping window with an unlooked-at turn is "unseen", not just asleep.
    ledger(&d, 20, 1);
    rows[1] = scan(&d, 20, Some("tb"), "/w/b", "claude", Some("sleeping"));
    let p = run(&rows, &d, &Seats::default(), "");
    assert_eq!(p.unseen.len(), 1);
    assert_eq!(p.unseen[0].state, State::Unseen);
}

#[test]
fn inbox_groups_are_disjoint_and_follow_the_ledger() {
    let d = state_dir("inbox");
    ledger(&d, 20, 2);
    ledger(&d, 30, 2);
    let rows = [
        scan(&d, 10, Some("ta"), "/w/a", "claude", Some("blocked")),
        scan(&d, 20, Some("tb"), "/w/b", "claude", Some("idle")),
        scan(&d, 30, Some("tc"), "/w/c", "codex", Some("working")),
        scan(&d, 40, Some("td"), "/w/d", "codex", Some("idle")),
    ];
    let p = run(&rows, &d, &Seats::default(), "");
    assert_eq!(p.waiting.iter().map(|w| w.number.as_deref().unwrap()).collect::<Vec<_>>(), ["ta"]);
    assert_eq!(p.unseen.iter().map(|w| w.number.as_deref().unwrap()).collect::<Vec<_>>(), ["tb"], "working and ledger-less windows are in neither group");
    assert_eq!(p.unseen[0].done_at.as_deref(), Some("2026-12-12T10:00:02.000Z"), "completion time is the ledger's last turn");
    assert_eq!(p.waiting[0].since.as_deref(), Some("2026-12-12T09:00:00Z"));
    assert!(p.waiting.iter().all(|w| !p.unseen.iter().any(|u| u.key == w.key)));
}

#[test]
fn a_looked_at_or_consumed_turn_is_not_unseen_again() {
    let d = state_dir("consumed");
    ledger(&d, 20, 2);
    let rows = [scan(&d, 20, Some("tb"), "/w/b", "claude", Some("idle"))];
    assert_eq!(run(&rows, &d, &Seats::default(), "").unseen.len(), 1);
    seen::merge_seen(&d, 20, START, 1).unwrap();
    assert_eq!(run(&rows, &d, &Seats::default(), "").unseen.len(), 1, "turn 2 is still unlooked-at");
    seen::mark_consumed(&d, 20, START, "c", "t2", "completed").unwrap();
    let p = run(&rows, &d, &Seats::default(), "");
    assert!(p.unseen.is_empty(), "a --wait handed turn 2 over");
    assert_eq!(all(&p)[0].state, State::Idle);
}

#[test]
fn a_reused_pid_inherits_nothing_from_the_old_generation() {
    let d = state_dir("pid-reuse");
    ledger(&d, 20, 3); // the old supervisor's ledger, owner START
    let mut row = scan(&d, 20, Some("tb"), "/w/b", "claude", Some("idle"));
    row.row.candidate.supervisor_start = Some("1796648999999999".into()); // a new supervisor on the same pid
    let p = run(&[row], &d, &Seats::default(), "");
    assert!(p.unseen.is_empty(), "the old generation's turns are not this window's");
    let w = all(&p)[0];
    assert_eq!(w.number, None, "the old generation's address is not this window's");
    assert_eq!(w.state, State::Idle);
}

#[test]
fn a_window_without_a_sidecar_has_no_number() {
    let d = state_dir("legacy");
    let p = run(&[scan(&d, 20, None, "/w/b", "claude", Some("idle"))], &d, &Seats::default(), "");
    assert_eq!(all(&p)[0].number, None);
}

#[test]
fn panel_unseen_agrees_with_the_list_json() {
    let d = state_dir("same-rule");
    ledger(&d, 20, 2);
    ledger(&d, 30, 1);
    seen::merge_seen(&d, 30, START, 1).unwrap();
    let rows = [
        scan(&d, 20, Some("tb"), "/w/b", "claude", Some("idle")),
        scan(&d, 30, Some("tc"), "/w/c", "claude", Some("sleeping")),
        scan(&d, 40, Some("td"), "/w/d", "claude", Some("working")),
    ];
    let list: Vec<ListRow> = rows.iter().map(|r| r.row.clone()).collect();
    let json: serde_json::Value = serde_json::from_str(&render_json(&list, None, &d, None)).unwrap();
    let from_json: Vec<u64> = json["windows"].as_array().unwrap().iter().filter(|w| w["doneUnseen"] == true).map(|w| w["supervisorPid"].as_u64().unwrap()).collect();
    let p = run(&rows, &d, &Seats::default(), "");
    let from_panel: Vec<u64> = p.unseen.iter().map(|w| w.key.split(':').next().unwrap().parse().unwrap()).collect();
    assert_eq!(from_json, [20]);
    assert_eq!(from_panel, from_json);
}

fn position(p: &Panel, number: &str) -> (usize, bool, usize) {
    for (i, r) in p.seats.0.iter().enumerate() {
        for (c, col) in [&r.claude, &r.codex].into_iter().enumerate() {
            if let Some(j) = col.iter().position(|w| w.number.as_deref() == Some(number)) {
                return (i, c == 1, j);
            }
        }
    }
    panic!("{number} has no seat");
}

#[test]
fn seats_do_not_move_when_states_change_or_windows_come_and_go() {
    let d = state_dir("seats");
    let mut rows = vec![
        scan(&d, 10, Some("ta"), "/w/zeta", "claude", Some("idle")),
        scan(&d, 20, Some("tb"), "/w/zeta", "claude", Some("working")),
        scan(&d, 30, Some("tc"), "/w/alpha", "codex", Some("idle")),
        scan(&d, 40, Some("td"), "/w/mid", "claude", Some("idle")),
    ];
    let first = run(&rows, &d, &Seats::default(), "");
    let before: Vec<_> = ["ta", "tb", "tc", "td"].map(|n| position(&first, n)).to_vec();

    // ta starts waiting, tb and tc are closed, a new window opens in a project that sorts first, and in zeta.
    rows[0] = scan(&d, 10, Some("ta"), "/w/zeta", "claude", Some("blocked"));
    rows.remove(2);
    rows.remove(1);
    rows.push(scan(&d, 50, Some("te"), "/w/aaa-new", "claude", Some("idle")));
    rows.push(scan(&d, 60, Some("tf"), "/w/zeta", "claude", Some("idle")));
    let second = run(&rows, &d, &first.seats, "");

    assert_eq!(position(&second, "ta"), before[0]);
    assert_eq!(position(&second, "tb"), before[1], "a closed window in a live project keeps its seat too");
    let tb = second.seats.0.iter().flat_map(|r| &r.claude).find(|w| w.number.as_deref() == Some("tb")).unwrap();
    assert!(tb.gone);
    assert_eq!(position(&second, "tc"), before[2], "a closed window keeps its seat");
    assert_eq!(position(&second, "td"), before[3]);
    let gone = second.seats.0.iter().flat_map(|r| &r.codex).find(|w| w.number.as_deref() == Some("tc")).unwrap();
    assert!(gone.gone);
    assert!(!second.waiting.iter().any(|w| w.number.as_deref() == Some("tc")));
    let ta = second.seats.0.iter().flat_map(|r| &r.claude).find(|w| w.number.as_deref() == Some("ta")).unwrap();
    assert_eq!(ta.state, State::Waiting, "the state is swapped in place");
    assert!(!ta.gone);
    assert_eq!(position(&second, "te").0, second.seats.0.len() - 1, "a new project goes to the end");
    assert_eq!(position(&second, "tf"), (before[0].0, false, 2), "a new window goes to the end of its cell");

    // A reopened panel starts from no seats and tidies up: sorted by project name.
    let tidy = run(&rows, &d, &Seats::default(), "");
    let names: Vec<_> = tidy.seats.0.iter().map(|r| r.name.clone()).collect();
    assert_eq!(names, ["aaa-new", "mid", "zeta"]);
}

#[test]
fn saved_project_order_places_a_first_open_and_seats_beat_it_afterwards() {
    let d = state_dir("saved-order");
    let rows = [scan(&d, 10, Some("ta"), "/w/a", "claude", Some("idle")), scan(&d, 20, Some("tb"), "/w/b", "claude", Some("idle"))];
    let saved = ["/w/b".to_string()];
    let first = build(&rows, &d, &saved, &Seats::default(), "");
    assert_eq!(first.seats.0[0].directory.as_deref(), Some("/w/b"));
    let again = build(&rows, &d, &["/w/a".to_string()], &first.seats, "");
    assert_eq!(again.seats.0[0].directory.as_deref(), Some("/w/b"), "an open panel does not reorder");
}

#[test]
fn search_keeps_whole_rows_and_leaves_the_inbox_and_seats_alone() {
    let d = state_dir("search");
    ledger(&d, 40, 1);
    let rows = [
        scan(&d, 10, Some("ta"), "/w/Billing", "claude", Some("idle")),
        scan(&d, 20, Some("tb"), "/w/Billing", "codex", Some("working")),
        scan(&d, 30, Some("tc"), "/w/other", "claude", Some("blocked")),
        scan(&d, 40, Some("td"), "/w/third", "codex", Some("idle")),
    ];
    let q = |s: &str| run(&rows, &d, &Seats::default(), s);
    let hit = q("BILLING");
    assert_eq!(hit.rows.len(), 1);
    assert_eq!((hit.rows[0].claude.len(), hit.rows[0].codex.len()), (1, 1), "the whole row stays, both columns");
    assert_eq!(hit.waiting.len(), 1, "the inbox is the whole machine");
    assert_eq!(hit.unseen.len(), 1);
    assert_eq!(hit.seats.0.len(), 3, "searching does not change the seats");
    assert_eq!(q("tb").rows[0].name, "Billing", "window number");
    assert_eq!(q("work").rows.len(), 3, "account");
    assert_eq!(q("CODEX").rows.len(), 2, "tool");
    assert_eq!(q("waiting").rows.len(), 1, "state");
    assert_eq!(q("billing codex").rows.len(), 1, "terms are all required, across the row");
    assert_eq!(q("billing nothing").rows.len(), 0);
    assert_eq!(q("   ").rows.len(), 3, "a blank query is no query");
}

#[test]
fn quota_tone_edges() {
    use QuotaTone::*;
    let t = quota_tone;
    assert_eq!(t(0.0), Gray);
    assert_eq!(t(0.1), Red);
    assert_eq!(t(19.9), Red);
    assert_eq!(t(20.0), Orange);
    assert_eq!(t(49.9), Orange);
    assert_eq!(t(50.0), Green);
    assert_eq!(t(100.0), Green);
    assert_eq!(t(f64::NAN), Gray, "a number that is not one is not a good one");
}
