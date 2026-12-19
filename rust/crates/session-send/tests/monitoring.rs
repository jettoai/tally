mod common;
use common::scratch;
use std::collections::HashMap;
use std::path::Path;
use tally_session_send::monitoring::{Monitor, FIRST_TURN_RUNNING, NO_CONVERSATION_YET, NO_VERIFIED_TERMINAL};
use tally_session_send::result::ErrorKind;

const SUP: i32 = 100;
const CHILD: i32 = 200;

fn starts() -> HashMap<i32, i64> {
    HashMap::from([(SUP, 5_000), (CHILD, 6_000)])
}

fn meta(dir: &Path, provider: &str, child: bool, tty: Option<&str>) {
    let mut m = serde_json::json!({
        "provider": provider, "supervisorPID": SUP, "supervisorStart": 5_000,
        "nonce": "n", "home": "/h",
    });
    if child {
        m["childPID"] = CHILD.into();
        m["childStart"] = 6_000.into();
    }
    if let Some(t) = tty {
        m["inputTTY"] = t.into();
    }
    std::fs::write(dir.join("100.monitoring"), m.to_string()).unwrap();
}

fn presence(dir: &Path, start: i64) {
    std::fs::write(dir.join("100"), format!("monitoring:{start}")).unwrap();
}

fn with<T>(dir: &Path, table: &HashMap<i32, i64>, f: impl FnOnce(&Monitor) -> T) -> T {
    let start = |pid: i32| table.get(&pid).copied();
    f(&Monitor::new(dir, &start))
}

fn direct_ready(dir: &Path) {
    meta(dir, "codex", true, Some("/dev/ttys001"));
    presence(dir, 5_000);
}

#[test]
fn each_marker_alone_marks_the_session() {
    let t = starts();
    let d = scratch("marks-none");
    assert!(!with(&d, &t, |m| m.is_marked("100")));
    let d = scratch("marks-meta");
    meta(&d, "codex", false, None);
    assert!(with(&d, &t, |m| m.is_marked("100")));
    let d = scratch("marks-presence");
    presence(&d, 1);
    assert!(with(&d, &t, |m| m.is_marked("100")));
    let d = scratch("marks-account");
    std::fs::write(d.join("100.account"), "codex:fixture").unwrap();
    assert!(with(&d, &t, |m| m.is_marked("100")));
    let d = scratch("marks-claude-account");
    std::fs::write(d.join("100.account"), "claude:fixture").unwrap();
    std::fs::write(d.join("100"), "").unwrap();
    assert!(!with(&d, &t, |m| m.is_marked("100")));
}

#[test]
fn a_unmarked_session_advertises_the_claude_actions_and_refuses_nothing() {
    let (d, t) = (scratch("claude"), starts());
    with(&d, &t, |m| {
        assert_eq!(m.supported_actions("100", &|| panic!("clear is not asked of Claude")), ["account", "model", "send", "clear", "reload"]);
        assert!(m.send_refusal("100").is_none() && m.control_refusal("100").is_none());
        assert!(m.presence_is_live("100"));
    });
}

#[test]
fn a_current_codex_registration_sends_but_never_controls() {
    let (d, t) = (scratch("direct"), starts());
    direct_ready(&d);
    with(&d, &t, |m| {
        assert!(m.supports_direct_send("100") && m.send_refusal("100").is_none());
        assert_eq!(m.supported_actions("100", &|| false), ["send"]);
        assert_eq!(m.supported_actions("100", &|| true), ["send", "clear"]);
        let control = m.control_refusal("100").unwrap();
        assert!(control.message.starts_with("This Codex session supports monitoring and direct input"));
        assert_eq!((control.kind, control.exit_code), (ErrorKind::TargetUnavailable, 3));
    });
}

#[test]
fn every_direct_send_requirement_is_required() {
    let t = starts();
    let cases: [(&str, Box<dyn Fn(&Path)>); 7] = [
        ("provider", Box::new(|d| { meta(d, "claude", true, Some("/dev/ttys001")); presence(d, 5_000) })),
        ("no child", Box::new(|d| { meta(d, "codex", false, Some("/dev/ttys001")); presence(d, 5_000) })),
        ("no tty", Box::new(|d| { meta(d, "codex", true, None); presence(d, 5_000) })),
        ("bare dev", Box::new(|d| { meta(d, "codex", true, Some("/dev/")); presence(d, 5_000) })),
        ("newline tty", Box::new(|d| { meta(d, "codex", true, Some("/dev/tt\nys")); presence(d, 5_000) })),
        ("not under dev", Box::new(|d| { meta(d, "codex", true, Some("/tmp/ttys001")); presence(d, 5_000) })),
        ("presence of another generation", Box::new(|d| { meta(d, "codex", true, Some("/dev/ttys001")); presence(d, 4_999) })),
    ];
    for (name, setup) in cases {
        let d = scratch(&format!("req-{}", name.replace(' ', "-")));
        setup(&d);
        assert!(!with(&d, &t, |m| m.supports_direct_send("100")), "{name}");
    }
    // The control: the same fixture with every requirement met.
    let d = scratch("req-control");
    direct_ready(&d);
    assert!(with(&d, &t, |m| m.supports_direct_send("100")));
}

#[test]
fn a_reused_pid_or_a_missing_presence_is_not_a_live_registration() {
    let d = scratch("reuse");
    direct_ready(&d);
    let reused = HashMap::from([(SUP, 5_001), (CHILD, 6_000)]);
    assert!(!with(&d, &reused, |m| m.supports_direct_send("100")));
    let child_reused = HashMap::from([(SUP, 5_000), (CHILD, 6_001)]);
    assert!(!with(&d, &child_reused, |m| m.supports_direct_send("100")));
    let gone = HashMap::new();
    assert!(!with(&d, &gone, |m| m.supports_direct_send("100")));
    // Presence missing: metadata alone is marked but not live.
    let d = scratch("no-presence");
    meta(&d, "codex", true, Some("/dev/ttys001"));
    assert!(with(&d, &starts(), |m| m.is_marked("100") && !m.presence_is_live("100") && !m.supports_direct_send("100")));
}

#[test]
fn damaged_metadata_keeps_the_marker_and_refuses() {
    let (d, t) = (scratch("damaged"), starts());
    std::fs::write(d.join("100.monitoring"), "broken").unwrap();
    with(&d, &t, |m| {
        assert!(m.is_marked("100") && m.read("100").is_none());
        assert!(m.control_refusal("100").unwrap().message.starts_with("This session supports monitoring only"));
        assert!(m.supported_actions("100", &|| true).is_empty());
    });
    // A required key missing, a key of the wrong type, and a metadata pid that is not the file's pid.
    for (i, body) in [
        r#"{"provider":"codex","supervisorPID":100,"supervisorStart":5000,"home":"/h"}"#,
        r#"{"provider":"codex","supervisorPID":"100","supervisorStart":5000,"nonce":"n","home":"/h"}"#,
        r#"{"provider":"codex","supervisorPID":101,"supervisorStart":5000,"nonce":"n","home":"/h"}"#,
    ]
    .iter()
    .enumerate()
    {
        let d = scratch(&format!("damaged-{i}"));
        std::fs::write(d.join("100.monitoring"), body).unwrap();
        assert!(with(&d, &t, |m| m.read("100").is_none()), "{body}");
    }
}

#[test]
fn a_child_with_no_recorded_start_that_cannot_be_read_still_reads_as_live() {
    // Swift compared `childPID.flatMap(generation) == childStart` as Optionals: nil == nil holds.
    let d = scratch("nil-nil");
    std::fs::write(
        d.join("100.monitoring"),
        r#"{"provider":"codex","supervisorPID":100,"supervisorStart":5000,"childPID":999,"nonce":"n","home":"/h"}"#,
    )
    .unwrap();
    assert!(with(&d, &starts(), |m| m.read("100").is_some()));
}

fn bound(dir: &Path, state: Option<&str>) {
    std::fs::write(dir.join("100.codex-binding"), "{}").unwrap();
    if let Some(s) = state {
        std::fs::write(dir.join("100.state"), s).unwrap();
    }
}

#[test]
fn the_three_codex_send_refusals_follow_binding_and_first_turn() {
    let t = starts();
    // A legacy registration (no terminal), by what the hook has bound so far.
    let legacy = |name: &str| {
        let d = scratch(name);
        meta(&d, "codex", true, None);
        presence(&d, 5_000);
        d
    };
    let ask = |d: &Path| with(d, &t, |m| m.send_refusal("100")).unwrap();

    let unbound = ask(&legacy("unbound"));
    assert_eq!(unbound.message, NO_CONVERSATION_YET);
    assert_eq!((unbound.kind, unbound.exit_code), (ErrorKind::TargetUnavailable, 3));

    let d = legacy("bound-working");
    bound(&d, Some(r#"{"state":"working","since":"2026-10-13T15:21:48Z"}"#));
    assert_eq!(ask(&d).message, FIRST_TURN_RUNNING);

    let d = legacy("bound-idle");
    bound(&d, Some(r#"{"state":"idle"}"#));
    assert_eq!(ask(&d).message, NO_VERIFIED_TERMINAL);

    // A state file without a binding is not a first turn: the hook never bound the conversation.
    let d = legacy("working-without-binding");
    std::fs::write(d.join("100.state"), r#"{"state":"working"}"#).unwrap();
    assert_eq!(ask(&d).message, NO_CONVERSATION_YET);

    // A binding whose state file is damaged or not an object falls through to the terminal sentence.
    let d = legacy("bound-damaged-state");
    bound(&d, Some("not json"));
    assert_eq!(ask(&d).message, NO_VERIFIED_TERMINAL);
    let d = legacy("bound-array-state");
    bound(&d, Some(r#"["working"]"#));
    assert_eq!(ask(&d).message, NO_VERIFIED_TERMINAL);
    let d = legacy("bound-no-state");
    bound(&d, None);
    assert_eq!(ask(&d).message, NO_VERIFIED_TERMINAL);
}

#[test]
fn the_unbound_sentence_no_longer_sends_the_caller_to_a_thread_id() {
    for sentence in [NO_CONVERSATION_YET, NO_VERIFIED_TERMINAL, FIRST_TURN_RUNNING] {
        assert!(!sentence.contains("<thread-id>") && !sentence.contains("codex resume"), "{sentence}");
        assert!(sentence.ends_with("Nothing was queued."));
    }
    assert!(NO_CONVERSATION_YET.contains("send its first prompt there"));
}
