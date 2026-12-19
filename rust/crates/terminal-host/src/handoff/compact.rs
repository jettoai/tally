//! Keeping the snapshot bounded: expired evidence goes, the pin and last-ran counts of the old stores
//! (256, 1,024) hold, and past the soft size the oldest FINISHED detail is dropped. Open work, the
//! evidence that a request was served and an interrupted attempt of a still-open request are never
//! dropped to make room.

use super::{ReqState, Scope, Snapshot, KEEP_MS, MAX_LAST_RAN, MAX_PINS};
use std::collections::{BTreeMap, BTreeSet};

impl Snapshot {
    /// Requests that can still be applied and attempts that are still moving.
    pub fn open_items(&self) -> usize {
        self.requests.values().filter(|r| r.state.is_open()).count() + self.attempts.values().filter(|a| a.phase.is_open()).count()
    }

    /// Expiry and the per-store caps; run on every commit.
    pub fn prune(&mut self, now: u64) {
        self.dedup.seen.retain(|_, s| now.saturating_sub(s.ms) <= KEEP_MS);
        self.dedup.floor.retain(|_, epoch| now.saturating_sub(*epoch) <= KEEP_MS);
        if self.conversations.len() > MAX_PINS.min(MAX_LAST_RAN) {
            self.cap_conversations();
        }
    }

    fn cap_conversations(&mut self) {
        let held: BTreeSet<String> = self.attempts.values().filter(|a| a.phase.is_open()).map(|a| a.key.id()).collect();
        let over = |n: usize, cap: usize| n.saturating_sub(cap);
        let mut pinned: Vec<(u64, String)> = self.conversations.iter().filter(|(k, c)| c.pin.is_some() && !held.contains(*k)).map(|(k, c)| (c.pin.as_ref().map_or(0, |p| p.updated_ms), k.clone())).collect();
        pinned.sort();
        let n_pins = self.conversations.values().filter(|c| c.pin.is_some()).count();
        for (_, k) in pinned.into_iter().take(over(n_pins, MAX_PINS)) {
            if let Some(c) = self.conversations.get_mut(&k) {
                c.pin = None;
                c.pin_version += 1;
            }
        }
        let mut ran: Vec<(u64, String)> = self.conversations.iter().filter(|(k, c)| c.last_ran.is_some() && !held.contains(*k)).map(|(k, c)| (c.last_ran.as_ref().map_or(0, |r| r.started_ms), k.clone())).collect();
        ran.sort();
        let n_ran = self.conversations.values().filter(|c| c.last_ran.is_some()).count();
        for (_, k) in ran.into_iter().take(over(n_ran, MAX_LAST_RAN)) {
            if let Some(c) = self.conversations.get_mut(&k) {
                c.last_ran = None;
                c.last_ran_version += 1;
            }
        }
        self.conversations.retain(|k, c| held.contains(k) || c.pin.is_some() || c.last_ran.is_some() || c.suspect_pin.is_some());
    }

    /// Drop the oldest finished detail until the document is about `target` bytes.
    pub fn compact(&mut self, target: usize) {
        let mut size = ser_len(&*self);
        let open: BTreeSet<&str> = self.attempts.values().filter(|a| a.phase.is_open()).map(|a| a.request_id.as_str()).collect();
        let waiting = |id: &str, s: &Snapshot| s.requests.get(id).is_some_and(|r| r.state.is_open());
        // (seq, is_attempt, id, bytes): everything here is finished and not needed to retry.
        let mut finished: Vec<(u64, bool, String, usize)> = vec![];
        for a in self.attempts.values().filter(|a| !a.phase.is_open() && !waiting(&a.request_id, self)) {
            finished.push((a.seq, true, a.id.clone(), ser_len(a)));
        }
        for r in self.requests.values().filter(|r| matches!(r.state, ReqState::Applied { .. } | ReqState::Superseded { .. }) && !open.contains(r.id.as_str())) {
            finished.push((r.seq, false, r.id.clone(), ser_len(r)));
        }
        finished.sort();
        for (_, is_attempt, id, bytes) in finished {
            if size <= target {
                break;
            }
            if is_attempt {
                self.attempts.remove(&id);
            } else {
                self.requests.remove(&id);
            }
            size = size.saturating_sub(bytes);
        }
    }
}

/// What finishing one more step of work can add to the document, from the largest value every field
/// may take (`MAX_*` in mod.rs), serialized by the same serializer that writes the file: nothing here
/// is a hand-counted size, so a new field is counted the day it is added.
mod worst {
    use super::super::*;
    use super::ser_len;
    use std::sync::OnceLock;

    fn s(n: usize) -> String {
        "x".repeat(n)
    }
    fn proc() -> Proc {
        Proc { pid: u32::MAX, start: s(MAX_PROC_START) }
    }
    fn key() -> ConvKey {
        ConvKey { provider: s(MAX_PROC_START), cwd: s(MAX_CWD), conversation: s(MAX_FIELD) }
    }
    /// A map entry costs its key, quotes, colon and comma on top of the value.
    fn entry(key_len: usize, value: usize) -> usize {
        key_len + 4 + value
    }

    pub fn attempt() -> usize {
        static V: OnceLock<usize> = OnceLock::new();
        *V.get_or_init(|| {
            let a = Attempt {
                id: s(MAX_FIELD),
                seq: u64::MAX,
                request_id: s(MAX_FIELD),
                key: key(),
                source_account: Some(s(MAX_FIELD)),
                target_account: s(MAX_FIELD),
                phase: Phase::Interrupted { why: Why::IdentityChanged { to: Some(s(MAX_FIELD)) } },
                window: Some(s(MAX_FIELD)),
                exec_generation: u64::MAX,
                binding_version: u64::MAX,
                owner: proc(),
                child: Some(proc()),
                pin_version: u64::MAX,
                retry_of: Some(s(MAX_FIELD)),
                prepared_ms: u64::MAX,
                updated_ms: u64::MAX,
            };
            entry(MAX_FIELD, ser_len(&a))
        })
    }

    pub fn conversation() -> usize {
        static V: OnceLock<usize> = OnceLock::new();
        *V.get_or_init(|| {
            let pin = Pin { account: s(MAX_FIELD), identity_uuid: Some(s(MAX_FIELD)), identity_email: Some(s(MAX_FIELD)), revision: u64::MAX, requests: vec![s(MAX_FIELD); MAX_PIN_REQUESTS], updated_ms: u64::MAX };
            let c = Conversation {
                key: key(),
                pin: Some(pin.clone()),
                pin_version: u64::MAX,
                last_ran: Some(LastRan { account: s(MAX_FIELD), identity_uuid: Some(s(MAX_FIELD)), identity_email: Some(s(MAX_FIELD)), generation: u64::MAX, started_ms: u64::MAX }),
                last_ran_version: u64::MAX,
                suspect_pin: Some(pin),
                touched_ms: u64::MAX,
            };
            entry(key().id().len() + 16, ser_len(&c))
        })
    }

    /// The evidence a served or superseded request leaves, and the room a request's own state change takes.
    pub fn evidence() -> usize {
        static V: OnceLock<usize> = OnceLock::new();
        *V.get_or_init(|| {
            let e = Seen { seq: u64::MAX, state: SeenState::Superseded, scope_kind: format!("c:{}|switch", key().id()), source_epoch_ms: u64::MAX, ms: u64::MAX };
            let state = ser_len(&ReqState::Unknown { attempt: s(MAX_FIELD) }) + ser_len(&proc());
            let floor = entry(e.scope_kind.len(), 24);
            entry(MAX_FIELD, ser_len(&e)) + floor + state + 256
        })
    }
}

/// Counters (revision, next_seq) gain digits as they grow; every commit leaves room for that.
const HEADER_SLACK: usize = 4096;

impl Snapshot {
    /// The most the document can still grow before every unfinished piece of work is finished. For each
    /// open request: its evidence entry and state change, and room for TWO attempts, because an owner that
    /// dies turns its attempt into an interrupted record that stays (the retry reference) while the retry
    /// needs a new one; what the request's attempts already take is no longer owed. Plus, once per
    /// conversation any of them touches, the conversation record at its largest. Counted from what is
    /// already in the document, so a step that has been taken is no longer owed, and an interruption (a
    /// Finish) turns reserved room into real bytes without creating debt. Every commit keeps
    /// `serialized + owed <= hard`.
    pub fn owed_bytes(&self) -> usize {
        let waiting = |id: &str| self.requests.get(id).is_some_and(|r| r.state.is_open());
        let mut owed = HEADER_SLACK;
        let mut keys: BTreeSet<String> = BTreeSet::new();
        let mut held: BTreeMap<&str, usize> = BTreeMap::new();
        for a in self.attempts.values() {
            let on_disk = ser_len(a) + a.id.len() + 4;
            if waiting(&a.request_id) {
                *held.entry(a.request_id.as_str()).or_default() += on_disk;
                keys.insert(a.key.id());
            } else if a.phase.is_open() {
                // Its request was settled meanwhile (superseded): the attempt still has to end.
                owed += worst::attempt().saturating_sub(on_disk) + worst::evidence() / 4;
                keys.insert(a.key.id());
            }
        }
        for r in self.requests.values().filter(|r| r.state.is_open()) {
            // The state change is reserved in full; a request that already is Unknown has taken part of it.
            let state_taken = ser_len(&r.state).saturating_sub(ser_len(&ReqState::Pending));
            owed += worst::evidence().saturating_sub(state_taken) + (2 * worst::attempt()).saturating_sub(held.get(r.id.as_str()).copied().unwrap_or(0));
            match &r.scope {
                Scope::Conversation { key } => {
                    keys.insert(key.id());
                }
                Scope::Window { .. } if !held.contains_key(r.id.as_str()) => owed += worst::conversation(),
                Scope::Window { .. } => {}
            }
        }
        for k in &keys {
            owed += worst::conversation().saturating_sub(self.conversations.get(k).map_or(0, ser_len));
        }
        owed
    }
}

fn ser_len<T: serde::Serialize>(v: &T) -> usize {
    serde_json::to_vec(v).map_or(0, |b| b.len())
}
