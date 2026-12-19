//! Replays the captured windows of tests/windowreplay/fixtures through the judge. The judge sees the
//! registry, the notice and the child pid; `expected` is read only to compare against, never fed in.
mod common;
use claude_state::*;
use serde_json::Value;

fn fixtures() -> Vec<(String, Value)> {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../tests/windowreplay/fixtures");
    let mut out = vec![];
    for entry in std::fs::read_dir(dir).expect("fixture dir") {
        let path = entry.unwrap().path();
        if path.extension().is_some_and(|e| e == "json") {
            let value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            out.push((path.file_stem().unwrap().to_string_lossy().into_owned(), value));
        }
    }
    out.sort_by(|a, b| a.0.cmp(&b.0));
    out
}

/// Times in a fixture are seconds relative to the capture (now = 0). The fixtures carry no process
/// start or conversation id, so the window and its notice are stamped with the pid alone.
fn inputs_of(f: &Value) -> Inputs {
    let pid = f["source"]["childPid"].as_u64().unwrap() as u32;
    let reg = &f["registry"];
    let registry = Registry {
        pid,
        status: reg["status"].as_str().unwrap().into(),
        status_updated_at: reg["statusUpdatedAt"].as_f64(),
        waiting_for: reg["waitingFor"].as_str().map(str::to_string),
        version: reg["version"].as_str().map(str::to_string),
        observed_at: 0.0,
    };
    let pid_only = Stamp { child_pid: pid, proc_start: None, conversation_id: None };
    let n = &f["notice"];
    let notice = n["type"].as_str().map(|kind| Notice {
        kind: kind.into(),
        at: n["t"].as_f64().unwrap(),
        stamp: pid_only.clone(),
    });
    Inputs {
        identity: Identity { stamp: pid_only, config_home: "x".into() },
        now: 0.0,
        registry: Some(registry),
        notice,
        logins: vec![],
        background: roll_call(f),
        open_question: None,
    }
}

/// The captured `hookAgents.background` is the count the last turn end's roll call carried, with no
/// ids (the fixtures are anonymised): a count-only census.
fn roll_call(f: &Value) -> Option<Report> {
    let n = f["hookAgents"]["background"].as_u64()?;
    let mut roster = Roster::default();
    let tasks = (0..n).map(|_| CensusTask { class: Class::Other, id: None }).collect();
    roster.observe(1, &Event::Census { at: -1.0, tasks });
    Some(roster.report(1, 0.0))
}

fn judged(class: &str) -> Vec<(String, Snapshot, Value)> {
    fixtures()
        .into_iter()
        .filter(|(_, f)| f["class"] == class)
        .map(|(id, f)| (id, evaluate(&inputs_of(&f)), f))
        .collect()
}

#[test]
fn idle_class_reads_as_ready_with_no_person_wait() {
    let rows = judged("idle");
    assert_eq!(rows.len(), 6, "idle-soft-a..f must all be found");
    for (id, snap, f) in rows {
        assert_eq!(snap.card.label(), f["expected"]["card"].as_str().unwrap(), "{id}");
        assert_eq!(snap.card, Card::IdleReady, "{id}");
        assert_eq!(snap.waiting_on_person, f["expected"]["waitingOnPerson"].as_bool().unwrap(), "{id}");
        assert!(!snap.waiting_on_person && !snap.dialog_possible && snap.intervention.value.is_none(), "{id}");
        assert_eq!(snap.composer.value, Composer::Available, "{id}");
    }
}

#[test]
fn control_idle_matches() {
    let rows = judged("control");
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].1.card.label(), rows[0].2["expected"]["card"].as_str().unwrap());
}

#[test]
fn shell_class_reads_as_running_with_background() {
    let rows = judged("background");
    assert_eq!(rows.len(), 5, "bg-shell-a..d and bg-shell-idle-e");
    for (id, snap, f) in rows {
        assert_eq!(snap.card.label(), f["expected"]["card"].as_str().unwrap(), "{id}");
        assert!(!snap.waiting_on_person, "{id}");
        // Registry `shell` lights it; the roll call's own count gives the number, never added to it.
        assert_eq!(snap.background.value, Background::Present, "{id}");
        assert_eq!(snap.background_count, f["hookAgents"]["background"].as_u64().map(|n| n as u32), "{id}");
    }
}

/// Anti-shortcut probe: the same captured window with its notice turned into a verified permission
/// dialog must read as a permission frame, so the idle verdict comes from the evidence, not the label.
#[test]
fn same_window_with_a_confirmed_permission_dialog_changes_verdict() {
    let (_, f) = fixtures().into_iter().find(|(id, _)| id == "idle-soft-a").unwrap();
    let mut inputs = inputs_of(&f);
    inputs.notice.as_mut().unwrap().kind = "permission_prompt".into();
    inputs.notice.as_mut().unwrap().at = -2.0;
    let r = inputs.registry.as_mut().unwrap();
    r.status = "waiting".into();
    r.waiting_for = Some("permission prompt".into());
    let snap = evaluate(&inputs);
    assert_eq!(snap.card, Card::Permission);
    assert!(snap.waiting_on_person && snap.dialog_possible);
}
