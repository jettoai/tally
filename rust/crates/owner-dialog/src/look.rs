//! WHEN THE SUPERVISOR READS THE SCREEN FOR THE DIALOG (B-5936). The reading itself is `stage`/`proof`;
//! this is only the decision to take one. Until 12-11 a first sighting needed the registry to say
//! somebody was awaited (`waiting`), and both slow cases (12-08 03:45Z, 12-11 01:36Z) sat on the dialog
//! with `waiting` not yet true. A child that resumes a conversation is now looked at from its start,
//! for a short window, until its composer is proven empty.

/// How long after launch a child that resumes a conversation is read with no `waiting` at all.
pub const FIRST_LOOK_SECS: f64 = 120.0;
/// How long after launch a `waiting` child is read for a first sighting (unchanged from before).
pub const WAITING_LOOK_SECS: f64 = 300.0;

#[derive(Clone, Copy, Debug)]
pub struct Look {
    /// This child resumes a conversation (it has a move).
    pub has_move: bool,
    /// The dialog is on record as seen (followed until gone).
    pub seen: bool,
    /// The 60-second alarm already fired.
    pub alarmed: bool,
    /// The registry says somebody is awaited.
    pub waiting: bool,
    /// The window has a pane whose screen can be read and verified.
    pub pane: bool,
    /// An empty composer was already proven on this child's screen.
    pub composer_proven: bool,
    pub since_launch: f64,
}

pub fn wants_screen(l: &Look) -> bool {
    if !l.has_move {
        return false;
    }
    if l.seen {
        return true;
    }
    if l.alarmed {
        return false;
    }
    (l.waiting && l.since_launch <= WAITING_LOOK_SECS)
        || (l.pane && !l.composer_proven && l.since_launch <= FIRST_LOOK_SECS)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base() -> Look {
        Look { has_move: true, seen: false, alarmed: false, waiting: false, pane: true, composer_proven: false, since_launch: 10.0 }
    }

    #[test]
    fn first_look_needs_no_waiting() {
        assert!(wants_screen(&base()));
    }

    #[test]
    fn first_look_is_bounded_by_move_pane_window_and_proof() {
        assert!(!wants_screen(&Look { has_move: false, ..base() }));
        assert!(!wants_screen(&Look { pane: false, ..base() }));
        assert!(!wants_screen(&Look { since_launch: FIRST_LOOK_SECS + 1.0, ..base() }));
        assert!(wants_screen(&Look { since_launch: FIRST_LOOK_SECS, ..base() }));
        assert!(!wants_screen(&Look { composer_proven: true, ..base() }));
    }

    #[test]
    fn the_old_waiting_window_is_kept_and_still_follows_a_proven_composer() {
        let waiting = Look { waiting: true, composer_proven: true, since_launch: 200.0, ..base() };
        assert!(wants_screen(&waiting));
        assert!(!wants_screen(&Look { since_launch: WAITING_LOOK_SECS + 1.0, ..waiting }));
        assert!(!wants_screen(&Look { alarmed: true, ..waiting }));
    }

    #[test]
    fn a_dialog_on_record_is_followed_whatever_else_holds() {
        assert!(wants_screen(&Look { seen: true, alarmed: true, pane: false, composer_proven: true, since_launch: 9999.0, ..base() }));
    }
}
