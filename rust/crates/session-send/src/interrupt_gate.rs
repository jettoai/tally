//! The order in which a supervisor's gates refuse an interrupt, the refusal codes, and what the result
//! of the key press means. The supervisor (Swift) only reads the one fact `next` asks for, presses the
//! one Esc and writes the answer; it decides nothing. A fact is read when its gate is reached, so a
//! refusal earlier in the order never pays for a later reading.
//!
//! `prepare` (the transcript's verdict on which turn to stop) is one of the gates and lives here too.

use claude_state::codex::interrupt as codex_ix;
use crate::registry;
use claude_state::interrupt::{active_turn, Active};
use std::path::Path;

/// The supervisor's last look before the byte: which turn to stop, or why nothing is written.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Prepared {
    Go { turn_id: String, cursor: u64 },
    Refuse { state: &'static str, reason: &'static str, turn_id: Option<String> },
}

/// `record` is the window's transcript as it is now, `expect` the `--expect-turn` the caller named.
pub fn prepare(record: &[u8], expect: Option<&str>) -> Prepared {
    decide(active_turn(record), expect)
}

/// `prepare` for a Codex window: `record` is its rollout, `thread` the conversation it is pinned to.
pub fn prepare_codex(record: &[u8], expect: Option<&str>, thread: &str) -> Prepared {
    decide(codex_ix::active_turn(record, thread), expect)
}

fn decide(active: Active, expect: Option<&str>) -> Prepared {
    match active {
        Active::Running { turn_id, cursor } => match expect {
            Some(e) if e != turn_id => Prepared::Refuse { state: "stale_target", reason: "expect_turn_mismatch", turn_id: Some(turn_id) },
            _ => Prepared::Go { turn_id, cursor: cursor as u64 },
        },
        Active::Idle if expect.is_some() => Prepared::Refuse { state: "stale_target", reason: "expect_turn_not_running", turn_id: None },
        Active::Idle => Prepared::Refuse { state: "not_running", reason: "no_open_turn", turn_id: None },
        Active::Unknown(reason) => Prepared::Refuse { state: "unsupported_state", reason, turn_id: None },
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Provider {
    Claude,
    Codex,
}

/// One thing only the supervisor can read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Fact {
    WindowMoved,
    Relaunch,
    Dialog,
    Draft,
    /// Claude: the composer is not idle. Codex: input is pending.
    Typing,
    LastInput,
    Terminal,
    Prepared,
    Working,
    Version,
    Keymap,
}

/// The last keyboard reading, in seconds since the epoch; `at` is None when there is no reading at all.
#[derive(Clone, Copy, Debug)]
pub struct Input {
    pub at: Option<f64>,
    pub now: f64,
}

/// What the request names and the supervisor already holds (first block), then what `next` asked for.
#[derive(Clone, Default, Debug)]
pub struct Facts {
    pub pin_supervisor: u32,
    pub supervisor_key: String,
    pub pin_provider: String,
    pub pin_conversation: Option<String>,
    /// The transcript path and the conversation it reports (Claude), or the rollout and the thread (Codex).
    pub record_path: Option<String>,
    pub record_id: Option<String>,
    pub window_moved: Option<bool>,
    pub relaunch: Option<bool>,
    pub dialog: Option<bool>,
    pub draft: Option<bool>,
    pub typing: Option<bool>,
    pub last_input: Option<Input>,
    pub terminal_ready: Option<bool>,
    pub prepared: Option<Look>,
    pub working: Option<bool>,
    pub version_ok: Option<bool>,
    pub keymap_custom: Option<bool>,
}

/// `Prepared` as the supervisor carries it.
#[derive(Clone, Debug)]
pub struct Look {
    pub go: bool,
    pub turn_id: Option<String>,
    pub state: String,
    pub reason: String,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Step {
    Need(Fact),
    Refuse { state: String, reason: String, turn_id: Option<String> },
    Go { turn_id: String },
}

#[derive(Clone, Copy)]
enum Gate {
    Supervisor,
    OtherProvider,
    Moved,
    Changing,
    Record,
    Dialog,
    Terminal,
    Draft,
    Keyboard,
    Prepare,
    Working,
    Version,
    Keymap,
}

use Gate::*;
const CLAUDE: &[Gate] = &[Supervisor, Moved, Changing, Dialog, Draft, Keyboard, Record, Prepare, Working];
const CODEX: &[Gate] = &[Supervisor, OtherProvider, Moved, Changing, Record, Dialog, Terminal, Draft, Keyboard, Prepare, Working, Version, Keymap];
/// How long the keyboard must have been still before a key is pressed for somebody else.
const QUIET_SECS: f64 = 2.0;

/// The next thing to do: read a fact, refuse with a code, or go on to the write.
pub fn next(p: Provider, f: &Facts) -> Step {
    let turn = f.prepared.as_ref().and_then(|l| l.turn_id.clone());
    let no = |state: &str, reason: &str| Step::Refuse { state: state.into(), reason: reason.into(), turn_id: turn.clone() };
    // A fact still unread asks for it; one that reads `bad` refuses.
    let ask = |v: Option<bool>, fact, bad, state: &str, reason: &str| match v {
        None => Some(Step::Need(fact)),
        Some(x) if x == bad => Some(no(state, reason)),
        Some(_) => None,
    };
    for g in if p == Provider::Claude { CLAUDE } else { CODEX } {
        let stop = match g {
            Supervisor if f.pin_supervisor.to_string() != f.supervisor_key => Some(no("stale_target", "other_supervisor")),
            OtherProvider if f.pin_provider != "codex" => Some(no("stale_target", "other_provider")),
            Moved => ask(f.window_moved, Fact::WindowMoved, true, "stale_target", "window_changed"),
            Changing => ask(f.relaunch, Fact::Relaunch, true, "unsupported_state", "window_changing"),
            Dialog => ask(f.dialog, Fact::Dialog, true, "unsupported_state", "dialog_open"),
            Terminal => ask(f.terminal_ready, Fact::Terminal, false, "unsupported_state", "terminal_unavailable"),
            Draft => ask(f.draft, Fact::Draft, true, "unsupported_state", "draft_suspected"),
            Working => ask(f.working, Fact::Working, false, "unsupported_state", "window_not_working"),
            Version => ask(f.version_ok, Fact::Version, false, "unsupported_state", "codex_version_unverified"),
            Keymap => ask(f.keymap_custom, Fact::Keymap, true, "unsupported_state", "codex_keymap_customized"),
            Keyboard => match (f.typing, f.last_input) {
                (None, _) => Some(Step::Need(Fact::Typing)),
                (Some(false), None) => Some(Step::Need(Fact::LastInput)),
                (Some(false), Some(i)) if i.at.is_some_and(|t| i.now - t >= QUIET_SECS) => None,
                _ => Some(no("unsupported_state", "keyboard_active")),
            },
            Record if !record_known(p, f) => Some(no("unsupported_state", "record_unknown")),
            Prepare => match &f.prepared {
                None => Some(Step::Need(Fact::Prepared)),
                Some(l) if l.go && l.turn_id.is_some() => None,
                Some(l) => Some(Step::Refuse { state: l.state.clone(), reason: l.reason.clone(), turn_id: l.turn_id.clone() }),
            },
            _ => None,
        };
        if let Some(step) = stop {
            return step;
        }
    }
    Step::Go { turn_id: turn.unwrap_or_default() }
}

/// The record the window reports, and only while it is the conversation the pin names (a Claude
/// transcript must also be named after its own session).
fn record_known(p: Provider, f: &Facts) -> bool {
    let (Some(path), Some(id)) = (&f.record_path, &f.record_id) else { return false };
    let named = f.pin_conversation.as_ref().is_none_or(|c| c == id);
    named && (p == Provider::Codex || Path::new(path).file_stem().is_some_and(|s| s == id.as_str()))
}

/// How the one key press ended.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Pressed {
    Done,
    Expired,
    Stale,
    Failed,
}

/// What to answer after the press: None is a send, Some is the refusal (state, reason). `pin_refused`:
/// the permit's own look at the pin said the window moved (Codex tells that from a terminal it cannot write to).
pub fn after_press(p: Provider, pressed: Pressed, pin_refused: bool) -> Option<(&'static str, &'static str)> {
    match pressed {
        Pressed::Done => None,
        Pressed::Expired => Some(("unsupported_state", "dispatch_expired")),
        Pressed::Stale if p == Provider::Claude || pin_refused => Some(("stale_target", "window_changed")),
        Pressed::Stale | Pressed::Failed => Some(("unsupported_state", "terminal_write_failed")),
    }
}

/// `begin_write` refused: only an expired request is answered, a withdrawn one is owed nothing.
pub fn after_begin_refusal(refusal: &str) -> Option<(&'static str, &'static str)> {
    (refusal == "expired").then_some(("unsupported_state", "dispatch_expired"))
}

/// Whether the CLI may publish an interrupt request for this window at all, or the refusal (state, reason)
/// that says nothing was written. The provider is asked first: a provider no supervisor presses a key
/// for is refused whatever its supervisor claims, and its supervisor is never read.
pub fn request_support(provider: &str, state_dir: &Path, supervisor_pid: u32, supervisor_start: &str) -> Option<(&'static str, &'static str)> {
    if !matches!(provider, "claude" | "codex") {
        return Some(("unsupported_state", "provider_not_supported_yet"));
    }
    (!registry::serves_interrupt(state_dir, supervisor_pid, supervisor_start)).then_some(("unsupported_state", "supervisor_predates_interrupt"))
}
