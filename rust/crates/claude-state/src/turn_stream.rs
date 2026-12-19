//! The root turns of one Claude conversation that have ended, read off its transcript as it grows,
//! with no request to match (the `--wait` judge in `turn.rs` needs a typed line; this does not).
//!
//! A turn is a main-chain prompt and every record whose `parentUuid` chain leads back to it. It ends
//! once: at its `turn_duration` close (completed, or failed when an API error was the last word), or
//! at a user-interrupt marker. A Stop alone, a Stop hook's feedback, a sidechain (subagent) record,
//! another conversation's record, and any record whose chain cannot be followed to a prompt this
//! stream saw never end anything. Replaying the same lines yields each end once.

use crate::ingest::is_launch;
use crate::turn::{classify, Kind};
use crate::wait_evidence::timestamp_ms;
use serde_json::Value;
use serde::{Serialize, Deserialize};
use std::collections::HashMap;

/// One ended root turn. `at` is the closing record's own timestamp, as written.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct NativeTurnEnd {
    pub conversation_id: String,
    /// The prompt's uuid.
    pub turn_id: String,
    pub at: String,
    /// `completed`, `interrupted` or `failed`.
    pub outcome: String,
}

#[derive(Default, Serialize, Deserialize)]
struct Root {
    id: String,
    answered: bool,
    failed: bool,
}

/// Past this many records the chain map is dropped; a turn whose prompt it forgot is never counted.
const MAX_TRACKED: usize = 200_000;

#[derive(Default, Serialize, Deserialize)]
pub struct ClaudeTurnStream {
    conversation: String,
    roots: HashMap<String, usize>,
    turns: Vec<Root>,
    /// Background-launch record uuid to the root turn whose chain holds it; handed out by `take_origins`.
    origins: HashMap<String, String>,
}

impl ClaudeTurnStream {
    /// `lines` are whole transcript lines in file order. Only a close stamped at or after
    /// `child_started_ms` counts: an older one belongs to a process this window did not run.
    pub fn feed(&mut self, conversation: &str, child_started_ms: i64, lines: &[String]) -> Vec<NativeTurnEnd> {
        if self.conversation != conversation {
            *self = Self { conversation: conversation.to_string(), ..Self::default() };
        }
        lines.iter().filter_map(|l| self.line(l, child_started_ms)).collect()
    }

    /// The background-launch records `feed` has seen since the last call, each with its root turn.
    /// Recorded before a turn's close forgets its chain, so a launch and its close in one batch both land.
    pub fn take_origins(&mut self) -> HashMap<String, String> {
        std::mem::take(&mut self.origins)
    }

    fn line(&mut self, raw: &str, since_ms: i64) -> Option<NativeTurnEnd> {
        let v: Value = serde_json::from_str(raw).ok()?;
        let uuid = v["uuid"].as_str()?;
        if v["isSidechain"].as_bool() == Some(true) || v["sessionId"].as_str() != Some(self.conversation.as_str()) {
            return None;
        }
        let kind = classify(&v).0;
        if matches!(kind, Kind::Prompt) {
            if self.roots.len() >= MAX_TRACKED {
                self.roots.clear();
                self.turns.clear();
            }
            self.roots.insert(uuid.to_string(), self.turns.len());
            self.turns.push(Root { id: uuid.to_string(), ..Root::default() });
            return None;
        }
        let idx = *self.roots.get(v["parentUuid"].as_str()?)?;
        self.roots.insert(uuid.to_string(), idx);
        let root = &mut self.turns[idx];
        if is_launch(&v) {
            if self.origins.len() >= MAX_TRACKED {
                self.origins.clear();
            }
            self.origins.insert(uuid.to_string(), root.id.clone());
        }
        // The last word before the close decides failed or completed.
        match kind {
            Kind::Assistant => (root.answered, root.failed) = (true, false),
            Kind::ApiError => root.failed = true,
            Kind::Interrupt => return self.end(idx, &v, "interrupted", since_ms),
            Kind::Close if root.failed => return self.end(idx, &v, "failed", since_ms),
            Kind::Close if root.answered => return self.end(idx, &v, "completed", since_ms),
            _ => {}
        }
        None
    }

    fn end(&mut self, idx: usize, v: &Value, outcome: &'static str, since_ms: i64) -> Option<NativeTurnEnd> {
        // The ended turn's whole chain is forgotten; a record that arrives later finds no parent.
        self.roots.retain(|_, i| *i != idx);
        let turn_id = std::mem::take(&mut self.turns[idx].id);
        if self.roots.is_empty() {
            self.turns.clear();
        }
        (timestamp_ms(v)? >= since_ms).then(|| NativeTurnEnd {
            conversation_id: self.conversation.clone(),
            turn_id,
            at: v["timestamp"].as_str().unwrap_or_default().to_string(),
            outcome: outcome.to_string(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(ty: &str, uuid: &str, parent: Option<&str>, sub: Option<&str>, content: &str) -> String {
        let mut v = serde_json::json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false,
            "sessionId": "s", "timestamp": "2026-12-08T10:00:00.000Z",
            "message": {"role": ty, "content": [{"type": "text", "text": content}]}});
        if let Some(s) = sub {
            v["subtype"] = serde_json::json!(s);
        }
        v.to_string()
    }

    #[test]
    fn a_thousand_complete_turns_leave_nothing_tracked() {
        let mut s = ClaudeTurnStream::default();
        let mut ended = 0;
        for n in 0..1000 {
            let (p, a, d) = (format!("p{n}"), format!("a{n}"), format!("d{n}"));
            let lines = [line("user", &p, None, None, "go"), line("assistant", &a, Some(&p), None, "ok"), line("system", &d, Some(&a), Some("turn_duration"), "")];
            ended += s.feed("s", 0, &lines).len();
        }
        assert_eq!(ended, 1000);
        assert_eq!((s.roots.len(), s.turns.len()), (0, 0));
    }

    #[test]
    fn an_open_turn_keeps_its_chain_while_another_ends() {
        let mut s = ClaudeTurnStream::default();
        let lines = [line("user", "p1", None, None, "go"), line("user", "p2", None, None, "go"), line("assistant", "a1", Some("p1"), None, "ok"), line("system", "d1", Some("a1"), Some("turn_duration"), "")];
        assert_eq!(s.feed("s", 0, &lines).len(), 1);
        assert_eq!(s.roots.len(), 1, "only p2 is still tracked");
        let lines = [line("assistant", "a2", Some("p2"), None, "ok"), line("system", "d2", Some("a2"), Some("turn_duration"), "")];
        assert_eq!(s.feed("s", 0, &lines)[0].turn_id, "p2");
        assert_eq!(s.roots.len(), 0);
    }
}
