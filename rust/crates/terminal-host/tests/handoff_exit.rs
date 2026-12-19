//! Issue #29: a conversation moved to another account whose provider ends within two minutes. The
//! expected words, exit fields, audit lines and the retry command are written out here, not derived.
use tally_terminal_host::handoff_exit::{carry, claim, launch_failure, report, strict_resume_refusal, Facts, WINDOW_MS};

const ID: &str = "0a1b2c3d-1111-2222-3333-444455556666";
const NAMES: [&str; 1] = [".codex-B"];

fn names(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| s.to_string()).collect()
}

/// A named Claude move from A to B whose child exited with code 17 after two seconds, with B's pin saved.
fn base<'a>(names: &'a [String]) -> Facts<'a> {
    Facts {
        provider: "claude",
        from_account: "claude:.claude-A",
        to_account: "claude:.claude-B",
        to_label: "Claude B",
        resume_id: Some(ID),
        forked: false,
        elapsed_ms: 2_000,
        reaped: true,
        status: 17 << 8,
        terminated: false,
        deliberate: false,
        saved_pin: Some("claude:.claude-B"),
        pin_unreadable: false,
        transcript_readable: true,
        other_writer: false,
        names,
        supervisor_pid: 4242,
        child_pid: 4243,
        cwd: "/work/my project",
        stamp: "2026-12-13T10:00:00Z",
    }
}

fn codex<'a>(names: &'a [String]) -> Facts<'a> {
    Facts { provider: "codex", from_account: "codex:A", to_account: "codex:B", to_label: "Work", saved_pin: None, ..base(names) }
}

fn lines(f: &Facts) -> Vec<String> {
    report(f).expect("reported").lines
}

fn command(f: &Facts) -> Option<String> {
    report(f).expect("reported").command
}

#[test]
fn exit_17_is_said_with_its_code_and_leaves_both_log_lines() {
    let n = names(&[]);
    let r = report(&base(&n)).unwrap();
    assert_eq!(r.lines[0], "Claude Code exited 2.0s after resuming conversation 0a1b2c3d on Claude B (exit code 17).");
    assert_eq!(r.lines[1], "The conversation is pinned to Claude B. Run this command from the same directory to retry.");
    assert_eq!(r.lines.len(), 2, "what happened, and how to run the command");
    assert_eq!(r.command.as_deref().unwrap(), "TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT='claude:.claude-B' tally claude --resume '0a1b2c3d-1111-2222-3333-444455556666'");
    assert_eq!(r.log, "2026-12-13T10:00:00Z session=0a1b2c3d pid=4242 handoff-resume-exit child=4243 elapsed=2000ms exit=17 cwd=/work/my project\n");
    assert_eq!(r.audit, "2026-12-13T10:00:00Z provider=claude session=0a1b2c3d pid=4242 child=4243 from=claude:.claude-A to=claude:.claude-B elapsed=2000ms exit=17 pin=saved\n");
}

#[test]
fn exit_zero_signals_and_an_unreaped_child_are_each_said() {
    let n = names(&[]);
    let mut f = base(&n);
    f.status = 0;
    assert_eq!(lines(&f)[0], "Claude Code exited 2.0s after resuming conversation 0a1b2c3d on Claude B (exit code 0).");
    assert!(report(&f).unwrap().log.contains(" exit=0 "));
    f.status = 9; // SIGKILL
    assert_eq!(lines(&f)[0], "Claude Code exited 2.0s after resuming conversation 0a1b2c3d on Claude B (signal 9).");
    assert!(report(&f).unwrap().audit.contains(" signal=9 "));
    f.reaped = false; // waitpid said ECHILD
    assert_eq!(lines(&f)[0], "Claude Code ended after resuming conversation 0a1b2c3d on Claude B (exit status unavailable).");
    assert!(report(&f).unwrap().audit.contains(" status=unavailable "));
}

#[test]
fn the_window_is_two_minutes_inclusive() {
    assert_eq!(WINDOW_MS, 120_000);
    let n = names(&[]);
    let mut f = base(&n);
    for (ms, expected) in [(0, true), (42_000, true), (119_999, true), (120_000, true), (120_001, false), (600_000, false)] {
        f.elapsed_ms = ms;
        assert_eq!(report(&f).is_some(), expected, "{ms} ms");
    }
    f.elapsed_ms = 42_000;
    f.status = 0;
    assert_eq!(lines(&f)[0], "Claude Code exited 42.0s after resuming conversation 0a1b2c3d on Claude B (exit code 0).");
}

#[test]
fn nothing_is_said_when_it_is_not_a_resume_after_a_move() {
    let n = names(&[]);
    let mut f = base(&n);
    f.terminated = true; // TERM or HUP reached the supervisor
    assert!(report(&f).is_none() && launch_failure(&f).is_none());
    f.terminated = false;
    f.deliberate = true; // a reopen as another provider
    assert!(report(&f).is_none() && launch_failure(&f).is_none());
    f.deliberate = false;
    f.from_account = "claude:.claude-B"; // same account: a reload, not a move
    assert!(report(&f).is_none() && launch_failure(&f).is_none());
    f.from_account = ""; // the child was not started by a move
    assert!(report(&f).is_none() && launch_failure(&f).is_none());
    f.from_account = "claude:.claude-A";
    f.resume_id = None; // nothing was resumed
    assert!(report(&f).is_none() && launch_failure(&f).is_none());
}

#[test]
fn the_claude_command_is_left_out_whenever_it_could_land_somewhere_else() {
    let n = names(&[]);
    let cases: Vec<(&str, Box<dyn Fn(&mut Facts)>)> = vec![
        ("no saved pin (a handoff, not a named move)", Box::new(|f| f.saved_pin = None)),
        ("the saved pin names another account", Box::new(|f| f.saved_pin = Some("claude:.claude-C"))),
        ("the pin file cannot be read", Box::new(|f| f.pin_unreadable = true)),
        ("a fork of a conversation another window holds", Box::new(|f| f.forked = true)),
        ("another window writes it now", Box::new(|f| f.other_writer = true)),
        ("transcript missing on the target", Box::new(|f| f.transcript_readable = false)),
        ("the account id has a control character", Box::new(|f| f.to_account = "claude:\n")),
    ];
    for (why, change) in cases {
        let mut f = base(&n);
        change(&mut f);
        let got = report(&f).unwrap();
        assert!(got.command.is_none() && got.lines.len() == 1, "{why}: the exit is still said, the command is not");
        assert!(got.lines[0].ends_with("(exit code 17)."), "{why}");
    }
}

#[test]
fn the_claude_command_never_uses_the_unsupervised_account_flag() {
    let n = names(&["unique"]);
    let c = command(&base(&n)).unwrap();
    assert!(!c.contains("--account"), "{c}");
}

#[test]
fn spaces_quotes_and_shell_characters_stay_one_word() {
    let n = names(&[]);
    let mut f = base(&n);
    f.to_account = "claude:it's `b`";
    f.saved_pin = Some("claude:it's `b`");
    assert_eq!(
        command(&f).unwrap(),
        "TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT='claude:it'\\''s `b`' tally claude --resume '0a1b2c3d-1111-2222-3333-444455556666'"
    );
}

#[test]
fn control_characters_never_reach_the_pane_or_the_logs() {
    let n = names(&[]);
    let mut f = base(&n);
    f.to_label = "Evil\x1b[2J B";
    f.cwd = "/work/a\nb";
    f.from_account = "claude:A\nB C";
    let r = report(&f).unwrap();
    assert!(r.lines[0].contains("on Evil[2J B ("));
    assert!(r.lines.iter().all(|l| !l.contains('\x1b')));
    assert_eq!(r.log.matches('\n').count(), 1, "one line");
    assert!(r.log.ends_with("cwd=/work/a?b\n"));
    assert_eq!(r.audit.matches('\n').count(), 1, "one line");
    assert!(r.audit.contains(" from=claude:A_B_C "), "{}", r.audit);
}

#[test]
fn the_audit_line_names_no_folder_and_no_argv() {
    let n = names(&[]);
    let a = report(&base(&n)).unwrap().audit;
    assert!(!a.contains("my project") && !a.contains("/work") && !a.contains(ID), "{a}");
}

#[test]
fn codex_is_said_with_a_one_shot_command_and_no_pin_field() {
    let n = names(&NAMES);
    let r = report(&codex(&n)).unwrap();
    assert_eq!(r.lines[0], "Codex exited 2.0s after resuming conversation 0a1b2c3d on Work (exit code 17).");
    assert_eq!(r.lines[1], "Run this command from the same directory to resume on Work.");
    assert_eq!(
        r.command.as_deref().unwrap(),
        "TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT='codex:B' tally codex --account '.codex-B' resume '0a1b2c3d-1111-2222-3333-444455556666' -c 'tui.resume_cwd=\"session\"'"
    );
    assert_eq!(r.audit, "2026-12-13T10:00:00Z provider=codex session=0a1b2c3d pid=4242 child=4243 from=codex:A to=codex:B elapsed=2000ms exit=17 pin=n/a\n");
}

#[test]
fn the_codex_command_needs_a_unique_name_a_readable_rollout_and_no_other_writer() {
    for (why, change) in [
        ("no unique name", Box::new(|f: &mut Facts| f.names = &[]) as Box<dyn Fn(&mut Facts)>),
        ("rollout or shared history missing", Box::new(|f| f.transcript_readable = false)),
        ("another writer", Box::new(|f| f.other_writer = true)),
    ] {
        let n = names(&NAMES);
        let mut f = codex(&n);
        change(&mut f);
        assert!(command(&f).is_none(), "{why}");
    }
    let bad = names(&["bad\nname"]);
    assert!(command(&codex(&bad)).is_none(), "an unusable name");
}

#[test]
fn a_launch_that_never_ran_says_so() {
    let n = names(&[]);
    let r = launch_failure(&base(&n)).unwrap();
    assert_eq!(r.lines, vec!["Could not start Claude Code on Claude B to resume conversation 0a1b2c3d.".to_string()]);
    assert!(r.command.is_none());
    assert!(r.audit.contains(" status=launch-failed ") && r.log.contains(" status=launch-failed "));
    let c = names(&NAMES);
    assert_eq!(launch_failure(&codex(&c)).unwrap().lines[0], "Could not start Codex on Work to resume conversation 0a1b2c3d.");
}

#[test]
fn the_carried_move_is_claimed_once_and_only_by_the_child_it_described() {
    let token = carry("claude:A", "claude:B", ID, "/work/p");
    assert_eq!(claim(&token, "claude:B", Some(ID), "/work/p").as_deref(), Some("claude:A"));
    assert!(claim(&token, "claude:C", Some(ID), "/work/p").is_none(), "another account");
    assert!(claim(&token, "claude:B", Some("other"), "/work/p").is_none(), "another conversation");
    assert!(claim(&token, "claude:B", None, "/work/p").is_none(), "no conversation in the argv");
    assert!(claim(&token, "claude:B", Some(ID), "/work/q").is_none(), "another folder");
    assert!(claim(&carry("claude:B", "claude:B", ID, "/work/p"), "claude:B", Some(ID), "/work/p").is_none(), "a reload is not a move");
    assert!(claim("not json", "claude:B", Some(ID), "/work/p").is_none());
}

#[test]
fn a_strict_resume_that_cannot_read_the_conversation_is_refused() {
    assert!(strict_resume_refusal("Claude B", ID, true).is_none());
    assert_eq!(
        strict_resume_refusal("Claude B", ID, false).as_deref(),
        Some("Conversation 0a1b2c3d is not available on Claude B in this folder, so nothing was started. Run the command from the folder it was running in.")
    );
}
