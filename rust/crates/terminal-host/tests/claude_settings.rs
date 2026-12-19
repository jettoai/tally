//! What a supervisor does to the arguments of one Claude spawn so its SessionStart hook reports. The
//! behaviours behind each row were measured on Claude Code 2.1.348 (`tally-ptycheck
//! claude-settings-matrix`): hooks of every layer run, a second `--settings` replaces the first, and
//! `disableAllHooks` in `--settings` silences everything. Expected texts are written out by hand.

use tally_terminal_host::claude_start::json_insert::{add_session_start_group, Refusal};
use tally_terminal_host::claude_start::settings::{hook_command, inject, Injection, Skip};

const CMD: &str = "exec '/t/tally' claude-session-hook";
/// The group as serde_json writes it (keys sorted).
const GROUP: &str = r#"{"hooks":[{"command":"exec '/t/tally' claude-session-hook","timeout":3,"type":"command"}]}"#;

fn w(s: &[&str]) -> Vec<String> {
    s.iter().map(|x| x.to_string()).collect()
}

fn injected(args: &[&str]) -> Vec<String> {
    match inject(&w(args), CMD) {
        Injection::Injected(a) => a,
        Injection::Skipped(s) => panic!("skipped: {s:?}"),
    }
}

fn skipped(args: &[&str]) -> Skip {
    match inject(&w(args), CMD) {
        Injection::Skipped(s) => s,
        Injection::Injected(a) => panic!("injected: {a:?}"),
    }
}

#[test]
fn no_settings_flag_gets_one_in_front_and_nothing_else_moves() {
    let out = injected(&["--model", "sonnet", "--resume", "abc"]);
    assert_eq!(out[0], "--settings");
    assert_eq!(out[1], format!(r#"{{"hooks":{{"SessionStart":[{GROUP}]}}}}"#));
    assert_eq!(out[2..], w(&["--model", "sonnet", "--resume", "abc"]));
    // the same words again give the same answer: a relaunch builds from the original and never piles up
    assert_eq!(injected(&["--model", "sonnet", "--resume", "abc"]), out);
}

#[test]
fn a_fake_settings_flag_past_a_bare_dashdash_or_as_a_value_is_not_the_users_flag() {
    // after `--` it is part of the prompt; as the value of --name it is a name
    for args in [vec!["--", "--settings", "x"], vec!["--name", "--settings", "--resume"]] {
        let out = injected(&args);
        assert_eq!(out[0], "--settings");
        assert_eq!(out[2..], w(&args));
    }
    let out = injected(&["--append-system-prompt", "--settings={\"a\":1}"]);
    assert_eq!(out[2..], w(&["--append-system-prompt", "--settings={\"a\":1}"]));
}

#[test]
fn an_inline_settings_value_keeps_every_byte_and_gains_the_group() {
    let theirs = r#"{"env":{"BIG":12345678901234567890,"n":1.50},"note":"héllo 日本","hooks":{"Stop":[{"hooks":[{"type":"command","command":"x"}]}]}}"#;
    let want = format!(r#"{{"env":{{"BIG":12345678901234567890,"n":1.50}},"note":"héllo 日本","hooks":{{"Stop":[{{"hooks":[{{"type":"command","command":"x"}}]}}],"SessionStart":[{GROUP}]}}}}"#);
    assert_eq!(injected(&["--settings", theirs]), w(&["--settings", &want]));
    // the joined spelling stays joined
    assert_eq!(injected(&["--model", "m", &format!("--settings={theirs}")]), w(&["--model", "m", &format!("--settings={want}")]));
}

#[test]
fn an_existing_session_start_list_gets_the_group_after_the_last_one() {
    let theirs = r#"{ "hooks" : { "SessionStart" : [ {"hooks":[{"type":"command","command":"a"}]} , {"matcher":"clear","hooks":[]} ] } }"#;
    let want = format!(r#"{{ "hooks" : {{ "SessionStart" : [ {{"hooks":[{{"type":"command","command":"a"}}]}} , {{"matcher":"clear","hooks":[]}},{GROUP} ] }} }}"#);
    assert_eq!(injected(&["--settings", theirs])[1], want);
}

#[test]
fn empty_shapes_are_filled_in_place() {
    for (theirs, want) in [
        ("{}", format!(r#"{{"hooks":{{"SessionStart":[{GROUP}]}}}}"#)),
        ("{ }", format!(r#"{{"hooks":{{"SessionStart":[{GROUP}]}} }}"#)),
        (r#"{"hooks":{}}"#, format!(r#"{{"hooks":{{"SessionStart":[{GROUP}]}}}}"#)),
        (r#"{"hooks":{"SessionStart":[]}}"#, format!(r#"{{"hooks":{{"SessionStart":[{GROUP}]}}}}"#)),
        (r#"{"a":1}"#, format!(r#"{{"a":1,"hooks":{{"SessionStart":[{GROUP}]}}}}"#)),
    ] {
        assert_eq!(injected(&["--settings", theirs])[1], want, "{theirs}");
    }
}

#[test]
fn what_cannot_be_merged_safely_is_passed_through_for_its_own_reason() {
    let secret = "sk-ant-SYNTHETIC-do-not-print";
    let rows: [(Vec<&str>, Skip); 13] = [
        (vec!["--settings", "/tmp/my settings.json"], Skip::PathForm),
        (vec!["--settings=relative/path.json"], Skip::PathForm),
        (vec!["--settings", "{}", "--settings", "{}"], Skip::Multiple),
        (vec!["--settings", "{}", "--model", "m", "--settings=/p"], Skip::Multiple),
        (vec!["--model", "m", "--settings"], Skip::MissingValue),
        (vec!["--settings", r#"{"hooks":{} // c
}"#], Skip::Unsafe(Refusal::NotJson)),
        (vec!["--settings", r#"{"a":1,}"#], Skip::Unsafe(Refusal::NotJson)),
        (vec!["--settings", r#"{"hooks":{},"hooks":{}}"#], Skip::Unsafe(Refusal::DuplicateKey)),
        (vec!["--settings", r#"{"hooks":{"Stop":[{"a":1,"a":2}]}}"#], Skip::Unsafe(Refusal::DuplicateKey)),
        (vec!["--settings", r#"{"hooks":[]}"#], Skip::Unsafe(Refusal::WrongType)),
        (vec!["--settings", r#"{"hooks":{"SessionStart":{}}}"#], Skip::Unsafe(Refusal::WrongType)),
        (vec!["--settings", r#"{"disableAllHooks":true}"#], Skip::HooksDisabled),
        (vec!["--settings", r#"{"disableAllHooks":"yes"}"#], Skip::Unsafe(Refusal::WrongType)),
    ];
    for (args, want) in rows {
        assert_eq!(skipped(&args), want, "{args:?}");
    }
    // a skip says why and nothing of what the settings held
    let text = format!(r#"{{"apiKeyHelper":"{secret}","hooks":[]}}"#);
    assert!(!format!("{:?}", skipped(&["--settings", &text])).contains(secret));
}

#[test]
fn disable_all_hooks_false_is_not_a_refusal_and_our_own_handler_is_not_added_twice() {
    let out = injected(&["--settings", r#"{"disableAllHooks":false}"#]);
    assert!(out[1].contains("claude-session-hook"));
    // feeding the result back in (a second pass over already injected words) changes nothing
    assert_eq!(inject(&out, CMD), Injection::Skipped(Skip::AlreadyThere));
    let first = injected(&[]);
    assert_eq!(inject(&first, CMD), Injection::Skipped(Skip::AlreadyThere));
}

#[test]
fn the_hook_command_quotes_an_odd_executable_path_and_survives_json() {
    let exe = "/Applications/My App's é/tally";
    let command = hook_command(exe);
    assert_eq!(command, r#"exec '/Applications/My App'\''s é/tally' claude-session-hook"#);
    let out = injected_with(&[], &command);
    let parsed: serde_json::Value = serde_json::from_str(&out[1]).unwrap();
    assert_eq!(parsed["hooks"]["SessionStart"][0]["hooks"][0]["command"].as_str(), Some(command.as_str()));
    assert_eq!(parsed["hooks"]["SessionStart"][0]["hooks"][0]["timeout"], 3);
}

fn injected_with(args: &[&str], command: &str) -> Vec<String> {
    match inject(&w(args), command) {
        Injection::Injected(a) => a,
        Injection::Skipped(s) => panic!("skipped: {s:?}"),
    }
}

#[test]
fn the_raw_insert_refuses_what_it_cannot_place() {
    for (text, want) in [("[]", Refusal::NotJson), ("", Refusal::NotJson), ("{\"a\":1} x", Refusal::NotJson), (r#"{"a":1,"a":2}"#, Refusal::DuplicateKey), (r#"{"hooks":3}"#, Refusal::WrongType)] {
        assert_eq!(add_session_start_group(text, GROUP), Err(want), "{text}");
    }
}
