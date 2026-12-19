//! The hand-off state machine over a `Snapshot`: pure, no I/O, every operation either changes the
//! document and says so (`dirty`) or refuses and leaves it as it was.
//!
//! `Prepared -> Starting -> Running -> Arrived`, or `Interrupted` from any open phase. Nothing touches
//! a conversation's pin before `arrive`; there the pin, the last-ran fact, the request result and the
//! versions change in the one transaction the caller commits. Who may act, and why a request is not
//! applied:
//!
//! - A request is ordered by `(source_epoch_ms, seq)` within its scope and kind. A newer request
//!   supersedes an older pending one in the same transaction; an older one that arrives after a newer
//!   was served is `Overtaken` and never pending.
//! - A request addressed to a live supervisor is its alone; a dead one's is claimed by exactly one
//!   successor, and a claimant that dies is replaced only while nothing could have started.
//! - One open attempt per conversation history (provider and full id, whatever the directory).
//! - A report from an older exec generation, or from a child that is not the one recorded, changes nothing.
//! - A conversation whose pin changed since the attempt was prepared was overtaken: the child's run
//!   is recorded as a fact, the pin is left to whoever wrote it.

use super::{fits, key_fits, opt_fits, plain_id, proc_fits, scope_kind, Attempt, ConvKey, LastRan, Phase, Pin, Proc, ReqState, Request, Scope, Seen, SeenState, Snapshot, Why, Window, KEEP_MS, MAX_CWD, MAX_FIELD, MAX_PIN_REQUESTS, MAX_SOURCE};
use crate::restart_request::Kind;

#[derive(Debug, PartialEq, Eq, Clone)]
pub enum Refusal {
    BadId,
    /// A field is longer than the document allows (the capacity reservation is computed from these limits).
    TooLong,
    Expired,
    UnknownRequest,
    NotPending,
    NotOrphan,
    OwnerAlive,
    /// The process asking to act is not the one it names (gone, or its pid was reused).
    OwnerDead,
    ClaimedByLive,
    NotClaimant,
    UnknownAttempt,
    DuplicateAttempt,
    BadPhase,
    Conflict { holder: String },
    UnknownWindow,
    StaleGeneration,
    WrongChild,
    RetryOf,
    PrevChildAlive,
    ScopeMismatch,
    /// A switch attempt must be for the account the request names.
    TargetMismatch,
}

#[derive(Clone, Debug)]
pub struct NewRequest {
    pub id: String,
    pub source: String,
    pub scope: Scope,
    pub kind: Kind,
    pub target: String,
    pub source_epoch_ms: u64,
    pub owner: Option<Proc>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Submitted {
    New { seq: u64 },
    /// The same id again: nothing changed.
    Duplicate { seq: u64, state: ReqState },
    /// The id was already decided and its body compacted away.
    Seen(SeenState),
    /// A newer request of this scope and kind was already served or is waiting: never pending.
    Overtaken { seq: u64 },
}

#[derive(Clone, Debug)]
pub struct NewAttempt {
    pub id: String,
    pub request_id: String,
    pub key: ConvKey,
    pub source_account: Option<String>,
    pub target_account: String,
    pub window: Option<String>,
    pub exec_generation: u64,
    pub owner: Proc,
    pub retry_of: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Started {
    Go,
    Interrupted(Why),
}

/// What a child reported about itself (status line checked against its pid and start time).
pub struct Arrival {
    pub account: String,
    pub conversation: String,
    pub cwd: String,
    pub child: Proc,
    pub child_generation: u64,
    pub exec_generation: u64,
    pub identity_uuid: Option<String>,
    pub identity_email: Option<String>,
    /// For a model request: the running child shows the requested model.
    pub model_confirmed: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Arrived {
    /// Pin, last-ran, request result and versions committed together.
    Committed,
    /// It ran on the target but a newer decision exists: only the fact was recorded.
    Ran,
    Interrupted(Why),
}

#[derive(Debug, PartialEq, Eq)]
pub enum Recorded {
    TooLong,
    Written,
    Unchanged,
    Stale,
}

/// The request still waits for this attempt: pending, or of unknown outcome and this attempt retries it.
fn awaits(state: &ReqState, a: &Attempt) -> bool {
    *state == ReqState::Pending || (matches!(state, ReqState::Unknown { .. }) && a.retry_of.is_some())
}

impl Why {
    /// Nothing can have been started: a successor may take the request without being told to retry.
    pub fn never_started(&self) -> bool {
        matches!(self, Why::OwnerDied | Why::Superseded | Why::WindowChanged | Why::StartFailed)
    }
}

impl Snapshot {
    fn take_seq(&mut self) -> u64 {
        self.dirty = true;
        self.header.next_seq += 1;
        self.header.next_seq - 1
    }

    fn settle(&mut self, id: &str, state: ReqState, seen: SeenState, now: u64) {
        let Some(r) = self.requests.get_mut(id) else { return };
        r.state = state;
        let (sk, epoch, seq) = (scope_kind(&r.scope, r.kind), r.source_epoch_ms, r.seq);
        if seen == SeenState::Served {
            let f = self.dedup.floor.entry(sk.clone()).or_insert(0);
            *f = (*f).max(epoch);
        }
        self.dedup.seen.insert(id.into(), Seen { seq, state: seen, scope_kind: sk, source_epoch_ms: epoch, ms: now });
        self.dirty = true;
    }

    pub fn submit(&mut self, n: NewRequest, now: u64) -> Result<Submitted, Refusal> {
        if !plain_id(&n.id) {
            return Err(Refusal::BadId);
        }
        let scope_ok = match &n.scope {
            Scope::Conversation { key } => key_fits(key),
            Scope::Window { id } => fits(id, MAX_FIELD),
        };
        if !scope_ok || !fits(&n.source, MAX_SOURCE) || !fits(&n.target, MAX_FIELD) || n.owner.as_ref().is_some_and(|o| !proc_fits(o)) {
            return Err(Refusal::TooLong);
        }
        if now.saturating_sub(n.source_epoch_ms) > KEEP_MS {
            return Err(Refusal::Expired);
        }
        if let Some(r) = self.requests.get(&n.id) {
            return Ok(Submitted::Duplicate { seq: r.seq, state: r.state.clone() });
        }
        if let Some(s) = self.dedup.seen.get(&n.id) {
            return Ok(Submitted::Seen(s.state));
        }
        let sk = scope_kind(&n.scope, n.kind);
        let seq = self.take_seq();
        let pending_of = |s: &Snapshot| -> Vec<(String, u64)> { s.requests.values().filter(|r| r.state == ReqState::Pending && scope_kind(&r.scope, r.kind) == sk).map(|r| (r.id.clone(), r.source_epoch_ms)).collect() };
        let pending = pending_of(self);
        let newer = pending.iter().find(|(_, epoch)| *epoch > n.source_epoch_ms).map(|(id, _)| id.clone());
        // Same millisecond is not older: a different id arriving later is a newer request (same rule as `newer`).
        let served_floor = self.dedup.floor.get(&sk).is_some_and(|f| *f > n.source_epoch_ms);
        if served_floor || newer.is_some() {
            self.dedup.seen.insert(n.id, Seen { seq, state: SeenState::Superseded, scope_kind: sk, source_epoch_ms: n.source_epoch_ms, ms: now });
            return Ok(Submitted::Overtaken { seq });
        }
        for (id, _) in pending {
            self.settle(&id, ReqState::Superseded { by_seq: Some(seq) }, SeenState::Superseded, now);
        }
        self.requests.insert(n.id.clone(), Request { id: n.id, seq, source: n.source, scope: n.scope, kind: n.kind, target: n.target, source_epoch_ms: n.source_epoch_ms, submitted_ms: now, owner: n.owner, claimant: None, state: ReqState::Pending });
        Ok(Submitted::New { seq })
    }

    pub fn bind_window(&mut self, id: &str, owner: Proc, child: Option<Proc>, exec_generation: u64) -> Result<u64, Refusal> {
        if !plain_id(id) {
            return Err(Refusal::BadId);
        }
        if !proc_fits(&owner) || child.as_ref().is_some_and(|c| !proc_fits(c)) {
            return Err(Refusal::TooLong);
        }
        let old = self.windows.get(id);
        if old.is_some_and(|w| exec_generation < w.exec_generation) {
            return Err(Refusal::StaleGeneration);
        }
        let binding_version = old.map_or(1, |w| if w.owner == owner && w.child == child && w.exec_generation == exec_generation { w.binding_version } else { w.binding_version + 1 });
        if old.is_some_and(|w| w.binding_version == binding_version) {
            return Ok(binding_version);
        }
        self.windows.insert(id.into(), Window { id: id.into(), owner, child, exec_generation, binding_version });
        self.dirty = true;
        Ok(binding_version)
    }

    /// A successor takes the request of a dead supervisor: one claimant at a time, and a dead claimant
    /// is replaced only while its attempt never started a child (`recover` settles that first).
    pub fn claim_orphan(&mut self, id: &str, me: &Proc, alive: &dyn Fn(&Proc) -> bool, now: u64) -> Result<(), Refusal> {
        if !proc_fits(me) {
            return Err(Refusal::TooLong);
        }
        self.recover(alive, now);
        let r = self.requests.get(id).ok_or(Refusal::UnknownRequest)?;
        if r.state != ReqState::Pending {
            return Err(Refusal::NotPending);
        }
        let owner = r.owner.as_ref().ok_or(Refusal::NotOrphan)?;
        if alive(owner) {
            return Err(Refusal::OwnerAlive);
        }
        match &r.claimant {
            Some(c) if c == me => return Ok(()),
            Some(c) if alive(c) => return Err(Refusal::ClaimedByLive),
            _ => {}
        }
        if let Some(r) = self.requests.get_mut(id) {
            r.claimant = Some(me.clone());
        }
        self.dirty = true;
        Ok(())
    }

    pub fn prepare(&mut self, n: NewAttempt, alive: &dyn Fn(&Proc) -> bool, now: u64) -> Result<(), Refusal> {
        self.recover(alive, now);
        if !alive(&n.owner) {
            return Err(Refusal::OwnerDead);
        }
        if !plain_id(&n.id) {
            return Err(Refusal::BadId);
        }
        if self.attempts.contains_key(&n.id) {
            return Err(Refusal::DuplicateAttempt);
        }
        if !key_fits(&n.key) || !fits(&n.target_account, MAX_FIELD) || !opt_fits(&n.source_account) || !opt_fits(&n.window) || !opt_fits(&n.retry_of) || !proc_fits(&n.owner) {
            return Err(Refusal::TooLong);
        }
        let req = self.requests.get(&n.request_id).ok_or(Refusal::UnknownRequest)?.clone();
        if matches!(&req.scope, Scope::Conversation { key } if *key != n.key) {
            return Err(Refusal::ScopeMismatch);
        }
        if req.kind == Kind::Switch && req.target != n.target_account { return Err(Refusal::TargetMismatch); }
        let last = self.attempts.values().filter(|a| a.request_id == n.request_id).max_by_key(|a| a.seq);
        match last {
            None if n.retry_of.is_some() => return Err(Refusal::RetryOf),
            None => {}
            Some(l) => {
                let free = matches!(&l.phase, Phase::Interrupted { why } if why.never_started());
                if !(n.retry_of.as_deref() == Some(l.id.as_str()) || (free && n.retry_of.is_none())) {
                    return Err(Refusal::RetryOf);
                }
                if l.child.as_ref().is_some_and(alive) {
                    return Err(Refusal::PrevChildAlive);
                }
            }
        }
        match req.state {
            ReqState::Pending => {}
            ReqState::Unknown { .. } if n.retry_of.is_some() => {}
            _ => return Err(Refusal::NotPending),
        }
        if let Some(o) = &req.owner {
            if *o != n.owner && (alive(o) || req.claimant.as_ref() != Some(&n.owner)) {
                return Err(if alive(o) { Refusal::OwnerAlive } else { Refusal::NotClaimant });
            }
        }
        if let Some(h) = self.attempts.values().find(|a| a.phase.is_open() && a.key.same_history(&n.key)) {
            return Err(Refusal::Conflict { holder: h.id.clone() });
        }
        let binding_version = match &n.window {
            Some(w) => {
                let win = self.windows.get(w).ok_or(Refusal::UnknownWindow)?;
                if win.exec_generation != n.exec_generation {
                    return Err(Refusal::StaleGeneration);
                }
                win.binding_version
            }
            None => 0,
        };
        let pin_version = self.conversation(&n.key).map_or(0, |c| c.pin_version);
        // A request keeps ONE interrupted attempt, the one this retry refers to; older ones are dropped, so
        // however often a move is retried the request holds at most two attempts (the capacity reservation).
        let (keep, request) = (last.map(|l| l.id.clone()), n.request_id.clone());
        let seq = self.take_seq();
        self.attempts.retain(|id, a| a.request_id != request || a.phase.is_open() || keep.as_ref() == Some(id));
        self.attempts.insert(
            n.id.clone(),
            Attempt { id: n.id, seq, request_id: n.request_id, key: n.key, source_account: n.source_account, target_account: n.target_account, phase: Phase::Prepared, window: n.window, exec_generation: n.exec_generation, binding_version, owner: n.owner, child: None, pin_version, retry_of: n.retry_of, prepared_ms: now, updated_ms: now },
        );
        Ok(())
    }

    fn open_attempt(&self, id: &str, phase: &Phase) -> Result<Attempt, Refusal> {
        let a = self.attempts.get(id).ok_or(Refusal::UnknownAttempt)?;
        if a.phase != *phase {
            return Err(Refusal::BadPhase);
        }
        Ok(a.clone())
    }

    /// The window is still the one the attempt was prepared in (same exec generation and binding).
    fn still_bound(&self, a: &Attempt) -> bool {
        a.window.as_ref().is_none_or(|w| self.windows.get(w).is_some_and(|win| win.exec_generation == a.exec_generation && win.binding_version == a.binding_version))
    }

    fn set_phase(&mut self, id: &str, phase: Phase, now: u64) {
        if let Some(a) = self.attempts.get_mut(id) {
            a.phase = phase;
            a.updated_ms = now;
            self.dirty = true;
        }
    }

    /// `Prepared -> Starting`, after the old child is stopped and the plan checked once more.
    pub fn start(&mut self, id: &str, exec_generation: u64, now: u64) -> Result<Started, Refusal> {
        let a = self.open_attempt(id, &Phase::Prepared)?;
        if a.exec_generation != exec_generation {
            return Err(Refusal::StaleGeneration);
        }
        let waiting = self.requests.get(&a.request_id).is_some_and(|r| awaits(&r.state, &a));
        let bound = self.still_bound(&a);
        let why = if !waiting { Some(Why::Superseded) } else if !bound { Some(Why::WindowChanged) } else { None };
        if let Some(why) = why {
            self.set_phase(id, Phase::Interrupted { why: why.clone() }, now);
            return Ok(Started::Interrupted(why));
        }
        self.set_phase(id, Phase::Starting, now);
        Ok(Started::Go)
    }

    /// `Starting -> Running`: the child's pid and start time are recorded before it is released.
    pub fn running(&mut self, id: &str, child: Proc, exec_generation: u64, now: u64) -> Result<(), Refusal> {
        if !proc_fits(&child) {
            return Err(Refusal::TooLong);
        }
        let a = self.open_attempt(id, &Phase::Starting)?;
        if a.exec_generation != exec_generation {
            return Err(Refusal::StaleGeneration);
        }
        if let Some(a) = self.attempts.get_mut(id) {
            a.child = Some(child);
        }
        self.set_phase(id, Phase::Running, now);
        Ok(())
    }

    pub fn interrupt(&mut self, id: &str, why: Why, now: u64) -> Result<(), Refusal> {
        let why_ok = match &why {
            Why::IdentityChanged { to } => opt_fits(to),
            Why::WrongAccount { got } => fits(got, MAX_FIELD),
            _ => true,
        };
        if !why_ok {
            return Err(Refusal::TooLong);
        }
        let a = self.attempts.get(id).ok_or(Refusal::UnknownAttempt)?;
        if !a.phase.is_open() {
            return Err(Refusal::BadPhase);
        }
        let request = a.request_id.clone();
        if why == Why::OutcomeUnknown && self.requests.get(&request).is_some_and(|r| r.state == ReqState::Pending) {
            if let Some(r) = self.requests.get_mut(&request) {
                r.state = ReqState::Unknown { attempt: id.into() };
            }
        }
        self.set_phase(id, Phase::Interrupted { why }, now);
        Ok(())
    }

    /// Attempts whose owner is gone: before the child started nothing happened; after, the outcome is
    /// unknown and nothing redoes it on its own. Returns the attempts it settled.
    pub fn recover(&mut self, alive: &dyn Fn(&Proc) -> bool, now: u64) -> Vec<String> {
        let dead: Vec<(String, Phase)> = self.attempts.values().filter(|a| a.phase.is_open() && !alive(&a.owner)).map(|a| (a.id.clone(), a.phase.clone())).collect();
        let mut out = vec![];
        for (id, phase) in dead {
            let why = if phase == Phase::Prepared { Why::OwnerDied } else { Why::OutcomeUnknown };
            if self.interrupt(&id, why, now).is_ok() {
                out.push(id);
            }
        }
        out
    }

    /// A reported run of `key`'s conversation: order by the child's generation, never by arrival.
    pub fn report_ran(&mut self, key: &ConvKey, account: &str, uuid: Option<String>, email: Option<String>, generation: u64, now: u64) -> Recorded {
        if !key_fits(key) || !fits(account, MAX_FIELD) || !opt_fits(&uuid) || !opt_fits(&email) {
            return Recorded::TooLong;
        }
        if let Some(old) = self.conversation(key).and_then(|c| c.last_ran.as_ref()) {
            if old.generation > generation {
                return Recorded::Stale;
            }
            if old.generation == generation && old.account == account && old.identity_uuid == uuid && old.identity_email == email {
                return Recorded::Unchanged;
            }
        }
        let c = self.conversation_mut(key, now);
        c.last_ran = Some(LastRan { account: account.into(), identity_uuid: uuid, identity_email: email, generation, started_ms: now });
        c.last_ran_version += 1;
        c.touched_ms = now;
        Recorded::Written
    }

    pub fn arrive(&mut self, id: &str, ev: &Arrival, now: u64) -> Result<Arrived, Refusal> {
        let a = self.open_attempt(id, &Phase::Running)?;
        if ev.exec_generation != a.exec_generation {
            return Err(Refusal::StaleGeneration);
        }
        if a.child.as_ref() != Some(&ev.child) {
            return Err(Refusal::WrongChild);
        }
        if !fits(&ev.account, MAX_FIELD) || !fits(&ev.conversation, MAX_FIELD) || !fits(&ev.cwd, MAX_CWD) || !opt_fits(&ev.identity_uuid) || !opt_fits(&ev.identity_email) || !proc_fits(&ev.child) {
            return Err(Refusal::TooLong);
        }
        let req = self.requests.get(&a.request_id).ok_or(Refusal::UnknownRequest)?.clone();
        let ran_key = ConvKey::new(&a.key.provider, &ev.cwd, &ev.conversation);
        let identity = (ev.identity_uuid.clone(), ev.identity_email.clone());
        let stop = |s: &mut Snapshot, why: Why| {
            s.report_ran(&ran_key, &ev.account, identity.0.clone(), identity.1.clone(), ev.child_generation, now);
            let _ = s.interrupt(id, why.clone(), now);
            Ok(Arrived::Interrupted(why))
        };
        // The window must still be the one the attempt was prepared in: a report from an older exec generation
        // or binding may be a fact about a child that ran, never the completion of this request.
        if !self.still_bound(&a) {
            return stop(self, Why::WindowChanged);
        }
        if ev.conversation != a.key.conversation || ev.cwd != a.key.cwd {
            return stop(self, Why::IdentityChanged { to: Some(ev.conversation.clone()) });
        }
        if ev.account != a.target_account {
            return stop(self, Why::WrongAccount { got: ev.account.clone() });
        }
        if req.kind == Kind::Model && !ev.model_confirmed {
            return stop(self, Why::ModelUnconfirmed);
        }
        let waiting = awaits(&req.state, &a);
        let pin_moved = self.conversation(&a.key).map_or(0, |c| c.pin_version) != a.pin_version;
        self.report_ran(&a.key, &ev.account, identity.0.clone(), identity.1.clone(), ev.child_generation, now);
        self.set_phase(id, Phase::Arrived, now);
        if !waiting || (pin_moved && req.kind == Kind::Switch) {
            if waiting {
                self.settle(&req.id, ReqState::Superseded { by_seq: None }, SeenState::Superseded, now);
            }
            return Ok(Arrived::Ran);
        }
        if req.kind == Kind::Switch {
            self.write_pin(&a.key, &ev.account, identity.0, identity.1, Some(&req.id), now);
        }
        self.settle(&req.id, ReqState::Applied { attempt: id.into() }, SeenState::Served, now);
        Ok(Arrived::Committed)
    }

    fn write_pin(&mut self, key: &ConvKey, account: &str, uuid: Option<String>, email: Option<String>, request: Option<&str>, now: u64) {
        let c = self.conversation_mut(key, now);
        let (revision, mut requests) = c.pin.as_ref().map_or((1, vec![]), |p| (p.revision + 1, p.requests.clone()));
        if let Some(r) = request {
            requests.retain(|x| x != r);
            requests.push(r.into());
            requests.drain(..requests.len().saturating_sub(MAX_PIN_REQUESTS));
        }
        c.pin = Some(Pin { account: account.into(), identity_uuid: uuid, identity_email: email, revision, requests, updated_ms: now });
        c.pin_version += 1;
        c.touched_ms = now;
    }

    /// A pin the person set directly (no request): the same version rules as an arrival.
    pub fn set_pin(&mut self, key: &ConvKey, account: &str, uuid: Option<String>, email: Option<String>, now: u64) -> Result<(), Refusal> {
        if !key_fits(key) || !fits(account, MAX_FIELD) || !opt_fits(&uuid) || !opt_fits(&email) {
            return Err(Refusal::TooLong);
        }
        self.write_pin(key, account, uuid, email, None, now);
        Ok(())
    }

    /// Remove the pin. The evidence that requests were served stays: a resend does not come back to life.
    pub fn clear_pin(&mut self, key: &ConvKey, now: u64) -> bool {
        if self.conversation(key).is_none_or(|c| c.pin.is_none()) {
            return false;
        }
        let c = self.conversation_mut(key, now);
        c.pin = None;
        c.pin_version += 1;
        true
    }
}
