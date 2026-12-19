//! What a hook notice means and how long it is kept. Two tables, never merged: `is_hard` answers
//! "does a person have to act" and fails open (no type, or a type nobody taught us, holds a
//! restart); `is_dialog` answers "can this notice alone confirm a dialog" and fails closed. Both,
//! the registered matcher and the hook's own filter read the one ordered `KNOWN` table below.
//! Times are epoch seconds on one clock, compared as given (milliseconds must not collapse).

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Class {
    /// A permission request: the session cannot move until somebody answers.
    Permission,
    /// A structured question or dialog.
    Question,
    /// An invitation to speak, not a call for anybody.
    Soft,
    /// News, not a wait: something ended.
    Settled,
}

/// Every type this build knows: (type, class, asked of Claude Code in the registration). The order
/// is the matcher's. Claude Code compares a matcher made only of `[A-Za-z0-9_|]` as an exact
/// `|`-separated list, so a type left out of the registration is one the hook never fires for.
pub const KNOWN: [(&str, Class, bool); 10] = [
    ("permission_prompt", Class::Permission, true),
    ("worker_permission_prompt", Class::Permission, true),
    ("idle_prompt", Class::Soft, true),
    ("agent_needs_input", Class::Question, true),
    ("elicitation_dialog", Class::Question, true),
    ("elicitation_url_dialog", Class::Question, true),
    ("auth_success", Class::Settled, true),
    ("agent_completed", Class::Settled, false),
    ("elicitation_complete", Class::Settled, false),
    ("elicitation_response", Class::Settled, false),
];

pub fn class(kind: &str) -> Option<Class> {
    KNOWN.iter().find(|(k, ..)| *k == kind).map(|(_, c, _)| *c)
}

/// The registration's matcher: the registered types, in table order.
pub fn hook_matcher() -> String {
    KNOWN.iter().filter(|(.., registered)| *registered).map(|(k, ..)| *k).collect::<Vec<_>>().join("|")
}

pub fn is_hard(kind: Option<&str>) -> bool {
    kind.and_then(class) != Some(Class::Soft)
}

/// A type that can confirm a dialog by itself; a type nobody taught us cannot.
pub fn is_dialog(kind: &str) -> bool {
    matches!(class(kind), Some(Class::Permission | Class::Question))
}

#[derive(Debug, PartialEq, Eq)]
pub enum HookAction {
    Ignore,
    /// A `/login` that succeeded: retires the session's "sign in again" mark.
    LoginRenewed,
    Record,
}

/// What the hook does with one event. An event from a different conversation than the one this
/// supervisor watches is not ours (a nested session inherits the supervisor marker); either side
/// unable to say reads as "cannot say" and the event stays. Settled news is dropped, but an
/// unknown type or none at all is recorded: a missed wait is what the board exists to show.
pub fn hook_action(kind: Option<&str>, event_session: Option<&str>, watching: Option<&str>) -> HookAction {
    if matches!((event_session, watching), (Some(e), Some(w)) if e != w) {
        return HookAction::Ignore;
    }
    match kind {
        Some("auth_success") => HookAction::LoginRenewed,
        Some(k) if class(k) == Some(Class::Settled) => HookAction::Ignore,
        _ => HookAction::Record,
    }
}

/// What a roster row counts as for the unattended-install gate. A blocked row with a soft type is
/// merely waiting for somebody to speak; no type stays hard. `state` is the supervised state word.
pub fn install_activity(state: &str, kind: Option<&str>) -> &'static str {
    match state {
        "idle" | "sleeping" => "idle",
        "working" => "working",
        "blocked" if !is_hard(kind) => "waitingSoft",
        "blocked" => "waitingHard",
        _ => "unknown",
    }
}

/// Whether a row sits on a question only a person can answer, so `/limit-reset` must not be typed
/// into it. The type outranks the state word (a soft `idle_prompt` folds into `blocked`); a row
/// that published no type is a person's only while blocked.
pub fn blocks_limit_reset(state: &str, kind: Option<&str>) -> bool {
    if kind.is_some() { is_hard(kind) } else { state == "blocked" }
}

/// The single notice slot: a soft event never displaces a hard one nobody has answered.
pub fn replaces(standing: Option<&str>, incoming: Option<&str>) -> bool {
    !(is_hard(standing) && !is_hard(incoming))
}

/// Housekeeping only: the conversation or a keyboard burst moving past the notice closes it.
pub fn still_open(at: f64, conversation_moved_at: Option<f64>, keyboard_burst_at: Option<f64>) -> bool {
    !conversation_moved_at.is_some_and(|t| t > at) && !keyboard_burst_at.is_some_and(|t| t > at)
}

/// What the tick reads of Claude Code's own session registry.
pub struct RegistryFacts {
    pub is_waiting: bool,
    pub status_updated_at: Option<f64>,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Standing {
    pub hard: bool,
    /// Keep the notice file: false means the dialog it announced is over.
    pub open: bool,
    /// A mover (restart, update) must hold: wider than what the board calls a person waiting.
    pub restart_hold: bool,
}

pub fn standing(
    notice: Option<(Option<&str>, f64)>, waiting_on_person: bool, registry: Option<&RegistryFacts>,
    conversation_moved_at: Option<f64>, keyboard_burst_at: Option<f64>,
) -> Standing {
    let hard_at = notice.filter(|(kind, _)| is_hard(*kind)).map(|(_, at)| at);
    // A hard notice the registry has since left behind is closed, the rule the judge applies too.
    let left_behind = hard_at.is_some_and(|at| {
        !waiting_on_person && registry.and_then(|r| r.status_updated_at).is_some_and(|c| c >= at)
    });
    let open = waiting_on_person
        || (!left_behind
            && notice.is_some_and(|(_, at)| still_open(at, conversation_moved_at, keyboard_burst_at)));
    let restart_hold = registry.is_some_and(|r| r.is_waiting) || (registry.is_none() && open && hard_at.is_some());
    Standing { hard: hard_at.is_some(), open, restart_hold }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_idle_prompt_is_soft_and_unknown_types_are_hard() {
        for kind in [Some("permission_prompt"), Some("worker_permission_prompt"), Some("agent_needs_input"),
                     Some("elicitation_dialog"), Some("elicitation_url_dialog"), Some("some_future_type"), None] {
            assert!(is_hard(kind), "{kind:?}");
        }
        assert!(!is_hard(Some("idle_prompt")));
    }

    #[test]
    fn a_soft_event_never_displaces_a_hard_one() {
        assert!(!replaces(Some("permission_prompt"), Some("idle_prompt")));
        assert!(!replaces(None, Some("idle_prompt")));
        assert!(replaces(Some("idle_prompt"), Some("idle_prompt")));
        assert!(replaces(Some("idle_prompt"), Some("permission_prompt")));
        assert!(replaces(Some("permission_prompt"), Some("agent_needs_input")));
        assert!(replaces(None, None));
    }

    #[test]
    fn the_notice_closes_on_a_later_move_only_and_compares_milliseconds() {
        assert!(still_open(10.000, None, None));
        assert!(!still_open(10.000, Some(10.001), None));
        assert!(!still_open(10.000, None, Some(10.001)));
        assert!(still_open(10.001, Some(10.000), Some(10.001)), "equal is not later");
    }

    #[test]
    fn standing_rows() {
        let reg = |w, at| RegistryFacts { is_waiting: w, status_updated_at: at };
        let hard = Some((Some("permission_prompt"), 100.0));
        // A confirmed dialog keeps the notice whatever else moved.
        assert!(standing(hard, true, Some(&reg(true, None)), Some(200.0), Some(200.0)).open);
        // Registry left the dialog after the notice fired: closed, and no hold.
        let s = standing(hard, false, Some(&reg(false, Some(100.0))), None, None);
        assert_eq!(s, Standing { hard: true, open: false, restart_hold: false });
        // Registry changed BEFORE the notice: still open.
        assert!(standing(hard, false, Some(&reg(false, Some(99.999))), None, None).open);
        // No registry: a hard notice nobody answered holds a restart; a soft one does not.
        assert!(standing(hard, false, None, None, None).restart_hold);
        let soft = Some((Some("idle_prompt"), 100.0));
        assert_eq!(standing(soft, false, None, None, None), Standing { hard: false, open: true, restart_hold: false });
        // Answered by the conversation moving: closed, no hold.
        assert_eq!(standing(hard, false, None, Some(100.5), None), Standing { hard: true, open: false, restart_hold: false });
        // The registry saying waiting in any dress holds a restart even with no notice.
        assert!(standing(None, false, Some(&reg(true, None)), None, None).restart_hold);
        assert_eq!(standing(None, false, None, None, None), Standing { hard: false, open: false, restart_hold: false });
    }

    #[test]
    fn the_matcher_is_the_registered_types_in_one_fixed_order() {
        assert_eq!(
            hook_matcher(),
            "permission_prompt|worker_permission_prompt|idle_prompt|agent_needs_input|elicitation_dialog|elicitation_url_dialog|auth_success"
        );
    }

    #[test]
    fn hook_action_per_type_and_a_nested_session_never_clears_the_parents_stamp() {
        use HookAction::*;
        for (kind, want) in [
            (Some("permission_prompt"), Record), (Some("idle_prompt"), Record), (Some("elicitation_dialog"), Record),
            (Some("auth_success"), LoginRenewed), (Some("agent_completed"), Ignore), (Some("elicitation_complete"), Ignore),
            (Some("elicitation_response"), Ignore), (Some("some_future_type"), Record), (None, Record),
        ] {
            assert_eq!(hook_action(kind, None, None), want, "{kind:?}");
            assert_eq!(hook_action(kind, Some("s1"), Some("s1")), want, "same conversation {kind:?}");
            assert_eq!(hook_action(kind, Some("child"), Some("parent")), Ignore, "nested session {kind:?}");
        }
        // Either side unable to say reads as "cannot say": the event is kept.
        assert_eq!(hook_action(Some("auth_success"), Some("s1"), None), LoginRenewed);
        assert_eq!(hook_action(Some("auth_success"), None, Some("s1")), LoginRenewed);
    }

    #[test]
    fn install_and_limit_reset_read_the_type_in_their_own_order() {
        // A working row is working for the installer even with a hard type; the reset gate reads the type first.
        assert_eq!(install_activity("working", Some("permission_prompt")), "working");
        assert!(blocks_limit_reset("working", Some("permission_prompt")));
        assert!(!blocks_limit_reset("working", Some("idle_prompt")));
        assert_eq!(install_activity("blocked", Some("idle_prompt")), "waitingSoft");
        assert_eq!(install_activity("blocked", Some("agent_needs_input")), "waitingHard");
        assert_eq!(install_activity("blocked", Some("some_future_type")), "waitingHard");
        assert_eq!(install_activity("blocked", None), "waitingHard");
        assert!(blocks_limit_reset("blocked", None));
        assert!(!blocks_limit_reset("idle", None));
        assert!(!blocks_limit_reset("blocked", Some("idle_prompt")));
        for (state, want) in [("idle", "idle"), ("sleeping", "idle"), ("unknown", "unknown"), ("surprise", "unknown")] {
            assert_eq!(install_activity(state, None), want);
        }
    }
}
