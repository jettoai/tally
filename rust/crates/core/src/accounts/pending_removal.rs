//! The grace period between "Remove account" and the folder going to the Trash. Pressing remove
//! only ACCEPTS the removal: the account is hidden everywhere at once, and nothing on disk or in the
//! settings moves until the deadline passes. Undo inside the window puts the row back untouched.
//!
//! One state machine and three transitions (accept, undo, due), so the host holds no timing or
//! ordering rule of its own. Time is a host-supplied millisecond count; the host owns the clock.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    /// Hidden, undo still possible.
    Waiting,
    /// The deadline passed (or the app is quitting): the host is moving the folder. Not undoable.
    Executing,
}

#[derive(Debug, Clone)]
struct Entry {
    ticket: u64,
    account_id: String,
    deadline_ms: u64,
    phase: Phase,
}

#[derive(Default)]
pub struct PendingRemovals {
    next_ticket: u64,
    entries: Vec<Entry>,
}

impl PendingRemovals {
    /// The user pressed remove. A ticket when the removal is accepted; None when this account is
    /// already on its way out (a second press must not start a second clock).
    pub fn accept(&mut self, account_id: &str, now_ms: u64, window_ms: u64) -> Option<u64> {
        if self.is_hidden(account_id) {
            return None;
        }
        self.next_ticket += 1;
        let ticket = self.next_ticket;
        self.entries.push(Entry {
            ticket,
            account_id: account_id.to_string(),
            deadline_ms: now_ms.saturating_add(window_ms),
            phase: Phase::Waiting,
        });
        Some(ticket)
    }

    /// Undo pressed. True only while the entry is still waiting and its deadline is ahead: a press
    /// that arrives after the deadline loses to the removal even if the host's timer has not fired.
    pub fn undo(&mut self, ticket: u64, now_ms: u64) -> bool {
        let Some(at) = self
            .entries
            .iter()
            .position(|e| e.ticket == ticket && e.phase == Phase::Waiting && now_ms < e.deadline_ms)
        else {
            return false;
        };
        self.entries.remove(at);
        true
    }

    /// Tickets whose deadline has passed, each now executing. Called by the host's timer.
    pub fn due(&mut self, now_ms: u64) -> Vec<u64> {
        self.start(|e| e.deadline_ms <= now_ms)
    }

    /// Every waiting ticket, now executing: the window was dismissed or the app is quitting.
    pub fn flush(&mut self) -> Vec<u64> {
        self.start(|_| true)
    }

    /// One ticket right now (the user closed its bar).
    pub fn expire(&mut self, ticket: u64) -> bool {
        !self.start(|e| e.ticket == ticket).is_empty()
    }

    /// The folder move came back. The account stops being hidden either way: on success it is gone
    /// from disk, on failure its row returns. Gives the account id back for the host's cleanup.
    pub fn finish(&mut self, ticket: u64) -> Option<String> {
        let at = self
            .entries
            .iter()
            .position(|e| e.ticket == ticket && e.phase == Phase::Executing)?;
        Some(self.entries.remove(at).account_id)
    }

    pub fn is_hidden(&self, account_id: &str) -> bool {
        self.entries.iter().any(|e| e.account_id == account_id)
    }

    /// Milliseconds left before the ticket executes, for the bar's timer.
    pub fn remaining_ms(&self, ticket: u64, now_ms: u64) -> Option<u64> {
        self.entries
            .iter()
            .find(|e| e.ticket == ticket && e.phase == Phase::Waiting)
            .map(|e| e.deadline_ms.saturating_sub(now_ms))
    }

    fn start(&mut self, pick: impl Fn(&Entry) -> bool) -> Vec<u64> {
        let mut started = Vec::new();
        for e in self.entries.iter_mut().filter(|e| e.phase == Phase::Waiting && pick(e)) {
            e.phase = Phase::Executing;
            started.push(e.ticket);
        }
        started
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "claude:.claude2";
    const B: &str = "claude:.claude3";

    #[test]
    fn accepting_hides_at_once_and_undo_inside_the_window_restores() {
        let mut p = PendingRemovals::default();
        let t = p.accept(A, 1_000, 10_000).unwrap();
        assert!(p.is_hidden(A) && !p.is_hidden(B));
        assert!(p.undo(t, 10_999), "one millisecond before the deadline");
        assert!(!p.is_hidden(A), "the row is back");
        assert!(p.due(99_999).is_empty(), "an undone removal never executes");
    }

    #[test]
    fn the_deadline_executes_and_a_late_undo_loses() {
        let mut p = PendingRemovals::default();
        let t = p.accept(A, 0, 10_000).unwrap();
        assert!(p.due(9_999).is_empty());
        assert!(!p.undo(t, 10_000), "at the deadline the removal wins, whatever the host timer says");
        assert_eq!(p.due(10_000), vec![t]);
        assert!(p.is_hidden(A), "still hidden while the folder moves");
        assert!(!p.undo(t, 10_000), "an executing removal cannot be undone");
        assert!(p.due(20_000).is_empty(), "and it starts only once");
    }

    #[test]
    fn success_and_failure_both_release_the_hold_and_return_the_id() {
        let mut p = PendingRemovals::default();
        let t = p.accept(A, 0, 10).unwrap();
        assert_eq!(p.finish(t), None, "nothing to finish before it started");
        p.due(10);
        assert_eq!(p.finish(t).as_deref(), Some(A));
        assert!(!p.is_hidden(A), "a failed move returns the row; a done one has no folder left");
        assert_eq!(p.finish(t), None, "reported once");
    }

    #[test]
    fn two_removals_keep_their_own_clocks_and_a_second_press_is_ignored() {
        let mut p = PendingRemovals::default();
        let a = p.accept(A, 0, 10_000).unwrap();
        assert_eq!(p.accept(A, 5, 10_000), None);
        let b = p.accept(B, 4_000, 10_000).unwrap();
        assert!(p.is_hidden(A) && p.is_hidden(B));
        assert_eq!(p.due(10_000), vec![a]);
        assert!(p.undo(b, 10_001), "B has its own deadline at 14_000");
        assert!(!p.is_hidden(B) && p.is_hidden(A));
    }

    #[test]
    fn flush_and_expire_start_waiting_entries_without_waiting_for_the_deadline() {
        let mut p = PendingRemovals::default();
        let a = p.accept(A, 0, 10_000).unwrap();
        let b = p.accept(B, 0, 10_000).unwrap();
        assert!(p.expire(a) && !p.expire(a));
        assert_eq!(p.flush(), vec![b], "quit executes what is still waiting, once");
        assert_eq!(p.remaining_ms(b, 1), None, "an executing entry has no countdown");
    }

    #[test]
    fn remaining_counts_down_and_never_goes_negative() {
        let mut p = PendingRemovals::default();
        let t = p.accept(A, 1_000, 10_000).unwrap();
        assert_eq!(p.remaining_ms(t, 4_000), Some(7_000));
        assert_eq!(p.remaining_ms(t, 50_000), Some(0));
    }
}
