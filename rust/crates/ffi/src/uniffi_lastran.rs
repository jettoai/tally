//! UniFFI surface of the last-ran record (rust/crates/core/src/accounts/conversation_last_ran.rs):
//! Swift hands over the directory and what the snapshot and the disk say about the recorded account;
//! the keeping, the order of the layers and the verdict are made there.
use crate::uniffi_eligibility::FfiEligibility;
use std::path::Path;
use tally_core::accounts::conversation_last_ran as lr;
use tally_core::accounts::conversation_pin::Listing;

#[derive(uniffi::Record)]
pub struct FfiLastRan {
    /// `none`, `found` or `unreadable` (a file is there and cannot be used).
    pub status: String,
    pub account: String,
}

#[uniffi::export]
pub fn conversation_last_ran_load(dir: String, provider: String, cwd: String, conversation: String) -> FfiLastRan {
    let (status, account) = match lr::lookup(Path::new(&dir), &provider, &cwd, &conversation) {
        lr::Lookup::Absent => ("none", String::new()),
        lr::Lookup::Found(r) => ("found", r.account),
        lr::Lookup::Unreadable => ("unreadable", String::new()),
    };
    FfiLastRan { status: status.into(), account }
}

/// `written`, `unchanged`, `stale` (a later child already reported), or `error: <why>`.
#[uniffi::export]
pub fn conversation_last_ran_record(dir: String, provider: String, cwd: String, conversation: String, account: String, state_file: Option<String>, generation: u64) -> String {
    match lr::record(Path::new(&dir), &provider, &cwd, &conversation, &account, state_file.as_deref().map(Path::new), generation) {
        Ok(lr::Recorded::Written) => "written".into(),
        Ok(lr::Recorded::Unchanged) => "unchanged".into(),
        Ok(lr::Recorded::Stale) => "stale".into(),
        Err(e) => format!("error: {}", e.0),
    }
}

/// Empty when the record is gone (or never was there), otherwise why not.
#[uniffi::export]
pub fn conversation_last_ran_forget(dir: String, provider: String, cwd: String, conversation: String) -> String {
    match lr::forget(Path::new(&dir), &provider, &cwd, &conversation) {
        Ok(_) => String::new(),
        Err(e) => e.0,
    }
}

#[derive(uniffi::Record)]
pub struct FfiLastRanChoice {
    /// `higher`, `account`, `refused`, `dropped`, `capped` or `unknown`.
    pub kind: String,
    pub account: String,
    /// `refused` only: the eligibility word (`removing`, `disabled`, `signedOut`, `noSubscription`,
    /// `unknown`) or `unlisted`.
    pub reason: String,
}

/// Which layer settles a relaunch of a known conversation. `higher` is `none`, `accountFlag`,
/// `conversationPin`, `projectPin` or `cap`; any of the last four is returned as `higher` untouched.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn conversation_last_ran_choose(
    dir: String,
    provider: String,
    cwd: String,
    conversation: Option<String>,
    higher: String,
    in_snapshot: bool,
    home_on_disk: bool,
    signed_out: bool,
    eligibility: FfiEligibility,
    capped: bool,
    state_file: Option<String>,
) -> FfiLastRanChoice {
    let higher = match higher.as_str() {
        "accountFlag" => lr::Higher::AccountFlag,
        "conversationPin" => lr::Higher::ConversationPin,
        "projectPin" => lr::Higher::ProjectPin,
        "cap" => lr::Higher::Cap,
        _ => lr::Higher::None,
    };
    let state = state_file.as_deref().map(Path::new);
    let facts = |_: &str| lr::Account {
        listing: Listing { in_snapshot, home_on_disk, signed_out, state_file: state },
        eligibility: eligibility.into(),
        capped,
    };
    let (kind, account, reason) = match lr::choose(Path::new(&dir), &provider, &cwd, conversation.as_deref(), higher, facts) {
        lr::Choice::Higher(_) => ("higher", String::new(), String::new()),
        lr::Choice::Account(a) => ("account", a, String::new()),
        lr::Choice::Refused { account, why } => {
            let why = match why {
                lr::Why::Unlisted => "unlisted".to_string(),
                lr::Why::Revoked(e) => e.name().to_string(),
            };
            ("refused", account, why)
        }
        lr::Choice::Dropped(a) => ("dropped", a, String::new()),
        lr::Choice::Capped(a) => ("capped", a, String::new()),
        lr::Choice::Unknown => ("unknown", String::new(), String::new()),
    };
    FfiLastRanChoice { kind: kind.into(), account, reason }
}
