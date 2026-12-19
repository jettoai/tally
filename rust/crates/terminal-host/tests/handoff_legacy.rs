//! Bringing the old per-file stores into the snapshot and writing them back. Fixtures are written out
//! as the old stores write them (field names and shapes of core's pin and last-ran files and of the
//! request files); the real writers are the oracle in crates/ffi/tests/handoff_legacy_roundtrip.rs.
mod common;
use common::scratch;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use tally_terminal_host::handoff::legacy::{export, import};
use tally_terminal_host::handoff::*;

const NOW: u64 = 1_800_000_000_000;
const ID: &str = "fe24867f-0cdd-464c-ba72-20c9edd44375";
const OTHER: &str = "0a1b2c3d-1111-2222-3333-444455556666";
const DEAD: u32 = 4_000_001;

fn tally() -> PathBuf {
    scratch("handoff-legacy").join(".tally")
}
fn put(path: &Path, v: &Value) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, serde_json::to_vec(v).unwrap()).unwrap();
}
fn pin_json(conversation: &str, account: &str, requests: &[&str]) -> Value {
    json!({"version":1,"provider":"claude","cwd":"/work/a","conversation":conversation,"account":account,"identityUuid":"u-1","identityEmail":null,"revision":3,"requests":requests,"updatedMs":NOW-5})
}
fn ran_json(conversation: &str, account: &str, generation: u64) -> Value {
    json!({"version":1,"provider":"claude","cwd":"/work/a","conversation":conversation,"account":account,"identityUuid":null,"identityEmail":"a@example.test","generation":generation,"startedMs":NOW-9})
}
fn slot(t: &Path, kind: &str, pid: u32, body: &str) {
    std::fs::create_dir_all(t.join(kind)).unwrap();
    std::fs::write(t.join(kind).join(pid.to_string()), body).unwrap();
}
fn key(c: &str) -> ConvKey {
    ConvKey::new("claude", "/work/a", c)
}
fn run(t: &Path, snap: &mut Snapshot) -> tally_terminal_host::handoff::legacy::Imported {
    import(t, snap, NOW, &|pid| pid != DEAD && pid != DEAD + 1)
}
fn dir_values(d: &Path) -> Vec<Value> {
    let mut v: Vec<Value> = std::fs::read_dir(d).into_iter().flatten().flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).map(|e| serde_json::from_slice(&std::fs::read(e.path()).unwrap()).unwrap()).collect();
    v.sort_by_key(|x| x.to_string());
    v
}

#[test]
fn the_four_classes_are_kept_apart() {
    let t = tally();
    let pins = t.join("conversation-pins");
    put(&pins.join("ok.json"), &pin_json(ID, "B", &["1:100"]));
    put(&pins.join("future.json"), &json!({"version":2,"provider":"claude"}));
    std::fs::write(pins.join("garbage.json"), b"{{").unwrap();
    // A pin whose request file is still on disk and which no last-ran record confirms: written before its move.
    put(&pins.join("pre.json"), &pin_json(OTHER, "B", &["77:200"]));
    slot(&t, "switch", 77, &format!("200\nB\n{OTHER}\npicker\n"));
    let mut snap = Snapshot::empty("g".into());
    let rep = run(&t, &mut snap);
    assert_eq!((rep.pins, rep.suspect_pins.len(), rep.unreadable.len()), (1, 1, 2), "{rep:?}");
    assert_eq!(snap.conversation(&key(ID)).unwrap().pin.as_ref().unwrap().account, "B");
    let pre = snap.conversation(&key(OTHER)).unwrap();
    assert!(pre.pin.is_none() && pre.suspect_pin.is_some(), "a suspected pre-write is never a pin");
    // The same pin, but the child was seen running on B: confirmed.
    put(&pins.join("last-ran/ran.json"), &ran_json(OTHER, "B", 500));
    let mut snap = Snapshot::empty("g".into());
    let rep = run(&t, &mut snap);
    assert!(rep.suspect_pins.is_empty() && rep.pins == 2, "{rep:?}");
}

#[test]
fn an_empty_home_imports_nothing_and_changes_nothing() {
    let t = tally();
    std::fs::create_dir_all(&t).unwrap();
    let mut snap = Snapshot::empty("g".into());
    assert_eq!(run(&t, &mut snap), Default::default());
    assert!(!snap.dirty);
}

#[test]
fn an_old_pin_is_a_preference_not_a_last_ran_or_an_applied_request() {
    let t = tally();
    put(&t.join("conversation-pins/p.json"), &pin_json(ID, "B", &["1:100", "1:150"]));
    let mut snap = Snapshot::empty("g".into());
    run(&t, &mut snap);
    let c = snap.conversation(&key(ID)).unwrap();
    assert!(c.last_ran.is_none(), "a pin does not say where the child ran");
    assert!(snap.requests.is_empty(), "and no request is made up for it");
    assert!(snap.dedup.seen.values().all(|s| s.state == SeenState::Served) && snap.dedup.seen.len() == 2, "its served requests stay known");
    // They cannot come back by resend.
    let again = snap.submit(NewRequest { id: "1:100".into(), source: "x".into(), scope: Scope::Conversation { key: key(ID) }, kind: tally_terminal_host::restart_request::Kind::Switch, target: "A".into(), source_epoch_ms: 100, owner: None }, NOW);
    assert!(matches!(again, Err(Refusal::Expired) | Ok(Submitted::Seen(_))));
}

#[test]
fn an_old_request_file_never_becomes_a_pending_request_even_for_one_known_conversation_and_a_dead_owner() {
    let t = tally();
    put(&t.join("conversation-pins/last-ran/r.json"), &ran_json(ID, "A", 10));
    slot(&t, "switch", DEAD, &format!("{}\nB\n{ID}\npicker\n", NOW - 1000)); // importable
    slot(&t, "switch", 1, &format!("{}\nB\n{ID}\npicker\n", NOW - 900)); // owner alive
    slot(&t, "switch", DEAD + 1, &format!("{}\nB\n{OTHER}\npicker\n", NOW - 800)); // names no known conversation
    slot(&t, "model", DEAD, &format!("{}\nsonnet\n\n{ID}\n", NOW - 700)); // a model request, importable
    slot(&t, "switch", 9, &format!("{}\nB\n{ID}\npicker\n", NOW - 8 * 24 * 3600 * 1000)); // past seven days (owner 9 is "alive" here: still expired first)
    let mut snap = Snapshot::empty("g".into());
    let rep = run(&t, &mut snap);
    // The file names its owner by pid only: no start time, no exec generation, no directory. Even with one
    // known conversation carrying that full id and an owner that is gone, nothing proves who may serve it.
    assert_eq!((rep.live_owner.len(), rep.held_for_resend.len(), rep.expired), (1, 3, 1), "{rep:?}");
    assert!(snap.requests.is_empty(), "no old request file became a request: {:?}", snap.requests.keys().collect::<Vec<_>>());
    assert!(snap.dedup.seen.is_empty());
    assert!(rep.held_for_resend.contains(&format!("switch/{DEAD}")) && rep.held_for_resend.contains(&format!("model/{DEAD}")), "listed for a resend: {rep:?}");
}

#[test]
fn a_claim_that_may_have_started_is_listed_as_unknown_and_a_done_claim_is_left_out() {
    let t = tally();
    put(&t.join("conversation-pins/last-ran/r.json"), &ran_json(ID, "A", 10));
    slot(&t, "switch", DEAD, &format!("{}\nB\n{ID}\npicker\n", NOW - 1000));
    slot(&t, "switch", DEAD + 1, &format!("{}\nC\n{ID}\npicker\n", NOW - 500));
    put(&t.join("restart-requests/a.json"), &json!({"kind":"switch","conversation":ID,"state":"spawning","claimant":{"pid":5,"start":"s"},"sources":[[DEAD, NOW - 1000]]}));
    put(&t.join("restart-requests/b.json"), &json!({"kind":"switch","conversation":ID,"state":"done","claimant":{"pid":5,"start":"s"},"sources":[[DEAD + 1, NOW - 500]]}));
    let mut snap = Snapshot::empty("g".into());
    let rep = run(&t, &mut snap);
    assert_eq!(rep.unknown_outcome, vec![format!("switch/{DEAD}")], "a claimant died after 'about to start': listed as unknown, never redone");
    assert!(rep.held_for_resend.is_empty(), "the done one is neither listed nor held: {rep:?}");
    assert!(snap.requests.is_empty());
}

#[test]
fn importing_twice_is_the_same_as_importing_once() {
    let t = tally();
    put(&t.join("conversation-pins/p.json"), &pin_json(ID, "B", &["1:100"]));
    put(&t.join("conversation-pins/last-ran/r.json"), &ran_json(ID, "B", 10));
    slot(&t, "switch", DEAD, &format!("{}\nB\n{ID}\npicker\n", NOW - 1000));
    let mut snap = Snapshot::empty("g".into());
    run(&t, &mut snap);
    snap.dirty = false;
    let once = snap.clone();
    let rep = run(&t, &mut snap);
    assert_eq!((rep.pins, rep.last_ran, rep.served_evidence), (0, 0, 0), "{rep:?}");
    assert_eq!(snap, once);
    assert!(!snap.dirty, "so the store would not even write");
}

#[test]
fn export_then_import_round_trips_and_writes_no_request_files() {
    let t = tally();
    put(&t.join("conversation-pins/p.json"), &pin_json(ID, "B", &["1:100"]));
    put(&t.join("conversation-pins/last-ran/r.json"), &ran_json(ID, "B", 10));
    put(&t.join("conversation-pins/pre.json"), &pin_json(OTHER, "C", &["77:200"]));
    slot(&t, "switch", 77, &format!("200\nC\n{OTHER}\npicker\n"));
    slot(&t, "switch", DEAD, &format!("{}\nB\n{ID}\npicker\n", NOW - 1000));
    let mut snap = Snapshot::empty("g".into());
    run(&t, &mut snap);
    let out = scratch("handoff-export").join(".tally");
    let rep = export(&snap, &out).unwrap();
    assert_eq!((rep.pins, rep.last_ran, rep.unfinished), (1, 1, 1), "the confirmed pin and last-ran go back; the suspect pin stays in unfinished (an old request file is never a request): {rep:?}");
    assert_eq!(dir_values(&out.join("conversation-pins")), vec![pin_json(ID, "B", &["1:100"])], "the confirmed pin reads back field for field");
    assert_eq!(dir_values(&out.join("conversation-pins/last-ran")), vec![ran_json(ID, "B", 10)]);
    assert!(!out.join("switch").exists() && !out.join("model").exists(), "an old pid slot is never brought back to life");
    let unfinished: Value = serde_json::from_slice(&std::fs::read(out.join("unfinished.json")).unwrap()).unwrap();
    assert_eq!(unfinished["suspectPins"].as_array().unwrap().len(), 1);
    // Back in: the confirmed state is the same.
    let mut back = Snapshot::empty("g".into());
    import(&out, &mut back, NOW, &|_| false);
    assert_eq!(back.conversation(&key(ID)).unwrap().pin, snap.conversation(&key(ID)).unwrap().pin);
    assert_eq!(back.conversation(&key(ID)).unwrap().last_ran, snap.conversation(&key(ID)).unwrap().last_ran);
    // An export never overwrites.
    assert!(export(&snap, &out).is_err());
}
