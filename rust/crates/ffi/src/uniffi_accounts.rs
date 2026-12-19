//! UniFFI surface of the account row rules (rust/crates/core/src/accounts): the nickname archive,
//! a row's state, discovery transitions and the per-account generation ledger. The host passes
//! facts in (existence checks only, never a credential's content) and holds no rule of its own.
use std::collections::HashMap;
use std::sync::Mutex;
use tally_core::accounts::{adoption, claude_usage, labels, ledger, operations, renewal, rows};

/// A Claude account whose own config says it has no plan, whose clean read carried no quota window.
#[uniffi::export]
pub fn claude_no_subscription(billing_type: Option<String>, exited_cleanly: bool, window_count: u32) -> bool {
    claude_usage::claude_no_subscription(billing_type.as_deref(), exited_cleanly, window_count)
}

#[derive(uniffi::Record)]
pub struct FfiLabelRestore {
    pub label: Option<String>,
    pub archive: HashMap<String, String>,
}

/// The archive after this account was removed in Tally: its nickname parked under provider + home.
#[uniffi::export]
pub fn account_label_archive_on_removal(
    archive: HashMap<String, String>,
    provider_id: String,
    home: String,
    label: Option<String>,
    default_label: String,
) -> HashMap<String, String> {
    labels::archive_on_removal(&archive, &provider_id, &home, label.as_deref(), &default_label)
}

/// An account at `home` was discovered with nickname `current`: what to apply, and the archive left.
#[uniffi::export]
pub fn account_label_restore_on_discovery(
    archive: HashMap<String, String>,
    provider_id: String,
    home: String,
    current: Option<String>,
) -> FfiLabelRestore {
    let r = labels::restore_on_discovery(&archive, &provider_id, &home, current.as_deref());
    FfiLabelRestore { label: r.label, archive: r.archive }
}

#[derive(uniffi::Enum, Clone, Copy)]
pub enum FfiPresence {
    Present,
    Absent,
    Indeterminate,
}

impl From<FfiPresence> for rows::Presence {
    fn from(p: FfiPresence) -> Self {
        match p {
            FfiPresence::Present => rows::Presence::Present,
            FfiPresence::Absent => rows::Presence::Absent,
            FfiPresence::Indeterminate => rows::Presence::Indeterminate,
        }
    }
}

#[derive(uniffi::Record)]
pub struct FfiRowFacts {
    pub removed: bool,
    pub disabled: bool,
    pub home: FfiPresence,
    pub credential: FfiPresence,
    pub reading: bool,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiRowPhase {
    Removed,
    Disabled,
    Unavailable,
    SignedOut,
    CheckingQuota,
    Normal,
}

#[uniffi::export]
pub fn account_row_phase(facts: FfiRowFacts) -> FfiRowPhase {
    match rows::resolve_row_phase(rows::RowFacts {
        removed: facts.removed,
        disabled: facts.disabled,
        home: facts.home.into(),
        credential: facts.credential.into(),
        reading: facts.reading,
    }) {
        rows::RowPhase::Removed => FfiRowPhase::Removed,
        rows::RowPhase::Disabled => FfiRowPhase::Disabled,
        rows::RowPhase::Unavailable => FfiRowPhase::Unavailable,
        rows::RowPhase::SignedOut => FfiRowPhase::SignedOut,
        rows::RowPhase::CheckingQuota => FfiRowPhase::CheckingQuota,
        rows::RowPhase::Normal => FfiRowPhase::Normal,
    }
}

#[derive(uniffi::Record)]
pub struct FfiListedAccount {
    pub id: String,
    pub signed_out: bool,
}

#[derive(uniffi::Record)]
pub struct FfiTransitions {
    pub signed_out: Vec<String>,
    pub signed_in: Vec<String>,
    pub gone: Vec<String>,
}

fn listed(v: Vec<FfiListedAccount>) -> Vec<rows::Listed> {
    v.into_iter().map(|l| rows::Listed { id: l.id, signed_out: l.signed_out }).collect()
}

#[uniffi::export]
pub fn account_transitions(before: Vec<FfiListedAccount>, after: Vec<FfiListedAccount>) -> FfiTransitions {
    let t = rows::transitions(&listed(before), &listed(after));
    FfiTransitions { signed_out: t.signed_out, signed_in: t.signed_in, gone: t.gone }
}

#[derive(uniffi::Record)]
pub struct FfiAdoptedAccount {
    pub id: String,
    pub provider_id: String,
    /// The home resolved on disk, so two spellings of one directory are one home.
    pub path_key: Option<String>,
    pub signed_out: bool,
}

#[derive(uniffi::Enum, Clone, PartialEq, Eq, Debug)]
pub enum FfiLanding {
    Checking,
    Duplicate,
    Adopted { id: String },
}

/// Whether the login the add flow finished is an account the store holds now (adoption.rs).
#[uniffi::export]
pub fn account_landing(provider_id: String, target_path_key: String, roster: Vec<FfiAdoptedAccount>,
                       duplicate: bool) -> FfiLanding {
    let roster: Vec<adoption::Adopted> = roster
        .into_iter()
        .map(|a| adoption::Adopted { id: a.id, provider: a.provider_id, path_key: a.path_key, signed_out: a.signed_out })
        .collect();
    match adoption::landing(&provider_id, &target_path_key, &roster, duplicate) {
        adoption::Landing::Checking => FfiLanding::Checking,
        adoption::Landing::Duplicate => FfiLanding::Duplicate,
        adoption::Landing::Adopted { id } => FfiLanding::Adopted { id },
    }
}

/// Accounts a discovery pass lists signed in that the previous pass did not list at all.
#[uniffi::export]
pub fn account_first_reads(before: Vec<FfiListedAccount>, after: Vec<FfiListedAccount>) -> Vec<String> {
    adoption::first_reads(&listed(before), &listed(after))
}

#[derive(uniffi::Record)]
pub struct FfiSettingsSlot {
    pub id: String,
    pub pending: bool,
}

/// The rows of one provider's Settings list, the add in flight included (adoption.rs).
#[uniffi::export]
pub fn account_settings_slots(accounts: Vec<String>, pending_id: Option<String>) -> Vec<FfiSettingsSlot> {
    adoption::settings_slots(&accounts, pending_id.as_deref())
        .into_iter()
        .map(|s| FfiSettingsSlot { id: s.id, pending: s.pending })
        .collect()
}

/// The account id a home added under `home_name` will have.
#[uniffi::export]
pub fn account_id_for_home(provider_id: String, home_name: String) -> String {
    adoption::account_id(&provider_id, &home_name)
}

#[uniffi::export]
pub fn account_snapshot_may_publish(unshipped_build: bool, demo: bool, had_accounts: bool) -> bool {
    rows::snapshot_may_publish(unshipped_build, demo, had_accounts)
}

#[uniffi::export]
pub fn account_publish_memory(had_accounts: bool, listed: u64, dropped_by_ledger: u64) -> bool {
    rows::publish_memory_after_roster(had_accounts, listed as usize, dropped_by_ledger as usize)
}

/// `Started` carries the generation the read runs under; `Coalesced` means one is already out.
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiRetry {
    Started { generation: u64 },
    Coalesced,
}

#[derive(uniffi::Object)]
pub struct FfiAccountLedger(Mutex<ledger::Ledger>);

#[uniffi::export]
impl FfiAccountLedger {
    #[uniffi::constructor]
    pub fn new() -> std::sync::Arc<Self> {
        std::sync::Arc::new(Self(Mutex::new(ledger::Ledger::default())))
    }
    pub fn invalidate(&self, account_id: String) -> u64 {
        self.0.lock().unwrap().invalidate(&account_id)
    }
    pub fn accepts(&self, account_id: String, observed: u64) -> bool {
        self.0.lock().unwrap().accepts(&account_id, observed)
    }
    pub fn snapshot(&self) -> HashMap<String, u64> {
        self.0.lock().unwrap().snapshot()
    }
    pub fn retry(&self, account_id: String) -> FfiRetry {
        match self.0.lock().unwrap().retry(&account_id) {
            ledger::Retry::Start(generation) => FfiRetry::Started { generation },
            ledger::Retry::Coalesced => FfiRetry::Coalesced,
        }
    }
    pub fn finish(&self, account_id: String, observed: u64) -> bool {
        self.0.lock().unwrap().finish(&account_id, observed)
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiReadPhase {
    Idle,
    Reading,
    WaitingForClaudeSlot,
    ReadingWithSlot,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiReadEvent {
    Accepted,
    QueuedForClaudeSlot,
    SlotAcquired,
    Ended,
}

impl From<FfiReadPhase> for operations::ReadPhase {
    fn from(p: FfiReadPhase) -> Self {
        match p {
            FfiReadPhase::Idle => Self::Idle,
            FfiReadPhase::Reading => Self::Reading,
            FfiReadPhase::WaitingForClaudeSlot => Self::WaitingForClaudeSlot,
            FfiReadPhase::ReadingWithSlot => Self::ReadingWithSlot,
        }
    }
}

impl From<operations::ReadPhase> for FfiReadPhase {
    fn from(p: operations::ReadPhase) -> Self {
        match p {
            operations::ReadPhase::Idle => Self::Idle,
            operations::ReadPhase::Reading => Self::Reading,
            operations::ReadPhase::WaitingForClaudeSlot => Self::WaitingForClaudeSlot,
            operations::ReadPhase::ReadingWithSlot => Self::ReadingWithSlot,
        }
    }
}

/// The phase after one event of a single-account read (accepted, queued for a Claude slot, slot
/// acquired, ended). Out-of-order reports from the slot gate are absorbed here.
#[uniffi::export]
pub fn account_read_apply(phase: FfiReadPhase, event: FfiReadEvent) -> FfiReadPhase {
    let event = match event {
        FfiReadEvent::Accepted => operations::ReadEvent::Accepted,
        FfiReadEvent::QueuedForClaudeSlot => operations::ReadEvent::QueuedForClaudeSlot,
        FfiReadEvent::SlotAcquired => operations::ReadEvent::SlotAcquired,
        FfiReadEvent::Ended => operations::ReadEvent::Ended,
    };
    operations::apply(phase.into(), event).into()
}

#[derive(uniffi::Record)]
pub struct FfiReadFacts {
    pub signed_out: bool,
    pub disabled: bool,
    pub demo: bool,
    pub matching_accounts: u32,
    pub shared_login_duplicate: bool,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiReadUnavailable {
    Demo,
    AmbiguousTarget,
    Disabled,
    SignedOut,
    SharedLoginDuplicate,
}

#[derive(uniffi::Record)]
pub struct FfiActionAvailability {
    pub available: bool,
    pub reason: Option<FfiReadUnavailable>,
}

#[uniffi::export]
pub fn account_read_availability(facts: FfiReadFacts) -> FfiActionAvailability {
    let verdict = operations::read_availability(operations::ReadFacts {
        signed_out: facts.signed_out,
        disabled: facts.disabled,
        demo: facts.demo,
        matching_accounts: facts.matching_accounts,
        shared_login_duplicate: facts.shared_login_duplicate,
    });
    let reason = verdict.err().map(|u| match u {
        operations::Unavailable::Demo => FfiReadUnavailable::Demo,
        operations::Unavailable::AmbiguousTarget => FfiReadUnavailable::AmbiguousTarget,
        operations::Unavailable::Disabled => FfiReadUnavailable::Disabled,
        operations::Unavailable::SignedOut => FfiReadUnavailable::SignedOut,
        operations::Unavailable::SharedLoginDuplicate => FfiReadUnavailable::SharedLoginDuplicate,
    });
    FfiActionAvailability { available: reason.is_none(), reason }
}

// MARK: login renewal (accounts/renewal.rs)

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiRenewalResult {
    StartFailed,
    Rejected,
    Cancelled,
    TimedOut,
    WrongAccount,
    Unconfirmed,
}

#[derive(uniffi::Record, Clone, Copy, PartialEq, Eq, Debug)]
pub struct FfiRenewalState {
    pub attempt: u64,
    pub running: bool,
    pub result: Option<FfiRenewalResult>,
    pub result_stamp: u64,
    pub succeeded_at_ms: Option<u64>,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiRenewalEvent {
    Accepted { attempt: u64 },
    Failed { attempt: u64, result: FfiRenewalResult, stamp: u64 },
    Succeeded { attempt: u64, now_ms: u64 },
    ReadSucceeded { stamp: u64 },
    Adopted,
}

#[derive(uniffi::Record)]
pub struct FfiRenewalFacts {
    pub demo: bool,
    pub can_start: bool,
    pub settling: bool,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiRenewalUnavailable {
    Demo,
    CannotStart,
    Running,
    Settling,
    Cooldown { remaining_ms: u64 },
}

#[derive(uniffi::Record)]
pub struct FfiRenewalAvailability {
    pub available: bool,
    pub reason: Option<FfiRenewalUnavailable>,
}

impl From<FfiRenewalResult> for renewal::RenewalResult {
    fn from(r: FfiRenewalResult) -> Self {
        match r {
            FfiRenewalResult::StartFailed => Self::StartFailed,
            FfiRenewalResult::Rejected => Self::Rejected,
            FfiRenewalResult::Cancelled => Self::Cancelled,
            FfiRenewalResult::TimedOut => Self::TimedOut,
            FfiRenewalResult::WrongAccount => Self::WrongAccount,
            FfiRenewalResult::Unconfirmed => Self::Unconfirmed,
        }
    }
}

impl From<renewal::RenewalResult> for FfiRenewalResult {
    fn from(r: renewal::RenewalResult) -> Self {
        match r {
            renewal::RenewalResult::StartFailed => Self::StartFailed,
            renewal::RenewalResult::Rejected => Self::Rejected,
            renewal::RenewalResult::Cancelled => Self::Cancelled,
            renewal::RenewalResult::TimedOut => Self::TimedOut,
            renewal::RenewalResult::WrongAccount => Self::WrongAccount,
            renewal::RenewalResult::Unconfirmed => Self::Unconfirmed,
        }
    }
}

impl From<FfiRenewalState> for renewal::RenewalState {
    fn from(s: FfiRenewalState) -> Self {
        Self {
            attempt: s.attempt,
            running: s.running,
            result: s.result.map(Into::into),
            result_stamp: s.result_stamp,
            succeeded_at_ms: s.succeeded_at_ms,
        }
    }
}

impl From<renewal::RenewalState> for FfiRenewalState {
    fn from(s: renewal::RenewalState) -> Self {
        Self {
            attempt: s.attempt,
            running: s.running,
            result: s.result.map(Into::into),
            result_stamp: s.result_stamp,
            succeeded_at_ms: s.succeeded_at_ms,
        }
    }
}

/// A row's renewal state after one event. A fresh row starts from `account_renewal_initial()`.
#[uniffi::export]
pub fn account_renewal_apply(state: FfiRenewalState, event: FfiRenewalEvent) -> FfiRenewalState {
    let e = match event {
        FfiRenewalEvent::Accepted { attempt } => renewal::RenewalEvent::Accepted { attempt },
        FfiRenewalEvent::Failed { attempt, result, stamp } => {
            renewal::RenewalEvent::Failed { attempt, result: result.into(), stamp }
        }
        FfiRenewalEvent::Succeeded { attempt, now_ms } => renewal::RenewalEvent::Succeeded { attempt, now_ms },
        FfiRenewalEvent::ReadSucceeded { stamp } => renewal::RenewalEvent::ReadSucceeded { stamp },
        FfiRenewalEvent::Adopted => renewal::RenewalEvent::Adopted,
    };
    renewal::apply(state.into(), e).into()
}

#[uniffi::export]
pub fn account_renewal_initial() -> FfiRenewalState {
    renewal::RenewalState::default().into()
}

/// Whether a renewal may start now, on the host's monotonic clock (milliseconds), and why not.
#[uniffi::export]
pub fn account_renewal_availability(state: FfiRenewalState, facts: FfiRenewalFacts, now_ms: u64) -> FfiRenewalAvailability {
    let verdict = renewal::availability(
        state.into(),
        renewal::RenewalFacts { demo: facts.demo, can_start: facts.can_start, settling: facts.settling },
        now_ms,
    );
    let reason = verdict.err().map(|u| match u {
        renewal::RenewalUnavailable::Demo => FfiRenewalUnavailable::Demo,
        renewal::RenewalUnavailable::CannotStart => FfiRenewalUnavailable::CannotStart,
        renewal::RenewalUnavailable::Running => FfiRenewalUnavailable::Running,
        renewal::RenewalUnavailable::Settling => FfiRenewalUnavailable::Settling,
        renewal::RenewalUnavailable::Cooldown { remaining_ms } => FfiRenewalUnavailable::Cooldown { remaining_ms },
    });
    FfiRenewalAvailability { available: reason.is_none(), reason }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_read_phase_round_trips_through_the_surface() {
        let mut p = FfiReadPhase::Idle;
        for (e, want) in [
            (FfiReadEvent::Accepted, FfiReadPhase::Reading),
            (FfiReadEvent::QueuedForClaudeSlot, FfiReadPhase::WaitingForClaudeSlot),
            (FfiReadEvent::SlotAcquired, FfiReadPhase::ReadingWithSlot),
            (FfiReadEvent::QueuedForClaudeSlot, FfiReadPhase::ReadingWithSlot),
            (FfiReadEvent::Ended, FfiReadPhase::Idle),
        ] {
            p = account_read_apply(p, e);
            assert_eq!(p, want);
        }
        let a = account_read_availability(FfiReadFacts {
            signed_out: true, disabled: false, demo: false, matching_accounts: 1,
            shared_login_duplicate: false,
        });
        assert!(!a.available);
        assert_eq!(a.reason, Some(FfiReadUnavailable::SignedOut));
    }

    #[test]
    fn the_ledger_object_round_trips_a_retry() {
        let l = FfiAccountLedger::new();
        let FfiRetry::Started { generation } = l.retry("a".into()) else { panic!() };
        assert_eq!(l.retry("a".into()), FfiRetry::Coalesced);
        assert!(l.finish("a".into(), generation));
    }

    #[test]
    fn a_signed_out_row_resolves_through_the_surface() {
        let phase = account_row_phase(FfiRowFacts {
            removed: false, disabled: false, home: FfiPresence::Present,
            credential: FfiPresence::Absent, reading: false,
        });
        assert_eq!(phase, FfiRowPhase::SignedOut);
    }
}
