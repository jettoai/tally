//! The hook's side: what it keeps of Claude Code's SessionStart input and what it refuses to send.

use tally_terminal_host::claude_start::reporter::{packet_from, run, Outcome, MAX_INPUT};

const ID: &str = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";

fn input(extra: &str) -> String {
    format!(r#"{{"session_id":"{ID}","transcript_path":"/h/projects/p/{ID}.jsonl","cwd":"/p","hook_event_name":"SessionStart","source":"resume"{extra}}}"#)
}

#[test]
fn only_the_naming_fields_of_a_session_start_input_are_kept() {
    let p = packet_from(input(r#","model":"m","prompt_id":"x","scratchpad_dir":"/s","secret":"SYNTHETIC-SECRET""#).as_bytes(), "nn", 77).unwrap();
    assert_eq!((p.v, p.pid, p.nonce.as_str(), p.event.as_str(), p.source.as_str()), (1, 77, "nn", "SessionStart", "resume"));
    assert_eq!((p.session_id.as_str(), p.cwd.as_str()), (ID, "/p"));
    assert!(!serde_json::to_string(&p).unwrap().contains("SYNTHETIC-SECRET"));
}

#[test]
fn input_that_is_not_a_whole_session_start_is_not_sent() {
    let big = format!("{}{}", input(""), " ".repeat(MAX_INPUT));
    for (text, want) in [
        (big, Outcome::BadInput),
        ("not json".to_string(), Outcome::BadInput),
        (String::new(), Outcome::BadInput),
        (input("").replace("SessionStart", "Stop"), Outcome::NotSessionStart),
        (input("").replace("\"session_id\"", "\"session_idx\""), Outcome::BadInput),
        (input("").replace(&format!("\"{ID}\""), "7"), Outcome::BadInput),
        (input("").replace("\"source\":\"resume\"", "\"src\":\"resume\""), Outcome::BadInput),
    ] {
        assert_eq!(packet_from(text.as_bytes(), "nn", 1).err(), Some(want), "{}", &text[..text.len().min(60)]);
    }
}

#[test]
fn a_missing_or_dead_socket_is_unreachable_and_never_a_panic() {
    assert_eq!(run(input("").as_bytes(), "nn", "/private/tmp/tally-no-such-socket/s"), Outcome::Unreachable);
    assert_eq!(run(input("").as_bytes(), "nn", &"x".repeat(300)), Outcome::Unreachable);
}
