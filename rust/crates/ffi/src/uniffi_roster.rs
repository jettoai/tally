//! UniFFI surface of the account roster (rust/crates/core/src/accounts/roster.rs), the ledger of
//! homes the user removed (removed_homes.rs) and the old-style read's readiness (claude_usage.rs).
use tally_core::accounts::{claude_usage, removed_homes, roster};

/// The old-style `/usage` read may only run on a home that already holds its state file.
#[uniffi::export]
pub fn claude_legacy_read_allowed(state_file_exists: bool) -> bool {
    claude_usage::claude_legacy_read_allowed(state_file_exists)
}

/// Did the user remove this home in Tally? A missing or corrupt ledger answers false.
#[uniffi::export]
pub fn removed_homes_contains(file: String, provider_id: String, home: String) -> bool {
    removed_homes::is_removed(std::path::Path::new(&file), &provider_id, &home)
}

#[derive(uniffi::Enum)]
pub enum FfiRecorded {
    New,
    Existing,
    Failed,
}

/// The home is about to go to the Trash. `Failed` when the ledger could not be written: the caller
/// must then leave the folder where it is. `New` is the only answer a later `unrecord` may undo.
#[uniffi::export]
pub fn removed_homes_record(file: String, provider_id: String, home: String, now_ms: u64) -> FfiRecorded {
    match removed_homes::record(std::path::Path::new(&file), &provider_id, &home, now_ms) {
        Ok(removed_homes::Recorded::New) => FfiRecorded::New,
        Ok(removed_homes::Recorded::Existing) => FfiRecorded::Existing,
        Err(_) => FfiRecorded::Failed,
    }
}

/// The Trash refused after `removed_homes_record`: take that entry back (the folder is still there).
#[uniffi::export]
pub fn removed_homes_unrecord(file: String, provider_id: String, home: String) -> bool {
    removed_homes::unrecord(std::path::Path::new(&file), &provider_id, &home).is_ok()
}

#[derive(uniffi::Record)]
pub struct FfiAccountEntry {
    pub id: String,
    pub provider_id: String,
    pub home: Option<String>,
}

#[derive(uniffi::Record)]
pub struct FfiAccountRemembered {
    pub entry: FfiAccountEntry,
    pub home_exists: bool,
}

#[derive(uniffi::Record)]
pub struct FfiAccountRoster {
    pub live: Vec<u32>,
    pub dropped: u32,
    pub dormant: Vec<u32>,
}

fn roster_entry(e: FfiAccountEntry) -> roster::RosterEntry {
    roster::RosterEntry { id: e.id, provider_id: e.provider_id, home: e.home }
}

/// Which accounts this machine has: the live ones that stay listed and the remembered ones that
/// stay on as signed out, as indices into the two inputs.
#[uniffi::export]
pub fn account_roster(ledger_file: String, live: Vec<FfiAccountEntry>, remembered: Vec<FfiAccountRemembered>) -> FfiAccountRoster {
    let live: Vec<_> = live.into_iter().map(roster_entry).collect();
    let remembered: Vec<_> = remembered
        .into_iter()
        .map(|r| roster::Remembered { entry: roster_entry(r.entry), home_exists: r.home_exists })
        .collect();
    let r = roster::resolve(std::path::Path::new(&ledger_file), &live, &remembered);
    FfiAccountRoster {
        dropped: r.dropped as u32,
        live: r.live.into_iter().map(|i| i as u32).collect(),
        dormant: r.dormant.into_iter().map(|i| i as u32).collect(),
    }
}

#[derive(uniffi::Record)]
pub struct FfiSnapshotRemoved {
    pub rows: Vec<u32>,
    pub withdrawn: Vec<u32>,
}

/// Which rows and withdrawn entries of a published snapshot name a home the user removed, as
/// indices into the two inputs. A row's home is its launch home or, for a signed-out row without
/// one, the home on the withdrawal with the same provider and id.
#[uniffi::export]
pub fn snapshot_removed(ledger_file: String, rows: Vec<FfiAccountEntry>, withdrawn: Vec<FfiAccountEntry>) -> FfiSnapshotRemoved {
    let rows: Vec<_> = rows.into_iter().map(roster_entry).collect();
    let withdrawn: Vec<_> = withdrawn.into_iter().map(roster_entry).collect();
    let r = roster::removed_in_snapshot(std::path::Path::new(&ledger_file), &rows, &withdrawn);
    FfiSnapshotRemoved {
        rows: r.rows.into_iter().map(|i| i as u32).collect(),
        withdrawn: r.withdrawn_removed.into_iter().map(|i| i as u32).collect(),
    }
}
