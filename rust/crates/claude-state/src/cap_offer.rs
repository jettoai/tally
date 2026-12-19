//! What becomes of a wall's resume offer once it is past its life, or once it is pending (B-5936). Pure
//! numbers in, one word out; the supervisor only wires it. Times are epoch seconds.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WallOffer {
    /// Still within its life, or pending and waiting for the gates: the ordinary tick decides.
    Live,
    /// Past its life and not yet marked: mark it pending and bind it to this child.
    Pend,
    /// Pending, and a different child is in the window now: the work is not in there to resume.
    OtherChild,
    /// The conversation answered on its own after the wall: the line is not wanted.
    Answered,
}

/// `at` is the wall, `dialog_at` the last tick the ownership dialog stood, `pending_at` the pending mark,
/// `bound` the child it was bound to, `answered_at` the conversation's newest main-chain event.
/// The answer is judged against the WALL, not against the pending mark: a child that was copied over keeps
/// its old timestamps, so an event after the wall is the conversation's own.
#[allow(clippy::too_many_arguments)]
pub fn wall_offer(at: f64, dialog_at: Option<f64>, pending_at: Option<f64>, bound: Option<i32>, child: i32,
                  answered_at: Option<f64>, now: f64, life: f64) -> WallOffer {
    if pending_at.is_some() && bound.is_some_and(|b| b != child) {
        return WallOffer::OtherChild;
    }
    let expired = now - at.max(dialog_at.unwrap_or(at)) > life;
    if pending_at.is_none() && !expired {
        return WallOffer::Live;
    }
    if answered_at.is_some_and(|a| a > at) {
        return WallOffer::Answered;
    }
    if pending_at.is_none() { WallOffer::Pend } else { WallOffer::Live }
}

#[cfg(test)]
mod tests {
    use super::*;
    const LIFE: f64 = 1800.0;
    // wall at 1000; every expectation is a literal from the brief, not computed by the function
    fn offer(dialog_at: Option<f64>, pending_at: Option<f64>, bound: Option<i32>, child: i32, answered_at: Option<f64>, now: f64) -> WallOffer {
        wall_offer(1000.0, dialog_at, pending_at, bound, child, answered_at, now, LIFE)
    }

    #[test]
    fn within_its_life_nothing_changes_even_when_the_conversation_answered() {
        assert_eq!(offer(None, None, None, 7, None, 1000.0 + 1799.0), WallOffer::Live);
        assert_eq!(offer(None, None, None, 7, Some(1000.0 + 600.0), 1000.0 + 1799.0), WallOffer::Live);
    }

    #[test]
    fn past_its_life_an_answer_after_the_wall_drops_it_and_none_marks_it_pending() {
        assert_eq!(offer(None, None, None, 7, Some(1000.0 + 1800.5), 1000.0 + 1801.0), WallOffer::Answered);
        assert_eq!(offer(None, None, None, 7, Some(1000.0 + 600.0), 1000.0 + 1801.0), WallOffer::Answered);
        assert_eq!(offer(None, None, None, 7, Some(1000.0 - 5.0), 1000.0 + 1801.0), WallOffer::Pend);
        assert_eq!(offer(None, None, None, 7, None, 1000.0 + 1801.0), WallOffer::Pend);
    }

    #[test]
    fn the_dialog_that_stood_pushes_the_end_of_the_life() {
        assert_eq!(offer(Some(1000.0 + 1500.0), None, None, 7, None, 1000.0 + 1801.0), WallOffer::Live);
        assert_eq!(offer(Some(1000.0 + 1500.0), None, None, 7, None, 1000.0 + 3301.0), WallOffer::Pend);
    }

    #[test]
    fn a_pending_offer_is_bound_to_its_child_and_ends_on_an_answer_after_the_wall() {
        let p = Some(1000.0 + 1801.0);
        assert_eq!(offer(None, p, Some(7), 7, None, 1000.0 + 1803.0), WallOffer::Live);
        assert_eq!(offer(None, p, Some(7), 8, None, 1000.0 + 1803.0), WallOffer::OtherChild);
        assert_eq!(offer(None, p, Some(7), 7, Some(1000.0 + 1802.0), 1000.0 + 1803.0), WallOffer::Answered);
        // an answer from before the pending mark but after the wall counts too (it is the wall that is the line)
        assert_eq!(offer(None, p, None, 7, Some(1000.0 + 1700.0), 1000.0 + 1803.0), WallOffer::Answered);
        assert_eq!(offer(None, p, None, 7, Some(1000.0), 1000.0 + 1803.0), WallOffer::Live);
    }
}
