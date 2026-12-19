//! One generation counter per account, so an answer that was asked for before the account changed
//! under it is dropped when it comes home. Sign-out, sign-in, removal and switching off all bump
//! the counter; every read remembers the value it started under and is accepted only if the
//! counter still has it.
use std::collections::{HashMap, HashSet};

#[derive(Debug, PartialEq, Eq)]
pub enum Retry {
    /// A read was started under this generation: hand its answer back to `finish`.
    Start(u64),
    /// One is already out for this account; the extra press folds into it.
    Coalesced,
}

#[derive(Default)]
pub struct Ledger {
    generations: HashMap<String, u64>,
    reading: HashSet<String>,
}

impl Ledger {
    pub fn current(&self, id: &str) -> u64 {
        self.generations.get(id).copied().unwrap_or(0)
    }

    /// The account changed under any read in flight: those answers are void, and so is the
    /// "reading" mark they were holding.
    pub fn invalidate(&mut self, id: &str) -> u64 {
        self.reading.remove(id);
        let g = self.generations.entry(id.to_string()).or_insert(0);
        *g += 1;
        *g
    }

    pub fn accepts(&self, id: &str, observed: u64) -> bool {
        self.current(id) == observed
    }

    /// Every counter that has moved, for a round to remember what it started under.
    pub fn snapshot(&self) -> HashMap<String, u64> {
        self.generations.clone()
    }

    pub fn is_reading(&self, id: &str) -> bool {
        self.reading.contains(id)
    }

    /// Retry pressed, or a login landed. The first press starts a read under a fresh generation, so
    /// anything older (a round's read of this account that is still out) can no longer land.
    pub fn retry(&mut self, id: &str) -> Retry {
        if self.reading.contains(id) {
            return Retry::Coalesced;
        }
        let g = self.invalidate(id);
        self.reading.insert(id.to_string());
        Retry::Start(g)
    }

    /// A read came home. True when it is still the current one (and clears its mark); false when
    /// the account changed since it started, in which case nothing may be written from it.
    pub fn finish(&mut self, id: &str, observed: u64) -> bool {
        if !self.accepts(id, observed) {
            return false;
        }
        self.reading.remove(id);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_read_from_before_the_logout_is_dropped() {
        let mut l = Ledger::default();
        let started_under = l.current("claude:.claude2");
        l.invalidate("claude:.claude2"); // signed out
        assert!(!l.accepts("claude:.claude2", started_under));
        assert!(l.accepts("claude:.claude3", 0), "other accounts are untouched");
    }

    #[test]
    fn retry_coalesces_and_only_the_newest_read_is_accepted() {
        let mut l = Ledger::default();
        let round_started_under = l.current("a"); // B-style round read of A still out
        let Retry::Start(g1) = l.retry("a") else { panic!("first press starts") };
        assert_eq!(l.retry("a"), Retry::Coalesced);
        assert_eq!(l.retry("a"), Retry::Coalesced);
        assert!(l.is_reading("a"));
        // Out of order: the old round read lands first, then the retry's.
        assert!(!l.finish("a", round_started_under), "older answer: no effect");
        assert!(l.is_reading("a"), "and it does not end the reading mark");
        assert!(l.finish("a", g1));
        assert!(!l.is_reading("a"));
        // Pressed again after it finished: a new read.
        assert!(matches!(l.retry("a"), Retry::Start(g2) if g2 > g1));
    }

    #[test]
    fn a_retry_in_flight_is_voided_by_a_logout() {
        let mut l = Ledger::default();
        let Retry::Start(g) = l.retry("a") else { panic!() };
        l.invalidate("a");
        assert!(!l.is_reading("a"), "the reading mark goes with the generation");
        assert!(!l.finish("a", g));
        // And a press after that starts afresh rather than folding into a dead read.
        assert!(matches!(l.retry("a"), Retry::Start(_)));
    }

    #[test]
    fn retrying_one_account_leaves_the_others_alone() {
        let mut l = Ledger::default();
        let b = l.current("b");
        let _ = l.retry("a");
        assert!(l.accepts("b", b));
        assert!(!l.is_reading("b"));
    }

    #[test]
    fn snapshot_carries_only_moved_counters() {
        let mut l = Ledger::default();
        l.invalidate("a");
        l.invalidate("a");
        let s = l.snapshot();
        assert_eq!(s.get("a"), Some(&2));
        assert_eq!(s.get("b"), None);
        assert_eq!(l.current("b"), 0);
    }
}
