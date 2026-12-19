mod common;
use serde_json::{json, Value};
use std::path::Path;
use tally_session_send::listing::{self, ListRow};
use tally_session_send::machine::{self, LocalIdentity};
use tally_session_send::registry::{self, Reading, Record};
use tally_session_send::resolve::Candidate;

fn who(node: &str) -> LocalIdentity {
    LocalIdentity { node_id: node.into(), cli_version: Some("0.85.150".into()), cli_build: Some("1799".into()) }
}

fn roster(rows: &[ListRow], state: &Path) -> Value {
    serde_json::from_str(&machine::render_json(rows, None, state, &who("N"))).unwrap()
}

/// The row the Swift side builds for a window whose sidecar is `r`.
fn row_of(r: &Record) -> ListRow {
    ListRow {
        candidate: Candidate {
            address: Some(r.address.clone()),
            pid: r.child_pid,
            supervisor_pid: Some(r.supervisor_pid),
            directory: Some("/Users/a/work/crm".into()),
            provider: Some(r.provider.clone()),
            state: Some("idle".into()),
            supervisor_start: Some(r.supervisor_start.clone()),
            binding_id: Some(r.binding_id.clone()),
        },
        send_capabilities: vec!["type".into(), "native_message".into()],
        ..Default::default()
    }
}

fn reading(sup: u32, start: &str, child: u32, conv: &str) -> Reading {
    Reading {
        supervisor_pid: sup,
        supervisor_start: start.into(),
        provider: "claude".into(),
        checkout: None,
        phase: "idle".into(),
        child_pid: Some(child),
        child_start: Some(format!("c{child}")),
        conversation_id: Some(conv.into()),
    }
}

/// A sidecar written by hand, so what it says is not what `publish` would have made of it.
fn write_record(dir: &Path, sup: u32, binding: &str, exact: bool, interrupt: bool) -> Record {
    let r = Record {
        version: registry::VERSION,
        address: "t9".into(),
        supervisor_pid: sup,
        supervisor_start: "S".into(),
        provider: "claude".into(),
        checkout: None,
        phase: "idle".into(),
        child_pid: Some(5),
        child_start: Some("c5".into()),
        conversation_id: Some("conv".into()),
        binding_id: binding.into(),
        exact,
        interrupt,
    };
    std::fs::write(registry::path(dir, sup), serde_json::to_vec(&r).unwrap()).unwrap();
    r
}

fn window(doc: &Value) -> &Value {
    &doc["windows"][0]
}

#[test]
fn one_supervisor_keeps_its_generation_across_a_new_child_or_conversation_and_gets_a_new_binding() {
    let (state, counter) = (common::scratch("gen-state"), common::scratch("gen-counter"));
    // Each roster is read right after its publish: a row against a sidecar that has moved on is the
    // disagreement `a_window_that_disagrees_with_itself...` covers.
    let publish = |r: Reading| {
        let rec = registry::publish(&state, &counter, &r).unwrap();
        let doc = roster(&[row_of(&rec)], &state);
        (rec, doc)
    };
    let (first, same, new_child, new_conversation) = (
        publish(reading(4242, "100", 7, "conv-a")),
        publish(reading(4242, "100", 7, "conv-a")),
        publish(reading(4242, "100", 8, "conv-a")),
        publish(reading(4242, "100", 8, "conv-b")),
    );
    let docs: Vec<Value> = vec![first.1, same.1, new_child.1, new_conversation.1];
    let first = first.0;
    for d in &docs {
        assert_eq!((window(d)["supervisorPid"].as_u64(), window(d)["supervisorStart"].as_str()), (Some(4242), Some("100")));
        assert_eq!(window(d)["address"], "t1", "the address is the same window's too");
    }
    let binding = |i: usize| window(&docs[i])["bindingId"].as_str().unwrap().to_string();
    assert_eq!(binding(0), binding(1), "nothing changed: the same binding");
    assert_ne!(binding(1), binding(2), "a new child is a new binding");
    assert_ne!(binding(2), binding(3), "a new conversation is a new binding");
    assert_eq!(binding(0), first.binding_id);
}

#[test]
fn another_supervisor_is_another_generation_by_pid_or_by_start_time() {
    let (state, counter) = (common::scratch("gen2-state"), common::scratch("gen2-counter"));
    let a = registry::publish(&state, &counter, &reading(4242, "100", 7, "c")).unwrap();
    let other_pid = registry::publish(&state, &counter, &reading(4243, "100", 7, "c")).unwrap();
    let other_start = registry::publish(&state, &counter, &reading(4242, "101", 7, "c")).unwrap();
    let gen = |r: &Record| {
        let d = roster(&[row_of(r)], &state);
        (window(&d)["supervisorPid"].clone(), window(&d)["supervisorStart"].clone())
    };
    assert_eq!(gen(&a), (json!(4242), json!("100")));
    assert_eq!(gen(&other_pid), (json!(4243), json!("100")));
    assert_eq!(gen(&other_start), (json!(4242), json!("101")));
}

#[test]
fn the_cli_claims_only_the_commands_it_has() {
    let d = roster(&[], &common::scratch("caps-state"));
    assert_eq!(d["capabilities"], json!({"list": true, "send": true, "result": true, "attach": true, "launch": true}));
    assert_eq!(d["protocol"], 1);
    assert_eq!(d["cli"], json!({"version": "0.85.150", "build": "1799"}));
    assert_eq!(d["nodeId"], "N");
}

#[test]
fn a_window_lists_only_what_its_own_supervisor_says_it_serves() {
    let state = common::scratch("supports");
    let both = write_record(&state, 11, "B", true, true);
    let only_exact = write_record(&state, 12, "B", true, false);
    let neither = write_record(&state, 13, "B", false, false);
    let supports = |r: &Record| window(&roster(&[row_of(r)], &state))["supports"].clone();
    assert_eq!(supports(&both), json!(["exact_send", "interrupt"]));
    assert_eq!(supports(&only_exact), json!(["exact_send"]));
    assert_eq!(supports(&neither), json!([]));
    // The window was rebound after the roster was read: its sidecar no longer vouches for that binding.
    let mut stale = row_of(&both);
    stale.candidate.binding_id = Some("OLD".into());
    assert_eq!(window(&roster(&[stale], &state))["supports"], json!([]));
    // A sidecar from a build that predates both claims has neither key at all.
    let mut old = row_of(&both);
    old.candidate.supervisor_pid = Some(14);
    let text = r#"{"version":1,"address":"t9","supervisorPid":14,"supervisorStart":"S","provider":"claude","checkout":null,"phase":"idle","childPid":5,"childStart":"c5","conversationId":"conv","bindingId":"B"}"#;
    std::fs::write(registry::path(&state, 14), text).unwrap();
    assert_eq!(window(&roster(&[old], &state))["supports"], json!([]));
    // No sidecar at all.
    let mut none = row_of(&both);
    none.candidate.supervisor_pid = Some(15);
    assert_eq!(window(&roster(&[none], &state))["supports"], json!([]));
}

#[test]
fn an_empty_machine_is_a_valid_document_with_an_empty_window_list() {
    let d = roster(&[], &common::scratch("empty"));
    assert_eq!(d["windows"], json!([]));
    assert_eq!(d["self"], Value::Null);
    let bare = machine::render_json(&[], None, &common::scratch("empty2"), &LocalIdentity { node_id: "N".into(), cli_version: None, cli_build: None });
    assert_eq!(serde_json::from_str::<Value>(&bare).unwrap()["cli"], json!({"version": null, "build": null}));
}

#[test]
fn every_window_is_the_v1_window_plus_three_keys_in_the_same_order() {
    let state = common::scratch("v1-in-machine");
    let recs = [write_record(&state, 21, "B1", true, true), write_record(&state, 22, "B2", true, false)];
    let rows: Vec<ListRow> = recs.iter().map(row_of).collect();
    let v1: Value = serde_json::from_str(&listing::render_json(&rows, Some(21), &state, None)).unwrap();
    let doc: Value = serde_json::from_str(&machine::render_json(&rows, Some(21), &state, &who("N"))).unwrap();
    assert_eq!(doc["self"], v1["self"]);
    let (mine, theirs) = (doc["windows"].as_array().unwrap(), v1["windows"].as_array().unwrap());
    assert_eq!((mine.len(), theirs.len()), (2, 2));
    for (m, t) in mine.iter().zip(theirs) {
        let mut stripped = m.clone();
        let extra: Vec<String> = ["supervisorStart", "bindingId", "supports"].iter().map(|k| k.to_string()).collect();
        for k in &extra {
            assert!(stripped.as_object_mut().unwrap().remove(k).is_some(), "{k} is there");
        }
        assert_eq!(&stripped, t);
    }
    // serde_json's Value sorts keys, so the order is read off the text.
    let text = machine::render_json(&rows[..1], Some(21), &state, &who("N"));
    let at = |k: &str| text.find(&format!("\"{k}\":")).unwrap();
    assert!(at("isSelf") < at("supervisorStart") && at("supervisorStart") < at("bindingId") && at("bindingId") < at("supports"));
}

/// The literals are what `render_json` printed for this row before the machine roster existed
/// (captured at the parent commit), so a changed key order or key fails here and not only in a consumer.
#[test]
fn the_v1_text_is_byte_for_byte_what_it_was_and_the_machine_text_is_that_plus_its_own_keys() {
    let row = ListRow {
        candidate: Candidate {
            pid: Some(150),
            supervisor_pid: Some(151),
            directory: Some("/Users/a/workspace/bigdata".into()),
            provider: Some("codex".into()),
            state: Some("idle".into()),
            supervisor_start: Some("S".into()),
            ..Default::default()
        },
        worktree: Some("wt".into()),
        send_capabilities: vec!["type".into()],
        ..Default::default()
    };
    let state = common::scratch("bytes");
    // The old keys, byte for byte, then the keys the ledger work appended after them: the turn count
    // (three keys) and the look-at ledger (`seenTurn`, `consumedTurn`, `doneUnseen`, B-5936), then `parent` and the background list.
    let old = r#"{"label":"bigdata/codex","base":"bigdata/codex","address":null,"provider":"codex","directory":"/Users/a/workspace/bigdata","worktree":"wt","state":"idle","pid":150,"supervisorPid":151,"sendVia":["type"],"reach":null,"refusal":null,"isSelf":false"#;
    let v1 = format!(r#"{old},"stateSource":"codex_native","turnsCompleted":null,"lastTurn":null,"seenTurn":null,"consumedTurn":null,"doneUnseen":false,"parent":null,"backgroundTasks":null,"backgroundTasksTotal":null"#);
    assert_eq!(listing::render_json(&[row.clone()], None, &state, None), format!(r#"{{"version":1,"self":null,"windows":[{v1}}}]}}"#));
    let head = r#"{"protocol":1,"cli":{"version":"0.85.150","build":"1799"},"nodeId":"N","capabilities":{"list":true,"send":true,"result":true,"attach":true,"launch":true},"self":null,"#;
    assert_eq!(
        machine::render_json(&[row], None, &state, &who("N")),
        format!(r#"{head}"windows":[{v1},"supervisorStart":"S","bindingId":null,"supports":[]}}]}}"#)
    );
}

#[test]
fn the_node_id_is_made_once_read_back_and_private() {
    use std::os::unix::fs::PermissionsExt;
    let dir = common::scratch("node-once").join("session-send");
    let first = machine::node_id(&dir).unwrap();
    assert_eq!(first.len(), 36);
    assert_eq!(machine::node_id(&dir).unwrap(), first);
    assert_eq!(std::fs::metadata(dir.join("node-id")).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(std::fs::read_to_string(dir.join("node-id")).unwrap().trim(), first);
    let names: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name()).collect();
    assert_eq!(names, ["node-id"], "no temp file is left behind");
    // Another Mac user's directory has another id.
    assert_ne!(machine::node_id(&common::scratch("node-other")).unwrap(), first);
}

#[test]
fn two_first_readers_at_once_leave_one_value_and_both_return_it() {
    for round in 0..20 {
        let dir = common::scratch(&format!("node-race-{round}"));
        let gate = std::sync::Barrier::new(8);
        let ids: Vec<String> = std::thread::scope(|s| {
            let hs: Vec<_> = (0..8)
                .map(|_| {
                    s.spawn(|| {
                        gate.wait();
                        machine::node_id(&dir).unwrap()
                    })
                })
                .collect();
            hs.into_iter().map(|h| h.join().unwrap()).collect()
        });
        assert!(ids.iter().all(|i| i == &ids[0]), "round {round}: {ids:?}");
        assert_eq!(std::fs::read_to_string(dir.join("node-id")).unwrap().trim(), ids[0]);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
    }
}

#[test]
fn a_node_id_file_that_is_not_an_id_is_an_error_and_is_left_alone() {
    let dir = common::scratch("node-bad");
    std::fs::write(dir.join("node-id"), "garbage\n").unwrap();
    assert!(machine::node_id(&dir).is_err());
    assert_eq!(std::fs::read_to_string(dir.join("node-id")).unwrap(), "garbage\n");
}

/// Binding and abilities come from one sidecar that agrees with the row on the child too: the two
/// files are written at different moments, so a row can pair a new child with the old binding.
#[test]
fn a_window_that_disagrees_with_itself_declares_neither_binding_nor_abilities() {
    let state = common::scratch("disagree");
    let r = write_record(&state, 31, "B", true, true); // sidecar: child 5, binding B
    let check = |pid: Option<u32>, binding: &str| {
        let mut row = row_of(&r);
        (row.candidate.pid, row.candidate.binding_id) = (pid, Some(binding.into()));
        let w = roster(&[row], &state)["windows"][0].clone();
        (w["bindingId"].clone(), w["supports"].clone())
    };
    assert_eq!(check(Some(5), "B"), (json!("B"), json!(["exact_send", "interrupt"])));
    assert_eq!(check(Some(7), "B"), (Value::Null, json!([])), "new child, old sidecar");
    assert_eq!(check(Some(8), "OLD"), (Value::Null, json!([])), "binding the sidecar no longer holds");
    assert_eq!(check(None, "B"), (Value::Null, json!([])), "a row with no child against a sidecar that names one");
}

/// An asleep window's row has no pid and its sleeping tick publishes `childPid: null`
/// (SupervisorIdleSleep.swift:211), so the pair agrees and the window keeps its abilities.
#[test]
fn an_asleep_window_whose_sidecar_names_no_child_keeps_its_binding() {
    let state = common::scratch("asleep");
    let mut r = write_record(&state, 32, "B", true, true);
    r.child_pid = None;
    std::fs::write(registry::path(&state, 32), serde_json::to_vec(&r).unwrap()).unwrap();
    let w = roster(&[row_of(&r)], &state)["windows"][0].clone();
    assert_eq!((w["pid"].clone(), w["bindingId"].clone(), w["supports"].clone()), (Value::Null, json!("B"), json!(["exact_send", "interrupt"])));
}

#[test]
fn a_node_id_file_must_be_8_4_4_4_12_hex() {
    for bad in ["0123456789abcdef0123456789abcdef0123", "2a93fffa-b5ad-4e4c-97d2-b214a9f329fg", "2a93fffa-b5ad-4e4c-97d2-b214a9f329fa0", "---------------------------------", "2a93fffa-b5ad-4e4c-97d2-b214a9f329fa-b5ad"] {
        let dir = common::scratch("shape");
        std::fs::write(dir.join("node-id"), format!("{bad}\n")).unwrap();
        assert!(machine::node_id(&dir).is_err(), "{bad}");
        assert_eq!(std::fs::read_to_string(dir.join("node-id")).unwrap(), format!("{bad}\n"), "left alone");
    }
    let dir = common::scratch("shape-ok");
    std::fs::write(dir.join("node-id"), "2A93FFFA-b5ad-4e4c-97d2-b214a9f329fa\n").unwrap();
    assert_eq!(machine::node_id(&dir).unwrap(), "2A93FFFA-b5ad-4e4c-97d2-b214a9f329fa");
}
