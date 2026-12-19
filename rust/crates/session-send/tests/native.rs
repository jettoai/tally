//! Every refusal of a native message as (sentence, kind, exit code). The expected values are written out
//! here, not derived from the code under test: they are what the Swift CLI printed before this crate decided.
use std::cell::RefCell;
use tally_session_send::native::*;
use tally_session_send::permit::WriteState;
use tally_session_send::request::Pin;
use tally_session_send::result::{ErrorKind, Refusal};

fn is(r: Option<Refusal>, kind: ErrorKind, rc: i32, message: &str) {
    let r = r.expect("a refusal");
    assert_eq!((r.kind, r.exit_code, r.message.as_str()), (kind, rc, message));
}

fn pin(conversation: Option<&str>) -> Pin {
    Pin {
        request_id: "r".into(),
        address: "t1".into(),
        provider: "claude".into(),
        supervisor_pid: 10,
        supervisor_start: "s".into(),
        child_pid: Some(11),
        child_start: Some("c".into()),
        conversation_id: conversation.map(Into::into),
        binding_id: "b".into(),
        deadline_ms: 0,
    }
}

#[test]
fn n01_a_stale_pin_is_rc_4_and_names_why() {
    is(
        pin_stale(Some("the window it was addressed to has closed or been replaced")),
        ErrorKind::StaleTarget,
        4,
        "stale: the window it was addressed to has closed or been replaced, so nothing was sent and it was not sent anywhere else",
    );
    assert!(pin_stale(None).is_none());
}

#[test]
fn n02_no_verified_pair_is_rc_3_and_names_the_missing_half() {
    let r = conversation("70324", None, None, Err(NativeMissing::Socket)).unwrap_err();
    assert_eq!((r.kind, r.exit_code), (ErrorKind::TargetUnavailable, 3));
    assert_eq!(
        r.message,
        "Session 70324 has no verified Claude native socket. Nothing was sent. Run tally session list to see the window's state."
    );
    let r = conversation("70324", None, None, Err(NativeMissing::Conversation)).unwrap_err();
    assert_eq!((r.kind, r.exit_code), (ErrorKind::TargetUnavailable, 3));
    assert_eq!(
        r.message,
        "Session 70324 has no verified conversation UUID bound to its Claude native socket. Nothing was sent. Run tally session list to see the window's state."
    );
    // the refusal no longer sends the caller to the terminal-input verb
    assert!(!r.message.contains("tally type"));
}

#[test]
fn n03_a_pinned_conversation_must_be_the_one_chosen_and_the_one_observed() {
    const SAID: &str = "stale: the window's conversation changed since the address was resolved, so nothing was sent and it was not sent anywhere else";
    let pinned = pin(Some("u1"));
    // no conversation recorded when the window was chosen
    assert_eq!(conversation("1", Some(&pinned), None, Ok("u1")).unwrap_err().message, SAID);
    // the inventory names another one now
    let r = conversation("1", Some(&pinned), Some("u1"), Ok("u2")).unwrap_err();
    assert_eq!((r.kind, r.exit_code, r.message.as_str()), (ErrorKind::StaleTarget, 4, SAID));
    // chosen and observed agree but the pin recorded a different one, or none
    assert_eq!(conversation("1", Some(&pin(Some("u9"))), Some("u2"), Ok("u2")).unwrap_err().message, SAID);
    assert_eq!(conversation("1", Some(&pin(None)), Some("u2"), Ok("u2")).unwrap_err().message, SAID);
    // all agree: the frame names it
    assert_eq!(conversation("1", Some(&pinned), Some("u1"), Ok("u1")).unwrap(), "u1");
}

#[test]
fn without_a_pin_the_chosen_conversation_wins_over_the_observed_one() {
    assert_eq!(conversation("1", None, Some("old"), Ok("new")).unwrap(), "old");
    assert_eq!(conversation("1", None, None, Ok("new")).unwrap(), "new");
}

#[test]
fn n04_n05_the_socket_path() {
    is(socket_entry(SocketEntry::Unreadable), ErrorKind::TargetUnavailable, 1, "Native socket is unavailable. Nothing was sent.");
    is(socket_entry(SocketEntry::Other), ErrorKind::Usage, 2, "Message target path is not a socket. Nothing was sent.");
    assert!(socket_entry(SocketEntry::Socket).is_none());
}

#[test]
fn n06_an_argument_body() {
    let said = "Message must be nonempty and at most 65536 bytes of UTF-8. Nothing was sent.";
    is(argv_text_problem(&"x".repeat(65_537)), ErrorKind::Usage, 2, said);
    assert!(argv_text_problem(&"x".repeat(65_536)).is_none(), "the limit is inclusive");
    // 21846 three-byte characters are 65538 bytes but only 21846 characters
    is(argv_text_problem(&"中".repeat(21_846)), ErrorKind::Usage, 2, said);
    assert!(argv_text_problem(&"中".repeat(21_845)).is_none());
    // Foundation's whitespace and newlines, and U+200B
    for blank in ["", " \n\t ", "\u{200B}", "\u{a0}", "\u{85}", "\u{2028}"] {
        is(argv_text_problem(blank), ErrorKind::Usage, 2, said);
    }
    assert!(argv_text_problem("hi").is_none());
}

#[test]
fn n07_a_file_body() {
    let said = "Message must be a nonempty UTF-8 file of at most 65536 bytes. Nothing was sent.";
    is(file_length_problem(None), ErrorKind::Usage, 2, said);
    is(file_length_problem(Some(65_537)), ErrorKind::Usage, 2, said);
    assert!(file_length_problem(Some(65_536)).is_none(), "the limit is inclusive");
    assert!(file_length_problem(Some(0)).is_none(), "an empty file is the text's to refuse");
    is(file_text_problem(None), ErrorKind::Usage, 2, said);
    is(file_text_problem(Some(" \n ")), ErrorKind::Usage, 2, said);
    assert!(file_text_problem(Some("hi")).is_none());
}

#[test]
fn n08_n09_n15_the_steps_that_end_one_way() {
    is(Some(failure(Failure::FrameEncoding)), ErrorKind::TargetUnavailable, 1, "Native message encoding failed. Nothing was sent.");
    is(Some(failure(Failure::MetadataEncoding)), ErrorKind::TargetUnavailable, 1, "Native message metadata encoding failed. Nothing was sent.");
    is(Some(failure(Failure::QueueStart)), ErrorKind::TargetUnavailable, 1, "Native queue could not start. Nothing was sent.");
}

#[test]
fn n10_n11_how_a_write_ended() {
    assert!(write_refusal(WriteState::Whole, false).is_none());
    assert!(write_refusal(WriteState::Whole, true).is_none(), "a whole write outranks a peer refusal");
    is(
        write_refusal(WriteState::Nothing, true),
        ErrorKind::StaleTarget,
        4,
        "stale: the process now listening on that socket is not the window this message was addressed to. Nothing was sent, and it was not sent anywhere else.",
    );
    is(
        write_refusal(WriteState::Partial, true),
        ErrorKind::StaleTarget,
        4,
        "stale: the process now listening on that socket is not the window this message was addressed to. Part of the frame may have been written before that, and no more of it was sent.",
    );
    for state in [WriteState::Nothing, WriteState::Partial] {
        is(write_refusal(state, false), ErrorKind::TargetUnavailable, 1, "Native socket write failed. Delivery is unknown; no retry was made.");
    }
}

#[test]
fn n12_n13_n14_codex() {
    is(codex_home_problem(false), ErrorKind::Usage, 2, "Message target home does not exist. Nothing was sent.");
    assert!(codex_home_problem(true).is_none());
    is(codex_text_problem("a\0b"), ErrorKind::Usage, 2, "Codex messages cannot contain NUL bytes. Nothing was sent.");
    assert!(codex_text_problem("ab").is_none());
    is(codex_executable_problem("codex"), ErrorKind::Usage, 2, "Could not resolve a native Codex executable. Nothing was sent.");
    assert!(codex_executable_problem("/usr/local/bin/codex").is_none());
}

struct Facts<'a> {
    start: Option<&'a str>,
    conversation: Option<&'a str>,
    stale: Option<&'a str>,
    asked: RefCell<Vec<&'static str>>,
}

impl PeerFacts for Facts<'_> {
    fn start(&self, _: u32) -> Option<String> {
        self.asked.borrow_mut().push("start");
        self.start.map(Into::into)
    }
    fn conversation(&self) -> Option<String> {
        self.asked.borrow_mut().push("conversation");
        self.conversation.map(Into::into)
    }
    fn stale(&self) -> Option<String> {
        self.asked.borrow_mut().push("stale");
        self.stale.map(Into::into)
    }
}

fn peer(pid: u32, start: Option<&str>, conversation: Option<&str>, stale: Option<&str>) -> (bool, Vec<&'static str>) {
    let facts = Facts { start, conversation, stale, asked: RefCell::new(vec![]) };
    let accepted = peer_accepts(&pin(Some("u1")), "u1", pid, &facts);
    (accepted, facts.asked.into_inner())
}

#[test]
fn the_peer_is_asked_pid_start_then_conversation_then_freshness_and_stops_at_the_first_no() {
    assert_eq!(peer(11, Some("c"), Some("u1"), None), (true, vec!["start", "conversation", "stale"]));
    // no start: nothing else is read
    assert_eq!(peer(11, None, Some("u1"), None), (false, vec!["start"]));
    // another pid, another start
    assert_eq!(peer(12, Some("c"), Some("u1"), None), (false, vec!["start"]));
    assert_eq!(peer(11, Some("other"), Some("u1"), None), (false, vec!["start"]));
    // the inventory names another conversation, or none
    assert_eq!(peer(11, Some("c"), Some("u2"), None), (false, vec!["start", "conversation"]));
    assert_eq!(peer(11, Some("c"), None, None), (false, vec!["start", "conversation"]));
    // the pin went stale
    assert_eq!(peer(11, Some("c"), Some("u1"), Some("gone")), (false, vec!["start", "conversation", "stale"]));
}

#[test]
fn the_peer_must_be_the_conversation_the_pin_recorded() {
    let facts = Facts { start: Some("c"), conversation: Some("u1"), stale: None, asked: RefCell::new(vec![]) };
    assert!(!peer_accepts(&pin(Some("u9")), "u1", 11, &facts), "the frame names a conversation the pin does not");
    assert!(!peer_accepts(&pin(None), "u1", 11, &facts));
}
