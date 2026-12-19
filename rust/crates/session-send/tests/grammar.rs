//! The command line of `session send`, `type|send <provider>`, `message <provider>` and `session model`.
//! Every row is an argument list the Swift suites fed the retired Swift grammar (tests/supervisor/
//! session*checks.swift, send*checks.swift), with the answer that grammar gave; expected values are literals.
use tally_session_send::grammar::{fault, parse, Parsed, Verb};

fn v(a: &[&str]) -> Vec<String> {
    a.iter().map(|s| s.to_string()).collect()
}

fn ok(verb: Verb, a: &[&str]) -> Parsed {
    parse(verb, &v(a)).unwrap_or_else(|f| panic!("{a:?} was refused: {f:?}"))
}

fn bad(verb: Verb, a: &[&str]) {
    assert!(parse(verb, &v(a)).is_err(), "{a:?} was accepted");
}

fn s(x: &str) -> Option<String> {
    Some(x.to_string())
}

#[test]
fn session_send_words_and_the_double_dash() {
    assert_eq!(ok(Verb::Session, &["hello"]).word, s("hello"));
    assert_eq!(ok(Verb::Session, &[]), Parsed::default());
    assert_eq!(ok(Verb::Session, &["--session", "412"]).session, s("412"));
    let p = ok(Verb::Session, &["y", "--no-queue", "--session", "9"]);
    assert_eq!((p.word, p.session, p.no_queue, p.composer_only), (s("y"), s("9"), true, false));
    let p = ok(Verb::Session, &["y", "--no-queue", "--composer-only"]);
    assert_eq!((p.no_queue, p.composer_only), (true, true));
    // `--` ends the flags: what follows is the one word, whatever it looks like.
    let p = ok(Verb::Session, &["--", "--submit"]);
    assert_eq!((p.word, p.no_queue), (s("--submit"), false));
    let p = ok(Verb::Session, &["--session", "9", "--", "--help"]);
    assert_eq!((p.session, p.word), (s("9"), s("--help")));
    assert_eq!(ok(Verb::Session, &["--", "--project"]).word, s("--project"));
    for a in [
        &["--no-queue", "--no-queue"][..],
        &["--composer-only", "--composer-only"],
        &["hello", "--submit"],
        &["--submit"],
        &["--force"],
        &["-x", "hi"],
        &["hello", "there"],
        &["--session"],
        &["--session", "1", "--session", "2", "hi"],
        &["--", "a", "b"],
    ] {
        bad(Verb::Session, a);
    }
}

#[test]
fn address_flags_exclude_each_other_and_provider_needs_a_project() {
    let dir = "/work/one";
    let p = ok(Verb::Session, &["--project", dir, "--provider", "codex"]);
    assert_eq!((p.project, p.provider), (s(dir), s("codex")));
    assert_eq!(ok(Verb::Session, &["--project", dir, "--", "--help"]).word, s("--help"));
    assert_eq!(ok(Verb::Session, &["--target", "crm/claude#t7"]).target, s("crm/claude#t7"));
    for a in [
        &["--session", "412", "--project", dir][..],
        &["--project", dir, "--session", "412", "hi"],
        &["--target", "t7", "--session", "412"],
        &["--target", "t7", "--project", dir],
        &["--project", dir, "--target", "t7"],
        &["--provider", "claude"],
        &["--session", "412", "--provider", "claude"],
        &["--target", "t7", "--provider", "claude"],
        &["--project", dir, "--provider", "gemini"],
        &["--project", dir, "--provider", "Claude"],
        &["--project", dir, "--provider", "--session"],
        &["--project", dir, "--provider"],
        &["--project"],
        &["--project", dir, "--project", "/work/two"],
        &["--project", ""],
        &["--project", dir, "hello", "there"],
        &["--target", "7"],
        &["--target", "T7"],
        &["--target", "t0"],
        &["--target"],
        &["--target", "t7", "--target", "t8"],
    ] {
        bad(Verb::Session, a);
    }
}

#[test]
fn wait_defaults_ranges_and_what_needs_it() {
    assert_eq!(ok(Verb::Session, &["do it", "--wait"]).wait_secs, Some(180));
    assert_eq!(ok(Verb::Session, &["--wait", "--timeout", "30", "x"]).wait_secs, Some(30));
    assert_eq!(ok(Verb::Session, &["x", "--timeout", "900", "--wait"]).wait_secs, Some(900));
    assert_eq!(ok(Verb::Session, &["y", "--target", "t7", "--json"]).wait_secs, None);
    let p = ok(Verb::Session, &["--target", "t3", "--wait", "--result-text", "hi"]);
    assert_eq!((p.result_text, p.wait_secs), (true, Some(180)));
    for a in [
        &["--timeout", "30", "x"][..],
        &["--wait", "--timeout", "0"],
        &["--wait", "--timeout", "901"],
        &["--wait", "--timeout", "soon"],
        &["--wait", "--timeout"],
        &["--wait", "--wait"],
        &["--wait", "--timeout", "5", "--timeout", "6"],
        &["--wait", "--no-queue"],
        &["--target", "t3", "--result-text", "hi"],
        &["--wait", "--result-text", "--result-text", "hi"],
    ] {
        bad(Verb::Session, a);
    }
}

#[test]
fn provider_first_verbs() {
    let p = ok(Verb::Provider, &["claude", "--target", "t3", "--wait", "--timeout", "60", "run it"]);
    assert_eq!((p.lead, p.wait_secs, p.word), (s("claude"), Some(60), s("run it")));
    assert_eq!(ok(Verb::Provider, &["claude", "/clear"]).word, s("/clear"));
    // The position answered which provider, so `--provider` and a missing or late provider word are refused.
    for a in [&["claude", "--provider", "claude"][..], &["--", "claude", "hi"], &["gemini", "hi"], &[], &["hi"]] {
        bad(Verb::Provider, a);
    }
    let p = ok(Verb::Message, &["claude", "hi", "--project", "/work/one", "--dry-run"]);
    assert_eq!((p.lead, p.project, p.dry_run, p.word), (s("claude"), s("/work/one"), true, s("hi")));
    assert_eq!(ok(Verb::Message, &["claude", "--file", "/tmp/m"]).file, s("/tmp/m"));
    assert_eq!(ok(Verb::Message, &["codex", "--target", "t8", "--json", "hi"]).target, s("t8"));
    for a in [
        &["claude", "--target", "t3", "--wait", "hi"][..],
        &["claude", "hi", "--project", "/work/one", "--provider", "claude"],
        &["claude", "hi", "--session", "412", "--project", "/work/one"],
        &["claude", "--socket", "/tmp/p.sock", "hi"],
        &["claude", "--file", "/tmp/a", "--file", "/tmp/b"],
        &["claude", "--file"],
        &["gemini", "hi"],
        &["--project", "/work/one"],
        &[],
    ] {
        bad(Verb::Message, a);
    }
}

#[test]
fn session_model_takes_its_flags_out_of_the_whole_line_first() {
    assert_eq!(ok(Verb::Model, &["opus", "--wait", "30"]).wait_secs, Some(30));
    assert_eq!(ok(Verb::Model, &["opus", "--wait", "1"]).wait_secs, Some(1));
    assert_eq!(ok(Verb::Model, &["opus", "--wait", "60"]).wait_secs, Some(60));
    assert_eq!(ok(Verb::Model, &["opus 4.8"]).word, s("opus 4.8"));
    let p = ok(Verb::Model, &["--json", "--wait", "30", "--effort", "high", "opus", "--session", "5"]);
    assert_eq!((p.word, p.effort, p.wait_secs, p.json, p.session), (s("opus"), s("high"), Some(30), true, s("5")));
    // The pre-pass has never honoured `--`: a `--json` after it is still the flag.
    assert!(ok(Verb::Model, &["opus", "--", "--json"]).json);
    for a in [
        &["opus", "--wait", "0"][..],
        &["opus", "--wait", "61"],
        &["opus", "--wait", "-3"],
        &["opus", "--wait", "abc"],
        &["opus", "--wait", "2.5"],
        &["opus", "--wait"],
        &["opus", "--wait", "--json"],
        &["opus", "--wait", "5", "--wait", "6"],
        &["opus", "--json", "--json"],
        &["fable", "--effort"],
        &["fable", "--effort", "high", "--effort", "low"],
        &["--target", "t7", "opus"],
        &["a", "b"],
        &["opus", "--force"],
        &[],
    ] {
        bad(Verb::Model, a);
    }
}

#[test]
fn a_bad_target_value_is_named_by_the_same_scan_that_refuses_the_line() {
    let said = |verb, a: &[&str]| fault(verb, &v(a)).target_problem.map(|r| r.message);
    let named = said(Verb::Provider, &["claude", "--target", "zz", "hi"]).unwrap();
    assert!(named.starts_with("Invalid --target value"), "{named}");
    // A flag the line refused earlier does not hide it, and a valued flag's value is not mistaken for one.
    assert!(said(Verb::Session, &["--bogus", "--target", "zz"]).is_some());
    assert!(said(Verb::Session, &["--timeout", "--target", "--target", "zz", "--wait"]).is_some());
    assert!(said(Verb::Message, &["claude", "--file", "--target", "hi"]).is_none());
    // `--wait` and `--file` are the verbs' own flags, so a value after the dash word is not skipped over wrongly.
    assert!(said(Verb::Message, &["claude", "--file", "/tmp/m", "--target", "zz"]).is_some());
    // Past `--` nothing is a flag; a refused line with no bad value is just a usage error.
    assert!(said(Verb::Session, &["--", "--target", "zz"]).is_none());
    assert!(said(Verb::Session, &["--target", "t7", "--bogus"]).is_none());
    assert!(said(Verb::Provider, &["claude", "--bogus"]).is_none());
    // `--json` counts only before `--`.
    assert!(fault(Verb::Session, &v(&["--target", "zz", "--json"])).json);
    assert!(!fault(Verb::Session, &v(&["--target", "zz", "--", "--json"])).json);
}

#[test]
fn a_project_is_a_path_by_its_spelling_alone() {
    use tally_session_send::grammar::{project_kind, ProjectKind::{Name, Path}};
    for typed in ["/Users/a/repo", "a/b", "repo/", "~/repo", "~", "~repo", "./repo", "../repo", ".", ".alias", ".git"] {
        assert_eq!(project_kind(typed), Path, "{typed}");
    }
    for typed in ["repo", "repo-feature", "a.b", "Repo", "repo~"] {
        assert_eq!(project_kind(typed), Name, "{typed}");
    }
}

#[test]
fn a_message_line_is_explicit_only_by_a_flag_before_the_double_dash() {
    use tally_session_send::grammar::{message_route, Route::*};
    let route = |a: &[&str]| message_route(&v(a));
    for a in [&["claude", "--socket", "/tmp/p.sock", "--session", "U", "hi"][..], &["codex", "--home", "/tmp/h", "--thread", "U", "hi"], &["claude", "hi", "--thread", "U"]] {
        assert_eq!(route(a), Explicit, "{a:?}");
    }
    // `--` ends the flags: those words are the message, whatever they look like.
    assert_eq!(route(&["claude", "--", "--socket"]), Addressed);
    assert_eq!(route(&["claude", "--", "--home"]), Addressed);
    assert_eq!(route(&["codex", "--", "--thread"]), AddressedCodex);
    assert_eq!(route(&["claude", "--home", "--", "--thread"]), Explicit);
    // `--session` alone is a pid, not an address written out; so are the other address flags.
    assert_eq!(route(&["claude", "hi", "--session", "412"]), Addressed);
    assert_eq!(route(&["claude", "hi", "--project", "/work/repo"]), Addressed);
    assert_eq!(route(&["claude", "hi"]), Addressed);
    assert_eq!(route(&["codex", "hi", "--project", "/work/repo"]), AddressedCodex);
    // The first word is judged before anything else, whatever follows it.
    for a in [&[][..], &["gemini", "--socket", "x"], &["--socket", "claude"], &["Claude", "hi"]] {
        assert_eq!(route(a), Usage, "{a:?}");
    }
    // Raw words: a flag's value that happens to read `--socket` still counts (the scan reads no grammar).
    assert_eq!(route(&["claude", "--project", "--socket"]), Explicit);
}
