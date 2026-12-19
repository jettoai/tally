//! What a row remembers about a "renew login" attempt, and whether another one may start. The host
//! feeds events in the order it sees them and shows the state that comes back; it keeps no rule of
//! its own. A result stays on the row until the same account proves itself again: a login that
//! landed on the right account, or a LATER successful read of it. Nothing else clears it (a redraw,
//! a read that began before the result, a repeat press, another account's success), and the
//! 60 second cooldown after a success runs on a monotonic clock the host reads, never a wall clock.

/// How an attempt ended without a login the row can trust.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RenewalResult {
    /// The login command could not be found or started.
    StartFailed,
    /// The command ran and ended without signing in.
    Rejected,
    Cancelled,
    TimedOut,
    /// Signed in, but as somebody else.
    WrongAccount,
    /// Nothing proved who signed in, or nothing changed before the hand-off ran out.
    Unconfirmed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct RenewalState {
    /// Highest attempt accepted so far; an event for any other attempt is stale.
    pub attempt: u64,
    pub running: bool,
    pub result: Option<RenewalResult>,
    /// The host's read-order stamp when `result` was filed: only a read that STARTED after it (a later
    /// stamp, round or single read alike) may clear it. Not the ledger generation: a round does not move
    /// that, so a round begun after the failure would be indistinguishable from one begun before.
    pub result_stamp: u64,
    /// Monotonic milliseconds of the last confirmed success.
    pub succeeded_at_ms: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RenewalEvent {
    Accepted { attempt: u64 },
    /// The attempt ended badly. `stamp` is taken from the host's read-order counter at that moment.
    Failed { attempt: u64, result: RenewalResult, stamp: u64 },
    /// The login landed on the account it was meant for.
    Succeeded { attempt: u64, now_ms: u64 },
    /// A read of this account that started at `stamp` (taken when it began) came back with real numbers (or the
    /// CLI's confirmed "no plan"). Never fed from last-good rows or another account's read.
    ReadSucceeded { stamp: u64 },
    /// The person kept the account that signed in on purpose.
    Adopted,
}

pub const COOLDOWN_MS: u64 = 60_000;

pub fn apply(s: RenewalState, e: RenewalEvent) -> RenewalState {
    match e {
        RenewalEvent::Accepted { attempt } if attempt > s.attempt => {
            RenewalState { attempt, running: true, ..s }
        }
        RenewalEvent::Failed { attempt, result, stamp } if attempt == s.attempt => {
            RenewalState { running: false, result: Some(result), result_stamp: stamp, ..s }
        }
        RenewalEvent::Succeeded { attempt, now_ms } if attempt == s.attempt => {
            RenewalState { running: false, result: None, succeeded_at_ms: Some(now_ms), ..s }
        }
        // A wrong account's numbers are the wrong account's: they prove nothing about this one.
        RenewalEvent::ReadSucceeded { stamp }
            if s.result.is_some_and(|r| r != RenewalResult::WrongAccount)
                && stamp > s.result_stamp =>
        {
            RenewalState { result: None, ..s }
        }
        RenewalEvent::Adopted => RenewalState { result: None, ..s },
        _ => s,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RenewalFacts {
    pub demo: bool,
    /// A config home to point at and a login command for the provider.
    pub can_start: bool,
    /// A login finished and discovery has not caught up yet (the host's settling window).
    pub settling: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RenewalUnavailable {
    Demo,
    CannotStart,
    Running,
    Settling,
    /// Whole milliseconds left of the cooldown, rounded up so the button never wakes early.
    Cooldown { remaining_ms: u64 },
}

pub fn availability(s: RenewalState, f: RenewalFacts, now_ms: u64) -> Result<(), RenewalUnavailable> {
    if f.demo {
        return Err(RenewalUnavailable::Demo);
    }
    if !f.can_start {
        return Err(RenewalUnavailable::CannotStart);
    }
    if s.running {
        return Err(RenewalUnavailable::Running);
    }
    if f.settling {
        return Err(RenewalUnavailable::Settling);
    }
    if let Some(at) = s.succeeded_at_ms {
        let elapsed = now_ms.saturating_sub(at);
        if elapsed < COOLDOWN_MS {
            return Err(RenewalUnavailable::Cooldown { remaining_ms: COOLDOWN_MS - elapsed });
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use RenewalEvent::*;
    use RenewalResult::*;

    fn run(events: &[RenewalEvent]) -> RenewalState {
        events.iter().fold(RenewalState::default(), |s, e| apply(s, *e))
    }
    fn facts() -> RenewalFacts {
        RenewalFacts { demo: false, can_start: true, settling: false }
    }

    #[test]
    fn every_way_to_fail_leaves_a_result_on_the_row() {
        for r in [StartFailed, Rejected, Cancelled, TimedOut, WrongAccount, Unconfirmed] {
            let s = run(&[Accepted { attempt: 1 }, Failed { attempt: 1, result: r, stamp: 4 }]);
            assert!(!s.running);
            assert_eq!(s.result, Some(r));
            assert_eq!(s.succeeded_at_ms, None, "a failure earns no cooldown");
        }
    }

    #[test]
    fn a_result_of_an_older_attempt_changes_nothing() {
        let s = run(&[
            Accepted { attempt: 1 },
            Accepted { attempt: 2 },
            Failed { attempt: 1, result: TimedOut, stamp: 0 },
            Succeeded { attempt: 1, now_ms: 10 },
        ]);
        assert!(s.running, "attempt 2 is still out");
        assert_eq!(s.result, None);
        assert_eq!(s.succeeded_at_ms, None);
        // A late accept of an attempt already superseded does not rewind it either.
        assert_eq!(apply(s, Accepted { attempt: 1 }).attempt, 2);
    }

    #[test]
    fn the_result_survives_a_repeat_press_and_a_read_that_began_before_it() {
        let failed = run(&[Accepted { attempt: 1 }, Failed { attempt: 1, result: Unconfirmed, stamp: 7 }]);
        let again = apply(failed, Accepted { attempt: 2 });
        assert_eq!(again.result, Some(Unconfirmed), "pressing Retry does not clear it");
        // The read of A that was out before the login (stamp 7 or older) lands afterwards.
        assert_eq!(apply(failed, ReadSucceeded { stamp: 7 }).result, Some(Unconfirmed));
        assert_eq!(apply(failed, ReadSucceeded { stamp: 3 }).result, Some(Unconfirmed));
    }

    #[test]
    fn a_round_started_after_the_failure_clears_it_and_one_started_before_does_not() {
        // Stamps come from the host's read-order counter: the failure took 5, a round already out
        // before it took 3, a round begun afterwards took 6. The ledger generation moved for neither.
        let failed = run(&[Accepted { attempt: 1 }, Failed { attempt: 1, result: Unconfirmed, stamp: 5 }]);
        assert_eq!(apply(failed, ReadSucceeded { stamp: 3 }).result, Some(Unconfirmed));
        assert_eq!(apply(failed, ReadSucceeded { stamp: 6 }).result, None);
    }

    #[test]
    fn a_later_successful_read_of_the_same_account_clears_it() {
        let failed = run(&[Accepted { attempt: 1 }, Failed { attempt: 1, result: Unconfirmed, stamp: 7 }]);
        assert_eq!(apply(failed, ReadSucceeded { stamp: 8 }).result, None);
    }

    #[test]
    fn a_wrong_accounts_numbers_never_clear_a_wrong_account_result() {
        let failed = run(&[Accepted { attempt: 1 }, Failed { attempt: 1, result: WrongAccount, stamp: 2 }]);
        assert_eq!(apply(failed, ReadSucceeded { stamp: 9 }).result, Some(WrongAccount));
        assert_eq!(apply(failed, Adopted).result, None, "keeping the new account does");
    }

    #[test]
    fn success_clears_the_result_and_starts_the_cooldown_at_the_boundary() {
        let s = run(&[
            Accepted { attempt: 1 },
            Failed { attempt: 1, result: Rejected, stamp: 1 },
            Accepted { attempt: 2 },
            Succeeded { attempt: 2, now_ms: 1_000 },
        ]);
        assert_eq!(s.result, None);
        assert_eq!(availability(s, facts(), 1_000), Err(RenewalUnavailable::Cooldown { remaining_ms: 60_000 }));
        assert_eq!(availability(s, facts(), 60_999), Err(RenewalUnavailable::Cooldown { remaining_ms: 1 }));
        assert_eq!(availability(s, facts(), 61_000), Ok(()));
        // The clock never runs backwards on a monotonic source; if it did, the cooldown holds.
        assert!(availability(s, facts(), 0).is_err());
    }

    #[test]
    fn availability_names_why_not_in_priority_order() {
        let idle = RenewalState::default();
        assert_eq!(availability(idle, facts(), 0), Ok(()));
        assert_eq!(availability(idle, RenewalFacts { demo: true, ..facts() }, 0), Err(RenewalUnavailable::Demo));
        assert_eq!(availability(idle, RenewalFacts { can_start: false, ..facts() }, 0), Err(RenewalUnavailable::CannotStart));
        assert_eq!(availability(idle, RenewalFacts { settling: true, ..facts() }, 0), Err(RenewalUnavailable::Settling));
        let running = apply(idle, Accepted { attempt: 1 });
        assert_eq!(availability(running, facts(), 0), Err(RenewalUnavailable::Running));
    }
}
