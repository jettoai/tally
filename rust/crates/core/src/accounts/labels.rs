//! Nickname archive. Removing an account in Tally moves its config home to the Trash and forgets
//! the account, which used to delete the nickname with it; found again at the same path (restored
//! from the Trash, signed in anew into the same folder) the account came back as "Claude 2".
//!
//! The archive is keyed by provider and absolute config home, not by account id: an id is the
//! folder's last path component, so two homes with one tail name would otherwise share a nickname.
//! A nickname the user cleared on purpose is never archived, and an entry is consumed the moment it
//! is applied or made moot, so nothing is resurrected later.
use std::collections::HashMap;

/// The archive's key for one config home. A trailing slash is not a different home.
pub fn archive_key(provider_id: &str, home: &str) -> String {
    format!("{provider_id}\u{1f}{}", home.trim_end_matches('/'))
}

/// A label that says something: not blank, and not the provider's own default name (the user typed
/// the default back, which `AccountIdentity.nickname` already reads as "no nickname").
fn meaningful<'a>(label: Option<&'a str>, default_label: &str) -> Option<&'a str> {
    label.map(str::trim).filter(|l| !l.is_empty() && *l != default_label.trim())
}

/// The archive after the user removed this account: its nickname is parked under the home. No
/// meaningful nickname parks nothing and drops any older entry for the home, so a name that was
/// cleared since cannot come back.
pub fn archive_on_removal(
    archive: &HashMap<String, String>,
    provider_id: &str,
    home: &str,
    label: Option<&str>,
    default_label: &str,
) -> HashMap<String, String> {
    let mut next = archive.clone();
    let key = archive_key(provider_id, home);
    match meaningful(label, default_label) {
        Some(label) => {
            next.insert(key, label.to_string());
        }
        None => {
            next.remove(&key);
        }
    }
    next
}

#[derive(Debug, PartialEq, Eq)]
pub struct Restore {
    /// The nickname to apply, when the account has none and the archive holds one for its home.
    pub label: Option<String>,
    pub archive: HashMap<String, String>,
}

/// An account at `home` was discovered carrying `current` as its nickname. A nickname already
/// there wins, and the archive entry is dropped since it is older than what the user has now.
pub fn restore_on_discovery(
    archive: &HashMap<String, String>,
    provider_id: &str,
    home: &str,
    current: Option<&str>,
) -> Restore {
    let key = archive_key(provider_id, home);
    let Some(parked) = archive.get(&key) else {
        return Restore { label: None, archive: archive.clone() };
    };
    let mut next = archive.clone();
    next.remove(&key);
    let has_current = current.map(str::trim).is_some_and(|c| !c.is_empty());
    Restore { label: (!has_current).then(|| parked.clone()), archive: next }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOME: &str = "/Users/a/.claude2";

    fn parked(label: &str) -> HashMap<String, String> {
        archive_on_removal(&HashMap::new(), "claude", HOME, Some(label), "Claude 2")
    }

    #[test]
    fn a_removed_accounts_nickname_comes_back_at_the_same_path() {
        let archive = parked("Work");
        let back = restore_on_discovery(&archive, "claude", HOME, None);
        assert_eq!(back.label.as_deref(), Some("Work"));
        assert!(back.archive.is_empty(), "applied once, then gone");
    }

    #[test]
    fn it_is_keyed_by_path_not_by_the_folder_name() {
        let archive = parked("Work");
        // Same tail name, another directory: a stranger, not the account that was removed.
        let other = restore_on_discovery(&archive, "claude", "/Volumes/x/.claude2", None);
        assert_eq!(other.label, None);
        assert_eq!(other.archive, archive);
        // Same path under another provider is not it either.
        assert_eq!(restore_on_discovery(&archive, "codex", HOME, None).label, None);
        // A trailing slash is the same home.
        let slash = restore_on_discovery(&archive, "claude", "/Users/a/.claude2/", None);
        assert_eq!(slash.label.as_deref(), Some("Work"));
    }

    #[test]
    fn a_nickname_cleared_on_purpose_is_not_parked_and_not_revived() {
        for cleared in [None, Some(""), Some("   "), Some("Claude 2"), Some(" Claude 2 ")] {
            let archive = archive_on_removal(&parked("Old"), "claude", HOME, cleared, "Claude 2");
            assert!(archive.is_empty(), "{cleared:?} must drop the older entry too");
            assert_eq!(restore_on_discovery(&archive, "claude", HOME, None).label, None);
        }
    }

    #[test]
    fn a_nickname_already_on_the_account_is_not_overwritten_and_retires_the_entry() {
        let archive = parked("Work");
        let found = restore_on_discovery(&archive, "claude", HOME, Some("Mine"));
        assert_eq!(found.label, None);
        assert!(found.archive.is_empty(), "stale entry must not wait for a later clear");
        // A blank nickname counts as none.
        let blank = restore_on_discovery(&archive, "claude", HOME, Some("  "));
        assert_eq!(blank.label.as_deref(), Some("Work"));
    }

    #[test]
    fn restore_once_then_cleared_stays_cleared() {
        let archive = parked("Work");
        let first = restore_on_discovery(&archive, "claude", HOME, None);
        assert_eq!(first.label.as_deref(), Some("Work"));
        // The user clears it; the account is found again on the next pass.
        let second = restore_on_discovery(&first.archive, "claude", HOME, None);
        assert_eq!(second.label, None);
    }
}
