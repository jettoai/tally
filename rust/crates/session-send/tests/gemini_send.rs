//! The send to a Gemini window as the command line sees it: what the line may say, which window the
//! name means, the one lock per window, and the exit code and words of each ending. The judgement of
//! the screen is tested in agent-census (`gemini_send_tests`); here nothing may reach herdr, so every
//! collaborator panics if it is touched.

use std::path::Path;
use std::time::{Duration, Instant};
use tally_agent_census::catalog::{Kind, Provider};
use tally_agent_census::classify::Launcher;
use tally_agent_census::env::Env;
use tally_agent_census::gemini_screen::gate::Installed;
use tally_agent_census::gemini_screen::send::{Enter, End, Env as SendEnv, Outcome, Typed, Typing};
use tally_agent_census::gemini_screen::Screens;
use tally_agent_census::proc::{Probe, ProcRow};
use tally_agent_census::{Agent, Observation};
use tally_session_send::gemini::{parse, render, run, Rendered};
use tally_session_send::wait_run::{take_slot, Take};
use tally_terminal_host::herdr_tui::Detection;
use tally_terminal_host::herdr_write::WriteError;

/// A probe that knows no process: the window checks fail with "version_unknown" and read nothing.
struct Nobody;

impl Probe for Nobody {
    fn processes(&self) -> Vec<ProcRow> {
        vec![]
    }
    fn argv1_matches(&self, _: u32, _: &dyn Fn(&str) -> bool) -> bool {
        false
    }
    fn exec_head(&self, _: u32) -> Option<(String, String)> {
        None
    }
    fn env_value(&self, _: u32, _: &str) -> Env {
        Env::Absent
    }
    fn cwd(&self, _: u32) -> Option<String> {
        None
    }
    fn tty_path(&self, _: u32) -> Option<String> {
        None
    }
}

struct Never;

impl Screens for Never {
    fn read(&self, _: &Path, _: &str, _: Option<&str>, _: Instant) -> Option<Detection> {
        panic!("a screen was read")
    }
}

impl Typing for Never {
    fn text(&self, _: &Path, _: &str, _: Option<&str>, _: u32, _: &str, _: Instant) -> Result<(), WriteError> {
        panic!("text was typed")
    }
    fn keys(&self, _: &Path, _: &str, _: Option<&str>, _: u32, _: &[&str], _: Instant) -> Result<(), WriteError> {
        panic!("a key was pressed")
    }
}

impl Installed for Never {
    fn version(&self, _: &str, _: i64) -> Result<String, &'static str> {
        panic!("the install was read")
    }
}

fn go(args: &[&str], agents: &[Agent], state: &Path) -> Rendered {
    let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
    let (clock, sleep) = (Instant::now, |_: Duration| {});
    run(&args, agents, &[], state, &SendEnv { probe: &Nobody, screens: &Never, typing: &Never, installed: &Never, clock: &clock, sleep: &sleep })
}

fn agent(pid: u32, directory: &str, host: &str, launcher: Launcher) -> Agent {
    Agent {
        pid,
        process_start_us: 1_000_000 * i64::from(pid),
        provider: Provider::Gemini,
        kind: Kind::Interactive,
        launcher,
        launcher_evidence: "no_supervisor",
        parent: None,
        address: None,
        directory: Some(directory.into()),
        cwd_mismatch: false,
        terminal: Some("/dev/ttys001".into()),
        terminal_host: host.into(),
        observation: Observation { state: "unknown", source: "none", detail_code: Some("no_source"), stale: true, background: false, rule_id: None, rule_version: None },
        send_capabilities: vec![],
        send_refusal: Some("not_tally_held"),
    }
}

fn herdr(pid: u32, directory: &str) -> Agent {
    agent(pid, directory, "herdr_tui", Launcher::External)
}

fn scratch(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("gemini-send-{tag}-{}", std::process::id()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn strs(a: &[&str]) -> Vec<String> {
    a.iter().map(|s| s.to_string()).collect()
}

#[test]
fn the_line_is_one_target_one_word_and_json_with_nothing_else_allowed() {
    let ok = parse(&strs(&["--target", "crm/gemini", "reply with ok"])).unwrap();
    assert_eq!((ok.target.as_str(), ok.text.as_str(), ok.json), ("crm/gemini", "reply with ok", false));
    // `--` makes what follows the line, even a word that looks like a flag.
    let literal = parse(&strs(&["--json", "--target", "crm/gemini", "--", "--wait"])).unwrap();
    assert_eq!((literal.text.as_str(), literal.json), ("--wait", true));
    for (args, why) in [
        (strs(&["reply"]), "--target"),
        (strs(&["--target", "a/gemini"]), "missing"),
        (strs(&["--target", "a/gemini", "one", "two"]), "more than one line"),
        (strs(&["--target", "a/gemini", "--target", "b/gemini", "x"]), "--target takes"),
        (strs(&["--target", "a/gemini", "--wait", "x"]), "--wait is not available"),
        (strs(&["--target", "a/gemini", "--timeout", "5", "x"]), "--timeout is not available"),
        (strs(&["--target", "a/gemini", "--project", "p", "x"]), "--project is not available"),
        (strs(&["--target", "a/gemini", "-p", "x"]), "unknown option -p"),
        (strs(&["--target", "--json", "x"]), "--target takes"),
    ] {
        let (problem, _) = parse(&args).unwrap_err();
        assert!(problem.contains(why), "{args:?}: {problem}");
    }
    assert!(parse(&strs(&["--json", "--target"])).unwrap_err().1, "json was before the fault");
}

#[test]
fn a_name_that_means_no_window_or_two_or_a_host_that_is_not_herdr_is_refused_before_anything_is_read() {
    let dir = scratch("names");
    let agents = [herdr(10, "/Users/u/work/crm"), herdr(11, "/Users/u/work/shop"), herdr(12, "/Users/u/other/shop"), agent(13, "/Users/u/work/web", "tmux", Launcher::External)];
    let sent = |name: &str| go(&["--target", name, "hi"], &agents, &dir);
    let none = sent("nobody/gemini");
    assert_eq!(none.exit_code, 3);
    assert!(none.stderr.contains("no Gemini window is named nobody/gemini"), "{}", none.stderr);
    // The name is exact and case sensitive.
    assert_eq!(sent("CRM/gemini").exit_code, 3);
    // Two windows, one name: 8, and both directories named, even though neither could be told apart by host.
    let two = sent("shop/gemini");
    assert_eq!(two.exit_code, 8);
    assert!(two.stderr.contains("/Users/u/work/shop") && two.stderr.contains("/Users/u/other/shop"), "{}", two.stderr);
    // A Gemini outside herdr.
    let tmux = sent("web/gemini");
    assert_eq!(tmux.exit_code, 3);
    assert!(tmux.stderr.contains("not in a herdr pane"), "{}", tmux.stderr);
    // A window a Tally supervisor holds is not listed under external[]: its name means nothing here.
    let held = [agent(20, "/Users/u/work/crm", "herdr_tui", Launcher::Tally)];
    assert_eq!(go(&["--target", "crm/gemini", "hi"], &held, &dir).exit_code, 3);
    // --json: the same refusal as a document.
    let json = go(&["--json", "--target", "shop/gemini", "hi"], &agents, &dir);
    let v: serde_json::Value = serde_json::from_str(&json.stdout).unwrap();
    assert_eq!((json.exit_code, v["transport"]["written"].as_str(), v["error"]["kind"].as_str(), v["error"]["candidates"].as_array().map(Vec::len)), (8, Some("nothing"), Some("ambiguous_target"), Some(2)));
}

#[test]
fn a_line_gemini_would_misread_is_a_usage_error_and_nothing_is_read() {
    let dir = scratch("lines");
    let agents = [herdr(10, "/Users/u/work/crm")];
    for line in ["", "!rm -rf build", "two\nlines", " lead", "a  b"] {
        let r = go(&["--target", "crm/gemini", "--", line], &agents, &dir);
        assert_eq!(r.exit_code, 2, "{line:?}: {}", r.stderr);
        assert!(r.stderr.starts_with("nothing was typed"), "{}", r.stderr);
    }
    let long = "x".repeat(201);
    assert_eq!(go(&["--target", "crm/gemini", &long], &agents, &dir).exit_code, 2);
}

#[test]
fn one_send_at_a_time_into_a_window_and_the_next_one_goes_once_it_ends() {
    let dir = scratch("lock");
    let agents = [herdr(10, "/Users/u/work/crm")];
    // The first send holds the window's lock (key: pid and start).
    let Take::Held(held) = take_slot(&dir, "gemini-10-10000000") else { panic!("the lock was taken by someone else") };
    let second = go(&["--target", "crm/gemini", "hi"], &agents, &dir);
    assert_eq!(second.exit_code, 3);
    assert!(second.stderr.contains("another send is typing"), "{}", second.stderr);
    // Once the first is over the second is not stopped by the lock: it reaches the window checks
    // (which here find no such process and so read and type nothing).
    drop(held);
    let after = go(&["--target", "crm/gemini", "hi"], &agents, &dir);
    assert!(after.stderr.contains("could not establish which Gemini version"), "{}", after.stderr);
    // A lock of another window does not count.
    let Take::Held(_other) = take_slot(&dir, "gemini-99-1") else { panic!() };
    assert!(go(&["--target", "crm/gemini", "hi"], &agents, &dir).stderr.contains("version"));
}

fn outcome(typed: Typed, enter: Enter, end: End, reason: &'static str) -> Outcome {
    // `Outcome` is built by the send; its fields are public for the renderer.
    Outcome { typed, enter, end, reason, detail: None }
}

#[test]
fn each_ending_has_its_exit_code_its_words_and_its_document() {
    for (name, o, code, written, state, receipt) in [
        ("submitted", outcome(Typed::Whole, Enter::Pressed, End::Submitted, ""), 0, "whole", "submitted", "unconfirmed"),
        ("only part typed", outcome(Typed::Partial(16), Enter::NotPressed, End::NotSubmitted, "partial_text"), 1, "partial", "not_submitted", "unconfirmed"),
        ("typed, Return had no effect", outcome(Typed::Whole, Enter::Pressed, End::NotSubmitted, "return_had_no_effect"), 1, "whole", "not_submitted", "unconfirmed"),
        ("Return unknown", outcome(Typed::Whole, Enter::Unknown, End::Unconfirmed, "return_unknown"), 1, "whole", "unconfirmed", "unconfirmed"),
        ("cannot read back", outcome(Typed::Unknown, Enter::NotPressed, End::Unconfirmed, "cannot_read_back"), 1, "unknown", "unconfirmed", "unconfirmed"),
        ("refused: draft", outcome(Typed::Nothing, Enter::NotPressed, End::NotSubmitted, "draft"), 3, "nothing", "not_sent", "none"),
        ("refused: permission", outcome(Typed::Nothing, Enter::NotPressed, End::NotSubmitted, "blocked"), 6, "nothing", "not_sent", "none"),
        ("refused: version", outcome(Typed::Nothing, Enter::NotPressed, End::NotSubmitted, "version_unsupported"), 3, "nothing", "not_sent", "none"),
    ] {
        let text = render("crm/gemini", &o, false);
        assert_eq!(text.exit_code, code, "{name}");
        let said = if code == 0 { &text.stdout } else { &text.stderr };
        assert!(said.contains(&o.sentence()) && said.starts_with(if code == 0 || code == 1 { "crm/gemini: " } else { "nothing was typed" }), "{name}: {said}");
        let doc: serde_json::Value = serde_json::from_str(&render("crm/gemini", &o, true).stdout).unwrap();
        assert_eq!(
            (doc["transport"]["written"].as_str(), doc["transport"]["state"].as_str(), doc["receipt"]["state"].as_str(), doc["completion"]["state"].as_str()),
            (Some(written), Some(state), Some(receipt), Some("not_requested")),
            "{name}"
        );
    }
}
