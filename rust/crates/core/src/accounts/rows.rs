//! Which state an account row is in, and which accounts changed state between two discovery passes.
//!
//! The host establishes the facts (does the home exist, does the credential exist: Claude's
//! Keychain item, Codex's `auth.json`, never their contents) and this decides. The order below is
//! the whole point: a signed-out row must not wait on, or be reshaped by, the usage-failure ladder
//! that a read of an account with a credential goes through.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Presence {
    Present,
    Absent,
    /// Could not be told (a permission error, an unmounted volume). Never read as absent.
    Indeterminate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RowFacts {
    pub removed: bool,
    pub disabled: bool,
    pub home: Presence,
    pub credential: Presence,
    /// A read for this account is out (Retry pressed, or a login just landed).
    pub reading: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowPhase {
    Removed,
    Disabled,
    /// The home or the credential could not be checked: neither signed out nor healthy.
    Unavailable,
    /// The home is there and the credential is confirmed absent.
    SignedOut,
    CheckingQuota,
    /// Shows whatever the latest read says.
    Normal,
}

/// Highest priority first.
pub fn resolve_row_phase(f: RowFacts) -> RowPhase {
    if f.removed || f.home == Presence::Absent {
        RowPhase::Removed
    } else if f.disabled {
        RowPhase::Disabled
    } else if f.home == Presence::Indeterminate || f.credential == Presence::Indeterminate {
        RowPhase::Unavailable
    } else if f.credential == Presence::Absent {
        RowPhase::SignedOut
    } else if f.reading {
        RowPhase::CheckingQuota
    } else {
        RowPhase::Normal
    }
}

impl RowPhase {
    /// Whether a usage failure for this row goes through the last-good fold (two quiet rounds,
    /// then a stale mark). Only a row that has a credential to read with does: a signed-out row
    /// is a known state, not a failed read, and must show at once.
    pub fn uses_failure_fold(self) -> bool {
        matches!(self, RowPhase::Normal | RowPhase::CheckingQuota)
    }
}

/// One account as a discovery pass lists it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Listed {
    pub id: String,
    pub signed_out: bool,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Transitions {
    /// Newly signed out: it was listed signed in, or was not listed at all.
    pub signed_out: Vec<String>,
    /// Was signed out, is signed in now.
    pub signed_in: Vec<String>,
    /// Listed before, not listed now (the home is gone).
    pub gone: Vec<String>,
}

pub fn transitions(before: &[Listed], after: &[Listed]) -> Transitions {
    let was = |id: &str| before.iter().find(|l| l.id == id);
    let mut t = Transitions::default();
    for l in after {
        match (was(&l.id), l.signed_out) {
            (Some(b), true) if b.signed_out => {}
            (_, true) => t.signed_out.push(l.id.clone()),
            (Some(b), false) if b.signed_out => t.signed_in.push(l.id.clone()),
            _ => {}
        }
    }
    t.gone = before
        .iter()
        .filter(|b| !after.iter().any(|a| a.id == b.id))
        .map(|b| b.id.clone())
        .collect();
    t
}

/// Whether the snapshot the `tally` CLI reads may be rewritten now. `had_accounts` is whether this
/// launch has ever published a non-empty list. Before that an empty list means "not looked yet" and
/// would wipe the last good file; after it an EMPTY list is a real answer (the last account was
/// removed) and the file must stop naming a home that is in the Trash.
pub fn snapshot_may_publish(unshipped_build: bool, demo: bool, had_accounts: bool) -> bool {
    !unshipped_build && !demo && had_accounts
}

/// `had_accounts` after a list of `listed` accounts was published: once true it stays true, so the
/// list that follows the last removal (empty) still counts as an answer.
pub fn publish_memory(had_accounts: bool, listed: usize) -> bool {
    had_accounts || listed > 0
}

/// The same memory, for a launch whose discovery dropped `dropped` accounts at homes the user removed:
/// the snapshot file the CLI reads may still name them, so an empty list is an answer even when this
/// launch never listed an account (a stale snapshot must not outlive the last account).
pub fn publish_memory_after_roster(had_accounts: bool, listed: usize, dropped: usize) -> bool {
    publish_memory(had_accounts, listed) || dropped > 0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn facts() -> RowFacts {
        RowFacts { removed: false, disabled: false, home: Presence::Present,
                   credential: Presence::Present, reading: false }
    }

    #[test]
    fn priority_runs_removed_disabled_unavailable_signed_out_reading_normal() {
        let all = RowFacts { removed: true, disabled: true, home: Presence::Present,
                             credential: Presence::Absent, reading: true };
        assert_eq!(resolve_row_phase(all), RowPhase::Removed);
        assert_eq!(resolve_row_phase(RowFacts { removed: false, ..all }), RowPhase::Disabled);
        assert_eq!(resolve_row_phase(RowFacts { removed: false, disabled: false, ..all }), RowPhase::SignedOut);
        assert_eq!(resolve_row_phase(RowFacts { credential: Presence::Indeterminate, ..all }),
                   RowPhase::Removed);
        let live = RowFacts { reading: true, ..facts() };
        assert_eq!(resolve_row_phase(live), RowPhase::CheckingQuota);
        assert_eq!(resolve_row_phase(facts()), RowPhase::Normal);
    }

    #[test]
    fn an_unknown_presence_is_never_read_as_signed_out() {
        let f = RowFacts { credential: Presence::Indeterminate, ..facts() };
        assert_eq!(resolve_row_phase(f), RowPhase::Unavailable);
        let g = RowFacts { home: Presence::Indeterminate, credential: Presence::Absent, ..facts() };
        assert_eq!(resolve_row_phase(g), RowPhase::Unavailable);
    }

    #[test]
    fn a_missing_home_is_a_removal_not_a_sign_out() {
        let f = RowFacts { home: Presence::Absent, credential: Presence::Absent, ..facts() };
        assert_eq!(resolve_row_phase(f), RowPhase::Removed);
    }

    #[test]
    fn only_rows_with_a_credential_go_through_the_failure_fold() {
        assert!(RowPhase::Normal.uses_failure_fold());
        assert!(RowPhase::CheckingQuota.uses_failure_fold());
        for p in [RowPhase::SignedOut, RowPhase::Removed, RowPhase::Disabled, RowPhase::Unavailable] {
            assert!(!p.uses_failure_fold(), "{p:?}");
        }
    }

    fn l(id: &str, signed_out: bool) -> Listed {
        Listed { id: id.into(), signed_out }
    }

    #[test]
    fn transitions_name_each_change_once() {
        let before = [l("a", false), l("b", true), l("c", false), l("d", true)];
        let after = [l("a", true), l("b", false), l("c", false), l("e", true), l("f", false)];
        let t = transitions(&before, &after);
        assert_eq!(t.signed_out, ["a", "e"]);
        assert_eq!(t.signed_in, ["b"]);
        assert_eq!(t.gone, ["d"]);
    }

    #[test]
    fn an_account_that_stays_signed_out_is_not_a_new_transition() {
        let t = transitions(&[l("a", true)], &[l("a", true)]);
        assert_eq!(t, Transitions::default());
    }

    #[test]
    fn a_launch_that_dropped_a_removed_account_may_publish_the_empty_list() {
        assert!(!publish_memory_after_roster(false, 0, 0), "nothing seen: an empty list is not yet an answer");
        assert!(publish_memory_after_roster(false, 0, 1), "a removed account was dropped: the old file may name it");
        assert!(publish_memory_after_roster(true, 0, 0) && publish_memory_after_roster(false, 2, 0));
    }

    #[test]
    fn publish_is_allowed_for_an_empty_list_once_a_round_has_run() {
        assert!(snapshot_may_publish(false, false, true));
        assert!(!snapshot_may_publish(false, false, false), "never published an account yet: an empty list is not an answer");
        assert!(!snapshot_may_publish(true, false, true), "unshipped build");
        assert!(!snapshot_may_publish(false, true, true), "demo");
    }
}
