//! What one row says while "Update this account" runs, and whether it can run at all. The host
//! feeds events in the order it sees them and shows the phase that comes back; it keeps no rule of
//! its own. Events can reach the host out of order (the slot gate reports from its own actor), so a
//! late "queued" must never pull a read that already holds a slot back to waiting.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadPhase {
    Idle,
    /// Accepted, no word from the slot gate yet (or a provider that needs none).
    Reading,
    WaitingForClaudeSlot,
    /// Holds a Claude slot: reads, and ignores a queued report that arrives late.
    ReadingWithSlot,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadEvent {
    Accepted,
    QueuedForClaudeSlot,
    SlotAcquired,
    /// The answer landed, or the account changed under the read.
    Ended,
}

pub fn apply(phase: ReadPhase, event: ReadEvent) -> ReadPhase {
    use ReadPhase::*;
    match (phase, event) {
        (_, ReadEvent::Ended) => Idle,
        (Idle, ReadEvent::Accepted) => Reading,
        // A press while a read is out folds into it.
        (p, ReadEvent::Accepted) => p,
        (Reading, ReadEvent::QueuedForClaudeSlot) => WaitingForClaudeSlot,
        (Reading | WaitingForClaudeSlot, ReadEvent::SlotAcquired) => ReadingWithSlot,
        // Late or repeated reports, and anything after the read ended.
        (p, ReadEvent::QueuedForClaudeSlot | ReadEvent::SlotAcquired) => p,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReadFacts {
    pub signed_out: bool,
    pub disabled: bool,
    pub demo: bool,
    /// How many discovered accounts carry this row's id: exactly one is a target.
    pub matching_accounts: u32,
    /// A second home on a Claude login another home already holds: one account, counted once, so
    /// it is never read as a seat of its own (the host marks it `sameAccountAs`).
    pub shared_login_duplicate: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unavailable {
    Demo,
    AmbiguousTarget,
    Disabled,
    SignedOut,
    SharedLoginDuplicate,
}

/// Healthy, stale and no-plan accounts can all be asked; the rest say why not.
pub fn read_availability(f: ReadFacts) -> Result<(), Unavailable> {
    if f.demo {
        Err(Unavailable::Demo)
    } else if f.matching_accounts != 1 {
        Err(Unavailable::AmbiguousTarget)
    } else if f.disabled {
        Err(Unavailable::Disabled)
    } else if f.signed_out {
        Err(Unavailable::SignedOut)
    } else if f.shared_login_duplicate {
        Err(Unavailable::SharedLoginDuplicate)
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ReadEvent::*;
    use ReadPhase::*;

    fn run(events: &[ReadEvent]) -> ReadPhase {
        events.iter().fold(Idle, |p, e| apply(p, *e))
    }

    #[test]
    fn accepted_reads_at_once_and_a_full_gate_shows_waiting_until_the_slot_comes() {
        assert_eq!(run(&[Accepted]), Reading);
        assert_eq!(run(&[Accepted, QueuedForClaudeSlot]), WaitingForClaudeSlot);
        assert_eq!(run(&[Accepted, QueuedForClaudeSlot, SlotAcquired]), ReadingWithSlot);
        assert_eq!(run(&[Accepted, QueuedForClaudeSlot, SlotAcquired, Ended]), Idle);
    }

    #[test]
    fn a_queued_report_that_arrives_after_the_slot_does_not_go_back_to_waiting() {
        assert_eq!(run(&[Accepted, SlotAcquired, QueuedForClaudeSlot]), ReadingWithSlot);
    }

    #[test]
    fn presses_fold_and_late_reports_after_the_end_change_nothing() {
        assert_eq!(run(&[Accepted, QueuedForClaudeSlot, Accepted, Accepted]), WaitingForClaudeSlot);
        assert_eq!(run(&[Accepted, Ended, QueuedForClaudeSlot, SlotAcquired]), Idle);
    }

    #[test]
    fn a_read_that_never_queued_goes_straight_through_for_other_providers() {
        assert_eq!(run(&[Accepted, Ended]), Idle);
    }

    fn facts() -> ReadFacts {
        ReadFacts { signed_out: false, disabled: false, demo: false, matching_accounts: 1, shared_login_duplicate: false }
    }

    #[test]
    fn availability_names_why_not() {
        assert_eq!(read_availability(facts()), Ok(()));
        assert_eq!(read_availability(ReadFacts { signed_out: true, ..facts() }), Err(Unavailable::SignedOut));
        assert_eq!(read_availability(ReadFacts { disabled: true, ..facts() }), Err(Unavailable::Disabled));
        assert_eq!(read_availability(ReadFacts { demo: true, ..facts() }), Err(Unavailable::Demo));
        assert_eq!(read_availability(ReadFacts { matching_accounts: 0, ..facts() }), Err(Unavailable::AmbiguousTarget));
        assert_eq!(read_availability(ReadFacts { matching_accounts: 2, ..facts() }), Err(Unavailable::AmbiguousTarget));
        assert_eq!(
            read_availability(ReadFacts { shared_login_duplicate: true, ..facts() }),
            Err(Unavailable::SharedLoginDuplicate)
        );
    }
}
