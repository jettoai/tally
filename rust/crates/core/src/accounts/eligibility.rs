//! Whether an account may be launched on and, when it may not, WHY: the one answer the app writes
//! into the files the `tally` CLI reads and the CLI reads back, so both sides name a refusal the
//! same way. The host establishes the facts; this decides, resolves a typed name against the whole
//! roster before it judges eligibility, and says whether the two files a reader holds belong to the
//! same write.
//!
//! Pure and I/O free. Time and files are the host's.

use crate::tokenstats::swift_str::key;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Eligibility {
    Eligible,
    /// Inside its removal grace period or being moved to the Trash.
    Removing,
    /// The user switched the account (or its provider) off.
    Disabled,
    /// The provider's own read said the login is gone.
    SignedOut,
    /// Signed in, but the plan is none: it has no quota and nothing to launch on.
    NoSubscription,
    /// Not enough evidence either way (not read yet, a claim moved the home). Never a launch target
    /// and never reported as one of the four reasons above.
    Unknown,
}

impl Eligibility {
    /// The word published in the snapshot.
    pub fn name(self) -> &'static str {
        match self {
            Eligibility::Eligible => "eligible",
            Eligibility::Removing => "removing",
            Eligibility::Disabled => "disabled",
            Eligibility::SignedOut => "signedOut",
            Eligibility::NoSubscription => "noSubscription",
            Eligibility::Unknown => "unknown",
        }
    }

    /// A published word back. A word this build does not know is `Unknown`, not `Eligible`: a newer
    /// writer's reason must not read as permission.
    pub fn parse(word: &str) -> Eligibility {
        match word {
            "eligible" => Eligibility::Eligible,
            "removing" => Eligibility::Removing,
            "disabled" => Eligibility::Disabled,
            "signedOut" => Eligibility::SignedOut,
            "noSubscription" => Eligibility::NoSubscription,
            _ => Eligibility::Unknown,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Facts {
    pub removing: bool,
    pub disabled: bool,
    /// The provider's usage read said "not logged in", or the home is dormant (credential gone).
    pub signed_out: bool,
    pub no_subscription: bool,
    /// The app holds a launchable home for it right now.
    pub launchable: bool,
}

/// Highest priority first. Disabled outranks signed out: an account that was signed out and then
/// switched off reads as off, and turning it back on still needs the login (the signed-out fact is
/// kept by the host, not dropped here).
pub fn classify(f: Facts) -> Eligibility {
    if f.removing {
        Eligibility::Removing
    } else if f.disabled {
        Eligibility::Disabled
    } else if f.signed_out {
        Eligibility::SignedOut
    } else if f.no_subscription {
        Eligibility::NoSubscription
    } else if f.launchable {
        Eligibility::Eligible
    } else {
        Eligibility::Unknown
    }
}

/// One account of one provider as the roster lists it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub id: String,
    pub label: String,
    /// The config directory's last path component.
    pub dir: String,
    pub eligibility: Eligibility,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Resolution {
    /// Exactly one launchable account answers to the name.
    One(String),
    /// Exactly one account answers to it exactly, and it cannot be launched: it belongs to that
    /// account, so the reason is that account's, not a sibling's.
    Refused { id: String, reason: Eligibility },
    /// Several answer: never acted on. Roster order.
    Several(Vec<String>),
    NoMatch,
}

/// A name as Swift compares it: lowercased, then equal under canonical equivalence (a folder name
/// macOS hands back decomposed and the same name typed composed are one name).
fn norm(s: &str) -> String {
    key(&s.to_lowercase())
}

/// A hand-typed name against the WHOLE roster of one provider. Exact hits (a nickname or a directory
/// name, case-insensitively, canonically equivalent) are judged before eligibility, so a nickname that equals another
/// account's directory name is a collision whichever of the two is launchable. Only when nothing hit
/// exactly does a substring match, and only among launchable accounts: a fragment is a convenience,
/// not a way to name a disabled account.
pub fn resolve_name(query: &str, roster: &[Entry]) -> Resolution {
    let q = norm(query);
    let is_exact = |e: &Entry| norm(&e.label) == q || norm(&e.dir) == q;
    let is_hit = |e: &Entry| {
        e.eligibility == Eligibility::Eligible && (norm(&e.label).contains(&q) || norm(&e.dir).contains(&q))
    };
    let exact: Vec<&Entry> = roster.iter().filter(|e| is_exact(e)).collect();
    if exact.len() == 1 {
        let e = exact[0];
        return if e.eligibility == Eligibility::Eligible {
            Resolution::One(e.id.clone())
        } else {
            Resolution::Refused { id: e.id.clone(), reason: e.eligibility }
        };
    }
    if exact.len() > 1 {
        // The candidates are the exact hits plus whatever else a substring would have offered.
        let ids = roster.iter().filter(|e| is_exact(e) || is_hit(e)).map(|e| e.id.clone()).collect();
        return Resolution::Several(ids);
    }
    let mut hits: Vec<String> = roster.iter().filter(|e| is_hit(e)).map(|e| e.id.clone()).collect();
    match hits.len() {
        0 => Resolution::NoMatch,
        1 => Resolution::One(hits.remove(0)),
        _ => Resolution::Several(hits),
    }
}

/// An account the app has taken out of the launchable set and says so by name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Revoked {
    pub id: String,
    pub home: Option<String>,
    pub reason: Eligibility,
}

fn same_home(a: &str, b: &str) -> bool {
    a.trim_end_matches('/') == b.trim_end_matches('/')
}

/// The revocation that applies to a launch target. An id that is on the list answers alone: the
/// target is that account, whoever shares its folder. Otherwise by the home the launch would use,
/// because an explicit path, the default home and a policy's denormalized home carry no id; there a
/// folder that still has an open account (`open_homes`) is let through unless one of its accounts is being
/// removed (always refused), and among the withdrawn
/// ones on it the strongest reason wins (removal, then switch-off), not the first listed.
pub fn find_revoked<'a>(
    id: Option<&str>,
    home: Option<&str>,
    open_homes: &[String],
    list: &'a [Revoked],
) -> Option<&'a Revoked> {
    if let Some(r) = id.and_then(|i| list.iter().find(|r| r.id == i)) {
        return Some(r);
    }
    let h = home?;
    // A folder that is being removed is about to be moved to the Trash: no open account beside the
    // one being removed makes it a place to launch.
    if let Some(r) = list.iter().find(|r| {
        r.reason == Eligibility::Removing && r.home.as_deref().is_some_and(|rh| same_home(h, rh))
    }) {
        return Some(r);
    }
    if open_homes.iter().any(|o| same_home(h, o)) {
        return None;
    }
    let strength = |r: &&Revoked| match r.reason {
        Eligibility::Removing => 0,
        Eligibility::Disabled => 1,
        _ => 2,
    };
    list.iter().filter(|r| r.home.as_deref().is_some_and(|rh| same_home(h, rh))).min_by_key(strength)
}

/// The number a launch of the app starts both files' revision from: the larger of the two numbers
/// the files already carry, so a restart that changes no setting leaves them equal, and the clock
/// only when neither file has one.
pub fn revision_seed(snapshot: Option<u64>, state: Option<u64>, clock_ms: u64) -> u64 {
    match (snapshot, state) {
        (None, None) => clock_ms,
        (a, b) => a.unwrap_or(0).max(b.unwrap_or(0)),
    }
}

/// Whether the policy file the app just read is behind the number it starts from (the last run died
/// between its two writes) and so has to be written once now. A file with no number is an older
/// writer's and is left alone.
pub fn state_needs_catch_up(state: Option<u64>, seed: u64) -> bool {
    state.is_some_and(|s| s < seed)
}

/// Whether the snapshot and the policy file a reader holds come from the same write. A file from an
/// app that predates the revision carries none and agrees with anything (the schema only gains
/// fields); two present revisions must be equal.
pub fn revisions_agree(snapshot: Option<u64>, state: Option<u64>) -> bool {
    match (snapshot, state) {
        (Some(a), Some(b)) => a == b,
        _ => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn facts() -> Facts {
        Facts { removing: false, disabled: false, signed_out: false, no_subscription: false, launchable: true }
    }
    fn entry(id: &str, label: &str, dir: &str, e: Eligibility) -> Entry {
        Entry { id: id.into(), label: label.into(), dir: dir.into(), eligibility: e }
    }

    #[test]
    fn each_fact_gives_its_own_reason_and_the_priority_is_removing_disabled_signed_out_no_plan() {
        assert_eq!(classify(facts()), Eligibility::Eligible);
        assert_eq!(classify(Facts { launchable: false, ..facts() }), Eligibility::Unknown, "no evidence");
        assert_eq!(classify(Facts { no_subscription: true, launchable: false, ..facts() }), Eligibility::NoSubscription);
        assert_eq!(classify(Facts { signed_out: true, no_subscription: true, ..facts() }), Eligibility::SignedOut);
        assert_eq!(classify(Facts { disabled: true, signed_out: true, ..facts() }), Eligibility::Disabled);
        assert_eq!(classify(Facts { removing: true, disabled: true, ..facts() }), Eligibility::Removing);
    }

    #[test]
    fn a_published_word_round_trips_and_a_strange_one_is_not_permission() {
        for e in [Eligibility::Eligible, Eligibility::Removing, Eligibility::Disabled,
                  Eligibility::SignedOut, Eligibility::NoSubscription, Eligibility::Unknown] {
            assert_eq!(Eligibility::parse(e.name()), e);
        }
        assert_eq!(Eligibility::parse("paused-by-a-newer-app"), Eligibility::Unknown);
    }

    #[test]
    fn a_unique_exact_hit_that_cannot_launch_answers_with_its_own_reason() {
        let roster = [
            entry("claude:.claude", "Claude", ".claude", Eligibility::Eligible),
            entry("claude:.claude2", "Claude 2", ".claude2", Eligibility::Disabled),
        ];
        assert_eq!(resolve_name(".claude2", &roster),
                   Resolution::Refused { id: "claude:.claude2".into(), reason: Eligibility::Disabled });
        assert_eq!(resolve_name("claude 2", &roster),
                   Resolution::Refused { id: "claude:.claude2".into(), reason: Eligibility::Disabled },
                   "it does not fall through to the sibling whose label merely contains the word");
        assert_eq!(resolve_name("Claude", &roster), Resolution::One("claude:.claude".into()));
    }

    #[test]
    fn a_nickname_equal_to_another_accounts_directory_is_two_candidates_and_a_refusal() {
        // A is disabled and nicknamed ".claude3"; B is launchable and lives in ".claude3".
        let roster = [
            entry("claude:.claude2", ".claude3", ".claude2", Eligibility::Disabled),
            entry("claude:.claude3", "Work", ".claude3", Eligibility::Eligible),
        ];
        assert_eq!(resolve_name(".claude3", &roster),
                   Resolution::Several(vec!["claude:.claude2".into(), "claude:.claude3".into()]),
                   "the launchable one must not win just because the other cannot launch");
    }

    #[test]
    fn a_fragment_only_names_launchable_accounts() {
        let roster = [
            entry("claude:.claude2", "Claude 2", ".claude2", Eligibility::Disabled),
            entry("claude:.claude3", "Claude 3", ".claude3", Eligibility::Eligible),
        ];
        assert_eq!(resolve_name("claude", &roster), Resolution::One("claude:.claude3".into()));
        assert_eq!(resolve_name("2", &roster), Resolution::NoMatch);
        assert_eq!(resolve_name("zzz", &roster), Resolution::NoMatch);
    }

    #[test]
    fn several_launchable_hits_are_listed_and_never_picked() {
        let roster = [
            entry("claude:.claude2", "Claude 2", ".claude2", Eligibility::Eligible),
            entry("claude:.claude3", "Claude 3", ".claude3", Eligibility::Eligible),
        ];
        assert_eq!(resolve_name("claude", &roster),
                   Resolution::Several(vec!["claude:.claude2".into(), "claude:.claude3".into()]));
    }

    #[test]
    fn a_revocation_is_found_by_id_or_by_the_home_a_launch_would_use() {
        let list = [Revoked { id: "claude:.claude2".into(), home: Some("/h/.claude2".into()), reason: Eligibility::Disabled }];
        assert!(find_revoked(Some("claude:.claude2"), None, &[], &list).is_some());
        assert!(find_revoked(None, Some("/h/.claude2/"), &[], &list).is_some(), "trailing slash");
        assert!(find_revoked(Some("claude:.claude3"), Some("/h/.claude3"), &[], &list).is_none());
        assert!(find_revoked(None, None, &[], &list).is_none());
    }

    fn revoked(id: &str, home: &str, reason: Eligibility) -> Revoked {
        Revoked { id: id.into(), home: Some(home.into()), reason }
    }

    #[test]
    fn two_accounts_on_one_folder_the_id_answers_alone_and_a_path_takes_the_strongest_reason() {
        // `~/.claude` is a link to `~/.claude2`: signed in under both names, one of them switched off.
        let list = [
            revoked("claude:.claude", "/h/.claude2", Eligibility::NoSubscription),
            revoked("claude:.claude2", "/h/.claude2", Eligibility::Disabled),
        ];
        let by_id = find_revoked(Some("claude:.claude2"), Some("/h/.claude2"), &[], &list).unwrap();
        assert_eq!((by_id.id.as_str(), by_id.reason), ("claude:.claude2", Eligibility::Disabled));
        let by_id_alone = find_revoked(Some("claude:.claude2"), None, &[], &list).unwrap();
        assert_eq!(by_id_alone.reason, Eligibility::Disabled, "the sibling listed first must not cover it");
        let by_path = find_revoked(None, Some("/h/.claude2"), &[], &list).unwrap();
        assert_eq!(by_path.reason, Eligibility::Disabled, "no id: the strongest reason, not the first listed");
        let removing = [
            revoked("claude:.claude", "/h/.claude2", Eligibility::Disabled),
            revoked("claude:.claude2", "/h/.claude2", Eligibility::Removing),
        ];
        assert_eq!(find_revoked(None, Some("/h/.claude2"), &[], &removing).unwrap().reason, Eligibility::Removing);
    }

    #[test]
    fn a_folder_with_an_open_account_lets_a_path_through_but_not_the_withdrawn_id() {
        let list = [revoked("claude:.claude2", "/h/.claude2", Eligibility::Disabled)];
        let open = ["/h/.claude2/".to_string()];
        assert!(find_revoked(None, Some("/h/.claude2"), &open, &list).is_none(), "an open account lives there");
        assert!(find_revoked(Some("claude:.claude"), Some("/h/.claude2"), &open, &list).is_none(),
                "a healthy id is not stopped for a sibling on its folder");
        assert!(find_revoked(Some("claude:.claude2"), Some("/h/.claude2"), &open, &list).is_some(),
                "the withdrawn account itself is still withdrawn");
    }

    #[test]
    fn a_name_matches_across_unicode_spellings_of_the_same_text() {
        let (nfc, nfd) = ("Caf\u{e9}", "Cafe\u{301}");
        // A nickname in one spelling, typed in the other; the sibling's longer name must not win.
        let roster = [
            entry("claude:.claude", nfc, ".claude", Eligibility::Eligible),
            entry("claude:.claude2", &format!("{nfd} \u{e9}quipe"), ".claude2", Eligibility::Eligible),
        ];
        assert_eq!(resolve_name(nfd, &roster), Resolution::One("claude:.claude".into()), "NFD typed, NFC stored");
        assert_eq!(resolve_name(&nfd.to_lowercase(), &roster), Resolution::One("claude:.claude".into()), "case too");
        // A directory name as macOS hands it back (decomposed), typed composed, whole or in part.
        let dir_nfd = ".claude-\u{1112}\u{1161}\u{11ab}"; // U+D55C decomposed into jamo
        let dir_nfc = ".claude-\u{d55c}";
        let roster = [entry("claude:.a", "A", dir_nfd, Eligibility::Eligible), entry("claude:.b", "B", ".claude-x", Eligibility::Eligible)];
        assert_eq!(resolve_name(dir_nfc, &roster), Resolution::One("claude:.a".into()), "whole name, NFC typed");
        assert_eq!(resolve_name("\u{d55c}", &roster), Resolution::One("claude:.a".into()), "fragment, NFC typed");
        // The fragment names two accounts, one spelled each way: never picked.
        let roster = [
            entry("claude:.a", "x", ".claude-\u{d55c}", Eligibility::Eligible),
            entry("claude:.b", "\u{1112}\u{1161}\u{11ab} two", ".b", Eligibility::Eligible),
        ];
        assert_eq!(resolve_name("\u{d55c}", &roster), Resolution::Several(vec!["claude:.a".into(), "claude:.b".into()]));
    }

    #[test]
    fn a_restart_starts_from_the_larger_file_number_and_the_clock_only_when_there_is_none() {
        assert_eq!(revision_seed(Some(5), Some(9), 1_000), 9);
        assert_eq!(revision_seed(Some(9), Some(5), 1_000), 9);
        assert_eq!(revision_seed(None, Some(5), 1_000), 5);
        assert_eq!(revision_seed(Some(5), None, 1_000), 5);
        assert_eq!(revision_seed(None, None, 1_000), 1_000);
        assert!(state_needs_catch_up(Some(5), 9), "the last run died between its two writes");
        assert!(!state_needs_catch_up(Some(9), 9));
        assert!(!state_needs_catch_up(None, 9), "an older writer's file is left alone");
    }

    #[test]
    fn a_folder_being_removed_is_refused_even_when_an_open_account_shares_it() {
        let list = [revoked("claude:.claude2", "/h/.claude2", Eligibility::Removing)];
        let open = ["/h/.claude2".to_string()];
        for id in [Some("claude:.claude"), None] {
            let r = find_revoked(id, Some("/h/.claude2/"), &open, &list).expect("a removal is never let through");
            assert_eq!((r.id.as_str(), r.reason), ("claude:.claude2", Eligibility::Removing));
        }
        // Only a removal: a switched-off sibling is still let through by the open account.
        let off = [revoked("claude:.claude2", "/h/.claude2", Eligibility::Disabled)];
        assert!(find_revoked(None, Some("/h/.claude2"), &open, &off).is_none());
    }

    #[test]
    fn two_present_revisions_must_match_and_a_missing_one_is_an_older_writer() {
        assert!(revisions_agree(Some(7), Some(7)));
        assert!(!revisions_agree(Some(7), Some(8)));
        assert!(revisions_agree(None, Some(8)));
        assert!(revisions_agree(Some(7), None));
    }
}
