//! UniFFI surface of the launch-home rule (rust/crates/core/src/accounts/launch_homes.rs): the host
//! hands in what discovery, the config files and the login claims say, and publishes the answer.
//! Also the login claim's digest and the check the `tally` CLI makes against a home's state file.
use tally_core::accounts::launch_homes::{self, HomeFacts};
use tally_core::accounts::login_claim::{self, Identity, Standing};

#[derive(uniffi::Record)]
pub struct FfiHomeFacts {
    pub id: String,
    pub claude: bool,
    pub enabled: bool,
    pub home: Option<String>,
    pub path_key: Option<String>,
    pub uuid: Option<String>,
    pub remembered_email: Option<String>,
    pub current_email: Option<String>,
    pub claim_uuid: Option<String>,
    pub claim_email: Option<String>,
}

#[derive(uniffi::Record)]
pub struct FfiLaunchHomes {
    pub homes: Vec<FfiLaunchHome>,
    pub duplicates: Vec<FfiLaunchDuplicate>,
}

#[derive(uniffi::Record)]
pub struct FfiLaunchHome {
    pub account_id: String,
    pub home: String,
}

#[derive(uniffi::Record)]
pub struct FfiLaunchDuplicate {
    pub account_id: String,
    pub kept_id: String,
}

#[derive(uniffi::Record)]
pub struct FfiLoginClaim {
    pub uuid: Option<String>,
    pub email: Option<String>,
}

/// The accounts a launch may use, and the homes that are one Claude login seen twice.
#[uniffi::export]
pub fn account_launch_homes(facts: Vec<FfiHomeFacts>) -> FfiLaunchHomes {
    let facts: Vec<HomeFacts> = facts
        .into_iter()
        .map(|f| HomeFacts {
            id: f.id,
            claude: f.claude,
            enabled: f.enabled,
            home: f.home,
            path_key: f.path_key,
            uuid: f.uuid,
            remembered_email: f.remembered_email,
            current_email: f.current_email,
            claim: Some(Identity { uuid: f.claim_uuid, email: f.claim_email })
                .filter(|c| c.uuid.as_deref().is_some_and(|s| !s.is_empty()) || c.email.as_deref().is_some_and(|s| !s.is_empty())),
        })
        .collect();
    let r = launch_homes::resolve(&facts);
    FfiLaunchHomes {
        homes: r.homes.into_iter().map(|(account_id, home)| FfiLaunchHome { account_id, home }).collect(),
        duplicates: r
            .duplicates
            .into_iter()
            .map(|(account_id, kept_id)| FfiLaunchDuplicate { account_id, kept_id })
            .collect(),
    }
}

/// A landing, a held login and the launch resolver use the same comparison. No shared field
/// means the login is unconfirmed, not a match.
#[uniffi::export]
pub fn account_login_claim_matches(
    claim_uuid: Option<String>, claim_email: Option<String>, uuid: Option<String>, email: Option<String>,
) -> Option<bool> {
    match login_claim::standing(&Identity { uuid: claim_uuid, email: claim_email }, &Identity { uuid, email }) {
        Standing::Holds => Some(true),
        Standing::Displaced => Some(false),
        Standing::Unknown => None,
    }
}

/// What the snapshot carries for a login claim: a sha256 hex per field, none when both are empty.
#[uniffi::export]
pub fn account_login_claim_digest(uuid: Option<String>, email: Option<String>) -> Option<FfiLoginClaim> {
    login_claim::digest(&Identity { uuid, email }).map(|d| FfiLoginClaim { uuid: d.uuid, email: d.email })
}

/// Whether the Claude state file at `state_file` says the home is somebody else than the (digested)
/// claim names. A file that cannot be read, or says nothing comparable, is not displaced.
#[uniffi::export]
pub fn account_login_claim_displaced(state_file: String, claim_uuid: Option<String>, claim_email: Option<String>) -> bool {
    let Ok(bytes) = std::fs::read(&state_file) else { return false };
    let now = login_claim::digest(&login_claim::identity_in_state_file(&bytes)).unwrap_or_default();
    login_claim::standing(&Identity { uuid: claim_uuid, email: claim_email }, &now) == Standing::Displaced
}
