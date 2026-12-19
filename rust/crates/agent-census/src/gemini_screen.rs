//! Gemini's state from its screen (herdr table row 8). Gemini publishes no state of its own, so the
//! one source is the screen of the herdr TUI pane it runs in, judged by the vendored herdr manifest
//! (`session-provider`). Read only, and only on demand: `census_here` (behind `session list --all`)
//! and the send gate (`gate::ready`) are the callers; nothing here runs on a timer.
//!
//! WHAT MAKES A READING TRUSTED. The agent is an interactive Gemini on a herdr TUI host, and the
//! pane found for its terminal device has that agent's pid in its foreground group both before and
//! after the screen was read, with the same kernel start time and terminal at both ends. The reply
//! is not truncated, not scrolled back, within 64 KiB / 200 lines, and fresh (6 s). Anything else is
//! `unknown` with the reason in `detail_code`; there is no retry and nothing is kept.
//!
//! COST. At most one read per window and four windows per census, one second for all of them.
//!
//! THE MANIFEST'S `whole_recent` REGION READS HISTORY TOO: a reply, or a shell result, that quotes
//! "esc to cancel" or "│ Allow execution" would show a resting prompt as working or blocked (recorded
//! in `tests/fixtures/gemini-0.35.3/quote-history` and `shell-box-quote`, the second on a live
//! window). The manifest stays byte for byte as vendored; it is run twice, each time on the lines
//! that can only be that kind of live UI: `working` is believed only from the spinner line (starts
//! with a braille glyph), `blocked` only from lines inside a box (start and end with `│`).
//! Named blind spot, kept on purpose and pinned by a test: a boxed past tool result that quotes
//! "│ Allow execution" or "Apply this change" reads `blocked`, the safe side. A reply that quotes a
//! dialog is not taken for one; a boxed tool result that does is.
//!
//! SENDING NEEDS MORE THAN "NO RULE MATCHED" (`compose`, `gate`): the idle state has to be seen,
//! not inferred from the manifest saying nothing.

pub mod compose;
pub mod gate;
pub mod send;

use crate::catalog::{Kind, Provider};
use crate::proc::Probe;
use crate::{Census, Observation};
use session_provider::{begin_sample, detect, finish_sample, ActiveBuffer, CapturedScreen, Rejection, SampleBudget, SampleInput, SampleOutcome, ScreenSample, State, Verdict, WindowGeneration};
use std::path::Path;
use std::time::{Duration, Instant};
use tally_terminal_host::herdr_tui::{self, Detection};

pub const MAX_WINDOWS: usize = 4;
pub const BUDGET: Duration = Duration::from_secs(1);

/// What one screen read hands back; the real one asks herdr, tests hand in a recording.
pub trait Screens {
    /// `socket` and `hint` come from the agent's own `HERDR_SOCKET_PATH` and `HERDR_PANE_ID`; `tty`
    /// is the terminal device the census found it on.
    fn read(&self, socket: &Path, tty: &str, hint: Option<&str>, deadline: Instant) -> Option<Detection>;
}

pub struct Herdr;

impl Screens for Herdr {
    fn read(&self, socket: &Path, tty: &str, hint: Option<&str>, deadline: Instant) -> Option<Detection> {
        let ours = own_socket(socket);
        let world = &tally_terminal_host::herdr_core::REAL;
        ours.then(|| herdr_tui::read_detection(socket, tty, hint, world, Some(deadline)).ok()).flatten()
    }
}

fn unknown(code: &'static str) -> Observation {
    Observation { detail_code: Some(code), ..Observation::none() }
}

/// The spinner lines and the boxed lines of a screen (see the module note).
fn live_lines(text: &str) -> (String, String) {
    let spinner = |t: &str| t.chars().next().is_some_and(|c| ('\u{2800}'..='\u{28FF}').contains(&c));
    // A bare `❯` row is the manifest's own permission-choice shape (`^\s*❯.*(yes|allow)`); it has no box edge.
    // Only where a live dialog can be (`compose::live_start`): a `❯` line in the history is a quotation.
    let all: Vec<&str> = text.lines().collect();
    let live = compose::live_start(&all);
    let boxed = |i: usize, t: &str| (t.chars().count() >= 2 && t.starts_with('│') && t.ends_with('│')) || (i >= live && t.starts_with('❯'));
    let pick = |keep: &dyn Fn(usize, &str) -> bool| all.iter().enumerate().filter(|(i, l)| keep(*i, l.trim())).map(|(_, l)| format!("{l}\n")).collect();
    (pick(&|_, t| spinner(t)), pick(&boxed))
}

/// What `finish_sample` and `ScreenSample` check; the screen is always the primary buffer, herdr having no alt-screen to name.
fn capture(text: &str, captured_at: Instant, generation: WindowGeneration) -> CapturedScreen<'_> {
    CapturedScreen { text, lines: text.lines().count(), truncated: false, copy_mode: false, active_buffer: ActiveBuffer::Primary, captured_at, generation, osc_title: None, osc_progress: None }
}

/// A screen read that passed every check but the manifest: what `observe_one` and the send gate share.
pub(crate) struct Read {
    pub text: String,
    pub verdict: Verdict,
}

/// Whether `a` is still the process the census found: same start time, still on a terminal, same terminal.
fn still_there(probe: &dyn Probe, a: &crate::Agent) -> bool {
    probe.process(a.pid).filter(|r| r.start_us == a.process_start_us && r.tty_dev.is_some()).and_then(|_| probe.tty_path(a.pid)) == a.terminal
}

/// The herdr socket, the terminal and the pane id the agent was started with.
pub(crate) fn herdr_where(probe: &dyn Probe, a: &crate::Agent) -> Result<(String, String, Option<String>), &'static str> {
    let (Some(tty), true) = (a.terminal.clone(), still_there(probe, a)) else { return Err("terminal_changed") };
    let socket = match probe.env_value(a.pid, "HERDR_SOCKET_PATH") {
        crate::env::Env::Value(s) if s.starts_with('/') => s,
        _ => return Err("no_herdr_socket"),
    };
    let hint = match probe.env_value(a.pid, "HERDR_PANE_ID") {
        crate::env::Env::Value(p) => Some(p),
        _ => None,
    };
    Ok((socket, tty, hint))
}

/// Whether `socket` is a socket this user owns: nothing is read from or typed into anyone else's.
pub(crate) fn own_socket(socket: &Path) -> bool {
    use std::os::unix::fs::{FileTypeExt, MetadataExt};
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    std::fs::metadata(socket).is_ok_and(|m| m.file_type().is_socket() && m.uid() == uid)
}

/// The reading of one Gemini agent's screen, or the `detail_code` of the check it failed. `clock` is
/// asked once at the start, once when the read is back and once for the verdict. The sample's age
/// counts from `started`, before the request went out: a reply that took long to arrive must not
/// make a screen look younger than it is.
pub(crate) fn read_verdict(probe: &dyn Probe, screens: &dyn Screens, clock: &dyn Fn() -> Instant, started: Instant, a: &crate::Agent) -> Result<Read, &'static str> {
    let (socket, tty, hint) = herdr_where(probe, a)?;
    let generation = WindowGeneration(u64::from(a.pid) ^ a.process_start_us as u64);
    let (budget, Some(attempt)) = begin_sample(SampleBudget::default(), generation, started) else { return Err("no_sample") };
    let Some(d) = screens.read(Path::new(&socket), &tty, hint.as_deref(), attempt.deadline) else { return Err("no_screen") };
    let read_at = clock();
    if !d.foreground_before.contains(&a.pid) || !d.foreground_after.contains(&a.pid) {
        return Err("not_foreground");
    }
    if !still_there(probe, a) {
        return Err("terminal_changed");
    }
    if d.truncated || d.scrolled_back {
        return Err("screen_not_trusted");
    }
    let (spinner, boxed) = live_lines(&d.text);
    // The caps are checked on what herdr sent; the cut-down text is what the manifest reads.
    if d.text.len() > session_provider::screen::MAX_SCREEN_BYTES || d.text.lines().count() > session_provider::screen::MAX_SCREEN_LINES {
        return Err("screen_not_trusted");
    }
    let (_, outcome) = finish_sample(budget, attempt, generation, read_at, Some(capture(&spinner, started, generation)));
    let sample = match outcome {
        SampleOutcome::Accepted(s) => s,
        SampleOutcome::Rejected(Rejection::DeadlineExceeded) => return Err("deadline"),
        _ => return Err("screen_not_trusted"),
    };
    let now = clock();
    let working = detect("gemini", SampleInput { sample: Some(&sample), generation, now });
    let blocked = ScreenSample::from_capture(capture(&boxed, started, generation)).ok().map(|s| detect("gemini", SampleInput { sample: Some(&s), generation, now }));
    // `blocked` outranks `working` as it does in the manifest; each only from the lines it is believed on.
    let v = match blocked {
        Some(b) if b.state == State::Blocked => b,
        _ if working.state == State::Working => working,
        _ => Verdict { state: State::Unknown, rule_id: None, ..working },
    };
    if v.state == State::Unknown && v.rule_id.is_none() && now.saturating_duration_since(started) >= session_provider::screen::SAMPLE_TTL {
        return Err("stale");
    }
    Ok(Read { text: d.text, verdict: v })
}

/// The state of one Gemini agent from one read, and whether that same read shows it idle with an empty
/// input box (what a send needs besides the version and a name that is its own).
fn observe_one(probe: &dyn Probe, screens: &dyn Screens, clock: &dyn Fn() -> Instant, started: Instant, a: &crate::Agent) -> (Observation, bool) {
    let read = match read_verdict(probe, screens, clock, started, a) {
        Ok(r) => r,
        Err(code) => return (unknown(code), false),
    };
    let idle_box = !matches!(read.verdict.state, State::Working | State::Blocked) && compose::judge(&read.text) == compose::Compose::Idle;
    let v = read.verdict;
    let state = match v.state {
        State::Working => "working",
        State::Blocked => "blocked",
        State::Idle => "idle",
        State::Unknown => "unknown",
    };
    let observation = Observation {
        state,
        source: "screen_manifest",
        detail_code: v.rule_id.is_none().then_some("no_rule_matched"),
        stale: false,
        background: false,
        rule_id: v.rule_id,
        rule_version: v.manifest_version,
    };
    (observation, idle_box)
}

/// `<checkout>/gemini`, the name `session list --all` shows (and `send gemini --target` takes).
fn gemini_name(a: &crate::Agent) -> String {
    let checkout = a.directory.as_deref().and_then(|d| d.trim_end_matches('/').rsplit('/').next()).filter(|s| !s.is_empty()).unwrap_or("?");
    format!("{checkout}/gemini")
}

/// Reads the screens of the Geminis a herdr TUI pane holds and puts what they show on their rows.
/// A row the same read shows idle with an empty box, on a version with a recording, whose name no other
/// Gemini shares, stops saying `not_tally_held`: it can be sent to. Everything else keeps what it had.
pub fn observe_with(census: &mut Census, probe: &dyn Probe, screens: &dyn Screens, installed: &dyn gate::Installed, clock: &dyn Fn() -> Instant) {
    let started = clock();
    let names: Vec<String> = census.agents.iter().filter(|a| a.provider == Provider::Gemini && a.launcher.name() != "tally").map(gemini_name).collect();
    let rows = census.agents.iter_mut().filter(|a| a.provider == Provider::Gemini && a.kind == Kind::Interactive && a.terminal_host == "herdr_tui");
    for a in rows.take(MAX_WINDOWS) {
        let (observation, idle_box) = observe_one(probe, screens, clock, started, a);
        a.observation = observation;
        let alone = names.iter().filter(|n| **n == gemini_name(a)).count() == 1;
        if idle_box && alone && a.launcher.name() != "tally" && gate::version_supported(probe, installed, a) {
            a.send_refusal = None;
        }
    }
}

pub fn observe(census: &mut Census, probe: &dyn Probe, screens: &dyn Screens, clock: &dyn Fn() -> Instant) {
    observe_with(census, probe, screens, &gate::OnDisk, clock);
}
