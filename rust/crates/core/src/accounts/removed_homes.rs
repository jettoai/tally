//! The ledger of config homes the user removed in Tally. Discovery is read off the disk (a
//! `~/.claudeN` folder plus its Keychain login), and a removal only moves the folder to the Trash,
//! so anything that recreates the folder (a log write, a tool run with `CLAUDE_CONFIG_DIR`) would
//! bring the account straight back. This file is the persistent "the user removed this" fact:
//! the roster (roster.rs) and the add-account slot walk both ask it. Nothing lifts an entry: a
//! removed slot number is retired, and adding the account again takes a fresh number.
//!
//! Keyed by provider + home path, normalised here (`home_key`) so every caller spells one home one
//! way. An entry also remembers WHICH folder was meant (device + inode at record time): the entry
//! is written before the folder moves, so a refused Trash or a process that ended in between
//! leaves the original folder standing, and that one is not removed. Only a folder that left, or
//! one recreated as a different object, is. A ledger file that is missing, unreadable or corrupt reads as "nothing removed": the
//! failure mode of a bad file must be a removed account reappearing, never every account
//! disappearing. Writes are the other way round: a write that did not land is an error the caller
//! must act on (the removal does not go on to move the folder).
//!
//! Writes are one read-modify-write under an exclusive lock on a sibling lock file (the app and
//! the `tally` CLI both write), then a private temp file renamed over the ledger, so a reader
//! never sees half a file and a second writer never loses the first one's entry.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::os::unix::fs::MetadataExt;
use std::{fs, io, path::{Path, PathBuf}};
use unicode_normalization::UnicodeNormalization;

/// One folder as the filesystem knows it. A removed folder's inode stays with the copy in the
/// Trash, so a folder recreated at the same path is never this one.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
struct Identity {
    dev: u64,
    ino: u64,
}

/// The folder at `home` itself (a symlink counts as the link, which is what the Trash moves).
/// None when nothing is there.
fn identity_of(home: &str) -> Option<Identity> {
    let path = home.trim_end_matches('/');
    if path.is_empty() {
        return None;
    }
    fs::symlink_metadata(path).ok().map(|m| Identity { dev: m.dev(), ino: m.ino() })
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
struct Entry {
    provider: String,
    home: String,
    removed_ms: u64,
    /// The folder that stood at `home` when the removal was written down. Absent: any folder at
    /// `home` is a recreation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    identity: Option<Identity>,
}

#[derive(Serialize, Deserialize, Default)]
struct Ledger {
    removed: Vec<Entry>,
}

fn load(file: &Path) -> Ledger {
    fs::read(file).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default()
}

/// The parent resolved on disk, the last component as written, NFC, lower-cased. The removed
/// folder itself is gone (or recreated as something else) by the time it is asked about, so it is
/// never resolved; the case is folded because the Mac's default filesystem reaches one folder by
/// `.CODEX2` and `.codex2` alike, and the ledger must not tell the two apart (a retired slot
/// number would come back under the other spelling). The cost is that two folders differing only
/// in case, which only a case-sensitive volume allows, share one entry.
pub fn home_key(home: &str) -> String {
    let path = Path::new(home.trim_end_matches('/'));
    let key = match (path.parent(), path.file_name()) {
        (Some(parent), Some(name)) => {
            let parent = fs::canonicalize(parent).unwrap_or_else(|_| parent.to_path_buf());
            parent.join(name)
        }
        _ => path.to_path_buf(),
    };
    key.to_string_lossy().nfc().collect::<String>().to_lowercase()
}

/// One read of the ledger, asked about many homes (a scan asks about every account it found).
pub struct RemovedSet(HashMap<(String, String), Option<Identity>>);

impl RemovedSet {
    pub fn load(file: &Path) -> Self {
        Self(load(file).removed.into_iter().map(|e| ((e.provider, e.home), e.identity)).collect())
    }

    /// Removed unless the very folder the removal was written for still stands at `home`: the entry
    /// goes down before the folder moves, so a Trash that refused (or a process that ended between
    /// the two steps) leaves that folder in place, and hiding it would make the account vanish
    /// with nothing removed.
    pub fn contains(&self, provider: &str, home: &str) -> bool {
        match self.0.get(&(provider.to_string(), home_key(home))) {
            None => false,
            Some(None) => true,
            Some(Some(recorded)) => identity_of(home) != Some(*recorded),
        }
    }
}

/// Did the user remove this account's home?
pub fn is_removed(file: &Path, provider: &str, home: &str) -> bool {
    RemovedSet::load(file).contains(provider, home)
}

/// Did `record` add this home, or was it already on the ledger?
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Recorded {
    New,
    Existing,
}

/// The home is about to go to the Trash: write it down (a second record of the same home just
/// renews the time). An error means the entry is NOT on disk and the folder must stay where it is.
/// The answer says whether this call added the entry, which is what `unrecord` may take back.
pub fn record(file: &Path, provider: &str, home: &str, now_ms: u64) -> io::Result<Recorded> {
    let identity = identity_of(home);
    update(file, home, |ledger, key| {
        let before = ledger.removed.len();
        ledger.removed.retain(|e| !(e.provider == provider && e.home == key));
        let outcome = if ledger.removed.len() == before { Recorded::New } else { Recorded::Existing };
        ledger.removed.push(Entry { provider: provider.into(), home: key.into(), removed_ms: now_ms, identity });
        outcome
    })
}

/// Take back an entry this process's `record` just ADDED (`Recorded::New`), because the Trash then
/// refused: the folder is still there, so the account must not stay hidden. Never called for an
/// entry that was already there: that earlier removal stands.
pub fn unrecord(file: &Path, provider: &str, home: &str) -> io::Result<()> {
    update(file, home, |ledger, key| ledger.removed.retain(|e| !(e.provider == provider && e.home == key)))
}

fn update<T>(file: &Path, home: &str, change: impl FnOnce(&mut Ledger, &str) -> T) -> io::Result<T> {
    if let Some(dir) = file.parent() {
        fs::create_dir_all(dir)?;
    }
    let lock = fs::OpenOptions::new().create(true).write(true).truncate(false).open(file.with_extension("lock"))?;
    lock.lock()?;
    let mut ledger = load(file);
    let outcome = change(&mut ledger, &home_key(home));
    let tmp: PathBuf = file.with_extension(format!("tmp{}", std::process::id()));
    let written = fs::write(&tmp, serde_json::to_vec(&ledger).map_err(io::Error::other)?)
        .and_then(|()| fs::rename(&tmp, file));
    if written.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    written.map(|()| outcome)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ledger_file(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("tally-removed-homes-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        dir.join("removed-homes.json")
    }

    const H2: &str = "/Users/u/.claude2";
    const H3: &str = "/Users/u/.claude3";

    #[test]
    fn a_removed_home_stays_removed_when_its_folder_comes_back_and_after_a_restart() {
        let f = ledger_file("persist");
        record(&f, "claude", H2, 1).unwrap();
        // "restart": nothing but the file carries state; the folder existing again changes nothing.
        assert!(is_removed(&f, "claude", H2));
        assert!(is_removed(&f, "claude", "/Users/u/.claude2/"), "a trailing slash is the same home");
    }

    #[test]
    fn other_accounts_are_not_affected() {
        let f = ledger_file("others");
        record(&f, "claude", H2, 1).unwrap();
        assert!(!is_removed(&f, "claude", H3));
        assert!(!is_removed(&f, "codex", H2), "the key is provider plus home");
        assert!(!is_removed(&f, "claude", "/Users/u/.claude"));
    }

    #[test]
    fn a_missing_or_corrupt_ledger_reads_as_nothing_removed() {
        let f = ledger_file("bad");
        assert!(!is_removed(&f, "claude", H2), "missing file");
        fs::create_dir_all(f.parent().unwrap()).unwrap();
        for garbage in ["", "not json", "{\"removed\": 3}", "\u{0}\u{1}"] {
            fs::write(&f, garbage).unwrap();
            assert!(!is_removed(&f, "claude", H2), "corrupt: {garbage:?}");
        }
        // A corrupt file does not block the next removal from being written down.
        record(&f, "claude", H2, 5).unwrap();
        assert!(is_removed(&f, "claude", H2));
    }

    #[test]
    fn recording_twice_keeps_one_entry() {
        let f = ledger_file("twice");
        record(&f, "claude", H2, 1).unwrap();
        record(&f, "claude", H2, 2).unwrap();
        assert_eq!(load(&f).removed, vec![Entry { provider: "claude".into(), home: home_key(H2), removed_ms: 2, identity: None }]);
    }

    #[test]
    fn a_write_that_cannot_land_is_an_error_not_a_silent_miss() {
        let blocker = ledger_file("blocked");
        fs::create_dir_all(blocker.parent().unwrap()).unwrap();
        fs::write(&blocker, "x").unwrap();
        // The ledger's directory is a regular file: nothing can be created under it.
        let under_a_file = blocker.join("removed-homes.json");
        assert!(record(&under_a_file, "claude", H2, 1).is_err());
        assert!(!is_removed(&under_a_file, "claude", H2));
    }

    #[test]
    fn two_writers_at_once_lose_nothing() {
        let f = ledger_file("race");
        fs::create_dir_all(f.parent().unwrap()).unwrap();
        let writers: Vec<_> = (0..8)
            .map(|w| {
                let f = f.clone();
                std::thread::spawn(move || {
                    for i in 0..10 {
                        record(&f, "claude", &format!("/Users/u/.claude-w{w}-{i}"), 1).unwrap();
                    }
                })
            })
            .collect();
        for w in writers {
            w.join().unwrap();
        }
        assert_eq!(load(&f).removed.len(), 80, "every writer's entries survive the others' writes");
    }

    #[test]
    fn a_home_reached_through_a_symlinked_parent_is_the_same_home() {
        let f = ledger_file("symlink");
        let real = f.parent().unwrap().join("real");
        fs::create_dir_all(&real).unwrap();
        let alias = f.parent().unwrap().join("alias");
        std::os::unix::fs::symlink(&real, &alias).unwrap();
        record(&f, "claude", real.join(".claude2").to_str().unwrap(), 1).unwrap();
        assert!(is_removed(&f, "claude", alias.join(".claude2").to_str().unwrap()));
        assert!(!is_removed(&f, "claude", alias.join(".claude3").to_str().unwrap()));
    }

    #[test]
    fn taking_back_an_entry_leaves_the_others() {
        let f = ledger_file("unrecord");
        record(&f, "claude", H2, 1).unwrap();
        record(&f, "claude", H3, 2).unwrap();
        unrecord(&f, "claude", H2).unwrap();
        assert!(!is_removed(&f, "claude", H2) && is_removed(&f, "claude", H3));
    }

    #[test]
    fn record_says_whether_it_added_the_entry_so_only_a_new_one_is_taken_back() {
        let f = ledger_file("outcome");
        assert_eq!(record(&f, "claude", H2, 1).unwrap(), Recorded::New);
        // The same home removed again (folder recreated, removed again, Trash refused): the earlier
        // removal must survive the host's rollback, which it only runs for `New`.
        assert_eq!(record(&f, "claude", H2, 2).unwrap(), Recorded::Existing);
        assert!(is_removed(&f, "claude", H2));
        assert_eq!(record(&f, "claude", H3, 3).unwrap(), Recorded::New);
        unrecord(&f, "claude", H3).unwrap();
        assert!(is_removed(&f, "claude", H2) && !is_removed(&f, "claude", H3));
    }

    /// A real home folder under the test's own directory, plus the ledger beside it.
    fn real_home(name: &str) -> (PathBuf, PathBuf) {
        let f = ledger_file(name);
        let home = f.parent().unwrap().join(".claude2");
        fs::create_dir_all(&home).unwrap();
        (f, home)
    }

    #[test]
    fn a_removal_whose_trash_refused_and_whose_rollback_failed_leaves_the_account_visible() {
        let (f, home) = real_home("rollback-fails");
        let h = home.to_str().unwrap();
        record(&f, "claude", h, 1).unwrap();
        assert!(!is_removed(&f, "claude", h), "recorded, the folder has not moved: still an account");
        // The rollback cannot be written: the ledger's directory is read-only.
        let dir = f.parent().unwrap();
        let writable = fs::metadata(dir).unwrap().permissions();
        let mut read_only = writable.clone();
        std::os::unix::fs::PermissionsExt::set_mode(&mut read_only, 0o555);
        fs::set_permissions(dir, read_only).unwrap();
        let rolled_back = unrecord(&f, "claude", h);
        fs::set_permissions(dir, writable).unwrap();
        assert!(rolled_back.is_err(), "the fixture must make the rollback fail, or this proves nothing");
        assert!(!is_removed(&f, "claude", h), "the entry is still on disk, and the folder still stands");
    }

    #[test]
    fn a_process_that_ended_between_the_record_and_the_move_leaves_the_account_visible() {
        let (f, home) = real_home("ended");
        record(&f, "claude", home.to_str().unwrap(), 1).unwrap();
        // "Restart": nothing but the file carries state; the folder was never moved.
        assert!(!is_removed(&f, "claude", home.to_str().unwrap()));
        assert!(!is_removed(&f, "claude", &format!("{}/", home.to_str().unwrap())));
    }

    #[test]
    fn a_folder_recreated_as_a_new_object_stays_removed() {
        let (f, home) = real_home("recreated");
        let h = home.to_str().unwrap();
        record(&f, "claude", h, 1).unwrap();
        // The Trash keeps the old folder alive (same inode) elsewhere, so the new one cannot share it.
        fs::rename(&home, home.with_file_name(".claude2-in-trash")).unwrap();
        assert!(is_removed(&f, "claude", h), "the folder left");
        fs::create_dir_all(&home).unwrap();
        assert!(is_removed(&f, "claude", h), "something else made a folder at the same path");
    }

    #[test]
    fn a_normal_removal_hides_the_account() {
        let (f, home) = real_home("normal");
        let h = home.to_str().unwrap();
        assert!(!is_removed(&f, "claude", h), "nothing recorded yet");
        record(&f, "claude", h, 1).unwrap();
        fs::rename(&home, home.with_file_name(".claude2-in-trash")).unwrap();
        assert!(is_removed(&f, "claude", h));
        assert!(!is_removed(&f, "codex", h), "the key is still provider plus home");
    }

    #[test]
    fn a_ledger_entry_without_an_identity_removes_whatever_stands_at_the_home() {
        let (f, home) = real_home("no-identity");
        fs::write(&f, format!(r#"{{"removed":[{{"provider":"claude","home":{:?},"removed_ms":1}}]}}"#, home_key(home.to_str().unwrap()))).unwrap();
        assert!(is_removed(&f, "claude", home.to_str().unwrap()), "an entry from before identities hides the folder, as before");
    }

    #[test]
    fn a_home_spelled_in_another_case_is_the_same_home() {
        let f = ledger_file("case");
        record(&f, "codex", "/Users/u/.CODEX2", 1).unwrap();
        assert!(is_removed(&f, "codex", "/Users/u/.codex2"), "the retired slot must not come back under another spelling");
        assert!(is_removed(&f, "codex", "/Users/u/.Codex2/"));
        assert!(!is_removed(&f, "codex", "/Users/u/.codex3"));
        assert!(!is_removed(&f, "claude", "/Users/u/.codex2"), "other providers stay apart");
    }
}
