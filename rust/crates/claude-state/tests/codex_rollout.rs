//! Rollout reader: turn facts out of bytes arriving in any chunking.
use claude_state::codex::Rollout;

const LOG: &str = include_str!("fixtures/codex/root-turns.jsonl");

fn lines() -> Vec<&'static str> {
    LOG.split_inclusive('\n').collect()
}

fn read(upto: usize) -> Rollout {
    let mut r = Rollout::default();
    r.feed(lines()[..upto].concat().as_bytes());
    r
}

#[test]
fn turns_open_and_close_in_file_order() {
    let facts = |n| {
        let r = read(n);
        (r.turn_open(), r.turn_seen(), r.background_call_seen(), r.incomplete())
    };
    assert_eq!(facts(1), (false, false, false, false), "session_meta alone");
    assert_eq!(facts(2), (true, true, false, false), "turn A started");
    assert_eq!(facts(3), (true, true, false, false), "an ordinary tool call is not background work");
    assert_eq!(facts(4), (false, true, false, false), "turn A completed");
    assert_eq!(facts(5), (true, true, false, false), "turn B started");
    assert_eq!(facts(6), (true, true, true, false), "a spawn call is seen");
    assert_eq!(facts(7), (false, true, true, false), "an abort closes the turn, the spawn stays seen");
}

#[test]
fn any_chunking_reads_the_same() {
    let all = LOG.as_bytes();
    for size in [1, 2, 7, 64, 1000] {
        let mut r = Rollout::default();
        for chunk in all.chunks(size) {
            r.feed(chunk);
        }
        assert!(!r.turn_open() && r.turn_seen() && r.background_call_seen() && !r.incomplete(), "chunk {size}");
    }
}

#[test]
fn a_partial_line_waits_for_its_newline() {
    let mut r = Rollout::default();
    let second = lines()[1];
    r.feed(&second.as_bytes()[..second.len() - 1]);
    assert!(r.incomplete() && !r.turn_open(), "the start record is not read before its newline");
    r.feed(b"\n");
    assert!(!r.incomplete() && r.turn_open());
}

#[test]
fn feeding_the_same_bytes_twice_does_not_double_count() {
    let mut r = read(2);
    r.feed(lines()[3].as_bytes());
    r.feed(lines()[3].as_bytes());
    assert!(!r.turn_open());
}

#[test]
fn a_garbled_turn_record_makes_the_reader_incomplete() {
    let mut r = Rollout::default();
    r.feed(b"{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"\n");
    assert!(r.incomplete());
    let mut r = Rollout::default();
    r.feed(b"{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n");
    assert!(r.incomplete(), "a turn record without a turn id cannot be matched to its end");
}

#[test]
fn an_oversized_response_item_is_skipped_and_the_next_line_still_reads() {
    let mut r = Rollout::default();
    let mut big = br#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"response_item","payload":{"type":"custom_tool_call_output","output":""#.to_vec();
    big.extend(std::iter::repeat_n(b'x', 2 << 20));
    big.extend(b"\"}}\n");
    for chunk in big.chunks(100_000) {
        r.feed(chunk);
    }
    assert!(!r.incomplete() && !r.background_call_seen(), "a skipped tool output is not a gap in the turn records");
    r.feed(lines()[1].as_bytes());
    assert!(r.turn_open());
}

#[test]
fn an_oversized_compaction_snapshot_is_skipped_like_a_response_item() {
    let mut r = Rollout::default();
    let mut big = br#"{"timestamp":"2026-12-07T10:00:00.000Z","ordinal":3,"type":"compacted","payload":{"message":""#.to_vec();
    big.extend(std::iter::repeat_n(b'x', 2 << 20));
    big.extend(b"\"}}\n");
    r.feed(&big);
    assert!(!r.incomplete());
}

#[test]
fn an_oversized_record_that_is_not_a_response_item_is_a_gap() {
    let mut r = Rollout::default();
    let mut big = br#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"event_msg","payload":{"type":"agent_message","message":""#.to_vec();
    big.extend(std::iter::repeat_n(b'x', 2 << 20));
    big.extend(b"\"}}\n");
    r.feed(&big);
    assert!(r.incomplete());
}

/// A resumed conversation whose last process died mid-turn leaves a start with no end behind it.
#[test]
fn records_older_than_this_launch_belong_to_a_previous_process() {
    let since = |t: &str| claude_state::parse_timestamp(t).unwrap();
    let mut r = Rollout::new(since("2026-12-07T10:00:03.500Z"));
    r.feed(lines()[..2].concat().as_bytes()); // turn A started at :01
    assert!(!r.turn_open() && !r.turn_seen(), "the old start is not an open turn");
    r.feed(lines()[4].as_bytes()); // turn B started at :04
    assert!(r.turn_open() && r.turn_seen());
    let mut r = Rollout::new(since("2026-12-07T10:00:05.500Z"));
    r.feed(lines()[..6].concat().as_bytes()); // everything up to the spawn call at :05
    assert!(!r.turn_seen() && !r.background_call_seen(), "an old spawn call is not this process's background work");
}

fn big_line(head: &str, tail: &str) -> Vec<u8> {
    let mut big = head.as_bytes().to_vec();
    big.extend(std::iter::repeat_n(b'x', 2 << 20));
    big.extend(tail.as_bytes());
    big
}

/// Codex keeps `last_agent_message` in the completion record, so the record that ends a turn can be big.
#[test]
fn an_oversized_turn_completion_still_closes_its_turn() {
    let mut r = read(2);
    assert!(r.turn_open());
    r.feed(&big_line(
        r#"{"timestamp":"2026-12-07T10:00:03.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"0a000000-0000-4000-8000-00000000000a","last_agent_message":""#,
        "\"}}\n",
    ));
    assert!(!r.turn_open() && r.turn_seen() && !r.incomplete());
}

#[test]
fn an_oversized_spawn_call_is_still_background_work() {
    let mut r = Rollout::default();
    r.feed(&big_line(
        r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"response_item","payload":{"type":"function_call","name":"spawn_agent","arguments":""#,
        "\",\"call_id\":\"c\"}}\n",
    ));
    assert!(r.background_call_seen() && !r.incomplete());
}

#[test]
fn an_oversized_exec_answer_that_says_the_process_lives_is_background_work() {
    let mut r = Rollout::default();
    r.feed(br#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{}","call_id":"e"}}"#);
    r.feed(b"\n");
    r.feed(&big_line(
        r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"response_item","payload":{"type":"function_call_output","call_id":"e","output":"Wall time: 1.0 seconds\nProcess running with session ID 7\nOutput:\n"#,
        "\"}}\n",
    ));
    assert!(r.background_call_seen() && !r.incomplete());
}

#[test]
fn an_oversized_exec_call_cannot_be_matched_to_its_answer_so_it_counts() {
    let mut r = Rollout::default();
    r.feed(&big_line(
        r#"{"timestamp":"2026-12-07T10:00:00.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":""#,
        "\",\"call_id\":\"e\"}}\n",
    ));
    assert!(r.background_call_seen() && !r.incomplete());
}

/// Shapes read off a real Codex 0.177.3 parent rollout (ids masked): `SubAgentActivity` started and
/// completed, a spawn call under namespace `collaboration` answered `{"task_name":..}`.
const AGENTS: &str = include_str!("fixtures/codex/subagent-activity.jsonl");

fn agent_lines() -> Vec<&'static str> {
    AGENTS.split_inclusive('\n').collect()
}

fn agents_after(n: usize) -> Option<Vec<(String, Option<String>)>> {
    let mut r = Rollout::default();
    r.feed(agent_lines()[..n].concat().as_bytes());
    r.agents().map(|v| v.into_iter().map(|a| (a.thread_id[..2].to_string(), a.origin_turn.map(|t| t[..2].to_string()))).collect())
}

fn both(a: &str, b: &str) -> Vec<(String, Option<String>)> {
    [a, b].map(|t| (t.to_string(), Some("0a".to_string()))).to_vec()
}

#[test]
fn subagent_activity_counts_direct_children() {
    assert_eq!(agents_after(2), Some(vec![]), "a turn and no spawn: known none");
    assert_eq!(agents_after(5), Some(vec![("a1".into(), Some("0a".into()))]), "started, then its spawn answer");
    assert_eq!(agents_after(8), Some(both("a1", "b2")), "two started, origin is the turn named on the activity");
    assert_eq!(agents_after(9), Some(both("a1", "b2")), "another thread's started is not this window's");
    assert_eq!(agents_after(10), Some(vec![("b2".into(), Some("0a".into()))]), "one completed");
    assert_eq!(agents_after(11), agents_after(10), "interacted changes nothing");
}

#[test]
fn an_activity_this_reader_cannot_place_is_unknown_not_none() {
    let rest = |extra: &str| {
        let mut r = Rollout::default();
        r.feed(agent_lines()[..8].concat().as_bytes());
        r.feed(extra.as_bytes());
        r.agents()
    };
    let item = |kind: &str, agent: &str| {
        format!(r#"{{"timestamp":"2026-12-12T09:34:00.000Z","type":"event_msg","payload":{{"type":"item_completed","thread_id":"0c000000-0000-4000-8000-00000000000c","turn_id":"0a","item":{{"type":"SubAgentActivity","kind":"{kind}","agent_thread_id":"{agent}"}}}}}}"#) + "\n"
    };
    assert_eq!(rest(&item("completed", "ee")), None, "completed for an agent never seen starting");
    assert_eq!(rest(&item("paused", "a1000000-0000-4000-8000-0000000000a1")), None, "a kind nobody has seen");
    assert!(rest(&item("completed", "a1000000-0000-4000-8000-0000000000a1")).is_some());
}

#[test]
fn an_accepted_spawn_with_no_start_or_an_unread_rollout_is_unknown() {
    let lines = agent_lines();
    // Lines 1-3 then the answer (5): the spawn was accepted, no activity says an agent started.
    let mut r = Rollout::default();
    r.feed([lines[0], lines[1], lines[2], lines[4]].concat().as_bytes());
    assert_eq!(r.agents(), None);
    // The same rollout cut inside a line is not read to its end.
    let mut r = Rollout::default();
    r.feed(lines[..8].concat().as_bytes());
    r.feed(&lines[8].as_bytes()[..40]);
    assert_eq!(r.agents(), None);
}

#[test]
fn an_mcp_tool_that_shares_the_name_is_not_a_spawn() {
    let call = |ns: &str, name: &str| {
        format!(r#"{{"timestamp":"2026-12-12T09:31:00.000Z","type":"response_item","payload":{{"type":"function_call","name":"{name}","namespace":"{ns}","call_id":"m1"}}}}"#) + "\n"
    };
    let out = r#"{"timestamp":"2026-12-12T09:31:01.000Z","type":"response_item","payload":{"type":"function_call_output","call_id":"m1","output":"{\"task_name\":\"x\"}"}}"#.to_string() + "\n";
    let facts = |ns: &str, name: &str| {
        let mut r = Rollout::default();
        r.feed((call(ns, name) + &out).as_bytes());
        r.background_call_seen()
    };
    assert!(!facts("mcp__srv__", "spawn_agent"), "namespace of an MCP server");
    assert!(!facts("", "mcp__srv__spawn_agent"), "an MCP tool name");
    assert!(facts("collaboration", "spawn_agent"), "the real one still counts");
}
