//! UniFFI surface of the per-window Claude state judge (rust/crates/claude-state). One `ClaudeWindow`
//! per supervised window keeps the generation tracker and the background roster; the supervisor hands
//! it each tick's readings and reads one verdict back. Nothing here decides anything.
use claude_state as cs;
use std::sync::{Arc, Mutex, PoisonError};

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiCard {
    Permission,
    Question,
    LoginFailed,
    RunningWithBackground,
    Running,
    IdleReady,
    Unknown,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiForeground {
    Running,
    Idle,
    Unknown,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiBackground {
    Absent,
    Present,
    Unknown,
}

// One mapping per enum, shared with the Codex judge's surface (uniffi_codexstate.rs).
impl From<cs::Card> for FfiCard {
    fn from(card: cs::Card) -> Self {
        match card {
            cs::Card::Permission => FfiCard::Permission,
            cs::Card::Question => FfiCard::Question,
            cs::Card::LoginFailed => FfiCard::LoginFailed,
            cs::Card::RunningWithBackground => FfiCard::RunningWithBackground,
            cs::Card::Running => FfiCard::Running,
            cs::Card::IdleReady => FfiCard::IdleReady,
            cs::Card::Unknown => FfiCard::Unknown,
        }
    }
}

impl From<cs::Foreground> for FfiForeground {
    fn from(foreground: cs::Foreground) -> Self {
        match foreground {
            cs::Foreground::Running => FfiForeground::Running,
            cs::Foreground::Idle => FfiForeground::Idle,
            cs::Foreground::Unknown => FfiForeground::Unknown,
        }
    }
}

impl From<cs::Background> for FfiBackground {
    fn from(background: cs::Background) -> Self {
        match background {
            cs::Background::None => FfiBackground::Absent,
            cs::Background::Present => FfiBackground::Present,
            cs::Background::Unknown => FfiBackground::Unknown,
        }
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiFrame {
    Permission,
    Question,
    LocalMenu,
    Unknown,
}

#[derive(uniffi::Record)]
pub struct FfiRegistry {
    pub pid: u32,
    pub status: String,
    pub status_updated_at: Option<f64>,
    pub waiting_for: Option<String>,
    pub version: Option<String>,
}

#[derive(uniffi::Record)]
pub struct FfiNotice {
    pub kind: String,
    pub at: f64,
}

/// One tick's readings. Times are epoch seconds. `hook_lines` are the new lines of the window's hook
/// log (`{"at":..,"payload":{..}}`), `transcript_lines` the new transcript lines, both in file order.
#[derive(uniffi::Record)]
pub struct FfiWindowInput {
    pub child_pid: u32,
    pub proc_start: Option<String>,
    pub conversation_id: Option<String>,
    pub config_home: String,
    pub now: f64,
    pub registry: Option<FfiRegistry>,
    pub notice: Option<FfiNotice>,
    pub login_first_failed_at: Option<f64>,
    pub login_last_failed_at: Option<f64>,
    pub open_question_since: Option<f64>,
    pub hook_lines: Vec<String>,
    pub transcript_lines: Vec<String>,
    /// New lines of the subagents' own transcripts, each with the agent its file name names.
    #[uniffi(default = [])]
    pub subagent_lines: Vec<crate::uniffi_claudestate_tasks::FfiAuthoredLine>,
    /// Every new line of the transcript file the watcher follows (`transcript_file`). They count for
    /// ended turns only when `transcript_report` (the text of the status line's `.transcript` report)
    /// names this conversation, this child pid and this child's start, and the file is that
    /// conversation's own; a file the watcher merely guessed at never counts.
    pub turn_lines: Vec<String>,
    pub transcript_report: Option<String>,
    pub transcript_file: Option<String>,
}

/// The `.transcript` report is `<conversation id>\n<child pid>\n<child start>\n[<path>]` (TallyCLI/TranscriptIdentity.swift).
fn report_pairs(report: &str, conversation: &str, child_pid: u32, start: &str, file: &str) -> bool {
    let mut l = report.lines().map(str::trim);
    l.next() == Some(conversation)
        && l.next().and_then(|p| p.parse::<u32>().ok()) == Some(child_pid)
        && l.next() == Some(start)
        && is_file_of(conversation, file)
        && same_file(l.next().unwrap_or(""), file)
}

/// A conversation's own transcript is named `<conversation id>.jsonl`.
fn is_file_of(conversation: &str, file: &str) -> bool {
    std::path::Path::new(file).file_stem().and_then(|s| s.to_str()) == Some(conversation)
}

/// The report's fourth line (the file the status line drew from) against the file being read. A report
/// without it pairs; two spellings of one file (a symlinked directory) must resolve to the same file, and a
/// path that cannot be resolved is not the file being read.
fn same_file(reported: &str, file: &str) -> bool {
    reported.is_empty()
        || reported == file
        || matches!((std::fs::canonicalize(reported), std::fs::canonicalize(file)), (Ok(a), Ok(b)) if a == b)
}

/// One root turn that ended; the same four facts `claude_state::NativeTurnEnd` carries.
#[derive(uniffi::Record, Clone)]
pub struct FfiTurnEnd {
    pub conversation_id: String,
    pub turn_id: String,
    pub at: String,
    pub outcome: String,
}

#[derive(uniffi::Record)]
pub struct FfiWindowSnapshot {
    pub revision: u64,
    pub window_generation: u64,
    pub conversation_generation: u64,
    pub card: FfiCard,
    pub foreground: FfiForeground,
    pub background: FfiBackground,
    pub background_count: Option<u32>,
    pub frame: Option<FfiFrame>,
    pub intervention_confirmed: bool,
    /// When the standing intervention began, by its own source's clock.
    pub intervention_since: Option<f64>,
    pub login_failed: bool,
    pub waiting_on_person: bool,
    pub dialog_possible: bool,
    pub reason_code: String,
    /// Root turns that ended in this tick's `turn_lines`, each reported once.
    pub turn_ends: Vec<FfiTurnEnd>,
}

/// Records the ended turns in the window's ledger (`session-send::progress`); false when they could
/// not be written, in which case the caller offers them again.
#[uniffi::export]
pub fn claude_turn_progress_commit(state_dir: String, supervisor_pid: u32, supervisor_start: String, ends: Vec<FfiTurnEnd>) -> bool {
    let ends: Vec<cs::NativeTurnEnd> = ends
        .into_iter()
        .map(|e| cs::NativeTurnEnd { conversation_id: e.conversation_id, turn_id: e.turn_id, at: e.at, outcome: e.outcome })
        .collect();
    tally_session_send::progress::commit(std::path::Path::new(&state_dir), supervisor_pid, &supervisor_start, &ends).is_ok()
}

fn event_at(e: &cs::Event) -> f64 {
    match e {
        cs::Event::Start { at, .. } | cs::Event::End { at, .. } | cs::Event::Census { at, .. } => *at,
    }
}

#[derive(Default)]
pub(crate) struct Inner {
    tracker: cs::Tracker,
    roster: cs::Roster,
    turns: cs::ClaudeTurnStream,
    /// Turns the stream has seen end that no status-line report has claimed yet; a report can arrive after the
    /// lines that ended the turn were read, and the lines are never offered twice.
    held: Vec<cs::NativeTurnEnd>,
    /// The (conversation generation, file) `turns` and `held` were built from; any other source starts them over.
    turn_source: Option<(u64, String)>,
    /// The newest verdict and the clock it was read on; idle sleep reads the window's facts from it.
    pub(crate) last: Option<(cs::Snapshot, f64)>,
}

#[derive(uniffi::Object, Default)]
pub struct ClaudeWindow {
    pub(crate) inner: Mutex<Inner>,
}

/// One hook log line, `{"at":..,"payload":{..},"child_pid":..,"child_start":".."}`. The two stamp
/// fields say which child process wrote the event; a line without them cannot be attributed.
struct HookLine {
    at: f64,
    payload: serde_json::Value,
    child_pid: Option<u64>,
    child_start: Option<String>,
}

fn parse_hook_line(line: &str) -> Option<HookLine> {
    let v: serde_json::Value = serde_json::from_str(line).ok()?;
    Some(HookLine {
        at: v.get("at")?.as_f64()?,
        payload: v.get("payload")?.clone(),
        child_pid: v.get("child_pid").and_then(|p| p.as_u64()),
        child_start: v.get("child_start").and_then(|p| p.as_str()).map(str::to_string),
    })
}

#[uniffi::export]
impl ClaudeWindow {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub fn observe(&self, input: FfiWindowInput) -> FfiWindowSnapshot {
        let mut inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let stamp = cs::Stamp {
            child_pid: input.child_pid,
            proc_start: input.proc_start.clone(),
            conversation_id: input.conversation_id,
        };
        let generation = inner.tracker.generations_for(&stamp).1;
        // Hook lines and transcript lines are ONE stream to the roster: it applies events in arrival
        // order, so they are merged by their own timestamps first (stable, hook line before transcript
        // line on a tie). Fed one source after the other, a replay would apply a roll call before the
        // start and end lines older than it and read a task still running as over.
        //
        // WHICH PROCESS AN EVENT BELONGS TO. With the child's start time known (`proc_start`, kernel
        // microseconds), a hook line must carry this very child's pid and start, and nothing stamped
        // before this child began is read: its background tasks died with the process it replaced.
        // That is what keeps a self-update replay, which re-reads the whole hook log and the
        // transcript's tail, from folding the previous child's lines into this one. A line that
        // cannot say which child wrote it is dropped, never trusted.
        let born = input.proc_start.as_deref().and_then(|s| s.parse::<i64>().ok()).map(|us| us as f64 / 1e6);
        let mut events: Vec<cs::Event> = vec![];
        for line in &input.hook_lines {
            let Some(h) = parse_hook_line(line) else { continue };
            if input.proc_start.is_some()
                && !(h.child_pid == Some(u64::from(input.child_pid)) && h.child_start == input.proc_start)
            {
                continue;
            }
            events.extend(cs::hook_events(&h.payload, h.at));
        }
        // The chain is followed whenever the file is this conversation's own, and the ends it finds are
        // handed out only once the status line's report ties the file to this child. The report can come
        // after the lines (the watcher binds a file and a turn can finish before the status line draws).
        let candidate = match (&stamp.conversation_id, born, input.proc_start.as_deref(), &input.transcript_file) {
            (Some(c), Some(b), Some(start), Some(file)) if is_file_of(c, file) => Some((c.as_str(), (b * 1e3) as i64, start, file.as_str())),
            _ => None,
        };
        let source = candidate.map(|(_, _, _, file)| (generation, file.to_string()));
        if inner.turn_source != source {
            inner.turns = cs::ClaudeTurnStream::default();
            inner.held.clear();
            inner.turn_source = source;
        }
        let mut turn_ends = vec![];
        if let Some((conversation, born_ms, start, file)) = candidate {
            if !input.turn_lines.is_empty() {
                let ends = inner.turns.feed(conversation, born_ms, &input.turn_lines);
                inner.held.extend(ends);
            }
            if input.transcript_report.as_deref().is_some_and(|r| report_pairs(r, conversation, input.child_pid, start, file)) {
                turn_ends = std::mem::take(&mut inner.held);
            }
        }
        events.extend(crate::uniffi_claudestate_tasks::line_events(&input.transcript_lines, &input.subagent_lines, &inner.turns.take_origins()));
        events.retain(|e| born.map_or(true, |b| event_at(e) >= b));
        events.sort_by(|a, b| event_at(a).total_cmp(&event_at(b)));
        for event in &events {
            inner.roster.observe(generation, event);
        }
        let login_event = |kind, at| cs::LoginEvent { kind, at, account: input.config_home.clone(), stamp: stamp.clone() };
        let mut logins = vec![];
        if let (Some(first), Some(last)) = (input.login_first_failed_at, input.login_last_failed_at) {
            logins.push(login_event(cs::LoginKind::Failed, first));
            logins.push(login_event(cs::LoginKind::Failed, last));
        }
        let inputs = cs::Inputs {
            identity: cs::Identity { stamp: stamp.clone(), config_home: input.config_home.clone() },
            now: input.now,
            registry: input.registry.map(|r| cs::Registry {
                pid: r.pid,
                status: r.status,
                status_updated_at: r.status_updated_at,
                waiting_for: r.waiting_for,
                version: r.version,
                observed_at: input.now,
            }),
            notice: input.notice.map(|n| cs::Notice { kind: n.kind, at: n.at, stamp: stamp.clone() }),
            logins,
            background: Some(inner.roster.report(generation, input.now)),
            open_question: input.open_question_since,
        };
        let snap = inner.tracker.observe(&inputs);
        inner.last = Some((snap.clone(), input.now));
        let (frame, confirmed) = match &snap.intervention.value {
            Some(i) => (
                Some(match i.frame {
                    cs::Frame::Permission => FfiFrame::Permission,
                    cs::Frame::Question => FfiFrame::Question,
                    cs::Frame::LocalMenu => FfiFrame::LocalMenu,
                    cs::Frame::Unknown => FfiFrame::Unknown,
                }),
                i.confirmed,
            ),
            None => (None, false),
        };
        FfiWindowSnapshot {
            revision: snap.revision,
            window_generation: snap.window_generation,
            conversation_generation: snap.conversation_generation,
            card: snap.card.into(),
            foreground: snap.foreground.value.into(),
            background: snap.background.value.into(),
            background_count: snap.background_count,
            frame,
            intervention_confirmed: confirmed,
            intervention_since: snap.intervention.evidence.as_ref().and_then(|e| e.changed_at),
            login_failed: matches!(snap.login.value, cs::Login::Failed { .. }),
            waiting_on_person: snap.waiting_on_person,
            dialog_possible: snap.dialog_possible,
            reason_code: snap.reason_code.to_string(),
            turn_ends: turn_ends
                .into_iter()
                .map(|e| FfiTurnEnd { conversation_id: e.conversation_id, turn_id: e.turn_id, at: e.at, outcome: e.outcome })
                .collect(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(hook_lines: Vec<String>, transcript_lines: Vec<String>) -> FfiWindowInput {
        FfiWindowInput {
            child_pid: 7,
            proc_start: None,
            conversation_id: Some("c".into()),
            config_home: "/h".into(),
            now: cs::parse_timestamp("2026-12-07T10:10:00.000Z").unwrap(),
            registry: Some(FfiRegistry { pid: 7, status: "shell".into(), status_updated_at: None, waiting_for: None, version: Some("2.1.337".into()) }),
            notice: None,
            login_first_failed_at: None,
            login_last_failed_at: None,
            open_question_since: None,
            hook_lines,
            transcript_lines,
            subagent_lines: vec![],
            turn_lines: vec![],
            transcript_report: None,
            transcript_file: None,
        }
    }

    /// A background Bash started at 10:00:00, ended by a notification at 10:00:30, and a turn end at
    /// 10:01:00 whose roll call names it again (it was restarted under the same id). Merged by time the
    /// roll call is the newest word and the task is alive; fed hook lines first it would be struck by
    /// the older end line and read as over.
    #[test]
    fn hook_and_transcript_lines_apply_in_time_order() {
        let start = r#"{"type":"user","timestamp":"2026-12-07T10:00:00.000Z","toolUseResult":{"backgroundTaskId":"b1"}}"#;
        let end = r#"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-12-07T10:00:30.000Z","content":"<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n<summary>Background command \"x\" completed (exit code 0)</summary></task-notification>"}"#;
        let at = cs::parse_timestamp("2026-12-07T10:01:00.000Z").unwrap();
        let stop = format!(r#"{{"at":{at},"payload":{{"hook_event_name":"Stop","background_tasks":[{{"id":"b1","type":"shell"}}]}}}}"#);
        let window = ClaudeWindow::default();
        let snap = window.observe(input(vec![stop], vec![start.into(), end.into()]));
        assert_eq!(snap.background, FfiBackground::Present);
        assert_eq!(snap.background_count, Some(1));
    }

    const START: &str = "1796648400000000"; // 2026-12-07T13:00:00Z in kernel microseconds
    const BEFORE: &str = "2026-12-07T12:30:00.000Z";

    fn stamped(at: f64, tasks: &str, pid: u32, start: &str) -> String {
        format!(r#"{{"at":{at},"payload":{{"hook_event_name":"Stop","background_tasks":{tasks}}},"child_pid":{pid},"child_start":"{start}"}}"#)
    }

    fn stamped_input(hook_lines: Vec<String>, transcript_lines: Vec<String>) -> FfiWindowInput {
        FfiWindowInput { proc_start: Some(START.into()), ..input(hook_lines, transcript_lines) }
    }

    /// The previous child's roll call (it named a task) is replayed into the next child's window:
    /// it must not count, and a missing stamp is not a stamp.
    #[test]
    fn hook_lines_of_another_child_are_not_this_childs_evidence() {
        let later = cs::parse_timestamp("2026-12-07T13:05:00.000Z").unwrap();
        let named = r#"[{"id":"b1","type":"shell"}]"#;
        let theirs = [
            stamped(later, named, 8, START),         // another child pid
            stamped(later, named, 7, "1"),           // same pid, another start (a reused pid)
            format!(r#"{{"at":{later},"payload":{{"hook_event_name":"Stop","background_tasks":{named}}}}}"#), // no stamp
        ];
        for line in theirs {
            let snap = ClaudeWindow::default().observe(stamped_input(vec![line.clone()], vec![]));
            // Only the registry's own `shell` reading is left, and it carries no number.
            assert_eq!((snap.background, snap.background_count), (FfiBackground::Present, None), "{line}");
        }
        let snap = ClaudeWindow::default().observe(stamped_input(vec![stamped(later, named, 7, START)], vec![]));
        assert_eq!(snap.background_count, Some(1), "this child's own roll call counts");
    }

    fn idle(mut i: FfiWindowInput) -> FfiWindowInput {
        i.registry.as_mut().unwrap().status = "idle".into();
        i
    }

    /// A start line from before this child existed belongs to a task that died with the old child.
    #[test]
    fn a_transcript_start_older_than_the_child_is_not_alive() {
        let old_start = format!(r#"{{"type":"user","timestamp":"{BEFORE}","toolUseResult":{{"backgroundTaskId":"b1"}}}}"#);
        let snap = ClaudeWindow::default().observe(idle(stamped_input(vec![], vec![old_start.clone()])));
        assert_eq!(snap.background, FfiBackground::Unknown, "the old child's task is not in this window's roster");
        // With the start time unknown nothing is fenced (an unverifiable window keeps the old behaviour).
        let snap = ClaudeWindow::default().observe(idle(input(vec![], vec![old_start])));
        assert_eq!(snap.background, FfiBackground::Present);
    }
}

/// What the composer on one whole screen says about typing into it (`claude_state::read_composer`).
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiComposer {
    Empty,
    Draft,
    Busy,
    NoComposer,
}

/// A panic reads as `NoComposer`: nothing is typed on it.
#[uniffi::export]
pub fn claude_composer_read(text: String) -> FfiComposer {
    match std::panic::catch_unwind(|| cs::read_composer(&text)) {
        Ok(cs::ComposerRead::Empty) => FfiComposer::Empty,
        Ok(cs::ComposerRead::Draft) => FfiComposer::Draft,
        Ok(cs::ComposerRead::Busy) => FfiComposer::Busy,
        _ => FfiComposer::NoComposer,
    }
}

/// The part of an empty-composer screen two readings are compared on (down to the lower rule, never the
/// footer), or nil when the composer does not read empty (`claude_state::composer_frame`).
#[uniffi::export]
pub fn claude_composer_frame(text: String) -> Option<String> {
    std::panic::catch_unwind(|| cs::composer_frame(&text)).ok().flatten()
}

/// What is typed in the composer when it reads `Draft`, else nil (`claude_state::composer_draft`).
#[uniffi::export]
pub fn claude_composer_draft(text: String) -> Option<String> {
    std::panic::catch_unwind(|| cs::composer_draft(&text)).ok().flatten()
}

/// What becomes of a wall's resume offer (`claude_state::wall_offer`).
#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiWallOffer {
    Live,
    Pend,
    OtherChild,
    Answered,
}

/// A panic reads as `Live`: the ordinary gates decide, and nothing is dropped on a failed reading.
#[allow(clippy::too_many_arguments)]
#[uniffi::export]
pub fn claude_wall_offer(at: f64, dialog_at: Option<f64>, pending_at: Option<f64>, bound: Option<i32>, child: i32,
                         answered_at: Option<f64>, now: f64, life: f64) -> FfiWallOffer {
    match std::panic::catch_unwind(|| cs::wall_offer(at, dialog_at, pending_at, bound, child, answered_at, now, life)) {
        Ok(cs::WallOffer::Pend) => FfiWallOffer::Pend,
        Ok(cs::WallOffer::OtherChild) => FfiWallOffer::OtherChild,
        Ok(cs::WallOffer::Answered) => FfiWallOffer::Answered,
        _ => FfiWallOffer::Live,
    }
}
