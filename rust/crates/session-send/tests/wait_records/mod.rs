//! Record writers and helpers shared by the `--wait` suites wait_phase.rs and wait_result_text.rs.
use crate::common;
use serde_json::{json, Value};
use std::io::Write;
use std::path::Path;
use tally_session_send::permit::WriteState;
use tally_session_send::result::{receipt, waited, Completion, Written};
use tally_session_send::wait::Poll;

pub const SESSION: &str = "sess-1";
pub const THREAD: &str = "thread-1";

pub fn line(v: Value) -> String {
    format!("{v}\n")
}

pub fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as i64
}

/// A timestamp a moment ahead of now, in the `...Z` form the providers write.
pub fn stamp() -> String {
    let ms = now_ms() + 100;
    let secs = ms.div_euclid(1000);
    let (days, rem) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}.{:03}Z", rem / 3600, rem / 60 % 60, rem % 60, ms.rem_euclid(1000))
}

pub fn rec(ty: &str, uuid: &str, parent: Option<&str>) -> Value {
    json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": SESSION, "timestamp": stamp()})
}

pub fn prompt(uuid: &str, parent: Option<&str>, text: &str) -> String {
    let mut v = rec("user", uuid, parent);
    v["message"] = json!({"role": "user", "content": text});
    line(v)
}

pub fn system(subtype: &str, uuid: &str, parent: &str) -> String {
    let mut v = rec("system", uuid, Some(parent));
    v["subtype"] = json!(subtype);
    line(v)
}

pub fn event(payload: Value) -> String {
    line(json!({"timestamp": stamp(), "type": "event_msg", "payload": payload}))
}

pub fn started(turn: &str) -> String {
    event(json!({"type": "task_started", "turn_id": turn, "root_turn_id": turn}))
}

pub fn user(turn: &str, text: &str) -> String {
    event(json!({"type": "item_completed", "thread_id": THREAD, "turn_id": turn, "item": {"type": "UserMessage", "id": "i1",
        "content": [{"type": "text", "text": text, "text_elements": []}]}}))
}

pub fn file_with(tag: &str, body: &str) -> std::path::PathBuf {
    let path = common::scratch(tag).join("record.jsonl");
    std::fs::write(&path, body).unwrap();
    path
}

pub fn append(path: &Path, body: &str) {
    let mut f = std::fs::OpenOptions::new().append(true).open(path).unwrap();
    f.write_all(body.as_bytes()).unwrap();
}

pub fn done(p: Poll) -> Completion {
    match p {
        Poll::Done(c) => c,
        Poll::Pending => panic!("expected the wait to have ended"),
    }
}

pub fn doc(provider: &str, c: Completion) -> Value {
    serde_json::from_str(&waited(None, "type", "submitted", Written::Known(WriteState::Whole), receipt(provider, false), c).to_json()).unwrap()
}
