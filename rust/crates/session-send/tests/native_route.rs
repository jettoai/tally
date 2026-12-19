//! Whether a supervised Claude window can be reached natively, decided from what the inventory read. The
//! expected values are written out here: a window nobody has typed in has a socket, a conversation UUID
//! from the status line and the child's stamp, and no usage reading yet (the 2026-12-15 diskcare window).
use tally_session_send::native::*;
use tally_session_send::request::Pin;

const UUID: &str = "11111111-2222-3333-4444-555555555555";
const OTHER: &str = "66666666-7777-8888-9999-000000000000";
const CHILD: Stamp = Stamp { pid: 16561, started_at: 1_800_000_000_000_000 };

fn reported(id: &str, by: Stamp) -> Option<Reported<'_>> {
    Some(Reported { id, claude_code: by })
}

/// A window with a socket, an account and the child's own report, and nothing else.
fn untouched<'a>() -> RouteFacts<'a> {
    RouteFacts { socket: true, account: Some("claude:.claude"), usage: None, reported: reported(UUID, CHILD), child: Some(CHILD) }
}

#[test]
fn a_window_nobody_typed_in_is_reachable_on_the_report_alone() {
    // binding before usage: socket + UUID + account, no `.session`
    assert_eq!(claude_route(&untouched()), Ok(UUID.to_string()));
}

#[test]
fn a_usage_reading_that_agrees_changes_nothing() {
    let usage = Some(UsageReading { account: "claude:.claude", conversation: Some(UUID) });
    assert_eq!(claude_route(&RouteFacts { usage, ..untouched() }), Ok(UUID.to_string()));
    // a reading that has not named a conversation yet is no witness against the report
    let usage = Some(UsageReading { account: "claude:.claude", conversation: None });
    assert_eq!(claude_route(&RouteFacts { usage, ..untouched() }), Ok(UUID.to_string()));
}

#[test]
fn a_missing_socket_is_named_first() {
    assert_eq!(claude_route(&RouteFacts { socket: false, ..untouched() }), Err(NativeMissing::Socket));
    assert_eq!(
        claude_route(&RouteFacts { socket: false, reported: None, account: None, ..untouched() }),
        Err(NativeMissing::Socket)
    );
}

#[test]
fn no_report_or_no_account_is_a_missing_conversation_binding() {
    assert_eq!(claude_route(&RouteFacts { reported: None, ..untouched() }), Err(NativeMissing::Conversation));
    assert_eq!(claude_route(&RouteFacts { account: None, ..untouched() }), Err(NativeMissing::Conversation));
    assert_eq!(claude_route(&RouteFacts { child: None, ..untouched() }), Err(NativeMissing::Conversation));
    // not a UUID
    assert_eq!(claude_route(&RouteFacts { reported: reported("invalid", CHILD), ..untouched() }), Err(NativeMissing::Conversation));
    assert_eq!(claude_route(&RouteFacts { reported: reported("", CHILD), ..untouched() }), Err(NativeMissing::Conversation));
}

#[test]
fn a_report_from_another_child_or_a_reused_pid_binds_nothing() {
    // the child before last
    let before = Stamp { pid: 16100, started_at: CHILD.started_at - 5_000_000 };
    assert_eq!(claude_route(&RouteFacts { reported: reported(UUID, before), ..untouched() }), Err(NativeMissing::Conversation));
    // the same pid, started later: a reused pid
    let reused = Stamp { started_at: CHILD.started_at + 1, ..CHILD };
    assert_eq!(claude_route(&RouteFacts { child: Some(reused), ..untouched() }), Err(NativeMissing::Conversation));
}

#[test]
fn a_usage_reading_that_disagrees_refuses() {
    // a handoff the reading did not keep up with
    let moved = Some(UsageReading { account: "claude:.claudeMOVED", conversation: Some(UUID) });
    assert_eq!(claude_route(&RouteFacts { usage: moved, ..untouched() }), Err(NativeMissing::Conversation));
    // a /clear the report did not keep up with, or the other way round
    let cleared = Some(UsageReading { account: "claude:.claude", conversation: Some(OTHER) });
    assert_eq!(claude_route(&RouteFacts { usage: cleared, ..untouched() }), Err(NativeMissing::Conversation));
}

#[test]
fn the_send_address_follows_the_tail_and_falls_back_to_the_childs_report() {
    assert_eq!(published_conversation(Some(OTHER), reported(UUID, CHILD), Some(CHILD)), Some(OTHER.to_string()));
    assert_eq!(published_conversation(None, reported(UUID, CHILD), Some(CHILD)), Some(UUID.to_string()));
    let reused = Stamp { started_at: CHILD.started_at + 1, ..CHILD };
    assert_eq!(published_conversation(None, reported(UUID, CHILD), Some(reused)), None);
    assert_eq!(published_conversation(None, reported("invalid", CHILD), Some(CHILD)), None);
    assert_eq!(published_conversation(None, None, Some(CHILD)), None);
}

fn pin(child_pid: u32, child_start: &str, conversation: Option<&str>) -> Pin {
    Pin {
        request_id: "r".into(),
        address: "t1".into(),
        provider: "claude".into(),
        supervisor_pid: 16347,
        supervisor_start: "s".into(),
        child_pid: Some(child_pid),
        child_start: Some(child_start.into()),
        conversation_id: conversation.map(Into::into),
        binding_id: "b".into(),
        deadline_ms: 0,
    }
}

struct Peer {
    start: Option<&'static str>,
    conversation: Option<&'static str>,
    stale: Option<&'static str>,
}

impl PeerFacts for Peer {
    fn start(&self, _pid: u32) -> Option<String> {
        self.start.map(Into::into)
    }
    fn conversation(&self) -> Option<String> {
        self.conversation.map(Into::into)
    }
    fn stale(&self) -> Option<String> {
        self.stale.map(Into::into)
    }
}

#[test]
fn the_pin_taken_before_the_first_turn_still_checks_the_listener_and_the_conversation() {
    // a pin resolved on the report alone names the conversation the window held then
    let pinned = pin(16561, "S", Some(UUID));
    let same = Peer { start: Some("S"), conversation: Some(UUID), stale: None };
    assert!(peer_accepts(&pinned, UUID, 16561, &same));
    // wrong peer: another pid, or the pid with another start time
    assert!(!peer_accepts(&pinned, UUID, 16562, &same));
    assert!(!peer_accepts(&pinned, UUID, 16561, &Peer { start: Some("NOT-S"), ..same }));
    assert!(!peer_accepts(&pinned, UUID, 16561, &Peer { start: None, ..same }));
    // same pid, same start, a /clear: the inventory names another conversation now
    assert!(!peer_accepts(&pinned, UUID, 16561, &Peer { conversation: Some(OTHER), ..same }));
    assert!(!peer_accepts(&pinned, UUID, 16561, &Peer { conversation: None, ..same }));
    // the pin went stale underneath
    assert!(!peer_accepts(&pinned, UUID, 16561, &Peer { stale: Some("moved"), ..same }));
}

#[test]
fn a_clear_after_the_pin_is_rc_4_and_a_window_without_a_bound_conversation_never_pins_one() {
    let pinned = pin(16561, "S", Some(UUID));
    let refused = conversation("16347", Some(&pinned), Some(UUID), Ok(OTHER)).unwrap_err();
    assert_eq!(refused.exit_code, 4);
    // a pin that recorded no conversation vouches for none: the frame is not sent
    let unbound = pin(16561, "S", None);
    assert_eq!(conversation("16347", Some(&unbound), None, Ok(UUID)).unwrap_err().exit_code, 4);
    // the whole way through: the report-only window, chosen and observed on the same conversation
    assert_eq!(conversation("16347", Some(&pinned), Some(UUID), Ok(UUID)), Ok(UUID.to_string()));
}
