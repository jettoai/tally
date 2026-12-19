//! Turns one transcript line or one hook payload into roster events. Pure: text in, events out.
//!
//! Transcript shapes (read off real transcripts, Claude Code 2.1.x; fixtures in tests/fixtures/background):
//! - background Bash started: `toolUseResult.backgroundTaskId`
//! - Monitor started: `toolUseResult.{taskId, persistent, timeoutMs}`
//! - background subagent started: `toolUseResult.{isAsync: true, status: "async_launched", agentId}`
//! - ended: a `queue-operation`/`enqueue` line whose content carries `<task-id>` tags and a
//!   `<status>` of completed | failed | killed | stopped. No `<status>` is a Monitor event, not an end.
//!   A subagent that "is waiting on its own background work" reports completed but is still alive.
//!
//! Hook payload shapes follow TallyCLI/AgentRoster.swift. They are NOT confirmed against a captured
//! payload: nothing on disk records hook payloads.

use crate::roster::{CensusTask, Class, EndReason, Event, Ns, Origin, Source};
use serde_json::Value;

const ID_KEYS: [&str; 5] = ["agent_id", "agentId", "id", "task_id", "taskId"];

/// `2026-11-17T11:34:09.885Z` to epoch seconds. Only the `Z` form Claude Code writes.
pub fn parse_timestamp(s: &str) -> Option<f64> {
    let s = s.strip_suffix('Z')?;
    let (date, time) = s.split_once('T')?;
    let mut d = date.split('-').map(|p| p.parse::<i64>());
    let (y, m, day) = (d.next()?.ok()?, d.next()?.ok()?, d.next()?.ok()?);
    let mut t = time.split(':');
    let (h, mi) = (t.next()?.parse::<f64>().ok()?, t.next()?.parse::<f64>().ok()?);
    let sec = t.next()?.parse::<f64>().ok()?;
    // Days from civil (Howard Hinnant).
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + day - 1;
    let days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468;
    Some(days as f64 * 86400.0 + h * 3600.0 + mi * 60.0 + sec)
}

fn tags<'a>(content: &'a str, tag: &str) -> Vec<&'a str> {
    let (open, close) = (format!("<{tag}>"), format!("</{tag}>"));
    let mut out = vec![];
    let mut rest = content;
    while let Some(i) = rest.find(&open) {
        let after = &rest[i + open.len()..];
        let Some(j) = after.find(&close) else { break };
        out.push(&after[..j]);
        rest = &after[j + close.len()..];
    }
    out
}

/// Events one transcript line holds. A line that cannot be read, or has no usable timestamp, holds none.
pub fn transcript_events(line: &str) -> Vec<Event> {
    transcript_events_with(line, &|_| None, None)
}

/// `transcript_events` that also says whose each start is. `origin_of` maps the line's own uuid to the
/// root turn whose chain holds it. `author` is the subagent whose transcript the line came from: only
/// its starts are read, and only when the line's own `agentId` names that same subagent (a line that
/// does not is another agent's and says nothing here).
pub fn transcript_events_with(line: &str, origin_of: &dyn Fn(&str) -> Option<String>, author: Option<&str>) -> Vec<Event> {
    let Ok(o) = serde_json::from_str::<Value>(line) else { return vec![] };
    let Some(at) = o.get("timestamp").and_then(Value::as_str).and_then(parse_timestamp) else { return vec![] };
    if author.is_some_and(|a| o.get("agentId").and_then(Value::as_str) != Some(a)) {
        return vec![];
    }
    let origin = Origin { turn: o.get("uuid").and_then(Value::as_str).and_then(origin_of), parent: author.map(str::to_string) };
    if let Some((ns, id, class, expires_at)) = launch(&o, at) {
        return vec![Event::Start { ns, id, class, at, expires_at, source: Source::Transcript, origin }];
    }
    if author.is_some() {
        return vec![];
    }
    if o.get("type").and_then(Value::as_str) == Some("queue-operation") {
        if o.get("operation").and_then(Value::as_str) != Some("enqueue") {
            return vec![];
        }
        let content = o.get("content").and_then(Value::as_str).unwrap_or("");
        let reason = match tags(content, "status").first().copied() {
            Some("completed") => EndReason::Completed,
            Some("failed") => EndReason::Failed,
            Some("killed") => EndReason::Killed,
            Some("stopped") => EndReason::Interrupted,
            _ => return vec![],
        };
        let summary = tags(content, "summary").first().copied().unwrap_or("");
        if summary.contains("is waiting on its own background work") {
            return vec![];
        }
        let ns = if summary.starts_with("Agent \"") { Ns::Agent } else { Ns::Task };
        // `<id>:shell` style entries are summary sentinels, not task ids.
        return tags(content, "task-id")
            .into_iter()
            .filter(|id| !id.is_empty() && !id.contains(':'))
            .map(|id| Event::End { ns, id: id.to_string(), at, reason, source: Source::Transcript })
            .collect();
    }
    vec![]
}

/// The task a line starts: `(namespace, id, class, expiry)`. `at` only dates a Monitor's expiry.
fn launch(o: &Value, at: f64) -> Option<(Ns, String, Class, Option<f64>)> {
    let t = o.get("toolUseResult")?.as_object()?;
    let text = |k: &str| t.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_string);
    if let Some(id) = text("backgroundTaskId") {
        return Some((Ns::Task, id, Class::Shell, None));
    }
    if let (Some(id), Some(persistent)) = (text("taskId"), t.get("persistent").and_then(Value::as_bool)) {
        // A non-persistent Monitor dies at its timeout; without one, only an end event closes it.
        let expires = if persistent { None } else { t.get("timeoutMs").and_then(Value::as_f64).map(|ms| at + ms / 1000.0) };
        return Some((Ns::Task, id, Class::Monitor, expires));
    }
    if t.get("isAsync").and_then(Value::as_bool) == Some(true) && text("status").as_deref() == Some("async_launched") {
        return text("agentId").map(|id| (Ns::Agent, id, Class::Subagent, None));
    }
    None
}

/// Whether a parsed transcript record announces a background task (the same test the roster's starts use).
pub(crate) fn is_launch(o: &Value) -> bool {
    launch(o, 0.0).is_some()
}

fn class_of(kind: &str) -> Class {
    match kind {
        "subagent" => Class::Subagent,
        "shell" | "bash" => Class::Shell,
        "monitor" => Class::Monitor,
        _ => Class::Other,
    }
}

fn id_in(o: &serde_json::Map<String, Value>) -> Option<String> {
    ID_KEYS.iter().find_map(|k| o.get(*k).and_then(Value::as_str)).filter(|s| !s.is_empty()).map(str::to_string)
}

/// Events one hook payload holds. `SubagentStart`/`SubagentStop` are edges. Only a `Stop` roll call
/// (`background_tasks`) is a census, and only when it is a list of objects: a missing key is not an
/// empty list, and a list with an entry that cannot be read is not a complete one.
pub fn hook_events(payload: &Value, at: f64) -> Vec<Event> {
    let Some(o) = payload.as_object() else { return vec![] };
    let agent = o.get("agent_id").and_then(Value::as_str).filter(|s| !s.is_empty());
    match o.get("hook_event_name").and_then(Value::as_str) {
        Some("SubagentStart") => agent
            .map(|id| vec![Event::Start { ns: Ns::Agent, id: id.into(), class: Class::Subagent, at, expires_at: None, source: Source::Hook, origin: Origin::default() }])
            .unwrap_or_default(),
        Some("SubagentStop") => agent
            .map(|id| vec![Event::End { ns: Ns::Agent, id: id.into(), at, reason: EndReason::Completed, source: Source::Hook }])
            .unwrap_or_default(),
        Some("Stop") => {
            let Some(list) = o.get("background_tasks").and_then(Value::as_array) else { return vec![] };
            let mut tasks = vec![];
            for entry in list {
                let Some(e) = entry.as_object() else { return vec![] };
                let class = e.get("type").and_then(Value::as_str).map_or(Class::Other, class_of);
                tasks.push(CensusTask { class, id: id_in(e) });
            }
            vec![Event::Census { at, tasks }]
        }
        _ => vec![],
    }
}
