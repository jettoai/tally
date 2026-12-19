mod common;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};
use tally_session_send::machine::node_id;
use tally_session_send::machine_send::*;
use tally_session_send::permit::WriteState;
use tally_session_send::registry::{self, Reading};
use tally_session_send::result::{after_write, receipt, Written};

const NOW: i64 = 1_800_000_000_000;
const HOUR: i64 = 3_600_000;
static N: AtomicU32 = AtomicU32::new(1);

struct Rig {
    state: PathBuf,
    counter: PathBuf,
    node: String,
    target: Target,
}

impl Rig {
    fn new(tag: &str) -> Rig {
        let (state, counter) = (common::scratch(&format!("{tag}-state")), common::scratch(&format!("{tag}-counter")));
        let rec = registry::publish(&state, &counter, &reading(7)).unwrap();
        let target = Target { address: rec.address, supervisor_pid: 4242, supervisor_start: "100".into(), binding_id: rec.binding_id };
        Rig { node: node_id(&counter).unwrap(), state, counter, target }
    }
    fn ctx(&self) -> Ctx<'_> {
        Ctx { counter_dir: &self.counter, state_dir: &self.state, max_line_bytes: 200 }
    }
    fn payload(&self, id: &str, line: &str) -> String {
        json!({"nodeId": self.node, "requestId": id, "line": line, "address": self.target.address,
               "supervisorPid": self.target.supervisor_pid, "supervisorStart": self.target.supervisor_start,
               "bindingId": self.target.binding_id}).to_string()
    }
}

fn reading(child: u32) -> Reading {
    Reading {
        supervisor_pid: 4242,
        supervisor_start: "100".into(),
        provider: "claude".into(),
        checkout: None,
        phase: "idle".into(),
        child_pid: Some(child),
        child_start: Some(format!("c{child}")),
        conversation_id: Some("conv".into()),
    }
}

fn new_id(issued_ms: i64) -> String {
    format!("{issued_ms}-aaaaaaaa-bbbb-4ccc-8ddd-{:012x}", N.fetch_add(1, Ordering::SeqCst))
}

/// The document the exact send prints for a Claude line typed whole.
fn typed_whole() -> String {
    after_write(None, "type", "queued", Written::Known(WriteState::Whole), receipt("claude", false), None).to_json()
}

/// One request through both phases, with `typed` standing in for the exact send (and counting how often it ran).
fn send(rig: &Rig, payload: &str, now: i64, typed: &mut u32) -> Value {
    let text = match send_begin(&rig.ctx(), payload, now).unwrap() {
        Step::Reply(text) => text,
        Step::Deliver { .. } => {
            *typed += 1;
            send_finish(&rig.ctx(), payload, &typed_whole()).unwrap()
        }
    };
    serde_json::from_str(&text).unwrap()
}

fn kind(v: &Value) -> &str {
    v["error"]["kind"].as_str().unwrap_or("")
}

#[test]
fn the_same_request_twice_types_once_and_the_second_says_what_the_first_did() {
    let rig = Rig::new("dedupe");
    let (id, mut typed) = (new_id(NOW), 0);
    let payload = rig.payload(&id, "hello");
    let first = send(&rig, &payload, NOW, &mut typed);
    let second = send(&rig, &payload, NOW + 5_000, &mut typed);
    assert_eq!(typed, 1);
    assert_eq!((first["duplicate"].clone(), second["duplicate"].clone()), (json!(false), json!(true)));
    for d in [&first, &second] {
        assert_eq!((d["requestId"].clone(), d["written"].clone(), d["receipt"]["state"].clone()), (json!(id), json!("whole"), json!("unconfirmed")));
    }
}

#[test]
fn a_request_that_never_finished_reads_as_unknown_and_is_never_typed_again() {
    let rig = Rig::new("crash");
    let id = new_id(NOW);
    let payload = rig.payload(&id, "hello");
    assert!(matches!(send_begin(&rig.ctx(), &payload, NOW).unwrap(), Step::Deliver { .. }));
    // The process died here: no send_finish.
    let mut typed = 0;
    let again = send(&rig, &payload, NOW + 1_000, &mut typed);
    assert_eq!((typed, again["written"].clone(), kind(&again)), (0, json!("unknown"), "outcome_unknown"));
}

#[test]
fn one_id_for_another_line_or_another_target_is_a_conflict_and_sends_nothing() {
    let rig = Rig::new("conflict");
    let (id, mut typed) = (new_id(NOW), 0);
    send(&rig, &rig.payload(&id, "hello"), NOW, &mut typed);
    let other_line = send(&rig, &rig.payload(&id, "hullo"), NOW, &mut typed);
    let other_target = send(&rig, &rig.payload(&id, "hello").replace(&rig.target.binding_id, "OTHER"), NOW, &mut typed);
    assert_eq!(typed, 1);
    for d in [&other_line, &other_target] {
        assert_eq!((kind(d), d["written"].clone()), ("request_conflict", json!("nothing")));
    }
}

#[test]
fn a_binding_from_before_the_child_changed_is_stale_and_stays_that_answer() {
    let rig = Rig::new("stale");
    registry::publish(&rig.state, &rig.counter, &reading(8)).unwrap();
    let (id, mut typed) = (new_id(NOW), 0);
    let payload = rig.payload(&id, "hello");
    let first = send(&rig, &payload, NOW, &mut typed);
    let again = send(&rig, &payload, NOW + 1_000, &mut typed);
    assert_eq!(typed, 0);
    assert_eq!((kind(&first), first["written"].clone(), first["transport"]["state"].clone()), ("stale_target", json!("nothing"), json!("not_sent")));
    assert_eq!((kind(&again), again["duplicate"].clone()), ("stale_target", json!(true)));
}

#[test]
fn an_address_that_is_no_longer_the_windows_is_stale_even_with_the_same_binding() {
    let rig = Rig::new("stale-address");
    let mut typed = 0;
    let d = send(&rig, &rig.payload(&new_id(NOW), "hello").replace(&format!("\"address\":\"{}\"", rig.target.address), "\"address\":\"t99\""), NOW, &mut typed);
    assert_eq!((typed, kind(&d), d["written"].clone()), (0, "stale_target", json!("nothing")));
}

#[test]
fn the_pin_comes_from_the_sidecar_and_carries_the_request_id_and_a_short_deadline() {
    let rig = Rig::new("pin");
    let id = new_id(NOW);
    let Step::Deliver { pin, line } = send_begin(&rig.ctx(), &rig.payload(&id, "hello"), NOW).unwrap() else { panic!("not delivered") };
    assert_eq!((line.as_str(), pin.request_id.as_str(), pin.child_pid, pin.binding_id.as_str()), ("hello", id.as_str(), Some(7), rig.target.binding_id.as_str()));
    assert_eq!(pin.deadline_ms, NOW + 15_000);
}

#[test]
fn a_request_for_another_mac_is_refused_without_a_record() {
    let rig = Rig::new("node");
    let id = new_id(NOW);
    let mut typed = 0;
    let wrong = rig.payload(&id, "hello").replace(&rig.node, "00000000-0000-4000-8000-000000000000");
    let d = send(&rig, &wrong, NOW, &mut typed);
    assert_eq!((typed, kind(&d), d["written"].clone()), (0, "node_mismatch", json!("nothing")));
    assert!(!rig.counter.join("machine-requests").exists());
}

#[test]
fn a_line_that_is_not_one_plain_line_registers_nothing() {
    let rig = Rig::new("lines");
    let mut typed = 0;
    for line in ["", "a\nb", "a\rb", "a\u{1b}[31mb", &"x".repeat(201)] {
        let d = send(&rig, &rig.payload(&new_id(NOW), line), NOW, &mut typed);
        assert_eq!((kind(&d), d["written"].clone()), ("bad_request", json!("nothing")), "{line:?}");
    }
    assert_eq!(send_begin(&rig.ctx(), &"x".repeat(PAYLOAD_MAX + 1), NOW).map(|s| matches!(s, Step::Reply(_))), Ok(true));
    assert_eq!(typed, 0);
    assert!(!rig.counter.join("machine-requests").exists());
}

#[test]
fn the_result_is_the_same_document_under_the_same_id_until_it_is_24_hours_old() {
    let rig = Rig::new("result");
    let (id, mut typed) = (new_id(NOW), 0);
    let sent = send(&rig, &rig.payload(&id, "hello"), NOW, &mut typed);
    let got: Value = serde_json::from_str(&result_reply(&rig.counter, &id, None, NOW + 60_000).unwrap()).unwrap();
    for k in ["requestId", "written", "transport", "receipt"] {
        assert_eq!(got[k], sent[k], "{k}");
    }
    assert_eq!((got["written"].clone(), got["receipt"]["state"].clone(), got["nodeId"].clone()), (json!("whole"), json!("unconfirmed"), json!(rig.node)));
    let at = |n: Option<&str>, now: i64| -> Value { serde_json::from_str(&result_reply(&rig.counter, &id, n, now).unwrap()).unwrap() };
    assert_eq!(kind(&at(Some("00000000-0000-4000-8000-000000000000"), NOW)), "node_mismatch");
    let gone = at(None, NOW + 24 * HOUR + 1);
    assert_eq!((kind(&gone), gone["written"].clone()), ("not_found", json!("unknown")), "unknown, not nothing");
    assert_eq!(kind(&at(None, NOW + 24 * HOUR)), "", "the last moment it is still kept");
    // The record of a node id this Mac no longer has is not this Mac's to answer for.
    let path = rig.counter.join(format!("machine-requests/{id}.json"));
    std::fs::write(&path, std::fs::read_to_string(&path).unwrap().replace(&rig.node, "00000000-0000-4000-8000-000000000001")).unwrap();
    assert_eq!(kind(&at(None, NOW)), "node_mismatch");
    let never: Value = serde_json::from_str(&result_reply(&rig.counter, &new_id(NOW), None, NOW).unwrap()).unwrap();
    assert_eq!(kind(&never), "not_found");
}

#[test]
fn an_id_outside_the_acceptance_window_is_refused_even_after_its_record_was_swept() {
    let rig = Rig::new("window");
    let (id, mut typed) = (new_id(NOW), 0);
    send(&rig, &rig.payload(&id, "hello"), NOW, &mut typed);
    let late = NOW + 25 * HOUR;
    let record = rig.counter.join(format!("machine-requests/{id}.json"));
    // Not swept yet, and past retention: it must not answer, and its id must not be accepted again.
    let early = send(&rig, &rig.payload(&id, "hello"), late, &mut typed);
    assert!(record.exists());
    assert_eq!((typed, kind(&early), early["written"].clone()), (1, "request_expired", json!("nothing")));
    // Any new registration sweeps the expired record away; the id stays refused.
    send(&rig, &rig.payload(&new_id(late), "other"), late, &mut typed);
    assert!(!record.exists());
    let replay = send(&rig, &rig.payload(&id, "hello"), late, &mut typed);
    assert_eq!((typed, kind(&replay), replay["written"].clone()), (2, "request_expired", json!("nothing")));
    for issued in [NOW - 61 * 60_000, NOW + 6 * 60_000] {
        let d = send(&rig, &rig.payload(&new_id(issued), "hello"), NOW, &mut typed);
        assert_eq!((kind(&d), d["written"].clone()), ("request_expired", json!("nothing")), "{issued}");
    }
    let mut ok = 0;
    send(&rig, &rig.payload(&new_id(NOW - 59 * 60_000), "hello"), NOW, &mut ok);
    send(&rig, &rig.payload(&new_id(NOW + 4 * 60_000), "hello"), NOW, &mut ok);
    assert_eq!(ok, 2, "inside the window on both sides");
}

#[test]
fn a_record_directory_that_cannot_be_written_refuses_the_send_before_anything_is_queued() {
    let rig = Rig::new("unwritable");
    std::fs::write(rig.counter.join("machine-requests"), "in the way").unwrap();
    let mut typed = 0;
    let d = send(&rig, &rig.payload(&new_id(NOW), "hello"), NOW, &mut typed);
    assert_eq!((typed, kind(&d), d["written"].clone()), (0, "record_unavailable", json!("nothing")));
}

#[test]
fn a_record_directory_that_refuses_the_file_refuses_the_send_too() {
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::new("readonly");
    let dir = rig.counter.join("machine-requests");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o500)).unwrap();
    let mut typed = 0;
    let d = send(&rig, &rig.payload(&new_id(NOW), "hello"), NOW, &mut typed);
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!((typed, kind(&d), d["written"].clone()), (0, "record_unavailable", json!("nothing")));
}

#[test]
fn the_record_is_private_and_keeps_a_digest_of_the_line_not_the_line() {
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::new("private");
    let (id, mut typed) = (new_id(NOW), 0);
    send(&rig, &rig.payload(&id, "hello"), NOW, &mut typed);
    let path = rig.counter.join(format!("machine-requests/{id}.json"));
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let text = std::fs::read_to_string(&path).unwrap();
    assert!(text.contains("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"), "sha256 of hello");
    assert!(!text.contains("hello"), "{text}");
    let names: Vec<_> = std::fs::read_dir(path.parent().unwrap()).unwrap().flatten().map(|e| e.file_name()).collect();
    assert_eq!(names.len(), 1, "no temp file is left behind: {names:?}");
}

#[test]
fn a_finish_with_no_document_is_an_unknown_outcome() {
    let rig = Rig::new("empty-finish");
    let payload = rig.payload(&new_id(NOW), "hello");
    send_begin(&rig.ctx(), &payload, NOW).unwrap();
    let d: Value = serde_json::from_str(&send_finish(&rig.ctx(), &payload, "").unwrap()).unwrap();
    assert_eq!((d["written"].clone(), kind(&d)), (json!("unknown"), "outcome_unknown"));
}

#[test]
fn of_many_registrations_of_one_id_at_once_exactly_one_is_the_claim() {
    for round in 0..20 {
        let dir = common::scratch(&format!("race-{round}"));
        let id = new_id(NOW);
        let meta = Meta { target: Target { address: "t1".into(), supervisor_pid: 1, supervisor_start: "s".into(), binding_id: "b".into() }, content_sha256: "x".into() };
        let wins: Vec<Begin> = std::thread::scope(|s| {
            let tasks: Vec<_> = (0..8).map(|_| s.spawn(|| begin_request(&dir, "N", &id, &meta, NOW).unwrap())).collect();
            tasks.into_iter().map(|t| t.join().unwrap()).collect()
        });
        assert_eq!(wins.iter().filter(|b| **b == Begin::Claimed).count(), 1, "round {round}");
        assert!(wins.iter().all(|b| matches!(b, Begin::Claimed | Begin::Existing(_))), "same request, so never a conflict");
    }
}

#[test]
fn the_digest_is_lowercase_sha256_hex() {
    assert_eq!(content_digest("hello"), "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824");
    assert_eq!(content_digest(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
}

#[test]
fn an_id_is_an_issue_time_and_a_uuid() {
    assert_eq!(parse_id(&new_id(NOW)), Some(NOW));
    for bad in ["", "x", "1800000000000", "1800000000000-", "180000000000-aaaaaaaa-bbbb-4ccc-8ddd-000000000001", "1800000000000-../../x", "1800000000000-aaaaaaaa-bbbb-4ccc-8ddd-00000000000g"] {
        assert_eq!(parse_id(bad), None, "{bad}");
    }
}
