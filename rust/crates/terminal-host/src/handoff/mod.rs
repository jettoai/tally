//! The account-handoff snapshot: one file per Tally home that commits a move between accounts as a
//! single unit (jettoai/tally switch-handoff-identity, package 2).
//!
//! `~/.tally/handoff/handoff.json` holds, in one versioned document, the pin and last-ran fact of each
//! conversation, the windows, the switch and model requests, the hand-off attempts and the evidence
//! that a request was already served. A move is a state machine over it
//! (`Prepared -> Starting -> Running -> Arrived | Interrupted`, see `machine`); nothing is written to
//! a pin before the child is confirmed, and the arrival commits pin, last-ran, request result and
//! versions in ONE replacement of the file.
//!
//! - `store`: the lock (`handoff.lock`, flock, never replaced), the seven-step write protocol (re-read
//!   inside the lock, temp file, fsync, rename, directory fsync), limits and fault hooks.
//! - `machine`: the pure transitions over a `Snapshot` (no I/O).
//! - `legacy`: import of the old per-file stores and export back to what the old version can read.
//!
//! A snapshot that is missing, unreadable, of an unknown version or corrupt is REFUSED, never treated
//! as an empty store. Nothing in here is wired to a production entry point yet.
//!
//! Blind spots: a power cut is not simulated (SIGKILL keeps the page cache; the fsync order is
//! asserted through the hook trace instead); `create` cannot tell a store that was never enabled from
//! one whose file was deleted, so only the explicit migration step may call it.

pub mod compact;
pub mod legacy;
pub mod machine;
pub mod store;

pub use machine::{Arrival, Arrived, NewAttempt, NewRequest, Refusal, Started, Submitted};
pub use store::{Error, Hook, Intake, Limits, Stage, Store, Timing};

use crate::recovery::Proc;
use crate::restart_request::Kind;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub const SCHEMA: u32 = 1;
/// How long served and superseded evidence is kept: the request retention of the old store.
pub const KEEP_MS: u64 = crate::restart_request::KEEP_MS;
pub const MAX_PINS: usize = 256;
pub const MAX_LAST_RAN: usize = 1024;
pub const MAX_PIN_REQUESTS: usize = 8;

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Header {
    pub schema: u32,
    /// Changes when the store is created again; a cache keyed on it cannot outlive its store.
    pub home_generation: String,
    /// Raised by one on every committed transaction.
    pub revision: u64,
    /// The next request and attempt sequence number; only a transaction hands one out.
    pub next_seq: u64,
}

/// The data key of a conversation: provider, canonical directory and the FULL conversation id.
#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub struct ConvKey {
    pub provider: String,
    pub cwd: String,
    pub conversation: String,
}

impl ConvKey {
    pub fn new(provider: &str, cwd: &str, conversation: &str) -> ConvKey {
        ConvKey { provider: provider.into(), cwd: cwd.into(), conversation: conversation.into() }
    }
    pub fn id(&self) -> String {
        format!("{}\u{1f}{}\u{1f}{}", self.provider, self.cwd, self.conversation)
    }
    /// Who may write the conversation: the same conversation under two directories is one history.
    pub fn same_history(&self, other: &ConvKey) -> bool {
        self.provider == other.provider && self.conversation == other.conversation
    }
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Pin {
    pub account: String,
    #[serde(default)]
    pub identity_uuid: Option<String>,
    #[serde(default)]
    pub identity_email: Option<String>,
    pub revision: u64,
    /// The requests this pin already holds as served, newest last (`MAX_PIN_REQUESTS`).
    pub requests: Vec<String>,
    pub updated_ms: u64,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct LastRan {
    pub account: String,
    #[serde(default)]
    pub identity_uuid: Option<String>,
    #[serde(default)]
    pub identity_email: Option<String>,
    /// Kernel start time (microseconds) of the child that reported: orders children across supervisors.
    pub generation: u64,
    pub started_ms: u64,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Conversation {
    pub key: ConvKey,
    pub pin: Option<Pin>,
    /// Raised by every pin write or removal: an attempt that saw another value was overtaken.
    pub pin_version: u64,
    pub last_ran: Option<LastRan>,
    pub last_ran_version: u64,
    /// An imported pin that may have been written before its move was confirmed: kept apart, never used.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suspect_pin: Option<Pin>,
    pub touched_ms: u64,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Window {
    pub id: String,
    pub owner: Proc,
    pub child: Option<Proc>,
    /// Raised each time the window's supervisor is replaced (self-update, recover).
    pub exec_generation: u64,
    pub binding_version: u64,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum Scope {
    Conversation { key: ConvKey },
    /// A conversation id nobody has reported yet: scoped to the window until it does.
    Window { id: String },
}

impl Scope {
    pub fn id(&self) -> String {
        match self {
            Scope::Conversation { key } => format!("c:{}", key.id()),
            Scope::Window { id } => format!("w:{id}"),
        }
    }
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum ReqState {
    Pending,
    Applied { attempt: String },
    /// A later request of the same scope and kind (or a direct pin change, `by_seq` None) decided first.
    Superseded { by_seq: Option<u64> },
    /// The child may have started and nobody can say how it ended: never redone on its own.
    Unknown { attempt: String },
}

impl ReqState {
    /// The request can still be applied: pending, or of unknown outcome (a retry may finish it).
    pub fn is_open(&self) -> bool {
        matches!(self, ReqState::Pending | ReqState::Unknown { .. })
    }
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    /// Stable across resends: a resend with the same id is the same request.
    pub id: String,
    pub seq: u64,
    pub source: String,
    pub scope: Scope,
    pub kind: Kind,
    pub target: String,
    /// The sender's own clock when it wrote the request: orders it against what was already served.
    pub source_epoch_ms: u64,
    pub submitted_ms: u64,
    /// The supervisor the request was addressed to; another window takes it over only when it is gone.
    pub owner: Option<Proc>,
    pub claimant: Option<Proc>,
    pub state: ReqState,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum Why {
    OwnerDied,
    /// The owner died after the child may have started.
    OutcomeUnknown,
    /// The window now runs another conversation (`/clear`, fork): the plan no longer applies.
    IdentityChanged { to: Option<String> },
    WrongAccount { got: String },
    Superseded,
    WindowChanged,
    StartFailed,
    ExitedEarly { rc: i32 },
    ModelUnconfirmed,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum Phase {
    Prepared,
    Starting,
    Running,
    Arrived,
    Interrupted { why: Why },
}

impl Phase {
    pub fn is_open(&self) -> bool {
        matches!(self, Phase::Prepared | Phase::Starting | Phase::Running)
    }
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Attempt {
    pub id: String,
    pub seq: u64,
    pub request_id: String,
    pub key: ConvKey,
    pub source_account: Option<String>,
    pub target_account: String,
    pub phase: Phase,
    pub window: Option<String>,
    pub exec_generation: u64,
    pub binding_version: u64,
    pub owner: Proc,
    pub child: Option<Proc>,
    /// The conversation's `pin_version` when the attempt was prepared.
    pub pin_version: u64,
    pub retry_of: Option<String>,
    pub prepared_ms: u64,
    pub updated_ms: u64,
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "lowercase")]
pub enum SeenState {
    Served,
    Superseded,
}

/// What stays of a request after its body is compacted away: enough to refuse a resend.
#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Seen {
    pub seq: u64,
    pub state: SeenState,
    pub scope_kind: String,
    pub source_epoch_ms: u64,
    pub ms: u64,
}

#[derive(Serialize, Deserialize, Clone, Default, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Dedup {
    /// Highest `source_epoch_ms` already served of each scope and kind: an older request is overtaken.
    pub floor: BTreeMap<String, u64>,
    pub seen: BTreeMap<String, Seen>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub header: Header,
    pub conversations: BTreeMap<String, Conversation>,
    pub windows: BTreeMap<String, Window>,
    pub requests: BTreeMap<String, Request>,
    pub attempts: BTreeMap<String, Attempt>,
    pub dedup: Dedup,
    /// Set by every mutating operation; the store writes only a dirty snapshot.
    #[serde(skip)]
    pub dirty: bool,
}

pub fn scope_kind(scope: &Scope, kind: Kind) -> String {
    format!("{}|{}", scope.id(), kind.name())
}

impl Snapshot {
    pub fn empty(home_generation: String) -> Snapshot {
        Snapshot {
            header: Header { schema: SCHEMA, home_generation, revision: 0, next_seq: 1 },
            conversations: BTreeMap::new(),
            windows: BTreeMap::new(),
            requests: BTreeMap::new(),
            attempts: BTreeMap::new(),
            dedup: Dedup::default(),
            dirty: false,
        }
    }

    pub fn conversation(&self, key: &ConvKey) -> Option<&Conversation> {
        self.conversations.get(&key.id())
    }

    pub(crate) fn conversation_mut(&mut self, key: &ConvKey, now: u64) -> &mut Conversation {
        self.dirty = true;
        self.conversations.entry(key.id()).or_insert_with(|| Conversation { key: key.clone(), pin: None, pin_version: 0, last_ran: None, last_ran_version: 0, suspect_pin: None, touched_ms: now })
    }

    /// Whether the document says what it must: keys match their records, sequence numbers are unique
    /// and below the counter, and an open attempt has its request.
    pub fn check(&self) -> Result<(), String> {
        if self.header.schema != SCHEMA {
            return Err(format!("schema {}", self.header.schema));
        }
        let mut seqs = std::collections::BTreeSet::new();
        for (k, c) in &self.conversations {
            if *k != c.key.id() {
                return Err("conversation key does not match its record".into());
            }
        }
        for (id, r) in &self.requests {
            if *id != r.id || r.seq >= self.header.next_seq || !seqs.insert(r.seq) {
                return Err(format!("request {id}"));
            }
        }
        for (id, a) in &self.attempts {
            if *id != a.id || a.seq >= self.header.next_seq || !seqs.insert(a.seq) {
                return Err(format!("attempt {id}"));
            }
            if a.phase.is_open() && !self.requests.contains_key(&a.request_id) {
                return Err(format!("attempt {id} has no request"));
            }
        }
        for (id, w) in &self.windows {
            if *id != w.id {
                return Err(format!("window {id}"));
            }
        }
        Ok(())
    }
}

/// Longest id, account, target, conversation id or identity digest a record may carry (serialized bytes).
pub const MAX_FIELD: usize = 128;
pub const MAX_CWD: usize = 1024;
pub const MAX_SOURCE: usize = 64;
pub const MAX_PROC_START: usize = 64;

/// The serialized (JSON-escaped) length of `s` without its quotes: what a field costs on disk.
pub(crate) fn escaped_len(s: &str) -> usize {
    serde_json::to_string(s).map_or(usize::MAX, |t| t.len() - 2)
}

pub(crate) fn fits(s: &str, max: usize) -> bool {
    escaped_len(s) <= max
}

pub(crate) fn plain_id(s: &str) -> bool {
    !s.is_empty() && s.len() <= 128 && s.chars().all(|c| c.is_ascii_alphanumeric() || ":._-".contains(c))
}

pub(crate) fn key_fits(k: &ConvKey) -> bool {
    fits(&k.provider, MAX_SOURCE) && fits(&k.cwd, MAX_CWD) && fits(&k.conversation, MAX_FIELD)
}

pub(crate) fn proc_fits(p: &Proc) -> bool {
    fits(&p.start, MAX_PROC_START)
}

pub(crate) fn opt_fits(s: &Option<String>) -> bool {
    s.as_deref().is_none_or(|s| fits(s, MAX_FIELD))
}
