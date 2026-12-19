//! Claude Esc-stop evidence (src/interrupt.rs). Records are built in the shapes read off real Claude Code
//! 2.1.33x transcripts (de-identified: ids are made up, the key sets and chains are the real ones):
//! form 1 `[Request interrupted by user]` chained through an attachment, form 2 `... for tool use`
//! chained through a tool_result. Every expected value is a literal, not something the judge computed.
use claude_state::interrupt::{active_turn, Active, Outcome, Watch};
use serde_json::{json, Value};

const SESSION: &str = "sess-1";

fn line(v: Value) -> String {
    format!("{v}\n")
}

fn rec(ty: &str, uuid: &str, parent: Option<&str>) -> Value {
    json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": SESSION, "timestamp": "2026-12-08T10:00:00.000Z"})
}

fn prompt(uuid: &str, text: &str) -> String {
    let mut v = rec("user", uuid, None);
    v["message"] = json!({"role": "user", "content": text});
    line(v)
}

fn asst(uuid: &str, parent: &str) -> String {
    let mut v = rec("assistant", uuid, Some(parent));
    v["message"] = json!({"role": "assistant", "content": [{"type": "text", "text": "ok"}]});
    line(v)
}

fn tool_result(uuid: &str, parent: &str) -> String {
    let mut v = rec("user", uuid, Some(parent));
    v["message"] = json!({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "x"}]});
    line(v)
}

fn attachment(uuid: &str, parent: &str) -> String {
    line(rec("attachment", uuid, Some(parent)))
}

fn dur(uuid: &str, parent: &str) -> String {
    let mut v = rec("system", uuid, Some(parent));
    v["subtype"] = json!("turn_duration");
    line(v)
}

/// The harness-written marker, exactly as the real transcripts carry it.
fn marker_value(uuid: &str, parent: &str, text: &str) -> Value {
    let mut v = rec("user", uuid, Some(parent));
    v["message"] = json!({"role": "user", "content": [{"type": "text", "text": text}]});
    v["rowSource"] = json!("harness");
    v["interruptedMessageId"] = json!("msg-gone");
    v
}

fn marker(uuid: &str, parent: &str) -> String {
    line(marker_value(uuid, parent, "[Request interrupted by user]"))
}

fn marker_tool(uuid: &str, parent: &str) -> String {
    line(marker_value(uuid, parent, "[Request interrupted by user for tool use]"))
}

/// A turn A that is running: prompt + one assistant record.
fn running_a() -> String {
    prompt("A", "do the long thing") + &asst("a1", "A")
}

/// What `active_turn` reads, then a watch fed `before` and `after` the cursor it gave.
fn watch(before: &str, after: &str) -> Outcome {
    let Active::Running { turn_id, cursor } = active_turn(before.as_bytes()) else { panic!("A must be running") };
    assert_eq!(cursor, before.len());
    let mut w = Watch::new(&turn_id, cursor);
    w.feed(before.as_bytes());
    w.feed(after.as_bytes());
    w.outcome()
}

fn stopped(id: &str, successor: bool) -> Outcome {
    Outcome::Stopped { turn_id: id.into(), offset: 0, successor }
}

/// Offsets are real byte positions; the tests check which turn and kind, the offset separately.
fn same_but_offset(got: Outcome, want: Outcome) {
    match (got, want) {
        (Outcome::Stopped { turn_id: a, successor: s, offset }, Outcome::Stopped { turn_id: b, successor: t, .. }) => {
            assert_eq!((a, s), (b, t));
            assert!(offset > 0);
        }
        (g, w) => assert_eq!(g, w),
    }
}

#[test]
fn active_turn_names_the_one_open_turn() {
    let before = prompt("Z", "earlier") + &asst("z1", "Z") + &dur("z2", "z1") + &running_a();
    assert_eq!(active_turn(before.as_bytes()), Active::Running { turn_id: "A".into(), cursor: before.len() });
}

#[test]
fn active_turn_idle_ambiguous_and_partial() {
    let closed = running_a() + &dur("a2", "a1");
    assert_eq!(active_turn(closed.as_bytes()), Active::Idle);
    assert_eq!(active_turn(b""), Active::Idle);
    // A prompt with no assistant record yet is not a running turn (zero write, safe side).
    assert_eq!(active_turn(prompt("A", "hi").as_bytes()), Active::Idle);
    // An older turn that never closed next to the latest one: refuse to name either.
    let two = running_a() + &prompt("B", "next") + &asst("b1", "B");
    assert_eq!(active_turn(two.as_bytes()), Active::Unknown("ambiguous_open_turns"));
    let torn = running_a() + "{\"type\":\"assi";
    assert_eq!(active_turn(torn.as_bytes()), Active::Unknown("partial_record_at_tail"));
    // A turn interrupted earlier counts as ended.
    let interrupted = running_a() + &marker("m1", "a1");
    assert_eq!(active_turn(interrupted.as_bytes()), Active::Idle);
}

#[test]
fn form_1_marker_through_an_attachment_stops_a() {
    let after = attachment("t1", "a1") + &marker("m1", "t1");
    same_but_offset(watch(&running_a(), &after), stopped("A", false));
}

#[test]
fn form_2_for_tool_use_through_a_tool_result_stops_a() {
    let before = running_a() + &tool_result("r1", "a1");
    same_but_offset(watch(&before, &marker_tool("m1", "r1")), stopped("A", false));
}

#[test]
fn only_a_successors_interrupt_is_reported_as_the_successor() {
    // A closed on its own, B began after the key, and B was the one interrupted.
    let after = dur("a2", "a1") + &prompt("B", "next") + &asst("b1", "B") + &marker("m1", "b1");
    same_but_offset(watch(&running_a(), &after), stopped("B", true));
    // Same with A still open (B typed over it): the interrupt is B's, never A's.
    let after = prompt("B", "next") + &asst("b1", "B") + &marker("m1", "b1");
    same_but_offset(watch(&running_a(), &after), stopped("B", true));
}

#[test]
fn a_write_that_leaves_no_interrupt_record_is_never_stopped() {
    assert_eq!(watch(&running_a(), ""), Outcome::Open { new_records: false });
    // Something was written, but not an interrupt.
    let after = tool_result("r1", "a1") + &asst("a2", "r1");
    assert_eq!(watch(&running_a(), &after), Outcome::Open { new_records: true });
}

#[test]
fn a_natural_close_is_finished_not_stopped() {
    let o = watch(&running_a(), &dur("a2", "a1"));
    assert!(matches!(o, Outcome::Finished { ref turn_id, .. } if turn_id == "A"), "{o:?}");
}

#[test]
fn an_interrupt_from_before_the_cursor_is_not_this_keys() {
    let older = prompt("Z", "old") + &asst("z1", "Z") + &marker("zm", "z1");
    let before = older + &running_a();
    assert_eq!(watch(&before, ""), Outcome::Open { new_records: false });
}

#[test]
fn the_same_text_typed_by_a_person_is_a_prompt_not_an_interrupt() {
    let mut typed = rec("user", "m1", Some("a1"));
    typed["message"] = json!({"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]});
    assert_eq!(watch(&running_a(), &line(typed)), Outcome::Open { new_records: true });
    let as_string = prompt("m2", "[Request interrupted by user]");
    assert_eq!(watch(&running_a(), &as_string), Outcome::Open { new_records: true });
}

#[test]
fn a_marker_that_is_not_exactly_the_real_shape_is_ignored() {
    let mut sidechain = marker_value("m1", "a1", "[Request interrupted by user]");
    sidechain["isSidechain"] = json!(true);
    let mut other_session = marker_value("m2", "a1", "[Request interrupted by user]");
    other_session["sessionId"] = json!("sess-2");
    let mut no_message_id = marker_value("m3", "a1", "[Request interrupted by user]");
    no_message_id.as_object_mut().unwrap().remove("interruptedMessageId");
    let mut two_blocks = marker_value("m4", "a1", "[Request interrupted by user]");
    two_blocks["message"]["content"].as_array_mut().unwrap().push(json!({"type": "text", "text": "and more"}));
    let longer = marker_value("m5", "a1", "[Request interrupted by user] please stop");
    let orphan = marker_value("m6", "not-in-the-file", "[Request interrupted by user]");
    for v in [sidechain, other_session, no_message_id, two_blocks, longer, orphan] {
        assert_eq!(watch(&running_a(), &line(v.clone())), Outcome::Open { new_records: true }, "{v}");
    }
}

#[test]
fn an_unreadable_record_after_the_cursor_blocks_a_no_stop_answer_but_not_a_stop() {
    let o = watch(&running_a(), "not json at all\n");
    assert_eq!(o, Outcome::Unconfirmed("unreadable_record"));
    let after = "not json at all\n".to_string() + &marker("m1", "a1");
    same_but_offset(watch(&running_a(), &after), stopped("A", false));
}

#[test]
fn the_answer_does_not_depend_on_how_the_bytes_were_cut() {
    let before = running_a();
    let after = attachment("t1", "a1") + &marker("m1", "t1");
    let Active::Running { turn_id, cursor } = active_turn(before.as_bytes()) else { panic!() };
    let mut w = Watch::new(&turn_id, cursor);
    for b in before.bytes().chain(after.bytes()) {
        w.feed(&[b]);
    }
    same_but_offset(w.outcome(), stopped("A", false));
}

#[test]
fn a_turn_the_file_never_had_is_unconfirmed() {
    let mut w = Watch::new("nope", 10);
    w.feed(running_a().as_bytes());
    assert_eq!(w.outcome(), Outcome::Unconfirmed("requested_turn_not_in_record"));
}

/// The two real-shape fixtures (de-identified chains cut from Claude Code 2.1.33x transcripts): the
/// last line is the harness marker, everything before it is what the supervisor would have read.
fn real(name: &str) -> (String, String) {
    let all = std::fs::read_to_string(format!("{}/tests/fixtures/interrupt/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap();
    let cut = all[..all.len() - 1].rfind('\n').unwrap() + 1;
    (all[..cut].to_string(), all[cut..].to_string())
}

#[test]
fn real_transcripts_both_interrupt_forms_stop_the_open_turn() {
    for name in ["claude-2.1.33x-interrupted-by-user.jsonl", "claude-2.1.33x-interrupted-for-tool-use.jsonl"] {
        let (before, marker) = real(name);
        let Active::Running { turn_id, cursor } = active_turn(before.as_bytes()) else { panic!("{name}: not running") };
        assert_eq!(cursor, before.len(), "{name}");
        // Without the marker nothing is stopped; with it, the very turn that was open is.
        let mut w = Watch::new(&turn_id, cursor);
        w.feed(before.as_bytes());
        assert_eq!(w.outcome(), Outcome::Open { new_records: false }, "{name}");
        w.feed(marker.as_bytes());
        let Outcome::Stopped { turn_id: stopped, successor, offset } = w.outcome() else { panic!("{name}: not stopped") };
        assert_eq!((stopped, successor, offset), (turn_id, false, cursor), "{name}");
    }
}

#[test]
fn real_transcript_marker_with_a_typed_look_alike_is_not_a_stop() {
    let (before, marker) = real("claude-2.1.33x-interrupted-by-user.jsonl");
    let Active::Running { turn_id, cursor } = active_turn(before.as_bytes()) else { panic!() };
    // The harness fields gone: what is left is a person typing the same words.
    let mut v: Value = serde_json::from_str(&marker).unwrap();
    v.as_object_mut().unwrap().remove("rowSource");
    let mut w = Watch::new(&turn_id, cursor);
    w.feed(before.as_bytes());
    w.feed(line(v).as_bytes());
    assert_eq!(w.outcome(), Outcome::Open { new_records: true });
}

#[test]
fn a_marker_after_the_cursor_that_chains_to_an_older_turn_is_nobodys_stop() {
    // Z was a prompt that never got an answer (no assistant record, so not "open"); A is running.
    let before = prompt("Z", "slash command") + &running_a();
    assert_eq!(watch(&before, &marker("m1", "Z")), Outcome::Open { new_records: true });
}

#[test]
fn a_stop_already_recorded_before_the_cursor_is_not_this_keys() {
    let before = running_a() + &marker("m1", "a1");
    let mut w = Watch::new("A", before.len());
    w.feed(before.as_bytes());
    assert_eq!(w.outcome(), Outcome::Open { new_records: false });
}
