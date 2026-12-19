//! The unified receipt. One `Item` per thing Tally installed; `state` says whether it still owes a
//! removal. Unknown members of the document and of every item are kept when the file is rewritten,
//! so an older build never drops what a newer one wrote.
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum Kind {
    SettingsHook,
    StatusLine,
    McpServer,
    CodexHooks,
    HarnessFile,
    SkillFile,
    PromptCommand,
    CompletionFile,
    ShimScript,
    ZshenvBlock,
    CliSymlink,
    SharedLink,
    UnknownLegacy,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum State {
    Installed,
    Removing,
    Removed,
    Absent,
    KeptForeign,
    Failed,
}

impl State {
    /// A removal is still owed: never started, interrupted, or failed last time.
    pub fn pending(self) -> bool {
        matches!(self, State::Installed | State::Removing | State::Failed)
    }
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Edition {
    Free,
    Pro,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Provider {
    Claude,
    Codex,
    Shell,
    System,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct Source {
    /// Where the item was imported from: `manifest.json#<component key>` (several joined with `,`
    /// when one item is shared, like the `.zshenv` block), `codex-session-hooks.json`,
    /// `harness/tools/manifest.json` or `harness/<id>/manifest.json`.
    pub legacy: String,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
pub struct LastError {
    pub kind: String,
    pub message: String,
    pub at: String,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub id: String,
    pub component: String,
    pub owner: String,
    pub edition: Edition,
    pub provider: Provider,
    pub provider_home: Option<String>,
    pub kind: Kind,
    pub target: String,
    pub spec: Value,
    pub before_hash: Option<String>,
    pub after_hash: Option<String>,
    pub backup: Option<String>,
    pub source: Option<Source>,
    pub state: State,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<LastError>,
    #[serde(default)]
    pub attempts: u32,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    Planned,
    Executing,
    Done,
}

/// One batch of removals: `item_ids` is the order a resume replays. Unknown members are kept.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Journal {
    pub op_id: String,
    pub phase: Phase,
    pub started_at: String,
    pub item_ids: Vec<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Receipt {
    pub schema: u32,
    pub generation: String,
    pub updated_at: String,
    /// The batch in flight, for crash recovery; `null` or absent when none is.
    #[serde(default)]
    pub journal: Option<Journal>,
    pub items: Vec<Item>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Receipt {
    pub const SCHEMA: u32 = 1;

    pub fn empty(now_iso: &str) -> Receipt {
        Receipt {
            schema: Self::SCHEMA,
            generation: new_uuid(),
            updated_at: now_iso.to_string(),
            journal: None,
            items: Vec::new(),
            extra: Map::new(),
        }
    }

    /// What serde cannot say: a journal never lists an item twice.
    pub fn validate(&self) -> Result<(), super::Error> {
        let mut seen = std::collections::HashSet::new();
        for id in self.journal.iter().flat_map(|j| &j.item_ids) {
            if !seen.insert(id) {
                return Err(super::Error::InvalidReceipt(format!("journal lists {id} twice")));
            }
        }
        Ok(())
    }

    /// Every item has left the retry list.
    pub fn complete(&self) -> bool {
        self.items.iter().all(|i| !i.state.pending())
    }
}

/// A random version 4 UUID from the OS, std only.
pub fn new_uuid() -> String {
    use std::io::Read;
    let mut b = [0u8; 16];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut b))
        .expect("the OS random device is readable");
    b[6] = b[6] & 0x0f | 0x40;
    b[8] = b[8] & 0x3f | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kinds_and_states_use_the_documented_spellings() {
        assert_eq!(serde_json::to_string(&Kind::McpServer).unwrap(), "\"mcp-server\"");
        assert_eq!(serde_json::to_string(&Kind::ZshenvBlock).unwrap(), "\"zshenv-block\"");
        assert_eq!(serde_json::to_string(&Kind::UnknownLegacy).unwrap(), "\"unknown-legacy\"");
        assert_eq!(serde_json::to_string(&State::KeptForeign).unwrap(), "\"kept-foreign\"");
    }

    #[test]
    fn unknown_members_survive_a_round_trip() {
        let text = r#"{"schema":1,"generation":"g","updatedAt":"t","journal":null,"future":{"a":1},
            "items":[{"id":"x","component":"c","owner":"o","edition":"free","provider":"claude",
            "providerHome":null,"kind":"cli-symlink","target":"/t","spec":{},"beforeHash":null,
            "afterHash":null,"backup":null,"source":null,"state":"installed","attempts":0,"note":"n"}]}"#;
        let r: Receipt = serde_json::from_str(text).unwrap();
        let back: Value = serde_json::to_value(&r).unwrap();
        assert_eq!(back["future"]["a"], 1);
        assert_eq!(back["items"][0]["note"], "n");
    }
}
