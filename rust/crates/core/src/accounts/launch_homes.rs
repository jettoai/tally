//! Which accounts may be launched from their config home, and which homes are one Claude login
//! seen twice. The single place both publishers ask (a targeted read of one renewed account and
//! the full refresh), so the two cannot answer differently about the same facts.
//!
//! The host passes facts it already holds (a home that discovery calls live, who the state file
//! says is signed in, who a login was meant for) and publishes the answer. Identities are
//! compared here and never leave: the answer carries account ids and homes only.

use super::login_claim::{same_email, standing, Identity, Standing};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug)]
pub struct HomeFacts {
    pub id: String,
    pub claude: bool,
    /// The provider and the account are both switched on.
    pub enabled: bool,
    /// The home a launch may use; none for a signed-out account or one without a home.
    pub home: Option<String>,
    /// What the home resolves to on disk, so two spellings of one directory are one home.
    pub path_key: Option<String>,
    /// The login's account uuid; none or empty matches nothing.
    pub uuid: Option<String>,
    pub remembered_email: Option<String>,
    pub current_email: Option<String>,
    /// Who the home was meant for while a login is open; none when no login is.
    pub claim: Option<Identity>,
}

impl HomeFacts {
    /// The home says it is somebody else than it was meant for: positive evidence only.
    fn displaced(&self) -> bool {
        let Some(claim) = &self.claim else { return false };
        let now = Identity { uuid: self.uuid.clone(), email: self.current_email.clone() };
        self.claude && standing(claim, &now) == Standing::Displaced
    }

    fn identity_unchanged(&self) -> bool {
        same_email(&self.remembered_email, &self.current_email) == Some(true)
    }

    fn path(&self) -> Option<&str> {
        self.path_key.as_deref().or(self.home.as_deref())
    }
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct LaunchHomes {
    /// account id, home: the accounts a launch may use.
    pub homes: Vec<(String, String)>,
    /// duplicate account id, kept account id: homes signed into another home's login.
    pub duplicates: Vec<(String, String)>,
}

pub fn resolve(facts: &[HomeFacts]) -> LaunchHomes {
    // A displaced login belongs to the directory, so an alias of a blocked home is blocked with it.
    let blocked_paths: BTreeSet<&str> = facts
        .iter()
        .filter(|f| f.displaced())
        .filter_map(HomeFacts::path)
        .collect();
    let eligible = |f: &HomeFacts| {
        f.enabled && f.home.is_some() && f.path().is_some_and(|p| !blocked_paths.contains(p))
    };

    let mut groups: BTreeMap<&str, Vec<&HomeFacts>> = BTreeMap::new();
    for f in facts.iter().filter(|f| {
        f.claude && f.enabled && f.home.is_some() && f.uuid.as_deref().is_some_and(|u| !u.is_empty())
    }) {
        groups.entry(f.uuid.as_deref().unwrap_or_default()).or_default().push(f);
    }
    let mut duplicates: BTreeMap<String, String> = BTreeMap::new();
    for members in groups.values() {
        let paths: BTreeSet<&str> = members.iter().filter_map(|f| f.path()).collect();
        if paths.len() < 2 {
            continue;
        }
        let mut candidates: Vec<&HomeFacts> = members.iter().copied().filter(|f| eligible(f)).collect();
        candidates.sort_by(|a, b| a.id.cmp(&b.id));
        let unchanged: Vec<&HomeFacts> = candidates.iter().copied().filter(|f| f.identity_unchanged()).collect();
        let unchanged_paths: BTreeSet<&str> = unchanged.iter().filter_map(|f| f.path()).collect();
        // Several equally good keepers: the first by id keeps the answer stable whatever order
        // discovery or polling ran in.
        let keeper = if unchanged_paths.len() == 1 { unchanged.first().copied() } else { candidates.first().copied() };
        let Some(keeper) = keeper else { continue };
        for f in members.iter().filter(|f| f.path() != keeper.path()) {
            duplicates.insert(f.id.clone(), keeper.id.clone());
        }
    }

    let homes = facts
        .iter()
        .filter(|f| eligible(f) && !duplicates.contains_key(&f.id))
        .filter_map(|f| f.home.clone().map(|h| (f.id.clone(), h)))
        .collect::<BTreeMap<_, _>>()
        .into_iter()
        .collect();
    LaunchHomes { homes, duplicates: duplicates.into_iter().collect() }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn f(id: &str, home: &str, uuid: Option<&str>) -> HomeFacts {
        HomeFacts {
            id: id.into(),
            claude: true,
            enabled: true,
            home: Some(home.into()),
            path_key: Some(home.into()),
            uuid: uuid.map(Into::into),
            remembered_email: None,
            current_email: None,
            claim: None,
        }
    }
    /// The home was meant for `uuid` (what `f` was given is who it says it is now).
    fn meant_for(mut x: HomeFacts, uuid: &str) -> HomeFacts {
        x.claim = Some(Identity { uuid: Some(uuid.into()), email: None });
        x
    }
    fn ids(r: &LaunchHomes) -> Vec<&str> {
        r.homes.iter().map(|(i, _)| i.as_str()).collect()
    }

    #[test]
    fn plain_live_accounts_are_launchable() {
        let r = resolve(&[f("A", "/a", Some("x")), f("B", "/b", Some("y"))]);
        assert_eq!(ids(&r), ["A", "B"]);
        assert!(r.duplicates.is_empty());
    }

    #[test]
    fn only_a_displaced_home_is_refused() {
        // Positive evidence refuses: the home says x, the login was meant for z.
        assert!(resolve(&[meant_for(f("A", "/a", Some("x")), "z")]).homes.is_empty());
        // The home is still who it was meant for, or says nothing comparable: launchable.
        assert_eq!(ids(&resolve(&[meant_for(f("A", "/a", Some("x")), "x")])), ["A"]);
        assert_eq!(ids(&resolve(&[meant_for(f("A", "/a", None), "z")])), ["A"]);
        let mut by_email = f("A", "/a", None);
        by_email.current_email = Some("Other@x.test".into());
        by_email.claim = Some(Identity { uuid: None, email: Some("a@x.test".into()) });
        assert!(resolve(&[by_email.clone()]).homes.is_empty());
        by_email.current_email = Some("A@X.test".into());
        assert_eq!(ids(&resolve(&[by_email])), ["A"]);
    }

    #[test]
    fn a_blocked_alias_takes_the_whole_directory_with_it() {
        let a = meant_for(f("A", "/a", Some("x")), "z");
        let alias = f("A2", "/a", Some("x"));
        assert!(resolve(&[a, alias]).homes.is_empty());
    }

    #[test]
    fn a_disabled_or_signed_out_account_is_not_launchable() {
        let mut off = f("A", "/a", None);
        off.enabled = false;
        let mut out = f("B", "/b", None);
        out.home = None;
        assert!(resolve(&[off, out]).homes.is_empty());
    }

    #[test]
    fn a_disabled_partner_is_not_a_peer() {
        let a = f("A", "/a", Some("x"));
        let mut b = f("B", "/b", Some("x"));
        b.enabled = false;
        let r = resolve(&[a, b]);
        assert_eq!(ids(&r), ["A"]);
        assert!(r.duplicates.is_empty());
    }

    #[test]
    fn a_signed_out_partner_is_not_a_peer() {
        let a = f("A", "/a", Some("x"));
        let mut b = f("B", "/b", Some("x"));
        b.home = None;
        assert_eq!(ids(&resolve(&[a, b])), ["A"]);
    }

    #[test]
    fn without_any_memory_the_first_id_keeps_the_login() {
        let r = resolve(&[f("B", "/b", Some("x")), f("A", "/a", Some("x"))]);
        assert_eq!(ids(&r), ["A"]);
        assert_eq!(r.duplicates, [("B".to_string(), "A".to_string())]);
    }

    #[test]
    fn the_home_whose_identity_did_not_change_keeps_the_login() {
        let mut am = f("AM", "/am", Some("u"));
        am.remembered_email = Some("am@x".into());
        am.current_email = Some("gm@x".into());
        let mut gm = f("GM", "/gm", Some("u"));
        gm.remembered_email = Some("gm@x".into());
        gm.current_email = Some("gm@x".into());
        let r = resolve(&[am, gm]);
        assert_eq!(r.duplicates, [("AM".to_string(), "GM".to_string())]);
        assert_eq!(ids(&r), ["GM"]);
    }

    #[test]
    fn canonical_owner_keeps_the_login_until_a_tie() {
        let mut a = f("A", "/a", Some("u"));
        let mut b = f("B", "/b", Some("u"));
        b.remembered_email = Some("josé@x".into());
        b.current_email = Some("Jose\u{301}@x".into());
        a.current_email = b.current_email.clone();
        assert_eq!(ids(&resolve(&[a.clone(), b.clone()])), ["B"]);
        a.remembered_email = a.current_email.clone();
        assert_eq!(ids(&resolve(&[b, a])), ["A"]);
    }

    #[test]
    fn a_wrong_login_never_keeps_the_login_even_when_its_partner_has_no_memory() {
        // A was re-signed into B's account and is blocked; B has nothing remembered. Sorting by id
        // alone would hand the keeper seat to A and leave B unlaunchable.
        let a = meant_for(f("A", "/a", Some("x")), "z");
        let b = f("B", "/b", Some("x"));
        let r = resolve(&[a, b]);
        assert_eq!(ids(&r), ["B"]);
        assert_eq!(r.duplicates, [("A".to_string(), "B".to_string())]);
    }

    #[test]
    fn a_group_with_no_eligible_home_publishes_nothing() {
        let a = meant_for(f("A", "/a", Some("x")), "z");
        let b = meant_for(f("B", "/b", Some("x")), "w");
        let r = resolve(&[a, b]);
        assert!(r.homes.is_empty() && r.duplicates.is_empty());
    }

    #[test]
    fn missing_or_empty_uuid_matches_nothing() {
        for (x, y) in [(None, Some("x")), (Some(""), Some("")), (None, None)] {
            let r = resolve(&[f("A", "/a", x), f("B", "/b", y)]);
            assert_eq!(ids(&r), ["A", "B"]);
            assert!(r.duplicates.is_empty());
        }
    }

    #[test]
    fn one_directory_under_two_ids_is_not_two_subscriptions() {
        let r = resolve(&[f("A", "/a", Some("x")), f("A2", "/a", Some("x"))]);
        assert_eq!(ids(&r), ["A", "A2"]);
        assert!(r.duplicates.is_empty());
    }

    #[test]
    fn another_provider_never_joins_a_claude_group() {
        let a = f("A", "/a", Some("x"));
        let mut c = f("C", "/c", Some("x"));
        c.claude = false;
        assert_eq!(ids(&resolve(&[a, c])), ["A", "C"]);
    }
}
