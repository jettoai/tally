//! When a login the add flow just finished has become an account Tally holds, and which accounts a
//! discovery pass shows for the first time.
//!
//! "The login command returned" and "discovery listed the home" are two facts, and success is
//! only the second one: a CLI that exits 0 without writing a credential, or a discovery pass that
//! lost a race, must leave the row on "checking" rather than say the account was added. The host
//! hands in what it holds (adopted accounts with their resolved homes) and acts on the answer.

use super::rows::Listed;

/// One account the store has adopted, with the home it resolves to on disk.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Adopted {
    pub id: String,
    pub provider: String,
    pub path_key: Option<String>,
    pub signed_out: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Landing {
    /// The login is not in the roster (yet): the row stays on "checking", nothing is announced and
    /// nothing is read.
    Checking,
    /// The home holds another home's login: the existing account and its pin are untouched.
    Duplicate,
    /// The target home is adopted as a signed-in account `id`; read that one account now.
    Adopted { id: String },
}

/// A duplicate wins even when a watcher adopted the home first: it is a verdict about the login,
/// the roster only says whether the home is known.
pub fn landing(provider: &str, target_key: &str, roster: &[Adopted], duplicate: bool) -> Landing {
    if duplicate {
        return Landing::Duplicate;
    }
    roster
        .iter()
        .find(|a| !a.signed_out && a.provider == provider && a.path_key.as_deref() == Some(target_key))
        .map_or(Landing::Checking, |a| Landing::Adopted { id: a.id.clone() })
}

/// Accounts a pass lists signed in that the previous pass did not list at all. A first sighting
/// is not a sign-in transition (that one needs a dormant row before it), so without this the new
/// row waited for a whole refresh round.
pub fn first_reads(before: &[Listed], after: &[Listed]) -> Vec<String> {
    after
        .iter()
        .filter(|a| !a.signed_out && !before.iter().any(|b| b.id == a.id))
        .map(|a| a.id.clone())
        .collect()
}

/// What the Settings list of one provider shows in a slot. `id` is the account id the slot's
/// account has or will have, so the add in flight and the account it becomes are one row identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Slot {
    pub id: String,
    pub pending: bool,
}

/// The id an account added in `home_name` gets (the discovery rule: provider, colon, folder name).
pub fn account_id(provider: &str, home_name: &str) -> String {
    format!("{provider}:{home_name}")
}

/// The rows of one provider's list: every account in its order, then the add in flight standing at
/// the end under its future account id, until that account is listed. Once it is, the account's
/// own row is the only one: no second row, and the id never leaves the list in between.
pub fn settings_slots(accounts: &[String], pending: Option<&str>) -> Vec<Slot> {
    let mut slots: Vec<Slot> = accounts.iter().map(|id| Slot { id: id.clone(), pending: false }).collect();
    if let Some(id) = pending.filter(|id| !accounts.iter().any(|a| a == id)) {
        slots.push(Slot { id: id.to_string(), pending: true });
    }
    slots
}

#[cfg(test)]
mod tests {
    use super::*;

    fn a(id: &str, key: &str, signed_out: bool) -> Adopted {
        Adopted { id: id.into(), provider: "claude".into(), path_key: Some(key.into()), signed_out }
    }

    fn l(id: &str, signed_out: bool) -> Listed {
        Listed { id: id.into(), signed_out }
    }

    #[test]
    fn a_login_that_returned_but_is_not_in_the_roster_stays_checking() {
        let roster = [a("claude:.claude", "/h/.claude", false)];
        assert_eq!(landing("claude", "/h/.claude4", &roster, false), Landing::Checking);
        assert_eq!(landing("claude", "/h/.claude4", &[], false), Landing::Checking);
    }

    #[test]
    fn the_target_home_in_the_roster_is_adopted_by_provider_and_resolved_home() {
        let roster = [a("claude:.claude", "/h/.claude", false), a("claude:.claude4", "/h/.claude4", false)];
        assert_eq!(landing("claude", "/h/.claude4", &roster, false),
                   Landing::Adopted { id: "claude:.claude4".into() });
        // Same directory name under another provider is another account.
        assert_eq!(landing("codex", "/h/.claude4", &roster, false), Landing::Checking);
    }

    #[test]
    fn a_signed_out_row_for_the_home_is_not_an_adoption() {
        assert_eq!(landing("claude", "/h/.claude4", &[a("claude:.claude4", "/h/.claude4", true)], false),
                   Landing::Checking);
    }

    #[test]
    fn a_home_without_a_resolved_path_never_matches() {
        let roster = [Adopted { id: "x".into(), provider: "claude".into(), path_key: None, signed_out: false }];
        assert_eq!(landing("claude", "/h/.claude4", &roster, false), Landing::Checking);
    }

    #[test]
    fn a_duplicate_verdict_wins_over_a_watcher_that_adopted_the_home_first() {
        let roster = [a("claude:.claude4", "/h/.claude4", false)];
        assert_eq!(landing("claude", "/h/.claude4", &roster, true), Landing::Duplicate);
        assert_eq!(landing("claude", "/h/.claude4", &[], true), Landing::Duplicate);
    }


    fn ids(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn the_add_in_flight_stands_at_the_end_under_the_id_its_account_will_have() {
        let id = account_id("claude", ".claude4");
        assert_eq!(id, "claude:.claude4");
        let slots = settings_slots(&ids(&["claude:.claude"]), Some(&id));
        assert_eq!(slots, [Slot { id: "claude:.claude".into(), pending: false },
                           Slot { id: id.clone(), pending: true }]);
    }

    #[test]
    fn once_the_account_is_listed_it_is_the_only_row_and_keeps_the_same_id() {
        let id = account_id("claude", ".claude4");
        let before = settings_slots(&ids(&["claude:.claude"]), Some(&id));
        let after = settings_slots(&ids(&["claude:.claude", "claude:.claude4"]), Some(&id));
        assert_eq!(after.len(), 2, "no second row for one account");
        assert!(after.iter().all(|s| !s.pending));
        assert_eq!(before.last().map(|s| &s.id), after.last().map(|s| &s.id),
                   "the slot's id is unchanged across the adoption");
    }

    #[test]
    fn no_add_in_flight_means_only_accounts() {
        assert_eq!(settings_slots(&ids(&["a"]), None), [Slot { id: "a".into(), pending: false }]);
        assert!(settings_slots(&[], None).is_empty());
    }

    #[test]
    fn only_a_signed_in_account_the_last_pass_did_not_list_is_a_first_read() {
        let before = [l("a", false), l("b", true)];
        let after = [l("a", false), l("b", false), l("c", false), l("d", true)];
        // b was listed (dormant) before: that is the sign-in transition's job, not a first read.
        assert_eq!(first_reads(&before, &after), ["c"]);
        assert!(first_reads(&after, &after).is_empty());
        assert!(first_reads(&[], &[]).is_empty());
    }
}
