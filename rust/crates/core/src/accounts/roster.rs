//! The one verdict on which accounts this machine HAS. The host reads system facts (which config
//! homes exist, which hold a login, which remembered homes are still on disk) and hands them in;
//! this decides what is listed, what is remembered as signed out, and what is gone. Discovery,
//! the watcher and the refresh all take their list from here, so the ledger of homes the user
//! removed (removed_homes.rs) is applied at one place instead of at every caller.
//!
//! live        a home found signed in this round. Dropped when the user removed that home: a folder
//!             something else recreated is not an account, whatever the Keychain still says.
//! remembered  an account seen signed in before. It stays on as a dormant (signed-out) account
//!             while its home is on disk, unless live replaces it, the user removed the home, or the
//!             home is gone (a removal by hand, forgotten without announcing an expired login).

use super::removed_homes::RemovedSet;
use std::collections::HashSet;
use std::path::Path;

pub struct RosterEntry {
    pub id: String,
    pub provider_id: String,
    /// None for an account with no config home: nothing to remember or to filter on.
    pub home: Option<String>,
}

pub struct Remembered {
    pub entry: RosterEntry,
    /// The host's check that this remembered home is still a directory.
    pub home_exists: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Roster {
    /// Indices into the live input that stay listed.
    pub live: Vec<usize>,
    /// How many live entries the ledger dropped.
    pub dropped: usize,
    /// Indices into the remembered input that stay as signed-out accounts.
    pub dormant: Vec<usize>,
}

pub fn resolve(ledger: &Path, live: &[RosterEntry], remembered: &[Remembered]) -> Roster {
    let removed = RemovedSet::load(ledger);
    let gone = |e: &RosterEntry| e.home.as_deref().is_some_and(|h| removed.contains(&e.provider_id, h));
    let kept: Vec<usize> = (0..live.len()).filter(|&i| !gone(&live[i])).collect();
    let live_ids: HashSet<&str> = kept.iter().map(|&i| live[i].id.as_str()).collect();
    let dormant = (0..remembered.len())
        .filter(|&i| {
            let r = &remembered[i];
            !live_ids.contains(r.entry.id.as_str()) && r.home_exists && !gone(&r.entry)
        })
        .collect();
    Roster { dropped: live.len() - kept.len(), live: kept, dormant }
}

#[derive(Debug, PartialEq, Eq)]
pub struct SnapshotRemoved {
    /// Indices into the snapshot's account rows that must not be listed.
    pub rows: Vec<usize>,
    /// Indices into the snapshot's withdrawn list at a home the user removed. They are NOT dropped: the
    /// launch's last look reads its refusal off them, so the host keeps each one and reads it as
    /// `removing`, whatever reason it was published with (a removed home is no place to sign in again).
    pub withdrawn_removed: Vec<usize>,
}

/// What of a published snapshot names an account the user removed. A row can carry its home
/// (`launch_home`) or not (a signed-out account has none), and then the home it had is only on the
/// withdrawn entry with the same provider and id: that entry's home counts for the row. Nothing is
/// ever guessed from an id or a folder name; a row with no home anywhere stays.
pub fn removed_in_snapshot(ledger: &Path, rows: &[RosterEntry], withdrawn: &[RosterEntry]) -> SnapshotRemoved {
    let removed = RemovedSet::load(ledger);
    let gone = |e: &RosterEntry| e.home.as_deref().is_some_and(|h| removed.contains(&e.provider_id, h));
    let withdrawn_gone: Vec<usize> = (0..withdrawn.len()).filter(|&i| gone(&withdrawn[i])).collect();
    let rows_gone = (0..rows.len())
        .filter(|&i| {
            let row = &rows[i];
            gone(row)
                || withdrawn_gone.iter().any(|&w| withdrawn[w].id == row.id && withdrawn[w].provider_id == row.provider_id)
        })
        .collect();
    SnapshotRemoved { rows: rows_gone, withdrawn_removed: withdrawn_gone }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::removed_homes::record;
    use std::{fs, path::PathBuf};

    fn ledger(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("tally-roster-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        dir.join("removed-homes.json")
    }

    fn entry(provider: &str, home: &str) -> RosterEntry {
        let name = home.rsplit('/').next().unwrap();
        RosterEntry { id: format!("{provider}:{name}"), provider_id: provider.into(), home: Some(home.into()) }
    }

    fn known(provider: &str, home: &str, exists: bool) -> Remembered {
        Remembered { entry: entry(provider, home), home_exists: exists }
    }

    const H1: &str = "/Users/u/.claude";
    const H2: &str = "/Users/u/.claude2";

    #[test]
    fn a_removed_home_recreated_by_someone_else_is_not_listed_with_or_without_a_state_file() {
        // The folder is back and its Keychain login is still there: the host reports it live.
        let f = ledger("recreated");
        let live = [entry("claude", H1), entry("claude", H2)];
        assert_eq!(resolve(&f, &live, &[]).live, vec![0, 1], "before the removal both are accounts");
        record(&f, "claude", H2, 1).unwrap();
        let after = resolve(&f, &live, &[]);
        assert_eq!((after.live, after.dropped), (vec![0], 1), "after it, only the other account is, and one was dropped");
    }

    #[test]
    fn a_removed_home_is_not_brought_back_as_a_signed_out_account() {
        let f = ledger("dormant");
        let remembered = [known("claude", H1, true), known("claude", H2, true)];
        assert_eq!(resolve(&f, &[], &remembered).dormant, vec![0, 1]);
        record(&f, "claude", H2, 1).unwrap();
        assert_eq!(resolve(&f, &[], &remembered).dormant, vec![0], "the folder being back changes nothing");
    }

    #[test]
    fn a_remembered_home_is_dormant_only_while_it_exists_and_live_replaces_it() {
        let f = ledger("merge");
        let remembered = [known("claude", H1, true), known("claude", H2, false)];
        assert_eq!(resolve(&f, &[], &remembered).dormant, vec![0], "a vanished home is forgotten");
        let live = [entry("claude", H1)];
        let r = resolve(&f, &live, &remembered);
        assert_eq!((r.live, r.dormant), (vec![0], vec![]), "a live account is not also dormant");
    }

    #[test]
    fn the_key_is_provider_plus_home_and_other_accounts_are_untouched() {
        let f = ledger("others");
        record(&f, "claude", H2, 1).unwrap();
        let live = [entry("codex", H2), entry("claude", "/Users/u/.claude3")];
        assert_eq!(resolve(&f, &live, &[]).live, vec![0, 1]);
        let homeless = [RosterEntry { id: "x".into(), provider_id: "claude".into(), home: None }];
        assert_eq!(resolve(&f, &homeless, &[]).live, vec![0], "no home, nothing to filter on");
    }

    #[test]
    fn a_missing_or_corrupt_ledger_removes_nobody() {
        let f = ledger("bad");
        let live = [entry("claude", H1), entry("claude", H2)];
        assert_eq!(resolve(&f, &live, &[known("claude", H2, true)]).live, vec![0, 1]);
        fs::create_dir_all(f.parent().unwrap()).unwrap();
        fs::write(&f, "{ not json").unwrap();
        let r = resolve(&f, &live, &[known("claude", "/Users/u/.claude3", true)]);
        assert_eq!((r.live, r.dormant), (vec![0, 1], vec![0]));
    }

    fn row(provider: &str, id: &str, home: Option<&str>) -> RosterEntry {
        RosterEntry { id: id.into(), provider_id: provider.into(), home: home.map(Into::into) }
    }

    #[test]
    fn dormant_snapshot_a_signed_out_row_whose_only_home_is_on_its_withdrawal_is_dropped_with_it() {
        // The review's sample: the signed-out row carries no launch home, the withdrawal carries it.
        let f = ledger("snapshot-dormant");
        let rows = [row("claude", "claude:.claude", Some(H1)), row("claude", "claude:.claude2", None)];
        let withdrawn = [row("claude", "claude:.claude2", Some(H2))];
        let kept = removed_in_snapshot(&f, &rows, &withdrawn);
        assert_eq!((kept.rows, kept.withdrawn_removed), (vec![], vec![]), "nothing removed yet: nothing dropped");
        record(&f, "claude", H2, 1).unwrap();
        let r = removed_in_snapshot(&f, &rows, &withdrawn);
        assert_eq!((r.rows, r.withdrawn_removed), (vec![1], vec![0]), "the removed home's row goes, its withdrawal is marked removed, the other row stays");
    }

    #[test]
    fn a_snapshot_row_is_matched_to_a_withdrawal_by_provider_and_id_only() {
        let f = ledger("snapshot-match");
        record(&f, "claude", H2, 1).unwrap();
        // Same id under another provider, and a different id with no home: neither is the removed row.
        let rows = [row("codex", "claude:.claude2", None), row("claude", "claude:.claude3", None)];
        let withdrawn = [row("claude", "claude:.claude2", Some(H2))];
        assert_eq!(removed_in_snapshot(&f, &rows, &withdrawn).rows, Vec::<usize>::new());
        assert_eq!(removed_in_snapshot(&f, &rows, &withdrawn).withdrawn_removed, vec![0]);
    }

    #[test]
    fn a_snapshot_row_at_a_removed_launch_home_is_dropped_and_a_missing_ledger_drops_nothing() {
        let f = ledger("snapshot-launch");
        let rows = [row("claude", "a", Some(H1)), row("claude", "b", Some(H2)), row("codex", "c", Some(H2))];
        assert!(removed_in_snapshot(&f, &rows, &[]).rows.is_empty(), "no ledger");
        record(&f, "claude", H2, 1).unwrap();
        assert_eq!(removed_in_snapshot(&f, &rows, &[]).rows, vec![1], "provider plus home: the codex row at that path stays");
    }
}
