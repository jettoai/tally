//! Whose each background task is: the root turn that started it and, for work a subagent started,
//! that subagent. Lines are authored in the shapes of tests/fixtures/background and claude_turn_stream.rs.
use claude_state::*;
use serde_json::{json, Value};

const SESSION: &str = "sess-1";
const GEN: u64 = 1;

fn rec(ty: &str, uuid: &str, parent: Option<&str>, secs: u32) -> Value {
    json!({"type": ty, "uuid": uuid, "parentUuid": parent, "isSidechain": false, "sessionId": SESSION,
           "timestamp": format!("2026-12-07T10:00:{secs:02}.000Z")})
}

fn prompt(uuid: &str, secs: u32) -> String {
    let mut v = rec("user", uuid, None, secs);
    v["message"] = json!({"role": "user", "content": "do it"});
    v.to_string()
}

fn asst(uuid: &str, parent: &str, secs: u32) -> String {
    let mut v = rec("assistant", uuid, Some(parent), secs);
    v["message"] = json!({"role": "assistant", "content": [{"type": "text", "text": "ok"}]});
    v.to_string()
}

fn close(uuid: &str, parent: &str, secs: u32) -> String {
    let mut v = rec("system", uuid, Some(parent), secs);
    v["subtype"] = json!("turn_duration");
    v.to_string()
}

/// A line whose tool result announced a background task.
fn launch(uuid: &str, parent: &str, secs: u32, result: Value) -> String {
    let mut v = rec("user", uuid, Some(parent), secs);
    v["message"] = json!({"role": "user", "content": [{"type": "tool_result", "content": "started"}]});
    v["toolUseResult"] = result;
    v.to_string()
}

/// What the supervisor does with one tick of new lines: the turn stream tells which turn each launch
/// line belongs to, the roster takes the events.
fn tick(stream: &mut ClaudeTurnStream, roster: &mut Roster, lines: &[String]) {
    stream.feed(SESSION, 0, lines);
    let origins = stream.take_origins();
    for l in lines {
        for e in transcript_events_with(l, &|u| origins.get(u).cloned(), None) {
            roster.observe(GEN, &e);
        }
    }
}

fn origins(r: &Roster) -> Vec<(String, Option<String>)> {
    let now = parse_timestamp("2026-12-07T10:30:00.000Z").unwrap();
    r.report(GEN, now).tasks.into_iter().map(|t| (t.key.id, t.origin_turn)).collect()
}

fn some(id: &str, turn: &str) -> (String, Option<String>) {
    (id.to_string(), Some(turn.to_string()))
}

#[test]
fn origin_turn_follows_the_prompt_chain() {
    let (mut stream, mut roster) = (ClaudeTurnStream::default(), Roster::default());
    // Turn p1 starts a background Bash; the turn is still open when the batch ends.
    tick(&mut stream, &mut roster, &[prompt("p1", 1), asst("a1", "p1", 2), launch("l1", "a1", 3, json!({"backgroundTaskId": "b1"}))]);
    // Turn p1 ends; p2 starts a Monitor.
    let monitor = json!({"taskId": "m1", "persistent": true, "timeoutMs": 0});
    tick(&mut stream, &mut roster, &[close("d1", "a1", 4), prompt("p2", 5), asst("a2", "p2", 6), launch("l2", "a2", 7, monitor)]);
    assert_eq!(origins(&roster), vec![some("b1", "p1"), some("m1", "p2")]);
}

#[test]
fn origin_survives_the_turn_closing_in_the_same_batch() {
    let (mut stream, mut roster) = (ClaudeTurnStream::default(), Roster::default());
    let lines = [prompt("p1", 1), asst("a1", "p1", 2), launch("l1", "a1", 3, json!({"backgroundTaskId": "b1"})), close("d1", "a1", 4)];
    tick(&mut stream, &mut roster, &lines);
    assert_eq!(origins(&roster), vec![some("b1", "p1")]);
}

#[test]
fn a_launch_outside_any_known_turn_has_no_origin() {
    let (mut stream, mut roster) = (ClaudeTurnStream::default(), Roster::default());
    tick(&mut stream, &mut roster, &[launch("l1", "unknown-parent", 3, json!({"backgroundTaskId": "b1"}))]);
    assert_eq!(origins(&roster), vec![("b1".to_string(), None)]);
}

fn start(id: &str, at: f64, origin: Origin) -> Event {
    Event::Start { ns: Ns::Task, id: id.into(), class: Class::Shell, at, expires_at: None, source: Source::Transcript, origin }
}

fn t(secs: u32) -> f64 {
    parse_timestamp(&format!("2026-12-07T10:00:{secs:02}.000Z")).unwrap()
}

#[test]
fn census_revival_and_new_activation_forget_origin() {
    let mine = || Origin { turn: Some("p1".into()), parent: None };
    let end = |at| Event::End { ns: Ns::Task, id: "b1".into(), at, reason: EndReason::Completed, source: Source::Transcript };
    let view = |r: &Roster| r.report(GEN, t(59)).tasks.into_iter().map(|v| (v.origin_turn, v.parent, v.activation)).collect::<Vec<_>>();

    let mut r = Roster::default();
    r.observe(GEN, &start("b1", t(1), mine()));
    assert_eq!(view(&r), vec![(Some("p1".into()), None, 1)], "the start line names its turn");
    r.observe(GEN, &end(t(2)));
    // A later roll call still lists it: alive again, but nobody says whose it is now.
    r.observe(GEN, &Event::Census { at: t(3), tasks: vec![CensusTask { class: Class::Shell, id: Some("b1".into()) }] });
    assert_eq!(view(&r), vec![(None, None, 2)]);

    let mut r = Roster::default();
    r.observe(GEN, &start("b1", t(1), mine()));
    r.observe(GEN, &end(t(2)));
    r.observe(GEN, &start("b1", t(5), Origin::default()));
    assert_eq!(view(&r), vec![(None, None, 2)], "a second activation does not inherit the first one's turn");
}

fn agent_launch(uuid: &str, agent: &str) -> String {
    launch(uuid, "a1", 3, json!({"isAsync": true, "status": "async_launched", "agentId": agent}))
}

fn sub_line(agent_on_line: &str, task: &str) -> String {
    json!({"type": "user", "uuid": format!("s-{task}"), "parentUuid": "x", "isSidechain": true, "agentId": agent_on_line,
           "sessionId": SESSION, "timestamp": "2026-12-07T10:00:09.000Z", "toolUseResult": {"backgroundTaskId": task}})
    .to_string()
}

#[test]
fn subagent_line_names_its_parent() {
    let (mut stream, mut roster) = (ClaudeTurnStream::default(), Roster::default());
    tick(&mut stream, &mut roster, &[prompt("p1", 1), asst("a1", "p1", 2), agent_launch("l1", "ag1")]);
    let mut sub = |file_agent: &str, line: &str| {
        for e in transcript_events_with(line, &|_| None, Some(file_agent)) {
            roster.observe(GEN, &e);
        }
    };
    sub("ag1", &sub_line("ag1", "b9"));
    // The file says ag1 but the line says another agent wrote it: not read.
    sub("ag1", &sub_line("ag2", "b8"));
    // An author the roster never saw start: the task is kept, its parent is not guessed.
    sub("ag3", &sub_line("ag3", "b7"));
    let now = parse_timestamp("2026-12-07T10:30:00.000Z").unwrap();
    let tasks: Vec<_> = roster.report(GEN, now).tasks.into_iter().filter(|t| t.key.ns == Ns::Task).map(|t| (t.key.id, t.parent, t.origin_turn)).collect();
    let agent = TaskKey { ns: Ns::Agent, generation: GEN, id: "ag1".into() };
    assert_eq!(
        tasks,
        vec![("b7".to_string(), None, None), ("b9".to_string(), Some(agent), Some("p1".to_string()))],
        "b8 never entered; b9 points at its subagent and inherits that subagent's turn",
    );
}

#[test]
fn a_hook_start_that_came_first_takes_its_origin_from_the_transcript_line_after_it() {
    let mut r = Roster::default();
    let hook = Event::Start { ns: Ns::Agent, id: "ag1".into(), class: Class::Subagent, at: t(1), expires_at: None, source: Source::Hook, origin: Origin::default() };
    r.observe(GEN, &hook);
    r.observe(GEN, &Event::Start { ns: Ns::Agent, id: "ag1".into(), class: Class::Subagent, at: t(2), expires_at: None, source: Source::Transcript, origin: Origin { turn: Some("p1".into()), parent: None } });
    let views: Vec<_> = r.report(GEN, t(59)).tasks.into_iter().map(|v| (v.origin_turn, v.activation)).collect();
    assert_eq!(views, vec![(Some("p1".to_string()), 1)], "one activation, now with its turn");
}

/// A task that exits at once: its end notice reaches the main transcript, and the subagent's own
/// transcript records the start 2 ms later (real: 01985e50, bq88fdrxa). Only the subagent's line gets
/// the grace; the same inversion from the main transcript is still a new activation.
#[test]
fn a_subagents_start_stamped_just_after_its_own_end_is_the_old_one_arriving_late() {
    let end = |id: &str| Event::End { ns: Ns::Task, id: id.into(), at: t(2), reason: EndReason::Completed, source: Source::Transcript };
    let from_agent = Origin { turn: None, parent: Some("ag1".into()) };
    let alive = |r: &Roster| r.report(GEN, t(59)).tasks.into_iter().map(|v| v.key.id).collect::<Vec<_>>();
    let mut r = Roster::default();
    r.observe(GEN, &start_agent("ag1", t(1)));
    r.observe(GEN, &end("b1"));
    r.observe(GEN, &end("b2"));
    r.observe(GEN, &start("b1", t(2) + 0.002, from_agent));
    r.observe(GEN, &start("b2", t(2) + 0.002, Origin::default()));
    assert_eq!(alive(&r), vec!["ag1".to_string(), "b2".to_string()], "b1 (a subagent's line) is over, b2 (main) started again");
    r.observe(GEN, &start("b1", t(5), Origin { turn: None, parent: Some("ag1".into()) }));
    assert!(alive(&r).contains(&"b1".to_string()), "a real second start, seconds later, is alive");
}

fn start_agent(id: &str, at: f64) -> Event {
    Event::Start { ns: Ns::Agent, id: id.into(), class: Class::Subagent, at, expires_at: None, source: Source::Transcript, origin: Origin::default() }
}
