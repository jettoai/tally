//! The order of the interrupt gates and their refusal codes, per provider. Expected values are literals
//! from the shipped Swift order (SessionInterruptServe.swift, CodexInterruptServe.swift before the move).
mod common;
use common::scratch;
use tally_session_send::interrupt_gate::{after_begin_refusal, after_press, next, request_support, Facts, Fact, Input, Look, Pressed, Provider, Step};
use tally_session_send::registry::{publish, Reading};

type Fail = fn(&mut Facts);
/// (state, reason, makes this gate the one that refuses)
type Row = (&'static str, &'static str, Fail);

fn ok(p: Provider) -> Facts {
    let codex = p == Provider::Codex;
    Facts {
        pin_supervisor: 100,
        supervisor_key: "100".into(),
        pin_provider: if codex { "codex" } else { "claude" }.into(),
        pin_conversation: Some("sess-1".into()),
        record_path: Some(if codex { "/r/rollout-x.jsonl" } else { "/r/sess-1.jsonl" }.into()),
        record_id: Some("sess-1".into()),
        window_moved: Some(false),
        relaunch: Some(false),
        dialog: Some(false),
        draft: Some(false),
        typing: Some(false),
        last_input: Some(Input { at: Some(940.0), now: 1000.0 }),
        terminal_ready: Some(true),
        prepared: Some(Look { go: true, turn_id: Some("A".into()), state: String::new(), reason: String::new() }),
        working: Some(true),
        version_ok: Some(true),
        keymap_custom: Some(false),
    }
}

const SUP: Row = ("stale_target", "other_supervisor", |f| f.supervisor_key = "999".into());
const OTHER: Row = ("stale_target", "other_provider", |f| f.pin_provider = "claude".into());
const MOVED: Row = ("stale_target", "window_changed", |f| f.window_moved = Some(true));
const CHANGING: Row = ("unsupported_state", "window_changing", |f| f.relaunch = Some(true));
const RECORD: Row = ("unsupported_state", "record_unknown", |f| f.record_id = None);
const DIALOG: Row = ("unsupported_state", "dialog_open", |f| f.dialog = Some(true));
const TERMINAL: Row = ("unsupported_state", "terminal_unavailable", |f| f.terminal_ready = Some(false));
const DRAFT: Row = ("unsupported_state", "draft_suspected", |f| f.draft = Some(true));
const KEYBOARD: Row = ("unsupported_state", "keyboard_active", |f| f.typing = Some(true));
const PREPARE: Row = ("not_running", "no_open_turn", |f| {
    f.prepared = Some(Look { go: false, turn_id: None, state: "not_running".into(), reason: "no_open_turn".into() })
});
const WORKING: Row = ("unsupported_state", "window_not_working", |f| f.working = Some(false));
const VERSION: Row = ("unsupported_state", "codex_version_unverified", |f| f.version_ok = Some(false));
const KEYMAP: Row = ("unsupported_state", "codex_keymap_customized", |f| f.keymap_custom = Some(true));

/// The order the shipped code refused in; the first row that fails is the answer.
const CLAUDE: [Row; 9] = [SUP, MOVED, CHANGING, DIALOG, DRAFT, KEYBOARD, RECORD, PREPARE, WORKING];
const CODEX: [Row; 13] = [SUP, OTHER, MOVED, CHANGING, RECORD, DIALOG, TERMINAL, DRAFT, KEYBOARD, PREPARE, WORKING, VERSION, KEYMAP];

fn every_gate_alone_and_every_pair(p: Provider, rows: &[Row]) {
    assert_eq!(next(p, &ok(p)), Step::Go { turn_id: "A".into() }, "nothing fails: go");
    let prepare = rows.iter().position(|r| r.1 == "no_open_turn").unwrap();
    for (i, a) in rows.iter().enumerate() {
        for b in &rows[i..] {
            let mut f = ok(p);
            (a.2)(&mut f);
            (b.2)(&mut f);
            if i < prepare {
                f.prepared = None;
            }
            // The turn is named only once the transcript has been read and judged (Prepare passed).
            let turn_id = (i > prepare).then(|| "A".to_string());
            let want = Step::Refuse { state: a.0.into(), reason: a.1.into(), turn_id };
            assert_eq!(next(p, &f), want, "{p:?}: {} alone or with {}", a.1, b.1);
        }
    }
}

#[test]
fn claude_each_gate_alone_and_each_pair_refuses_with_the_first() {
    every_gate_alone_and_every_pair(Provider::Claude, &CLAUDE);
}

#[test]
fn codex_each_gate_alone_and_each_pair_refuses_with_the_first() {
    every_gate_alone_and_every_pair(Provider::Codex, &CODEX);
}

#[test]
fn claude_does_not_look_at_the_pinned_provider() {
    let mut f = ok(Provider::Claude);
    f.pin_provider = "codex".into();
    assert_eq!(next(Provider::Claude, &f), Step::Go { turn_id: "A".into() });
    f.pin_provider = "gemini".into();
    assert_eq!(next(Provider::Claude, &f), Step::Go { turn_id: "A".into() });
}

/// Feed `next` the answer to what it asks, each answer the passing one, and list what it asked for.
fn asked(p: Provider) -> Vec<Fact> {
    let full = ok(p);
    let mut f = Facts { pin_supervisor: 100, supervisor_key: "100".into(), pin_provider: full.pin_provider.clone(), pin_conversation: full.pin_conversation.clone(), record_path: full.record_path.clone(), record_id: full.record_id.clone(), ..Facts::default() };
    let mut seen = vec![];
    loop {
        match next(p, &f) {
            Step::Need(n) => {
                seen.push(n);
                match n {
                    Fact::WindowMoved => f.window_moved = full.window_moved,
                    Fact::Relaunch => f.relaunch = full.relaunch,
                    Fact::Dialog => f.dialog = full.dialog,
                    Fact::Draft => f.draft = full.draft,
                    Fact::Typing => f.typing = full.typing,
                    Fact::LastInput => f.last_input = full.last_input,
                    Fact::Terminal => f.terminal_ready = full.terminal_ready,
                    Fact::Prepared => f.prepared = full.prepared.clone(),
                    Fact::Working => f.working = full.working,
                    Fact::Version => f.version_ok = full.version_ok,
                    Fact::Keymap => f.keymap_custom = full.keymap_custom,
                }
            }
            Step::Go { .. } => return seen,
            other => panic!("unexpected {other:?}"),
        }
        assert!(seen.len() < 20, "asks forever");
    }
}

#[test]
fn facts_are_asked_one_at_a_time_in_gate_order() {
    use Fact::*;
    assert_eq!(asked(Provider::Claude), [WindowMoved, Relaunch, Dialog, Draft, Typing, LastInput, Prepared, Working]);
    assert_eq!(
        asked(Provider::Codex),
        [WindowMoved, Relaunch, Dialog, Terminal, Draft, Typing, LastInput, Prepared, Working, Version, Keymap]
    );
}

#[test]
fn a_refusal_asks_for_nothing_after_it() {
    // Claude: the dialog answers yes, so the draft, keyboard, transcript and keymap are never read.
    let mut f = Facts { pin_supervisor: 100, supervisor_key: "100".into(), window_moved: Some(false), relaunch: Some(false), dialog: Some(true), ..Facts::default() };
    assert_eq!(next(Provider::Claude, &f), Step::Refuse { state: "unsupported_state".into(), reason: "dialog_open".into(), turn_id: None });
    // A person typing means the last-input time is not read.
    f.dialog = Some(false);
    f.draft = Some(false);
    f.typing = Some(true);
    assert_eq!(next(Provider::Claude, &f), Step::Refuse { state: "unsupported_state".into(), reason: "keyboard_active".into(), turn_id: None });
    // The keymap is the last thing Codex reads: a refusal at the version never asks for it.
    let mut c = ok(Provider::Codex);
    c.version_ok = Some(false);
    c.keymap_custom = None;
    assert_eq!(next(Provider::Codex, &c), Step::Refuse { state: "unsupported_state".into(), reason: "codex_version_unverified".into(), turn_id: Some("A".into()) });
}

#[test]
fn keyboard_must_have_been_still_two_seconds() {
    let at = |at: Option<f64>, now: f64| {
        let mut f = ok(Provider::Claude);
        f.last_input = Some(Input { at, now });
        next(Provider::Claude, &f)
    };
    assert_eq!(at(Some(998.0), 1000.0), Step::Go { turn_id: "A".into() });
    for refused in [at(Some(998.5), 1000.0), at(None, 1000.0)] {
        assert!(matches!(&refused, Step::Refuse { reason, .. } if reason == "keyboard_active"), "{refused:?}");
    }
}

#[test]
fn the_record_must_be_the_pinned_conversation_and_named_after_itself() {
    let claude = |edit: fn(&mut Facts)| {
        let mut f = ok(Provider::Claude);
        edit(&mut f);
        next(Provider::Claude, &f)
    };
    let unknown = |s: &Step| matches!(s, Step::Refuse { reason, .. } if reason == "record_unknown");
    assert!(unknown(&claude(|f| f.record_path = None)));
    assert!(unknown(&claude(|f| f.record_id = Some("sess-2".into()))), "another conversation than the pin's");
    assert!(unknown(&claude(|f| f.record_path = Some("/r/sess-2.jsonl".into()))), "a file named after another session");
    assert_eq!(claude(|f| f.pin_conversation = None), Step::Go { turn_id: "A".into() }, "a pin with no conversation yet");
    // Codex has no file-name rule: a rollout is named by its start, the thread is in its head.
    let mut c = ok(Provider::Codex);
    c.pin_conversation = Some("sess-2".into());
    assert!(unknown(&next(Provider::Codex, &c)));
}

#[test]
fn what_the_press_result_means() {
    let r = |p, x, pin| after_press(p, x, pin);
    for p in [Provider::Claude, Provider::Codex] {
        assert_eq!(r(p, Pressed::Done, false), None);
        assert_eq!(r(p, Pressed::Expired, true), Some(("unsupported_state", "dispatch_expired")));
        assert_eq!(r(p, Pressed::Failed, true), Some(("unsupported_state", "terminal_write_failed")));
    }
    // Claude's stale is always the pinned window; Codex's is the pin's only when the gate's own look said so.
    assert_eq!(r(Provider::Claude, Pressed::Stale, false), Some(("stale_target", "window_changed")));
    assert_eq!(r(Provider::Codex, Pressed::Stale, true), Some(("stale_target", "window_changed")));
    assert_eq!(r(Provider::Codex, Pressed::Stale, false), Some(("unsupported_state", "terminal_write_failed")));
    assert_eq!(after_begin_refusal("expired"), Some(("unsupported_state", "dispatch_expired")));
    assert_eq!(after_begin_refusal("withdrawn"), None);
    assert_eq!(after_begin_refusal(""), None);
}

/// A supervisor 101 of `provider` that published its sidecar under the returned state directory.
fn published(provider: &str) -> std::path::PathBuf {
    let (state, counter) = (scratch("state"), scratch("counter"));
    let reading = Reading {
        supervisor_pid: 101,
        supervisor_start: "S1".into(),
        provider: provider.into(),
        checkout: Some("/work/one".into()),
        phase: "idle".into(),
        child_pid: Some(201),
        child_start: Some("C1".into()),
        conversation_id: Some("U1".into()),
    };
    publish(&state, &counter, &reading).unwrap();
    state
}

#[test]
fn an_interrupt_request_needs_a_provider_whose_supervisor_presses_and_a_sidecar_that_says_it_serves() {
    const NOT_YET: Option<(&str, &str)> = Some(("unsupported_state", "provider_not_supported_yet"));
    const PREDATES: Option<(&str, &str)> = Some(("unsupported_state", "supervisor_predates_interrupt"));
    for provider in ["claude", "codex"] {
        assert_eq!(request_support(provider, &published(provider), 101, "S1"), None, "{provider} serves it");
        // The sidecar is read only for the supervisor process running now: another start is not it.
        assert_eq!(request_support(provider, &published(provider), 101, "S2"), PREDATES, "{provider}, another start");
        assert_eq!(request_support(provider, &scratch("empty"), 101, "S1"), PREDATES, "{provider}, no sidecar");
    }
    // The provider is judged FIRST: neither a sidecar that is there (and does not serve) nor one that is
    // missing turns "this provider is not pressed for" into "your supervisor is old".
    for state in [published("gemini"), scratch("empty")] {
        assert_eq!(request_support("gemini", &state, 101, "S1"), NOT_YET);
        assert_eq!(request_support("", &state, 101, "S1"), NOT_YET);
        assert_eq!(request_support("Claude", &state, 101, "S1"), NOT_YET, "the provider word is exact");
    }
}
