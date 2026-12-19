//! Where a `--wait` that ran out of time was standing: not sent yet, sent, running, or held by a
//! dialog that waits for a person.
//!
//! The only "waiting for a person" signal read is the `card` the window's supervisor already writes into
//! its state record (`permission` or `question`, which both providers' judges set only for a CONFIRMED
//! dialog). Silence is never read as a dialog, and neither are `state`, `quiet`, `updatedAt` or a soft
//! notice. A card counts only when it is about the child process the request was pinned to.
//! NAMED BLIND SPOTS. The reading is the last one before the answer, not a history: a dialog opened and
//! closed between two polls is not seen. A Codex sign-in dialog is a `question` card. The state record is
//! not a heartbeat: a supervisor that stopped ticking leaves its last card behind. A card is matched on the
//! child's PID alone, not its start time, so a PID that comes round again within the wait (900 s at most)
//! could lend another process's card (P2-6297, not fixed).

/// What the window is waiting for a person to answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BlockedOn {
    Permission,
    Question,
}

impl BlockedOn {
    pub fn as_str(self) -> &'static str {
        match self {
            BlockedOn::Permission => "permission",
            BlockedOn::Question => "question",
        }
    }
}

/// The dialog a state record reports, when it is about the child this request is pinned to.
pub fn blocked_on(card: Option<&str>, card_child: Option<u32>, pin_child: Option<u32>) -> Option<BlockedOn> {
    if pin_child.is_none() || card_child != pin_child {
        return None;
    }
    match card {
        Some("permission") => Some(BlockedOn::Permission),
        Some("question") => Some(BlockedOn::Question),
        _ => None,
    }
}

/// `queued` (nothing typed), `blocked` (typed, a dialog waits for a person), `running` (typed, the judge
/// has seen this request's prompt), `sent` (typed, the record has not shown the prompt yet).
pub fn phase(typed: bool, turn_seen: bool, window: Option<BlockedOn>) -> (&'static str, Option<BlockedOn>) {
    match (typed, window, turn_seen) {
        (false, _, _) => ("queued", None),
        (true, Some(b), _) => ("blocked", Some(b)),
        (true, None, true) => ("running", None),
        (true, None, false) => ("sent", None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_card_counts_only_for_the_pinned_child() {
        assert_eq!(blocked_on(Some("permission"), Some(200), Some(200)), Some(BlockedOn::Permission));
        assert_eq!(blocked_on(Some("question"), Some(200), Some(200)), Some(BlockedOn::Question));
        // another child, no child on the card, or a pin that names no child: never a dialog
        assert_eq!(blocked_on(Some("permission"), Some(201), Some(200)), None);
        assert_eq!(blocked_on(Some("permission"), None, Some(200)), None);
        assert_eq!(blocked_on(Some("permission"), Some(200), None), None);
        assert_eq!(blocked_on(Some("permission"), None, None), None);
        for card in [None, Some("loginFailed"), Some("unknown"), Some("running"), Some("idleReady"), Some("Permission")] {
            assert_eq!(blocked_on(card, Some(200), Some(200)), None, "{card:?}");
        }
    }

    #[test]
    fn the_phase_table() {
        assert_eq!(phase(false, true, Some(BlockedOn::Permission)), ("queued", None));
        assert_eq!(phase(true, false, Some(BlockedOn::Question)), ("blocked", Some(BlockedOn::Question)));
        assert_eq!(phase(true, true, None), ("running", None));
        assert_eq!(phase(true, false, None), ("sent", None));
    }
}
