//! UniFFI surface of the idle-sleep decision (rust/crates/claude-state, idle-sleep pack A). The
//! supervisor reads what only it can read (processes, keyboard, draft, the transcript) and hands it
//! here as one record; the window's own verdict comes from the `ClaudeWindow` it asks, so the
//! decision can only ever use a verdict this window judged. Nothing here decides anything.
use crate::uniffi_claudestate::ClaudeWindow;
use claude_state as cs;
use std::sync::{Mutex, PoisonError};

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiGate {
    Clear,
    Blocked,
    Unknown,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiWindowClass {
    Line,
    Main,
    Unresolved,
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiSleepOutcome {
    Eligible,
    Refused,
    Deferred,
}

#[derive(uniffi::Record)]
pub struct FfiIdleSleepInput {
    pub now: f64,
    pub enabled: bool,
    pub line_hours: f64,
    pub main_hours: f64,
    pub exclude_pm: bool,
    pub window_class: FfiWindowClass,
    pub pm_window: FfiGate,
    pub child_pid: Option<u32>,
    pub child_start: Option<String>,
    pub session_id: Option<String>,
    pub identity: FfiGate,
    pub conversation_at: Option<f64>,
    pub transcript_readable: bool,
    pub transcript_quiet: bool,
    pub transcript_modified_at: Option<f64>,
    pub descendants: FfiGate,
    pub keyboard: FfiGate,
    pub draft: FfiGate,
    pub pending_action: FfiGate,
}

/// Names the window an eligible verdict held for; equal tokens from two evaluations mean the window
/// did not change between them.
#[derive(uniffi::Record, Clone, PartialEq, Eq, Debug)]
pub struct FfiSleepToken {
    pub child_pid: u32,
    pub child_start: String,
    pub session_id: String,
    pub window_generation: u64,
    pub conversation_generation: u64,
}

#[derive(uniffi::Record)]
pub struct FfiIdleSleepVerdict {
    pub outcome: FfiSleepOutcome,
    /// `eligible`, or the stable reason code (`cs::Reason::code`).
    pub reason: String,
    pub token: Option<FfiSleepToken>,
}

fn gate(g: FfiGate) -> cs::Gate {
    match g {
        FfiGate::Clear => cs::Gate::Clear,
        FfiGate::Blocked => cs::Gate::Blocked,
        FfiGate::Unknown => cs::Gate::Unknown,
    }
}

#[uniffi::export]
impl ClaudeWindow {
    /// May this window sleep now? Reads the window's newest verdict; with none (no tick yet) the
    /// answer is a deferral.
    pub fn idle_sleep(&self, input: FfiIdleSleepInput) -> FfiIdleSleepVerdict {
        let window = {
            let inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            inner.last.as_ref().map(|(snap, at)| cs::WindowFacts::from_snapshot(snap, *at))
        };
        let verdict = cs::evaluate_idle_sleep(&cs::IdleSleepInput {
            now: input.now,
            policy: cs::Policy {
                enabled: input.enabled,
                line_hours: input.line_hours,
                main_hours: input.main_hours,
                exclude_pm: input.exclude_pm,
            },
            window_class: match input.window_class {
                FfiWindowClass::Line => cs::WindowClass::Line,
                FfiWindowClass::Main => cs::WindowClass::Main,
                FfiWindowClass::Unresolved => cs::WindowClass::Unresolved,
            },
            pm_window: gate(input.pm_window),
            child_pid: input.child_pid,
            child_start: input.child_start,
            session_id: input.session_id,
            identity: gate(input.identity),
            conversation_at: input.conversation_at,
            transcript_readable: input.transcript_readable,
            transcript_quiet: input.transcript_quiet,
            transcript_modified_at: input.transcript_modified_at,
            window,
            descendants: gate(input.descendants),
            keyboard: gate(input.keyboard),
            draft: gate(input.draft),
            pending_action: gate(input.pending_action),
        });
        match verdict {
            cs::Verdict::Eligible(t) => FfiIdleSleepVerdict {
                outcome: FfiSleepOutcome::Eligible,
                reason: "eligible".into(),
                token: Some(FfiSleepToken {
                    child_pid: t.child_pid,
                    child_start: t.child_start,
                    session_id: t.session_id,
                    window_generation: t.window_generation,
                    conversation_generation: t.conversation_generation,
                }),
            },
            cs::Verdict::Refused(r) => FfiIdleSleepVerdict { outcome: FfiSleepOutcome::Refused, reason: r.code().into(), token: None },
            cs::Verdict::Deferred(r) => FfiIdleSleepVerdict { outcome: FfiSleepOutcome::Deferred, reason: r.code().into(), token: None },
        }
    }
}

/// The conversation clock of one transcript (`claude_state::ConversationClock`): feed it lines in
/// file order, read the newest instant a person was talking to the window.
#[derive(uniffi::Object, Default)]
pub struct ConversationClock {
    inner: Mutex<cs::ConversationClock>,
}

#[uniffi::export]
impl ConversationClock {
    #[uniffi::constructor]
    pub fn new() -> std::sync::Arc<Self> {
        std::sync::Arc::new(Self::default())
    }

    pub fn feed(&self, lines: Vec<String>) {
        let mut c = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        lines.iter().for_each(|l| c.feed(l));
    }

    /// `None` until a typed prompt has been seen: "cannot say", never "long ago".
    pub fn last_at(&self) -> Option<f64> {
        self.inner.lock().unwrap_or_else(PoisonError::into_inner).last_at()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::uniffi_claudestate::{FfiRegistry, FfiWindowInput};

    const START: &str = "1796648400000000"; // 2026-12-07T13:00:00Z in kernel microseconds
    const NOW: f64 = 1_796_648_400.0 + 40.0 * 3600.0; // 40 hours after the child began

    fn tick(window: &ClaudeWindow, now: f64) {
        // A turn end naming nothing: the roll call that proves zero.
        let stop = format!(
            r#"{{"at":{},"payload":{{"hook_event_name":"Stop","background_tasks":[]}},"child_pid":7,"child_start":"{START}"}}"#,
            now - 5.0
        );
        window.observe(FfiWindowInput {
            child_pid: 7,
            proc_start: Some(START.into()),
            conversation_id: Some("sid".into()),
            config_home: "/h".into(),
            now,
            registry: Some(FfiRegistry { pid: 7, status: "idle".into(), status_updated_at: None, waiting_for: None, version: Some("2.1.337".into()) }),
            notice: None,
            login_first_failed_at: None,
            login_last_failed_at: None,
            open_question_since: None,
            hook_lines: vec![stop],
            transcript_lines: vec![],
            subagent_lines: vec![],
            turn_lines: vec![],
            transcript_report: None,
            transcript_file: None,
        });
    }

    fn input(now: f64) -> FfiIdleSleepInput {
        FfiIdleSleepInput {
            now,
            enabled: true,
            line_hours: 12.0,
            main_hours: 24.0,
            exclude_pm: true,
            window_class: FfiWindowClass::Line,
            pm_window: FfiGate::Clear,
            child_pid: Some(7),
            child_start: Some(START.into()),
            session_id: Some("sid".into()),
            identity: FfiGate::Clear,
            conversation_at: Some(now - 30.0 * 3600.0),
            transcript_readable: true,
            transcript_quiet: true,
            transcript_modified_at: None,
            descendants: FfiGate::Clear,
            keyboard: FfiGate::Clear,
            draft: FfiGate::Clear,
            pending_action: FfiGate::Clear,
        }
    }

    #[test]
    fn the_decision_reads_the_window_s_own_verdict() {
        let window = ClaudeWindow::default();
        // No tick yet: no verdict to stand on.
        let v = window.idle_sleep(input(NOW));
        assert_eq!((v.outcome, v.reason.as_str()), (FfiSleepOutcome::Deferred, "no_window_verdict"));
        tick(&window, NOW - 1.0);
        let v = window.idle_sleep(input(NOW));
        assert_eq!((v.outcome, v.reason.as_str()), (FfiSleepOutcome::Eligible, "eligible"));
        let token = v.token.unwrap();
        assert_eq!((token.child_pid, token.child_start.as_str(), token.session_id.as_str()), (7, START, "sid"));
        // The verdict is for child 7; asking about another child, or a later moment, defers.
        let mut other = input(NOW);
        other.child_pid = Some(8);
        assert_eq!(window.idle_sleep(other).reason, "verdict_of_another_window");
        assert_eq!(window.idle_sleep(input(NOW + 60.0)).reason, "stale_window_verdict");
    }

    #[test]
    fn the_clock_object_folds_lines_in_order() {
        let clock = ConversationClock::default();
        assert_eq!(clock.last_at(), None);
        clock.feed(vec![r#"{"type":"user","timestamp":"2026-12-07T01:00:00.000Z","origin":{"kind":"human"},"message":{"content":"x"}}"#.into()]);
        assert_eq!(clock.last_at(), cs::parse_timestamp("2026-12-07T01:00:00.000Z"));
    }
}
