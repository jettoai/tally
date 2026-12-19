//! UniFFI surface of account eligibility (rust/crates/core/src/accounts/eligibility.rs): the app
//! classifies and publishes, the `tally` CLI resolves names and checks revocations with the same
//! rules. The host passes facts in and holds no rule of its own.
use tally_core::accounts::eligibility::{self as e, Eligibility};

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiEligibility {
    Eligible,
    Removing,
    Disabled,
    SignedOut,
    NoSubscription,
    Unknown,
}

impl From<Eligibility> for FfiEligibility {
    fn from(v: Eligibility) -> Self {
        match v {
            Eligibility::Eligible => FfiEligibility::Eligible,
            Eligibility::Removing => FfiEligibility::Removing,
            Eligibility::Disabled => FfiEligibility::Disabled,
            Eligibility::SignedOut => FfiEligibility::SignedOut,
            Eligibility::NoSubscription => FfiEligibility::NoSubscription,
            Eligibility::Unknown => FfiEligibility::Unknown,
        }
    }
}

impl From<FfiEligibility> for Eligibility {
    fn from(v: FfiEligibility) -> Self {
        match v {
            FfiEligibility::Eligible => Eligibility::Eligible,
            FfiEligibility::Removing => Eligibility::Removing,
            FfiEligibility::Disabled => Eligibility::Disabled,
            FfiEligibility::SignedOut => Eligibility::SignedOut,
            FfiEligibility::NoSubscription => Eligibility::NoSubscription,
            FfiEligibility::Unknown => Eligibility::Unknown,
        }
    }
}

#[derive(uniffi::Record)]
pub struct FfiEligibilityFacts {
    pub removing: bool,
    pub disabled: bool,
    pub signed_out: bool,
    pub no_subscription: bool,
    pub launchable: bool,
}

#[uniffi::export]
pub fn account_eligibility(facts: FfiEligibilityFacts) -> FfiEligibility {
    e::classify(e::Facts {
        removing: facts.removing,
        disabled: facts.disabled,
        signed_out: facts.signed_out,
        no_subscription: facts.no_subscription,
        launchable: facts.launchable,
    })
    .into()
}

/// The word the snapshot carries for a reason.
#[uniffi::export]
pub fn account_eligibility_name(value: FfiEligibility) -> String {
    Eligibility::from(value).name().to_string()
}

/// A published word back; one this build does not know is `Unknown`.
#[uniffi::export]
pub fn account_eligibility_parse(word: String) -> FfiEligibility {
    Eligibility::parse(&word).into()
}

#[derive(uniffi::Record)]
pub struct FfiRosterEntry {
    pub id: String,
    pub label: String,
    pub dir: String,
    pub eligibility: FfiEligibility,
}

#[derive(uniffi::Enum, Clone, PartialEq, Eq, Debug)]
pub enum FfiNameResolution {
    One { id: String },
    Refused { id: String, reason: FfiEligibility },
    Several { ids: Vec<String> },
    NoMatch,
}

#[uniffi::export]
pub fn account_resolve_name(query: String, roster: Vec<FfiRosterEntry>) -> FfiNameResolution {
    let roster: Vec<e::Entry> = roster
        .into_iter()
        .map(|r| e::Entry { id: r.id, label: r.label, dir: r.dir, eligibility: r.eligibility.into() })
        .collect();
    match e::resolve_name(&query, &roster) {
        e::Resolution::One(id) => FfiNameResolution::One { id },
        e::Resolution::Refused { id, reason } => FfiNameResolution::Refused { id, reason: reason.into() },
        e::Resolution::Several(ids) => FfiNameResolution::Several { ids },
        e::Resolution::NoMatch => FfiNameResolution::NoMatch,
    }
}

#[derive(uniffi::Record)]
pub struct FfiRevoked {
    pub id: String,
    pub home: Option<String>,
    pub reason: FfiEligibility,
}

/// The reason a launch target is revoked, by id or by home; None when nothing revokes it.
/// `open_homes` are the folders that still have an account open on them.
#[uniffi::export]
pub fn account_revoked_reason(
    id: Option<String>,
    home: Option<String>,
    open_homes: Vec<String>,
    list: Vec<FfiRevoked>,
) -> Option<FfiEligibility> {
    let list: Vec<e::Revoked> = list
        .into_iter()
        .map(|r| e::Revoked { id: r.id, home: r.home, reason: r.reason.into() })
        .collect();
    e::find_revoked(id.as_deref(), home.as_deref(), &open_homes, &list).map(|r| r.reason.into())
}

#[uniffi::export]
pub fn account_revisions_agree(snapshot: Option<u64>, state: Option<u64>) -> bool {
    e::revisions_agree(snapshot, state)
}

/// The number a launch of the app starts its revision from (see `eligibility::revision_seed`).
#[uniffi::export]
pub fn account_revision_seed(snapshot: Option<u64>, state: Option<u64>, clock_ms: u64) -> u64 {
    e::revision_seed(snapshot, state, clock_ms)
}

/// Whether the policy file just read is behind the seed and must be written once.
#[uniffi::export]
pub fn account_state_needs_catch_up(state: Option<u64>, seed: u64) -> bool {
    e::state_needs_catch_up(state, seed)
}
