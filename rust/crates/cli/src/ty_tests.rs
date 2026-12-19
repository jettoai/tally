use super::*;

fn args(words: &[&str]) -> Vec<OsString> {
    words.iter().map(OsString::from).collect()
}

#[test]
fn shortcuts_preserve_arguments() {
    assert_eq!(
        route(args(&["ls", "--all", "--json"])),
        Action::List(true, true)
    );
    for (input, output) in [
        (
            &["cc", "--account", "my account"][..],
            &["claude", "--account", "my account"][..],
        ),
        (
            &["cx", "resume", "some-uuid"],
            &["codex", "resume", "some-uuid"],
        ),
        (&["--json"], &["status", "--json"]),
        (
            &["read", "t1a", "--history", "12"],
            &["read", "--target", "t1a", "--history", "12"],
        ),
        (&["read", "--target", "t3"], &["read", "--target", "t3"]),
        (
            &["send", "t7", "--", "--help"],
            &["session", "send", "--target", "t7", "--", "--help"],
        ),
        (
            &["send", "app/codex", "hello world", "--wait", "--json"],
            &[
                "session",
                "send",
                "--target",
                "app/codex",
                "hello world",
                "--wait",
                "--json",
            ],
        ),
        (
            &["send", "claude", "--session", "123", "hi"],
            &["send", "claude", "--session", "123", "hi"],
        ),
        (
            &["send", "gemini", "--target", "app/gemini", "hi"],
            &["send", "gemini", "--target", "app/gemini", "hi"],
        ),
        (&["inbox", "list"], &["inbox", "list"]),
    ] {
        assert_eq!(route(args(input)), Action::Exec(args(output)), "{input:?}");
    }
}

#[test]
fn no_implicit_return_or_ambiguous_target() {
    for bad in [
        &["send"][..],
        &["send", "t7"],
        &["send", "t7", "  "],
        &["send", "claude", "hi"],
        &["send", "codex", "--session", "123"],
        &["send", "t7", "a", "b"],
        &["send", "gemini", "--target", "app/gemini", " "],
        &["send", "t7", "--target", "t8", "hi"],
        &["send", "t7", "--session", "3", "hi"],
        &["send", "t7", "--timeout", "30", "hi"],
        &["send", "t7", "--dry-run", "hi"],
        &["send", "t7", "--wait", "--timeout", "901", "hi"],
    ] {
        assert!(
            matches!(route(args(bad)), Action::Error(_, false)),
            "{bad:?}"
        );
    }
    assert!(matches!(
        route(args(&["send", "t7", "--json"])),
        Action::Error(_, true)
    ));
}

#[test]
fn help_is_local_and_consistent() {
    assert_eq!(
        route(args(&["cc", "--account", "test", "--help"])),
        Action::Print(CC)
    );
    assert_eq!(
        route(args(&["cx", "--", "--help"])),
        Action::Exec(args(&["codex", "--", "--help"]))
    );
    for word in [
        "ls", "send", "cc", "cx", "read", "claude", "codex", "msg", "message",
    ] {
        assert_eq!(
            route(args(&[word, "--help"])),
            Action::Print(help_for(word).unwrap())
        );
        assert_eq!(route(args(&["help", word])), route(args(&[word, "-h"])));
    }
}

#[test]
fn tab_only_offers_safe_targets() {
    let roster = br#"{"windows":[
        {"address":"t2","label":"app/codex","isSelf":false,"sendVia":["type"]},
        {"address":"t3","label":"mine/claude","isSelf":true,"sendVia":["type"]},
        {"address":"t4","label":"app/claude","isSelf":false,"sendVia":["native_message"]},
        {"address":"t5","label":"$(foo)/codex","isSelf":false,"sendVia":["type"]},
        {"address":"t0","label":"-bad/codex","isSelf":false,"sendVia":["type"]} ]}"#;
    assert_eq!(targets(roster, true, false), ["t2", "app/codex", "t5"]);
    assert_eq!(targets(roster, false, false), ["t2", "t3", "t4", "t5"]);
    assert!(targets(b"bad", true, false).is_empty());
}

#[test]
fn approval_routes_valid_and_rejects_invalid_inputs() {
    assert_eq!(
        route(args(&["approval", "claude", "--json"])),
        Action::Approval(ty_approval::Query {
            provider: "claude".into(),
            json: true,
            check: None,
            interactive: false
        })
    );
    assert_eq!(
        route(args(&["approval", "other-provider"])),
        Action::Approval(ty_approval::Query {
            provider: "other-provider".into(),
            json: false,
            check: None,
            interactive: false
        })
    );
    for words in [
        &["approval"][..],
        &["approval", "Claude"][..],
        &["approval", "foo;bar"][..],
        &["approval", "codex", "--json", "extra"][..],
    ] {
        assert!(matches!(route(args(words)), Action::Error(_, _)));
    }
    assert_eq!(
        route(args(&["help", "approval"])),
        route(args(&["approval", "--help"]))
    );
}

#[test]
fn single_session_shortcuts_do_not_fall_back_to_fleet_controls() {
    assert_eq!(
        route(args(&["restart", "t7", "--json"])),
        Action::Exec(args(&["reload", "--session", "t7", "--json"]))
    );
    assert_eq!(
        route(args(&["switch", "t7", "Claude 2"])),
        Action::Exec(args(&["account", "Claude 2", "--session", "t7"]))
    );
    for bad in [
        &["restart"][..],
        &["restart", "t0"],
        &["restart", "all"],
        &["switch", "t7"],
        &["switch", "t7", "--session-other"],
        &["switch", "t7", "a", "b"],
    ] {
        assert!(matches!(route(args(bad)), Action::Error(..)));
    }
    assert_eq!(
        route(args(&["warning", "--help"])),
        Action::Print(ty_warning::HELP)
    );
    assert_eq!(
        route(args(&["hooks", "check"])),
        Action::Hooks(vec!["check".to_owned()])
    );
}
