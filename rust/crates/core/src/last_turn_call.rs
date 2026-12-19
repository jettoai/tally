//! Conservative reading of unanswered calls in the latest assistant message.
use std::collections::HashSet;

pub fn last_turn_open_call(tail: &str, from_start: bool) -> Option<bool> {
    let mut answered = HashSet::new();
    let mut message_id: Option<String> = None;
    let mut calls = Vec::new();
    for line in tail.lines().rev().filter(|line| !line.trim().is_empty()) {
        let value: serde_json::Value = serde_json::from_str(line).ok()?;
        if value.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) { continue; }
        let kind = value.get("type").and_then(|v| v.as_str());
        if kind != Some("user") && kind != Some("assistant") { continue; }
        let message = value.get("message")?;
        let content = message.get("content")?;
        if kind == Some("user") {
            if let Some(blocks) = content.as_array() {
                let mut result = false;
                for block in blocks {
                    if block.get("type").and_then(|v| v.as_str()) == Some("tool_result") {
                        answered.insert(block.get("tool_use_id")?.as_str()?.to_owned());
                        result = true;
                    }
                }
                if result { continue; }
            }
            // Hook feedback and peer notices can follow a still-running tool.
            if value.get("isMeta").and_then(|v| v.as_bool()) == Some(true) { continue; }
            if message_id.is_none() { return None; }
            return Some(calls.iter().any(|id| !answered.contains(id)));
        }
        let id = message.get("id")?.as_str()?;
        if message_id.as_deref().is_some_and(|previous| previous != id) {
            return Some(calls.iter().any(|id| !answered.contains(id)));
        }
        message_id.get_or_insert_with(|| id.to_owned());
        for block in content.as_array()? {
            if block.get("type").and_then(|v| v.as_str()) == Some("tool_use") {
                calls.push(block.get("id")?.as_str()?.to_owned());
            }
        }
    }
    if from_start { Some(calls.iter().any(|id| !answered.contains(id))) } else { None }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parallel_calls_and_truncated_boundary() {
        let a = r#"{"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"a"}]}}"#;
        let b = r#"{"type":"assistant","message":{"id":"m","content":[{"type":"tool_use","id":"b"}]}}"#;
        let result = r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"b"}]}}"#;
        let meta = r#"{"type":"user","isMeta":true,"message":{"content":"hook feedback"}}"#;
        assert_eq!(last_turn_open_call(&format!("{a}\n{meta}"), true), Some(true));
        let user = r#"{"type":"user","message":{"content":"next turn"}}"#;
        assert_eq!(last_turn_open_call(&format!("{a}\n{user}"), true), None);
        let tail = format!("{a}\n{b}\n{result}\n");
        assert_eq!(last_turn_open_call(&tail, true), Some(true));
        assert_eq!(last_turn_open_call(&tail, false), None);
        let done = r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a"}]}}"#;
        assert_eq!(last_turn_open_call(&format!("{tail}{done}\n"), true), Some(false));
        assert_eq!(last_turn_open_call("{broken", true), None);
    }
}
