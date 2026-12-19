//! `detect` against the pinned manifests. Screens are minimal replays built from the rules in
//! the vendored TOML (upstream ships no Gemini fixtures); expected ids and versions are literals
//! read from those files.

use std::time::{Duration, Instant};

use session_provider::{
    begin_sample, detect, finish_sample,
    manifest::{bundled, Manifest},
    ActiveBuffer, CapturedScreen, Rejection, SampleBudget, SampleInput, SampleOutcome,
    ScreenSample, State, Verdict, WindowGeneration,
};

const G: WindowGeneration = WindowGeneration(7);
const GEMINI_VERSION: &str = "2026.06.10.1";

fn ms(n: u64) -> Duration {
    Duration::from_millis(n)
}

fn capture<'a>(text: &'a str, at: Instant) -> CapturedScreen<'a> {
    CapturedScreen {
        text,
        lines: text.lines().count(),
        truncated: false,
        copy_mode: false,
        active_buffer: ActiveBuffer::Primary,
        captured_at: at,
        generation: G,
        osc_title: None,
        osc_progress: None,
    }
}

/// Runs a capture through the real begin/finish path, started at `t0`, finished at `t0 + 20 ms`.
fn finish<'a>(c: CapturedScreen<'a>, t0: Instant) -> SampleOutcome<'a> {
    let (b, a) = begin_sample(SampleBudget::default(), G, t0);
    finish_sample(b, a.unwrap(), G, t0 + ms(20), Some(c)).1
}

fn accepted<'a>(c: CapturedScreen<'a>, t0: Instant) -> ScreenSample<'a> {
    match finish(c, t0) {
        SampleOutcome::Accepted(s) => s,
        other => panic!("sample rejected: {other:?}"),
    }
}

fn plain<'a>(text: &'a str, t0: Instant) -> ScreenSample<'a> {
    accepted(capture(text, t0 + ms(10)), t0)
}

fn run(provider: &str, s: &ScreenSample<'_>, now: Instant) -> Verdict {
    detect(
        provider,
        SampleInput {
            sample: Some(s),
            generation: G,
            now,
        },
    )
}

fn want(state: State, rule: Option<&str>, version: Option<&str>) -> Verdict {
    Verdict {
        state,
        rule_id: rule.map(str::to_string),
        manifest_version: version.map(str::to_string),
    }
}

#[test]
fn gemini_working_matches_pinned_rule() {
    let t0 = Instant::now();
    for screen in [
        "esc to cancel\n",
        "⠋ Thinking... (esc to cancel, 4s)\n",
        "ESC TO CANCEL",
    ] {
        let s = plain(screen, t0);
        assert_eq!(
            run("gemini", &s, t0 + ms(30)),
            want(
                State::Working,
                Some("esc_cancel_working"),
                Some(GEMINI_VERSION)
            ),
            "{screen:?}"
        );
    }
}

#[test]
fn gemini_blocker_beats_working_footer() {
    let t0 = Instant::now();
    let blocked = Some("apply_or_allow_change");
    let footer = "(esc to cancel, 4s)\n";
    for (screen, label) in [
        (
            format!("│ Apply this change?\n│ ❯ 1. Yes\n{footer}"),
            "approval box with the footer",
        ),
        (
            format!("│ Allow execution of: ls\n{footer}"),
            "allow execution",
        ),
        (
            format!("yes\nwaiting for user confirmation\n{footer}"),
            "nested all/any form",
        ),
        (
            format!("  ❯ Yes, allow once\n{footer}"),
            "line-level cursor row",
        ),
    ] {
        let s = plain(&screen, t0);
        assert_eq!(
            run("gemini", &s, t0 + ms(30)),
            want(State::Blocked, blocked, Some(GEMINI_VERSION)),
            "{label}"
        );
    }
    // A cursor row that is neither yes nor allow does not block; the footer then wins.
    let s = plain("  ❯ 2. No, suggest changes\n(esc to cancel, 4s)\n", t0);
    assert_eq!(
        run("gemini", &s, t0 + ms(30)),
        want(
            State::Working,
            Some("esc_cancel_working"),
            Some(GEMINI_VERSION)
        )
    );
}

#[test]
fn known_provider_without_match_is_unknown() {
    let t0 = Instant::now();
    for screen in ["", "\n\n", "$ ls\nCargo.toml  src\n"] {
        let s = plain(screen, t0);
        assert_eq!(
            run("gemini", &s, t0 + ms(30)),
            want(State::Unknown, None, Some(GEMINI_VERSION)),
            "{screen:?} must not become idle"
        );
    }
    // No sample at all is also unknown, with the version of the manifest that would apply.
    let none = SampleInput {
        sample: None,
        generation: G,
        now: t0,
    };
    assert_eq!(
        detect("gemini", none),
        want(State::Unknown, None, Some(GEMINI_VERSION))
    );
}

#[test]
fn native_and_unregistered_providers_are_unknown() {
    let t0 = Instant::now();
    let capture_with = |title: &'static str| {
        let mut c = capture("", t0 + ms(10));
        c.osc_title = Some(title);
        c
    };
    // Each upstream rule really fires on its own manifest, so the exclusion is what we test.
    let claude = bundled("claude").expect("claude manifest loads");
    assert_eq!(
        claude.evaluate("", Some("⠋ thinking"), None).state,
        State::Working
    );
    let codex = bundled("codex").expect("codex manifest loads");
    assert_eq!(
        codex.evaluate("", Some("Action Required"), None).state,
        State::Blocked
    );

    let s = accepted(capture_with("⠋ thinking"), t0);
    assert_eq!(
        run("claude", &s, t0 + ms(30)),
        want(State::Unknown, None, None)
    );
    let s = accepted(capture_with("Action Required"), t0);
    assert_eq!(
        run("codex", &s, t0 + ms(30)),
        want(State::Unknown, None, None)
    );

    // A real Gemini footer under ids with no manifest: aider ships none, and ids are exact.
    let s = plain("esc to cancel\n", t0);
    for id in [
        "aider",
        "Gemini",
        "GEMINI",
        "antigravity",
        "github-copilot",
        "",
    ] {
        assert_eq!(
            run(id, &s, t0 + ms(30)),
            want(State::Unknown, None, None),
            "{id:?}"
        );
    }
    // Canonical ids with a differently named file resolve.
    assert!(bundled("agy").is_some() && bundled("copilot").is_some());
}

#[test]
fn historical_prompt_outside_live_region_is_ignored() {
    let t0 = Instant::now();
    let prompt = "> ask a question or describe a task";
    let filler = "output a\noutput b\noutput c\noutput d\n";
    fn both(text: &str, t0: Instant) -> ScreenSample<'_> {
        let mut c = capture(text, t0 + ms(10));
        c.osc_title = Some("");
        c.osc_progress = Some("");
        accepted(c, t0)
    }
    // The idle prompt scrolled above the last four non-empty lines: no evidence.
    let old = format!("{prompt}\n{filler}");
    assert_eq!(
        run("kiro", &both(&old, t0), t0 + ms(30)),
        want(State::Unknown, None, Some("2026.09.19.1"))
    );
    // The same prompt as the last line is the live prompt.
    let live = format!("{filler}{prompt}\n");
    assert_eq!(
        run("kiro", &both(&live, t0), t0 + ms(30)),
        want(State::Idle, Some("live_prompt_idle"), Some("2026.09.19.1"))
    );
}

#[test]
fn skip_rule_wins_without_reusing_state() {
    let t0 = Instant::now();
    let working = "◆ Working (3s · esc to interrupt)\n";
    let with_menu = format!("{working}  enter confirm · esc go back\n");
    let s = plain(&with_menu, t0);
    assert_eq!(
        run("muse", &s, t0 + ms(30)),
        want(State::Unknown, Some("menu_overlay"), Some("2026.08.26.1"))
    );
    let s = plain(working, t0);
    assert_eq!(
        run("muse", &s, t0 + ms(30)),
        want(
            State::Working,
            Some("working_esc_interrupt"),
            Some("2026.08.26.1")
        )
    );
}

#[test]
fn missing_osc_is_unknown_when_it_could_win() {
    let t0 = Instant::now();
    let kiro = Some("2026.09.19.1");
    let neutral = "hello\nworld\n";
    let osc = |title: Option<&'static str>, progress: Option<&'static str>| {
        let mut c = capture(neutral, t0 + ms(10));
        c.osc_title = title;
        c.osc_progress = progress;
        accepted(c, t0)
    };
    // osc_title (900) outranks osc_progress (890); with the title unobtained the progress rule
    // cannot be allowed to win.
    assert_eq!(
        run("kiro", &osc(None, Some("4;3;")), t0 + ms(30)),
        want(State::Unknown, None, kiro)
    );
    // An observed empty title is a real "no match", so the progress rule wins.
    assert_eq!(
        run("kiro", &osc(Some(""), Some("4;3;")), t0 + ms(30)),
        want(State::Working, Some("osc_progress_working"), kiro)
    );
    // A screen rule ranked above every OSC rule still wins with both fields unobtained.
    let s = plain("kiro is working | type to steer | ctrl+s to queue\n", t0);
    assert_eq!(
        run("kiro", &s, t0 + ms(30)),
        want(State::Working, Some("live_working_footer"), kiro)
    );
}

#[test]
fn verified_alt_screen_uses_its_live_buffer() {
    let t0 = Instant::now();
    let text = "esc to cancel\n";
    let mut c = capture(text, t0 + ms(10));
    c.active_buffer = ActiveBuffer::Alt;
    let s = accepted(c, t0);
    assert_eq!(
        run("gemini", &s, t0 + ms(30)),
        want(
            State::Working,
            Some("esc_cancel_working"),
            Some(GEMINI_VERSION)
        )
    );
    // Copy mode, truncation or an unconfirmed active buffer produce no sample, so no state.
    let bad: [(&str, fn(&mut CapturedScreen<'_>), Rejection); 3] = [
        ("copy mode", |c| c.copy_mode = true, Rejection::CopyMode),
        ("truncated", |c| c.truncated = true, Rejection::Truncated),
        (
            "unconfirmed",
            |c| c.active_buffer = ActiveBuffer::Unconfirmed,
            Rejection::UnconfirmedBuffer,
        ),
    ];
    for (name, tweak, rejection) in bad {
        let mut c = capture(text, t0 + ms(10));
        c.active_buffer = ActiveBuffer::Alt;
        tweak(&mut c);
        match finish(c, t0) {
            SampleOutcome::Rejected(r) => assert_eq!(r, rejection, "{name}"),
            other => panic!("{name}: {other:?}"),
        }
    }
}

#[test]
fn sample_expires_at_six_seconds() {
    let t0 = Instant::now();
    let s = plain("esc to cancel\n", t0); // captured at t0 + 10 ms
    let at = t0 + ms(10);
    let working = want(
        State::Working,
        Some("esc_cancel_working"),
        Some(GEMINI_VERSION),
    );
    let expired = want(State::Unknown, None, Some(GEMINI_VERSION));
    assert_eq!(run("gemini", &s, at + ms(5999)), working);
    assert_eq!(run("gemini", &s, at + ms(6000)), expired);
    assert_eq!(run("gemini", &s, at + Duration::from_secs(600)), expired);
    // A clock that went backwards past the capture is not trusted.
    assert_eq!(run("gemini", &s, t0), expired);
    // A sample from another window incarnation never answers for this one.
    let other = SampleInput {
        sample: Some(&s),
        generation: WindowGeneration(8),
        now: at + ms(1),
    };
    assert_eq!(detect("gemini", other), expired);
}

#[test]
fn every_bundled_manifest_survives_an_empty_screen() {
    // Evaluating each vendored manifest must not panic on region slicing, and an empty screen
    // with every OSC field observed empty is never idle through a fallback.
    let t0 = Instant::now();
    let s = plain("", t0);
    for b in session_provider::manifest::BUNDLED {
        let m = Manifest::parse(b.toml).unwrap();
        let v = m.evaluate("", Some(""), Some(""));
        assert_ne!(
            v.state,
            State::Idle,
            "{} idled on an empty screen: {v:?}",
            b.id
        );
        let _ = run(b.id, &s, t0 + ms(30));
    }
}
