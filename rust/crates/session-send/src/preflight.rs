//! The refusals a line meets before anything is queued. Swift collects the facts (the text, the
//! session key, the state dir) and the order the CLI asks in; the judgement and the sentence are here.

use crate::monitoring::Monitor;
use crate::result::{ErrorKind, Refusal};

const CODEX_EMPTY_OR_COMMAND: &str = "Codex direct send requires a nonempty prompt, not a slash command, shell command, or an empty Return. Use the native Codex session for those actions.";
const CODEX_CONTROL: &str = "Codex direct prompts cannot contain terminal control characters. Nothing was typed.";
const CODEX_CLEAR_UNAVAILABLE: &str = "This Codex window cannot be cleared from here: a clear reopens it as a fresh Codex window, which needs this Tally's own binary, an account Codex can launch on, and a supervisor that carries the reopen. Nothing was queued.";

/// A line longer than `max_bytes` of UTF-8, as a sentence. Named in bytes, because a caller looking at 60
/// characters of Chinese has no way to guess why 200 was exceeded. The caller picks the kind and exit code
/// (`type` ends 3, a `--wait` that never queued ends 2).
pub fn length_problem(text: &str, max_bytes: usize) -> Option<String> {
    let bytes = text.len();
    (bytes > max_bytes).then(|| {
        format!(
            "that is {bytes} bytes of UTF-8 and the limit is {max_bytes}; nothing was queued. This sends short lines - a slash command, an answer to a prompt - and anything longer belongs in the conversation itself"
        )
    })
}

/// The scalars `trimmingCharacters(in: .whitespacesAndNewlines)` strips: Unicode White_Space plus U+200B
/// (measured against Foundation over every scalar; tests/preflight.rs holds the table).
pub(crate) fn foundation_blank(c: char) -> bool {
    c.is_whitespace() || c == '\u{200B}'
}

/// What a Codex composer cannot be given: nothing, a slash command, a shell command, or terminal
/// control characters (tab and newline are fine).
pub fn codex_prompt_problem(text: &str) -> Option<&'static str> {
    let trimmed = text.trim_matches(foundation_blank);
    if trimmed.is_empty() || trimmed.starts_with('/') || trimmed.starts_with('!') {
        return Some(CODEX_EMPTY_OR_COMMAND);
    }
    if text.chars().any(|c| (c as u32) < 32 && c != '\n' && c != '\t' || c as u32 == 127) {
        return Some(CODEX_CONTROL);
    }
    None
}

/// What the session itself can take, asked once the window is chosen and the provider matched: first
/// whether it accepts direct input at all (`Monitor::send_refusal`), then, for a marked (Codex) session,
/// whether a clear is one it can do (`supported_actions` lists `clear`, so a clear that is queued is a
/// clear that can land) or, for any other line, whether the prompt is one a Codex composer can be typed.
/// `codex_clears` is `Monitor::supported_actions`' own question, asked only for a marked clear.
pub fn line_admission(monitor: &Monitor, pid: &str, text: &str, is_clear: bool, codex_clears: &dyn Fn() -> bool) -> Result<(), Refusal> {
    if let Some(refusal) = monitor.send_refusal(pid) {
        return Err(refusal);
    }
    if monitor.is_marked(pid) {
        if is_clear {
            if !monitor.supported_actions(pid, codex_clears).contains(&"clear") {
                return Err(Refusal::new(ErrorKind::TargetUnavailable, 3, CODEX_CLEAR_UNAVAILABLE));
            }
        } else if let Some(problem) = codex_prompt_problem(text) {
            return Err(Refusal::new(ErrorKind::TargetUnavailable, 3, problem));
        }
    }
    Ok(())
}

// ---- The first prompt of a fresh Codex window ----

const FIRST_PROMPT_ONE_LINE: &str = "The first prompt of a new Codex window must be one line. Nothing was queued.";

const FIRST_PROMPT_LIST_NUMBER: &str = "The first prompt of a new Codex window cannot start with a list number such as \"1.\", because Codex draws it like a menu row. Start it with a word. Nothing was queued.";

/// What a line sent with an explicit `--target` is, to a Codex window that has no conversation yet.
#[derive(Debug)]
pub enum FirstPrompt {
    /// Not a first prompt: the ordinary admission (`line_admission`) answers.
    Not,
    /// The window's supervisor says its composer is open to one first prompt, and the line is one it can take.
    Admit,
    Refused(Refusal),
}

/// Whether a line is the first prompt of a window that cannot yet take a direct line. Only an explicit target
/// qualifies (`--project`, `--session` and the caller's own window never do), the window must be unbound and
/// say it is ready, and the line must be one nonempty line a Codex composer can be given.
pub fn first_prompt_admission(monitor: &Monitor, pid: &str, text: &str, explicit_target: bool) -> FirstPrompt {
    if !explicit_target || !monitor.is_marked(pid) || monitor.supports_direct_send(pid) || !monitor.first_prompt_ready(pid) {
        return FirstPrompt::Not;
    }
    if text.contains('\n') {
        return FirstPrompt::Refused(Refusal::new(ErrorKind::TargetUnavailable, 3, FIRST_PROMPT_ONE_LINE));
    }
    if let Some(problem) = codex_prompt_problem(text) {
        return FirstPrompt::Refused(Refusal::new(ErrorKind::TargetUnavailable, 3, problem));
    }
    // A leading list number is drawn in the composer exactly like a menu row, so the two cannot be told apart on screen; only the start is checked, since a draft later in the line can only make the screen look more like a menu, which stops the Return.
    let line = text.trim();
    let rest = line.trim_start_matches(char::is_numeric);
    if rest.len() < line.len() && rest.starts_with('.') {
        return FirstPrompt::Refused(Refusal::new(ErrorKind::TargetUnavailable, 3, FIRST_PROMPT_LIST_NUMBER));
    }
    FirstPrompt::Admit
}

/// A launch that opens a new, empty conversation: no `resume`, `fork` or other positional word (an initial
/// prompt), no image or remote option, and nothing the argument reader does not carry.
pub fn first_prompt_launch(args: &[String]) -> bool {
    use claude_state::codex::launch_args::{parse, Profile};
    let p = parse(args);
    p.positionals.is_empty() && !p.delimited && !p.unknown_option && !p.image_or_remote && p.profile != Profile::Invalid
}

/// What the supervisor reads off one window at one instant. Every field must be positive evidence: an
/// unknown is a no.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FirstPromptFacts {
    /// `first_prompt_launch` of the argument vector the child was started with.
    pub launch_fresh: bool,
    /// The window's card reads idle-ready.
    pub idle_ready: bool,
    /// Codex's first idle report of a launch that never started a turn, and no dialog open.
    pub fresh_idle: bool,
    /// The child's output stops at a control-sequence boundary, so no report is half read.
    pub osc_at_boundary: bool,
    /// The composer placeholder is on screen (the startup screen reached its prompt, and is not unreliable).
    pub composer_drawn: bool,
    /// A keyboard edit was ever seen at the window's terminal.
    pub human_input_seen: bool,
    /// A half-read input sequence is held.
    pub input_pending: bool,
    /// A byte is waiting on the outer terminal.
    pub outer_input_waiting: bool,
    /// The relay is open and the child has turned bracketed paste on.
    pub can_send: bool,
    /// This exact child, by pid and start time, still owns the relay's terminal as its foreground process group.
    pub terminal_owned: bool,
    /// No conversation binding exists for the window.
    pub unbound: bool,
    /// The window is about to be replaced (a hand-off, a reopen, an image update).
    pub relaunch_planned: bool,
    /// A byte of a first prompt was already written in this launch.
    pub spent: bool,
    /// The screen shows a title (a recognised menu or a numbered row). A first prompt never starts with a list number
    /// (`first_prompt_admission`), so any title is a menu. Asked on the Return too: a menu can open after the paste.
    pub picker_up: bool,
}

/// Whether the composer is open to one first prompt. `returning` is the look just before the Return: the
/// pasted text has changed what the screen shows, so the placeholder and the idle card are no longer asked,
/// and everything that would make the Return somebody else's still is.
pub fn first_prompt_open(f: &FirstPromptFacts, returning: bool) -> bool {
    f.launch_fresh
        && f.fresh_idle
        && f.osc_at_boundary
        && !f.human_input_seen
        && !f.input_pending
        && !f.outer_input_waiting
        && f.can_send
        && f.terminal_owned
        && f.unbound
        && !f.relaunch_planned
        && !f.spent
        && !f.picker_up
        && (returning || (f.idle_ready && f.composer_drawn))
}

// ---- One send at a time at one address ----

/// Whether a request stamped `epoch_ms` is past `ttl` seconds at `now` (seconds since 1970). Exactly `ttl`
/// old is still live, so a caller who wrote one at the limit is not refused by a rounding. Float arithmetic
/// on purpose: the supervisor's own expiry asks the same question and the two must never disagree.
pub fn expired(epoch_ms: i64, now: f64, ttl: f64) -> bool {
    now - epoch_ms as f64 / 1000.0 > ttl
}

/// How long an answer is somebody's to collect: what its caller said it would wait, and the longest wait
/// anybody makes when it said nothing.
pub fn answer_life(wait_seconds: Option<i64>, default_wait: f64) -> f64 {
    wait_seconds.map_or(default_wait, |w| w as f64)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Occupant {
    /// A line still on its way: written, and not served yet.
    Request,
    /// A line already served, whose answer the caller that asked for it has not read yet.
    Answer,
}

/// What is at a session's input address, when something is. A request outranks an answer; each half has
/// its own clock: a request is live for `queued_life` (how long the supervisor will still act on it), an
/// answer for as long as its caller said it would wait.
pub fn occupant(
    request_epoch_ms: Option<i64>,
    answer: Option<(i64, Option<i64>)>,
    now: f64,
    queued_life: f64,
    default_answer_wait: f64,
) -> Option<Occupant> {
    if request_epoch_ms.is_some_and(|e| !expired(e, now, queued_life)) {
        return Some(Occupant::Request);
    }
    let (epoch, wait) = answer?;
    (!expired(epoch, now, answer_life(wait, default_answer_wait))).then_some(Occupant::Answer)
}

/// What the second caller is told: refused rather than written over, and not queued. Two wordings,
/// because a pending request will be served or expire while an uncollected answer is somebody's delivery
/// report for text already in the session. `epoch_ms` and `life` are the occupant's own stamp and clock.
pub fn busy_refusal(occupant: Occupant, session_key: &str, epoch_ms: i64, life: f64, outcome: &str, now: f64) -> Refusal {
    // Clamped, because the stamp comes out of a file any process of this user can write: a poisoned stamp
    // must print a number so wrong it reads as the diagnosis, not trap (`as` saturates, NaN `max` is 0).
    let left = (epoch_ms as f64 / 1000.0 + life - now).max(0.0) as i64;
    let message = match occupant {
        Occupant::Request => format!(
            "session {session_key} already has a line waiting to be typed into it, so nothing was queued for this one: a second request at that address would replace the first, and the line somebody queued would be dropped with nothing anywhere recording it. That one is typed at the first moment that session is out of its own turn, or dropped in {left}s if no such moment arrives; ask again after either"
        ),
        Occupant::Answer => format!(
            "session {session_key} was sent a line already and the answer to it ({outcome}) has not been collected yet, so nothing was queued for this one: that answer is what the caller before you is still polling for, and taking it away would tell them nobody answered for text that was in fact typed. It goes away when they read it, or in {left}s if they are gone"
        ),
    };
    Refusal::new(ErrorKind::TargetBusy, 3, message)
}

// ---- `--wait` ----

/// What a `--wait` send has when it starts. Swift reads the intent and the environment; the order the
/// refusals are asked in, and every sentence, are here.
pub struct WaitFacts<'a> {
    pub has_seconds: bool,
    pub has_pin: bool,
    pub has_window: bool,
    pub text: &'a str,
    pub max_bytes: usize,
    /// This process descends from the very window it would wait on.
    pub inside_waited_window: bool,
    pub address: &'a str,
}

/// Refusals ahead of the wait slot, all `usage` (exit 2): the wait needs a window that can check which
/// window it is, the line must fit, and the turn running this command cannot be the turn it waits for.
pub fn wait_preflight(f: &WaitFacts) -> Result<(), Refusal> {
    let usage = |m: String| Refusal::new(ErrorKind::Usage, 2, m);
    if !(f.has_seconds && f.has_pin && f.has_window) {
        return Err(usage("--wait follows one window's own record, so it needs --target <address> or --project <dir> naming a window that can check which window it is; nothing was queued".into()));
    }
    if let Some(problem) = length_problem(f.text, f.max_bytes) {
        return Err(usage(problem));
    }
    if f.inside_waited_window {
        return Err(usage(format!(
            "waiting from inside window {}, the turn being waited for, would hold that turn open and never end; run it from another window or drop --wait. Nothing was queued.",
            f.address
        )));
    }
    Ok(())
}

/// Why the wait slot of a window could not be taken: another wait holds it, or the lock file cannot be opened.
pub fn wait_slot_refusal(busy: bool, address: &str) -> Refusal {
    if busy {
        Refusal::new(ErrorKind::TargetBusy, 3, format!("another --wait is already in flight at {address}; two waits for one window could not tell their turns apart, so nothing was queued for this one"))
    } else {
        Refusal::new(ErrorKind::TargetUnavailable, 3, format!("cannot take the wait slot of {address}, so nothing was queued"))
    }
}

// ---- What the supervisor's build can honour ----

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Gate {
    /// A `--composer-only` line: an older supervisor would type it into an open dialog.
    ComposerOnly,
    /// A `tally session model` pick: an older supervisor would only open the menu.
    ModelPick,
    /// A `tally session clear` that must reopen the window as another provider: an older one only types /clear.
    ClearReopen,
}

/// Why a line cannot be queued for a supervisor of this build, or None when it can. `at_least` is whether the
/// supervisor's version is `since` or later (false when it reports no version, which is refused: the one
/// supervisor that would mis-serve the line is an old one, and "unknown" includes it). The numeric version
/// comparison stays with the caller (Foundation's `.numeric` also folds non-ASCII digits and canonically
/// equivalent text, which a copy here would not match); the verdict and the sentence are here. `reopen_target`
/// is read only for an old supervisor (reading it loads the snapshot) and is required for `ClearReopen`.
pub fn version_refusal(gate: Gate, since: &str, version: Option<&str>, at_least: bool, reopen_target: Option<&str>) -> Option<String> {
    if at_least && version.is_some() {
        return None;
    }
    let running = version.map_or("does not report its version".to_string(), |v| format!("runs {v}"));
    match gate {
        Gate::ComposerOnly => Some(format!("this session's supervisor {running} and cannot honour --composer-only (it arrived in {since}), so it would type the line into an open dialog; nothing was queued. Restart that session once (exit, then launch it again with `tally claude`) and it can be sent to from then on")),
        Gate::ModelPick => Some(format!("this session's supervisor {running} and cannot pick a model for one window (that arrived in {since}); it would only open the menu, so nothing was queued. Restart that session once (exit, then launch it again with `tally claude`)")),
        Gate::ClearReopen => reopen_target.map(|target| format!("this session's supervisor {running} and will not reopen this window as {target}, this project's default provider (that arrived in {since}); it would only type /clear, so nothing was queued. Run `tally reload --self` first (the supervisor swaps in the installed build once this turn ends), then run `tally session clear` again")),
    }
}

// ---- What the supervisor's build means for this line (the verdict is Swift's `supervisionStatus`) ----

/// What `requestHonourability` made of the supervisor's version stamp: read by the supervisor itself,
/// read only after it replaces itself, or never read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Honourability {
    Honoured,
    AfterSelfUpdate,
    TooOld,
}

/// A supervisor with no version stamp predates `tally session send` and would never read the request.
pub fn honourability_refusal(h: Honourability) -> Option<Refusal> {
    (h == Honourability::TooOld).then(|| {
        Refusal::new(
            ErrorKind::TargetUnavailable,
            3,
            "this session's supervisor predates `tally session send` and would never read the request, so nothing was queued. Restart this session once (exit, then launch again with `tally claude`) and it can be typed into from then on.",
        )
    })
}

/// What a line queued for a supervisor from another build is told, after it was queued. `queued_life` is
/// how long this build holds a queued line, in seconds.
pub fn skew_note(h: Honourability, queued_life: u32) -> Option<String> {
    (h == Honourability::AfterSelfUpdate).then(|| {
        format!(
            "this session runs a supervisor from another build: it replaces itself with the installed one at the next idle moment, and until then this line is served on that build's terms rather than these. A supervisor from before 0.58.0 holds a queued line for 120s instead of {queued_life}s and refuses it when they run out, whatever this command printed"
        )
    })
}

/// Why a model pick cannot be queued for the session at `session_key`: the model axis is Claude's only, and
/// the supervisor must be a build that drives the menu (`at_least` is the caller's numeric comparison with `since`).
pub fn model_queue_refusal(provider: &str, session_key: &str, since: &str, version: Option<&str>, at_least: bool) -> Option<String> {
    if provider != "claude" {
        return Some(format!("a model pick is Claude-only; session {session_key} is not a Claude session. Nothing was queued."));
    }
    version_refusal(Gate::ModelPick, since, version, at_least, None)
}

/// Why a model pick is refused because the window runs outside tmux. `in_tmux` is None when the launch record
/// cannot say, which is no refusal (the supervisor then decides); a herdr terminal is not tmux and is not refused.
pub fn model_no_tmux_refusal(session_key: &str, provider: &str, in_tmux: Option<bool>, herdr_terminal: &str) -> Option<String> {
    (provider == "claude" && in_tmux == Some(false) && herdr_terminal.is_empty()).then(|| {
        format!("session {session_key} runs outside tmux, so its /model menu cannot be read or driven. Nothing was queued.")
    })
}
