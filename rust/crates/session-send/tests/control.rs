//! The words, kinds and exit codes of the control verbs' refusals. Every expected value is a literal copied from
//! what the Swift CLI printed before they moved here (HEAD 5c37a501), not computed from the code under test.
use tally_session_send::control::{codex_handoff, interrupt_gap, lookup, session, session_from, CodexAddress, ControlVerb, InterruptGap, Lookup, RefusalOrigin};
use tally_session_send::result::ErrorKind;

fn pids(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

#[test]
fn the_marker_names_the_session_and_a_lone_supervisor_does_when_there_is_no_marker() {
    assert_eq!(lookup(Some("9"), &pids(&["4242"])), Lookup::Session("9".into()));
    assert_eq!(lookup(None, &pids(&["4242"])), Lookup::Session("4242".into()));
    assert_eq!(lookup(None, &[]), Lookup::Nobody);
    assert_eq!(lookup(None, &pids(&["1", "2"])), Lookup::Ambiguous(pids(&["1", "2"])));
}

#[test]
fn s01_m01_nobody_is_exit_1_in_each_verbs_words() {
    let s = session(ControlVerb::Switch, &Lookup::Nobody).unwrap_err();
    assert_eq!(
        (s.kind, s.exit_code, s.message.as_str()),
        (
            ErrorKind::TargetUnavailable,
            1,
            "this session is not supervised, so there is nothing here to move it: it was launched bare, with --no-handoff, or with an --account pin. Sessions started with `tally claude` can be switched."
        )
    );
    let m = session(ControlVerb::Model, &Lookup::Nobody).unwrap_err();
    assert_eq!(
        (m.kind, m.exit_code, m.message.as_str()),
        (
            ErrorKind::TargetUnavailable,
            1,
            "this session is not supervised, so nothing here can change what it runs: it was launched bare, with --no-handoff, or with an --account pin. Sessions started with `tally claude` can be changed."
        )
    );
}

#[test]
fn s02_m02_several_sessions_are_exit_1_naming_the_pids() {
    let s = session(ControlVerb::Switch, &Lookup::Ambiguous(pids(&["11", "22", "33"]))).unwrap_err();
    assert_eq!(
        (s.kind, s.exit_code, s.message.as_str()),
        (
            ErrorKind::AmbiguousTarget,
            1,
            "3 supervised sessions are running in this directory, so this command cannot tell which one you mean (pids 11, 22, 33). Run it inside the session you want to move - or ask the agent in that session to run it."
        )
    );
    let m = session(ControlVerb::Model, &Lookup::Ambiguous(pids(&["7", "8"]))).unwrap_err();
    assert_eq!(
        (m.kind, m.exit_code, m.message.as_str()),
        (
            ErrorKind::AmbiguousTarget,
            1,
            "2 supervised sessions are running in this directory, so this command cannot tell which one you mean (pids 7, 8). Run it inside the session you want to change - or ask the agent in that session to run it."
        )
    );
    assert_eq!(session(ControlVerb::Model, &Lookup::Session("5".into())), Ok("5".to_string()));
}

#[test]
fn h01_h02_h03_only_a_codex_owner_is_a_codex_window() {
    assert_eq!(codex_handoff(true, Some("5"), Some("codex")), CodexAddress::Codex("5".into()));
    assert_eq!(codex_handoff(false, Some("5"), Some("codex")), CodexAddress::Codex("5".into()));
    let h01 = |provider| match codex_handoff(true, Some("5"), provider) {
        CodexAddress::Refused(r) => (r.kind, r.exit_code, r.message),
        other => panic!("{other:?}"),
    };
    let sentence = "--session moves Codex windows only; run `tally account <name>` inside that Claude session instead";
    assert_eq!(h01(Some("claude")), (ErrorKind::ProviderMismatch, 1, sentence.to_string()));
    assert_eq!(h01(None), (ErrorKind::ProviderMismatch, 1, sentence.to_string()), "a window with no provider is not Codex");
    match codex_handoff(true, None, None) {
        CodexAddress::Refused(r) => assert_eq!((r.exit_code, r.message.as_str()), (1, "that pid is not a session this machine supervises")),
        other => panic!("{other:?}"),
    }
    // Without --session the command falls through to the Claude switch, whatever the owner is.
    assert_eq!(codex_handoff(false, Some("5"), Some("claude")), CodexAddress::NotCodex);
    assert_eq!(codex_handoff(false, Some("5"), None), CodexAddress::NotCodex);
    assert_eq!(codex_handoff(false, None, None), CodexAddress::NotCodex);
}

#[test]
fn i01_i02_the_interrupt_gaps_keep_their_kind_and_exit_code_apart() {
    let none = interrupt_gap("t9", InterruptGap::NoWindow);
    assert_eq!((none.kind, none.exit_code, none.message.as_str()), (ErrorKind::NotFound, 3, "no supervised window has the address t9"));
    let pin = interrupt_gap("t9", InterruptGap::NoPin);
    assert_eq!(
        (pin.kind, pin.exit_code, pin.message.as_str()),
        (
            ErrorKind::UnsupportedTransport,
            3,
            "the window at t9 predates pinned requests and cannot check which window it is, so nothing was pressed. Restart that session once"
        )
    );
}

#[test]
fn an_interrupt_report_keeps_the_exit_code_its_refusal_carries_apart_from_its_kind() {
    use tally_session_send::interrupt::Report;
    use tally_session_send::result::Refusal;
    let report = Report::refusal(Refusal::new(ErrorKind::NotFound, 5, "gone"), None);
    assert_eq!(report.exit, 5, "not the 3 that not_found ends with when nobody says otherwise");
    assert_eq!(report.error.as_ref().map(|e| e.kind), Some("not_found"));
    assert_eq!(report.sentence(), "stale_target: gone");
}

fn origin(marker_cwd: Option<&str>, arguments: &[&str]) -> RefusalOrigin {
    RefusalOrigin {
        prompt_cwd: "/Users/me/proj/sub".into(),
        marker: "8974".into(),
        marker_cwd: marker_cwd.map(String::from),
        arguments: arguments.iter().map(|s| s.to_string()).collect(),
    }
}

fn nobody_says(verb: ControlVerb, o: &RefusalOrigin) -> String {
    let r = session_from(verb, &Lookup::Nobody, Some(o)).unwrap_err();
    assert_eq!((r.kind, r.exit_code), (ErrorKind::TargetUnavailable, 1));
    r.message
}

#[test]
fn nobody_with_a_dropped_marker_names_the_prompt_dir_and_the_marker_session() {
    assert_eq!(
        nobody_says(ControlVerb::Switch, &origin(Some("/Users/me/proj"), &["FP"])),
        "this session is not supervised, so there is nothing here to move it. The prompt came from /Users/me/proj/sub, which no supervisor was launched in. The session marker names supervisor 8974 (launched in /Users/me/proj), but this Claude Code was not started by it, so it is probably a session started from a shell inside 8974. To move session 8974 instead, run `tally account FP --session 8974` from any shell."
    );
    assert_eq!(
        nobody_says(ControlVerb::Model, &origin(Some("/Users/me/proj"), &["opus"])),
        "this session is not supervised, so nothing here can change what it runs. The prompt came from /Users/me/proj/sub, which no supervisor was launched in. The session marker names supervisor 8974 (launched in /Users/me/proj), but this Claude Code was not started by it, so it is probably a session started from a shell inside 8974. To change session 8974 instead, run `cd /Users/me/proj && tally model opus` in a shell there."
    );
}

#[test]
fn a_refusal_without_the_launch_dir_or_the_words_still_gives_a_command() {
    let switch = nobody_says(ControlVerb::Switch, &origin(None, &[]));
    assert!(switch.contains("names supervisor 8974, but") && !switch.contains("launched in /"), "{switch}");
    assert!(switch.ends_with("run `tally account <name> --session 8974` from any shell."), "{switch}");
    let model = nobody_says(ControlVerb::Model, &origin(None, &[]));
    assert!(model.ends_with("To change session 8974 instead, run `tally model <model>` inside session 8974."), "{model}");
    let two_words = nobody_says(ControlVerb::Model, &origin(None, &["opus", "xhigh"]));
    assert!(two_words.ends_with("run `tally model opus xhigh` inside session 8974."), "{two_words}");
}

#[test]
fn words_and_paths_a_shell_would_split_are_quoted() {
    let m = nobody_says(ControlVerb::Model, &origin(Some("/Users/me/my proj"), &["it's"]));
    assert!(m.contains("run `cd '/Users/me/my proj' && tally model 'it'\\''s'` in a shell there."), "{m}");
    let s = nobody_says(ControlVerb::Switch, &origin(Some("/x"), &["Work Account"]));
    assert!(s.contains("run `tally account 'Work Account' --session 8974` from any shell."), "{s}");
}

/// Only the nobody-found case says more; everything else, and no origin at all, is the old sentence.
#[test]
fn only_a_nobody_lookup_with_an_origin_changes_the_words() {
    let o = origin(Some("/Users/me/proj"), &["FP"]);
    assert_eq!(session_from(ControlVerb::Switch, &Lookup::Nobody, None), session(ControlVerb::Switch, &Lookup::Nobody));
    assert_eq!(session_from(ControlVerb::Model, &Lookup::Nobody, None), session(ControlVerb::Model, &Lookup::Nobody));
    let many = Lookup::Ambiguous(pids(&["1", "2"]));
    assert_eq!(session_from(ControlVerb::Switch, &many, Some(&o)), session(ControlVerb::Switch, &many));
    let named = Lookup::Session("5".into());
    assert_eq!(session_from(ControlVerb::Model, &named, Some(&o)), Ok("5".to_string()));
    // The hook's own marker test (`ptycheck` promptcwd) looks for this phrase in the refusal.
    assert!(nobody_says(ControlVerb::Switch, &o).starts_with("this session is not supervised"));
}
