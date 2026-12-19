//! Smart clears can replace a child without typing. Reserve the write before the
//! supervisor chooses an ending, and validate the preview on the receiving side.
//! A legacy verifier cannot match a prefixed binding, even after a downgrade.
use crate::{registry, reopen, request::Pin, store, tasks};
use serde_json::Value;
use std::path::Path;

pub const PREFIX: &str = "guarded-clear-v1:";

fn load(path: &Path) -> Option<Value> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

pub fn supported(dir: &Path, pid: u32) -> bool {
    load(&registry::path(dir, pid)).is_some_and(|v| v["guardedClear"] == 1)
}

/// The project default a guard recorded: a string, or null for none. Any other shape is not a state this ever wrote.
fn declared(v: &Value) -> Option<Option<&str>> {
    match v {
        Value::Null => Some(None),
        Value::String(s) => Some(Some(s.as_str())),
        _ => None,
    }
}

pub(crate) fn reserved(bytes: &[u8]) -> bool {
    serde_json::from_slice::<Value>(bytes)
        .ok()
        .is_some_and(|v| v["pin"]["bindingId"].as_str().is_some_and(|s| s.starts_with(PREFIX)))
}

/// Called by the supervisor's exact pin check, including the last check before typing.
pub(crate) fn admitted(dir: &Path, pin: &Pin, row: &registry::Record) -> Option<()> {
    let pid = pin.supervisor_pid;
    let root = dir.parent()?;
    let input = root.join("input");
    let slot = store::Kind::Exact.slot_name(&pid.to_string());
    if pid != std::process::id() || row.phase != "idle" || !row.exact || store::marker_id(&input, &slot).as_ref() != Some(&pin.request_id) {
        return None;
    }
    let body = load(&input.join(slot))?;
    if body["pin"] != serde_json::to_value(pin).ok()?
        || body["intent"] != "clear"
        || body["text"] != "/clear"
        || body["composerOnly"] != true
        || body["life"] != 1
    {
        return None;
    }
    let guard = &body["clearGuard"];
    let state = load(&dir.join(format!("{pid}.state")))?;
    if state["state"] != "idle"
        || state["background"] != "absent"
        || state["childPid"].as_u64()? != pin.child_pid? as u64
        || state["accountID"].as_str()? != guard["account"].as_str()?
    {
        return None;
    }
    let active = tasks::read(dir, pid, &pin.supervisor_start)??;
    if active.total != 0 || !active.rows.is_empty() {
        return None;
    }
    let project = guard["project"].as_str()?;
    if state["project"].as_str()? != project {
        return None;
    }
    let path = root.join("project-policies.json");
    let policies = if path.try_exists().ok()? { load(&path)? } else { Value::Null };
    if policies["defaults"][project] != guard["default"] {
        return None;
    }
    let conversation = guard["conversation"].as_str()?;
    match pin.provider.as_str() {
        "claude" if state["quiet"] == true && pin.conversation_id.as_deref()? == conversation => Some(()),
        "codex"
            if declared(&guard["default"]).is_some_and(|d| reopen::clear_reopen_target("codex", d).is_some())
                && load(&dir.join(format!("{pid}.codex-binding")))?["sessionID"] == conversation =>
        {
            Some(())
        }
        _ => None,
    }
}
