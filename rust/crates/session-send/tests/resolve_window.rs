//! `resolve`: one window, chosen once, checked against its sidecar once (B-5936 row 7, package 1).
mod common;
use common::scratch;
use std::path::Path;
use tally_session_send::registry::{publish, Reading};
use tally_session_send::resolve::{resolve, Candidate, Kind, Op, ResolveRefusal, Selector};

fn reading(provider: &str, start: &str) -> Reading {
    Reading {
        supervisor_pid: 101,
        supervisor_start: start.into(),
        provider: provider.into(),
        checkout: Some("/work/one".into()),
        phase: "idle".into(),
        child_pid: Some(201),
        child_start: Some("C1".into()),
        conversation_id: Some("U1".into()),
    }
}

/// The roster row of the window published for supervisor 101 (A1's `tN/claude/101/S1/BN`).
fn listed(state: &Path, counter: &Path) -> Candidate {
    let rec = publish(state, counter, &reading("claude", "S1")).unwrap();
    Candidate {
        address: Some(rec.address),
        pid: Some(201),
        supervisor_pid: Some(101),
        directory: Some("/work/one".into()),
        provider: Some("claude".into()),
        state: Some("idle".into()),
        supervisor_start: Some("S1".into()),
        binding_id: Some(rec.binding_id),
    }
}

fn edit_sidecar(state: &Path, key: &str, value: &str) {
    let path = state.join("101.send-address-v1.json");
    let mut v: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    v[key] = value.into();
    std::fs::write(path, serde_json::to_vec(&v).unwrap()).unwrap();
}

/// `--target tN`, `--project ./one` and `--session 101`: all three must reach the same handle.
fn selector<'a>(kind: u8, row: &'a Candidate) -> Selector<'a> {
    match kind {
        0 => Selector::Target(row.address.as_deref().unwrap()),
        1 => Selector::Directory("/work/one"),
        _ => Selector::Session(101),
    }
}

#[test]
fn a1_a_window_that_changed_between_the_roster_and_the_check_is_stale_for_both_selectors() {
    // One subcase per field the roster recorded, so skipping any single comparison turns exactly its
    // subcase red.
    for (json_key, value) in [("address", "t8"), ("provider", "codex"), ("bindingId", "B8"), ("supervisorStart", "S2")] {
        for target in 0..3u8 {
            let (state, counter) = (scratch("state"), scratch("counter"));
            let row = listed(&state, &counter);
            edit_sidecar(&state, json_key, value);
            let got = resolve(std::slice::from_ref(&row), selector(target, &row), Some("claude"), Op::Send, &state);
            assert!(matches!(got, Err(ResolveRefusal::Stale(_, 0))), "target={target} {json_key}: {got:?}");
        }
    }
}

#[test]
fn a1_control_the_listed_window_resolves_and_everything_reported_comes_from_it() {
    for target in 0..3u8 {
        let (state, counter) = (scratch("state"), scratch("counter"));
        let row = listed(&state, &counter);
        let w = resolve(std::slice::from_ref(&row), selector(target, &row), Some("claude"), Op::Send, &state).unwrap();
        let t = w.target_info();
        assert_eq!((t.address.as_deref(), t.binding_id.as_deref()), (row.address.as_deref(), row.binding_id.as_deref()));
        assert_eq!((w.supervisor_key().pid, w.supervisor_key().start.as_str()), (101, "S1"));
        assert_eq!((w.child_pid(), w.conversation_id()), (Some(201), Some("U1")));
        let pin = w.pin(1_000, 900).unwrap();
        assert_eq!((pin.address.as_str(), pin.binding_id.as_str(), pin.supervisor_pid), (w.address(), w.binding_id(), 101));
    }
}

#[test]
fn a_supervisor_that_never_claimed_pins_is_unsupported_for_a_send_but_can_still_be_looked_at() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let row = listed(&state, &counter);
    let path = state.join("101.send-address-v1.json");
    let mut v: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    v.as_object_mut().unwrap().remove("exact");
    std::fs::write(&path, serde_json::to_vec(&v).unwrap()).unwrap();
    for target in 0..3u8 {
        let got = resolve(std::slice::from_ref(&row), selector(target, &row), None, Op::Send, &state);
        assert_eq!(got.unwrap_err(), ResolveRefusal::Unsupported(0), "target={target}");
    }
    assert!(resolve(std::slice::from_ref(&row), selector(0, &row), None, Op::Observe, &state).is_ok());
}

#[test]
fn a_row_with_no_sidecar_facts_is_unsupported_not_guessed_at() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let mut row = listed(&state, &counter);
    row.binding_id = None;
    let got = resolve(std::slice::from_ref(&row), selector(1, &row), None, Op::Send, &state);
    assert_eq!(got.unwrap_err(), ResolveRefusal::Unsupported(0));
}

#[test]
fn a_lone_sleeping_window_is_refused_for_a_send_and_resolved_for_a_look() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let mut row = listed(&state, &counter);
    row.state = Some("sleeping".into());
    let address = row.address.clone().unwrap();
    let rows = std::slice::from_ref(&row);
    let sent = resolve(rows, Selector::Target(&address), None, Op::Send, &state).unwrap_err();
    assert!(matches!(sent, ResolveRefusal::NoMatch(o) if o.kind == Kind::Asleep));
    assert!(resolve(rows, Selector::Target(&address), None, Op::Observe, &state).is_ok());
    // Two rows holding one address are ambiguous even when both sleep: the first is not taken.
    let two = [row.clone(), row];
    let both_asleep = resolve(&two, Selector::Target(&address), None, Op::Observe, &state).unwrap_err();
    assert!(matches!(both_asleep, ResolveRefusal::NoMatch(o) if o.kind == Kind::Ambiguous));
}

#[test]
fn a_session_names_the_window_of_that_supervisor_and_no_other() {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let row = listed(&state, &counter);
    let rows = std::slice::from_ref(&row);
    let other = resolve(rows, Selector::Session(102), None, Op::Send, &state).unwrap_err();
    assert!(matches!(other, ResolveRefusal::NoMatch(o) if o.kind == Kind::NotFound));
    let wrong_kind = resolve(rows, Selector::Session(101), Some("codex"), Op::Send, &state).unwrap_err();
    assert!(matches!(wrong_kind, ResolveRefusal::NoMatch(o) if o.kind == Kind::ProviderMismatch));
    let two = [row.clone(), row];
    let both = resolve(&two, Selector::Session(101), None, Op::Send, &state).unwrap_err();
    assert!(matches!(both, ResolveRefusal::NoMatch(o) if o.kind == Kind::Ambiguous));
}
