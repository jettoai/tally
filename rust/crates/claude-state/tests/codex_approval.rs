//! The root approval dialog of Codex 0.177.3 (`blocked:kind=permission`, no id): when it opened, when it
//! closed, and that two of them never share a number. The bytes are the sampled sequence of startup.tsv.
use claude_state::codex::{Approval, ChildStamp, Window};

const IDLE: &str = "\x1b]7501;state=idle:app=codex\x1b\\";
const WORKING: &str = "\x1b]7501;state=working:app=codex\x1b\\";
const BLOCKED: &str = "\x1b]7501;state=blocked:app=codex:kind=permission\x1b\\";
const CLEAR: &str = "\x1b]7501;state=clear\x1b\\";
const NAMED_CLEAR: &str = "\x1b]7501;state=clear:id=startup/trust\x1b\\";

fn child(pid: u32) -> ChildStamp {
    ChildStamp { pid, start: None }
}

fn ap(ordinal: u32, since_ms: i64, open: bool) -> Approval {
    Approval { ordinal, since_ms, open }
}

#[test]
fn the_sampled_sequence_in_one_read_opens_and_closes_one_dialog() {
    let mut w = Window::new(0.0);
    w.feed_output_at(&child(1), format!("{IDLE}{WORKING}{BLOCKED}{WORKING}{IDLE}{CLEAR}").as_bytes(), 1000);
    let a = w.take_approvals();
    assert_eq!(a.edges, vec![ap(1, 1000, true), ap(1, 1000, false)]);
    assert_eq!((a.standing, a.closed_ms), (None, Some(1000)));
    assert!(w.take_approvals().edges.is_empty(), "taken once");
}

#[test]
fn every_split_point_stamps_a_report_with_the_read_that_finished_it() {
    let full = format!("{IDLE}{WORKING}{BLOCKED}{WORKING}");
    let (opened_at, closed_at) = (IDLE.len() + WORKING.len() + BLOCKED.len(), full.len());
    for cut in 0..=full.len() {
        let mut w = Window::new(0.0);
        w.feed_output_at(&child(1), &full.as_bytes()[..cut], 1000);
        w.feed_output_at(&child(1), &full.as_bytes()[cut..], 2000);
        let a = w.take_approvals();
        let (since, closed) = (if cut >= opened_at { 1000 } else { 2000 }, if cut >= closed_at { 1000 } else { 2000 });
        assert_eq!(a.edges, vec![ap(1, since, true), ap(1, since, false)], "cut {cut}");
        assert_eq!(a.closed_ms, Some(closed), "cut {cut}");
    }
}

#[test]
fn blocked_working_blocked_is_two_dialogs_even_in_the_same_millisecond() {
    let mut w = Window::new(0.0);
    w.feed_output_at(&child(1), format!("{BLOCKED}{WORKING}{BLOCKED}").as_bytes(), 1000);
    let a = w.take_approvals();
    assert_eq!(a.edges, vec![ap(1, 1000, true), ap(1, 1000, false), ap(2, 1000, true)]);
    assert_eq!(a.standing, Some(ap(2, 1000, true)));
}

#[test]
fn a_repeated_blocked_and_a_named_clear_leave_the_dialog_alone_and_a_root_clear_closes_it() {
    let mut w = Window::new(0.0);
    w.feed_output_at(&child(1), BLOCKED.as_bytes(), 1000);
    w.feed_output_at(&child(1), format!("{BLOCKED}{NAMED_CLEAR}").as_bytes(), 2000);
    let a = w.take_approvals();
    assert_eq!((a.edges, a.standing), (vec![ap(1, 1000, true)], Some(ap(1, 1000, true))));
    w.feed_output_at(&child(1), CLEAR.as_bytes(), 3000);
    let a = w.take_approvals();
    assert_eq!((a.edges, a.standing, a.closed_ms), (vec![ap(1, 1000, false)], None, Some(3000)));
}

#[test]
fn a_new_child_forgets_the_open_dialog_but_not_the_count() {
    let mut w = Window::new(0.0);
    w.feed_output_at(&child(1), BLOCKED.as_bytes(), 1000);
    w.take_approvals();
    w.feed_output_at(&child(2), IDLE.as_bytes(), 2000);
    assert_eq!(w.take_approvals().standing, None);
    w.feed_output_at(&child(2), BLOCKED.as_bytes(), 3000);
    assert_eq!(w.take_approvals().standing, Some(ap(2, 3000, true)));
}

#[test]
fn a_named_dialog_and_other_root_states_are_not_approvals() {
    let mut w = Window::new(0.0);
    w.feed_output_at(&child(1), "\x1b]7501;state=blocked:app=codex:kind=permission:id=startup/trust\x1b\\\x1b]7501;state=blocked:app=codex:kind=question\x1b\\".as_bytes(), 1000);
    let a = w.take_approvals();
    assert_eq!((a.edges, a.standing), (vec![], None));
}
