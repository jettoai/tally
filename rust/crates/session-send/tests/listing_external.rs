//! `tally session list --all`: the agents no Tally supervisor holds, listed after the table.
mod common;
use serde_json::Value;
use std::path::PathBuf;
use tally_session_send::listing::{render_json, render_text, External, ListRow};
use tally_session_send::resolve::Candidate;

const START: &str = "2026-12-09T16:59:58Z";

fn scratch() -> PathBuf {
    common::scratch("listing_external")
}

fn window(pid: u32, dir: &str, provider: &str) -> ListRow {
    ListRow {
        candidate: Candidate {
            address: Some("te".into()),
            pid: Some(pid),
            supervisor_pid: Some(pid + 1),
            directory: Some(format!("/Users/a/workspace/{dir}")),
            provider: Some(provider.into()),
            state: Some("idle".into()),
            ..Default::default()
        },
        ..Default::default()
    }
}

fn ext(pid: u32, kind: &str, launcher: &str, dir: Option<&str>, provider: &str) -> External {
    External {
        pid,
        provider: provider.into(),
        kind: kind.into(),
        launcher: launcher.into(),
        directory: dir.map(|d| format!("/Users/a/{d}")),
        state: "idle".into(),
        state_source: "claude_native".into(),
        process_start: START.into(),
        terminal_host: "unknown".into(),
        send_refusal: Some("not_tally_held".into()),
        ..Default::default()
    }
}

fn external_array(json: &str) -> Vec<Value> {
    let v: Value = serde_json::from_str(json).unwrap();
    v["external"].as_array().unwrap().clone()
}

#[test]
fn what_tally_launched_or_a_supervised_row_already_names_is_not_listed_again() {
    let rows = vec![window(100, "crm", "claude"), window(200, "tally", "codex")];
    let all = vec![
        ext(100, "interactive", "tally", Some("crm"), "claude"),
        // A child of window 200 whose generation could not be read: looks inside_tally_window, same pid.
        ext(200, "interactive", "inside_tally_window", Some("tally"), "codex"),
        ext(46278, "interactive", "external", Some(".claude"), "claude"),
        ext(300, "headless", "inside_tally_window", Some("x"), "claude"),
    ];
    let listed = external_array(&render_json(&rows, None, &scratch(), Some(&all)));
    let pids: Vec<u64> = listed.iter().map(|e| e["pid"].as_u64().unwrap()).collect();
    assert_eq!(pids, [46278, 300]);
    let e = &listed[0];
    let keys: Vec<&str> = e.as_object().unwrap().keys().map(String::as_str).collect();
    for k in [
        "name", "pid", "provider", "kind", "launcher", "parent", "directory", "state", "stateSource", "processStart", "terminal",
        "terminalHost", "sendRefusal",
    ] {
        assert!(keys.contains(&k), "missing {k}");
    }
    assert_eq!((e["name"].as_str(), e["processStart"].as_str()), (Some(".claude/claude"), Some(START)));
}

#[test]
fn the_external_key_is_there_when_the_census_found_nothing_and_absent_when_it_was_not_taken() {
    let rows = vec![window(100, "crm", "claude")];
    assert!(render_json(&rows, None, &scratch(), Some(&[])).contains("\"external\":[]"));
    let plain: Value = serde_json::from_str(&render_json(&rows, None, &scratch(), None)).unwrap();
    assert!(plain.get("external").is_none());
}

#[test]
fn the_text_lists_each_interactive_agent_and_counts_the_rest() {
    let all = vec![
        ext(46278, "interactive", "inside_tally_window", Some(".claude"), "claude"),
        ext(7, "headless", "external", None, "claude"),
        ext(8, "service", "external", None, "codex"),
    ];
    let text = render_text(&[], None, &scratch(), Some(&all));
    assert!(text.starts_with("No window is supervised by Tally on this machine.\n"));
    let tail = text.split_once("not started by Tally (cannot be sent to):\n").unwrap().1;
    assert_eq!(
        tail,
        format!(
            "  .claude/claude  pid 46278  idle (claude_native)  started {START}  unknown\n  and 2 more with no terminal (headless, service or \
             desktop app): tally session list --all --json\n"
        )
    );
    let only_headless = render_text(&[], None, &scratch(), Some(&all[1..]));
    assert!(only_headless.ends_with("  and 2 more with no terminal (headless, service or desktop app): tally session list --all --json\n"));
    assert_eq!(only_headless.matches("  pid ").count(), 0);
    assert!(render_text(&[], None, &scratch(), Some(&[])).ends_with("not started by Tally (cannot be sent to):\n  none\n"));
}

#[test]
fn an_external_row_is_named_apart_and_never_changes_a_supervised_name() {
    let rows = vec![window(100, "crm", "claude")];
    let all = vec![ext(5, "interactive", "external", Some("crm"), "claude"), ext(6, "interactive", "external", None, "codex")];
    let text = render_text(&rows, None, &scratch(), Some(&all));
    assert!(text.lines().nth(1).unwrap().starts_with("     crm/claude  "), "{text}");
    assert!(!text.contains("#te"));
    assert!(text.contains("  crm/claude  pid 5  "));
    assert!(text.contains("  ?/codex  pid 6  "));
}

#[test]
fn the_all_text_only_adds_to_the_end_of_the_plain_one() {
    let rows = vec![window(100, "crm", "claude"), window(200, "tally", "codex")];
    let all = vec![ext(5, "interactive", "external", Some("crm"), "claude")];
    let dir = scratch();
    let plain = render_text(&rows, Some(101), &dir, None);
    let with = render_text(&rows, Some(101), &dir, Some(&all));
    assert_eq!(with.strip_prefix(&plain).and_then(|t| t.lines().next()), Some("not started by Tally (cannot be sent to):"));
}


#[test]
fn a_row_that_can_be_sent_to_says_how_and_the_header_allows_for_it() {
    let sendable = External { send_refusal: None, ..ext(4242, "interactive", "external", Some("work/crm"), "gemini") };
    let text = render_text(&[], None, &scratch(), Some(&[sendable]));
    assert!(text.contains("not started by Tally (cannot be sent to, except the rows that say how):"), "{text}");
    assert!(text.contains("    send: tally send gemini --target crm/gemini \"<line>\""), "{text}");
    // A list of rows that all say `not_tally_held` keeps the old header, word for word.
    let held = ext(4242, "interactive", "external", Some("work/crm"), "gemini");
    assert!(render_text(&[], None, &scratch(), Some(&[held])).contains("not started by Tally (cannot be sent to):\n"));
}
