//! Per-window Claude state, judged from whitelisted evidence only (window-state pack B).
//!
//! `evaluate` is a pure function: registry reading, one hook notice, login events and the window's
//! identity in, a versioned `Snapshot` out. `Tracker` adds the generation and revision counters.
//! Nothing here reads files, clocks or the keyboard; the caller supplies `now`.
//!
//! Rules that hold the judgement together:
//! - Only a confirmed dialog (registry `waiting` with a verified version and a known `waitingFor`)
//!   sets `waiting_on_person`. A soft notice (`idle_prompt`, `Stop`, ...) never does.
//! - Evidence stamped for another window or conversation is dropped, not downgraded.
//! - Expired or unreadable evidence reads as unknown; unknown never raises a person-wait.
//! - Login is its own axis; the registry going back to idle/busy does not clear it.

mod answer;
mod cap_offer;
mod composer;
pub mod codex;
mod idle_activity;
mod idle_sleep;
mod ingest;
pub mod interrupt;
mod judge;
pub mod notice;
mod registry;
mod roster;
pub mod self_update;
mod turn;
mod turn_stream;
mod wait_evidence;

use serde::{Serialize, Deserialize, Deserializer};

pub use idle_activity::ConversationClock;
pub use idle_sleep::{evaluate as evaluate_idle_sleep, Gate, IdleSleepInput, Policy, Reason, Token, Verdict, WindowClass, WindowFacts, VERDICT_MAX_AGE};
pub use ingest::{hook_events, parse_timestamp, transcript_events, transcript_events_with};
pub use judge::evaluate;
pub use registry::parse_registry;
pub use answer::{ResultText, RESULT_TEXT_MAX};
pub use cap_offer::{wall_offer, WallOffer};
pub use composer::{composer_draft, composer_frame, read_composer, ComposerRead};
pub use turn::{judge_claude_turn, ClaudeTurn, TurnEvidence, TurnState, TurnVerdict};
pub use turn_stream::{ClaudeTurnStream, NativeTurnEnd};
pub use wait_evidence::{WaitEvidence, ATTRIBUTION_WINDOW_MS, RETURN_SLACK_MS};
pub use roster::{
    CensusTask, Class, EndReason, Event, Ns, Origin, Presence, Report, Roster, Source, TaskKey, TaskView,
};

pub const SCHEMA_VERSION: u32 = 1;
/// The supervisor polls every 2 s; a registry reading older than this no longer speaks for the window.
pub const REGISTRY_MAX_AGE: f64 = 30.0;
/// How long a hard notice the registry did not confirm may still mark a dialog as possible.
/// Unmeasured assumption; it only gates `dialog_possible`, never `waiting_on_person`.
pub const UNCONFIRMED_NOTICE_TTL: f64 = 60.0;
/// `waiting` / `waitingFor` were read off 2.1.280 (see TallyCLI/UserNotice.swift); older or unlabelled
/// builds get an unknown frame type.
pub const MIN_REGISTRY_VERSION: (u32, u32, u32) = (2, 1, 280);

/// What a piece of evidence was written for. Strict equality, so an event whose stamp lacks a field
/// the window has (or the reverse) does not attach: it cannot be proven to belong.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stamp {
    pub child_pid: u32,
    /// Opaque process start identity (e.g. kernel start time). Same child pid + new start = new window.
    pub proc_start: Option<String>,
    pub conversation_id: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct Identity {
    pub stamp: Stamp,
    pub config_home: String,
}

/// One reading of `<config home>/sessions/<pid>.json`. Times are seconds on the caller's clock.
#[derive(Clone, Debug)]
pub struct Registry {
    pub pid: u32,
    pub status: String,
    pub status_updated_at: Option<f64>,
    pub waiting_for: Option<String>,
    pub version: Option<String>,
    /// When this reading was taken (not when the file changed).
    pub observed_at: f64,
}

/// The single `.usernotice` slot a hook wrote.
#[derive(Clone, Debug)]
pub struct Notice {
    pub kind: String,
    pub at: f64,
    pub stamp: Stamp,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LoginKind {
    Failed,
    Succeeded,
}

#[derive(Clone, Debug)]
pub struct LoginEvent {
    pub kind: LoginKind,
    pub at: f64,
    /// Scope of the event; a success clears only a failure of the same account.
    pub account: String,
    pub stamp: Stamp,
}

#[derive(Clone, Debug)]
pub struct Inputs {
    pub identity: Identity,
    pub now: f64,
    pub registry: Option<Registry>,
    pub notice: Option<Notice>,
    pub logins: Vec<LoginEvent>,
    /// The window's background roster as `Roster::report` read it; `None` when no roster exists.
    pub background: Option<Report>,
    /// Since when the conversation's own transcript holds an `AskUserQuestion` or plan approval call
    /// that nobody has answered. A structured fact of the same conversation, so it confirms a
    /// question where the registry is too old to say `input needed`.
    pub open_question: Option<f64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Evidence {
    pub source: String,
    pub observed_at: f64,
    pub changed_at: Option<f64>,
    pub expires_at: Option<f64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Axis<T> {
    pub value: T,
    pub evidence: Option<Evidence>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Foreground {
    Running,
    Idle,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Background {
    /// A full roll call covering every class says nothing is running.
    None,
    /// At least one background job is alive; `Snapshot::background_count` says whether the number is known.
    Present,
    /// No source covers it. Never read as "none".
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Frame {
    Permission,
    Question,
    /// A menu a slash command opened (`dialog open`).
    LocalMenu,
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Intervention {
    pub frame: Frame,
    /// The registry (or an equally direct source) says a dialog is open now.
    pub confirmed: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub enum Login {
    NoFailure,
    Failed { account: String, first_at: f64, last_at: f64 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Composer {
    Available,
    Unavailable,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Card {
    Permission,
    Question,
    LoginFailed,
    RunningWithBackground,
    Running,
    IdleReady,
    Unknown,
}

impl Card {
    /// The labels of the design sheet (section 2, 1), as the replay fixtures spell them.
    pub fn label(self) -> &'static str {
        match self {
            Card::Permission => "權限框",
            Card::Question => "待答",
            Card::LoginFailed => "登入失效",
            Card::RunningWithBackground => "跑中含背景",
            Card::Running => "跑中",
            Card::IdleReady => "閒置可接話",
            Card::Unknown => "未知",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Snapshot {
    pub schema_version: u32,
    pub window_generation: u64,
    pub conversation_generation: u64,
    pub revision: u64,
    pub child_pid: u32,
    pub proc_start: Option<String>,
    pub conversation_id: Option<String>,
    pub config_home: String,
    pub foreground: Axis<Foreground>,
    pub background: Axis<Background>,
    /// Only with evidence; `None` while Present or Unknown without a number.
    pub background_count: Option<u32>,
    pub background_tasks: Vec<TaskView>,
    pub intervention: Axis<Option<Intervention>>,
    pub login: Axis<Login>,
    pub composer: Axis<Composer>,
    /// A confirmed dialog that only a person can close. The only input to waiting notices.
    pub waiting_on_person: bool,
    /// Automatic typing is risky: any dialog, confirmed or not, of any frame type.
    pub dialog_possible: bool,
    pub card: Card,
    /// Why the card is what it is: one fixed code per branch of `evaluate`, never derived from the card.
    pub reason_code: &'static str,
}

#[derive(Deserialize)]
struct LiveSnapshotWire {
    schema_version: u32,
    window_generation: u64,
    conversation_generation: u64,
    revision: u64,
    child_pid: u32,
    proc_start: Option<String>,
    conversation_id: Option<String>,
    config_home: String,
    foreground: Axis<Foreground>,
    background: Axis<Background>,
    background_count: Option<u32>,
    background_tasks: Vec<TaskView>,
    intervention: Axis<Option<Intervention>>,
    login: Axis<Login>,
    composer: Axis<Composer>,
    waiting_on_person: bool,
    dialog_possible: bool,
    card: Card,
    reason_code: String,
}

impl<'de> Deserialize<'de> for Snapshot {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let w = LiveSnapshotWire::deserialize(d)?;
        let reason_code = match w.reason_code.as_str() {
            "" => "",
            "registry_permission_confirmed" => "registry_permission_confirmed",
            "registry_question_confirmed" => "registry_question_confirmed",
            "registry_local_menu" => "registry_local_menu",
            "registry_dialog_unlabelled" => "registry_dialog_unlabelled",
            "transcript_question" => "transcript_question",
            "notice_unconfirmed" => "notice_unconfirmed",
            "login_failed" => "login_failed",
            "background_present" => "background_present",
            "registry_busy" => "registry_busy",
            "registry_idle" => "registry_idle",
            "registry_status_unrecognized" => "registry_status_unrecognized",
            "evidence_stale" => "evidence_stale",
            "evidence_unavailable" => "evidence_unavailable",
            _ => return Err(serde::de::Error::custom("unknown reason code")),
        };
        Ok(Self {
            schema_version: w.schema_version,
            window_generation: w.window_generation,
            conversation_generation: w.conversation_generation,
            revision: w.revision,
            child_pid: w.child_pid,
            proc_start: w.proc_start,
            conversation_id: w.conversation_id,
            config_home: w.config_home,
            foreground: w.foreground,
            background: w.background,
            background_count: w.background_count,
            background_tasks: w.background_tasks,
            intervention: w.intervention,
            login: w.login,
            composer: w.composer,
            waiting_on_person: w.waiting_on_person,
            dialog_possible: w.dialog_possible,
            card: w.card,
            reason_code: reason_code,
        })
    }
}

impl Snapshot {
    /// The part of the snapshot a reader can see change; evidence times and counters are excluded.
    fn verdict(&self) -> impl PartialEq + '_ {
        (
            self.foreground.value,
            self.background.value,
            self.background_count,
            &self.background_tasks,
            &self.intervention.value,
            &self.login.value,
            self.composer.value,
            self.waiting_on_person,
            self.dialog_possible,
            self.card,
            self.reason_code,
        )
    }
}

/// Owns the generation and revision counters for one supervised window.
#[derive(Default, Serialize, Deserialize)]
pub struct Tracker {
    last_stamp: Option<Stamp>,
    window_generation: u64,
    conversation_generation: u64,
    revision: u64,
    last: Option<Snapshot>,
}

impl Tracker {
    /// The (window, conversation) generations `stamp` would be judged under, without moving them.
    /// The roster is read under the conversation generation before `observe` runs.
    pub fn generations_for(&self, stamp: &Stamp) -> (u64, u64) {
        match &self.last_stamp {
            None => (1, 1),
            Some(prev) if prev.child_pid != stamp.child_pid || prev.proc_start != stamp.proc_start => {
                (self.window_generation + 1, self.conversation_generation + 1)
            }
            // A conversation id appearing for the first time is learning, not switching.
            Some(prev) => {
                let switched = matches!((&prev.conversation_id, &stamp.conversation_id), (Some(a), Some(b)) if a != b);
                (self.window_generation, self.conversation_generation + u64::from(switched))
            }
        }
    }

    pub fn observe(&mut self, inputs: &Inputs) -> Snapshot {
        let stamp = &inputs.identity.stamp;
        (self.window_generation, self.conversation_generation) = self.generations_for(stamp);
        let mut merged = stamp.clone();
        if merged.conversation_id.is_none() {
            // Only the same process may lend its conversation: a new child that has not bound its
            // transcript yet would otherwise read the next id it learns as a switch from the old one.
            merged.conversation_id = self
                .last_stamp
                .as_ref()
                .filter(|s| s.child_pid == stamp.child_pid && s.proc_start == stamp.proc_start)
                .and_then(|s| s.conversation_id.clone());
        }
        self.last_stamp = Some(merged);

        let mut snap = evaluate(inputs);
        snap.window_generation = self.window_generation;
        snap.conversation_generation = self.conversation_generation;
        let changed = match &self.last {
            None => true,
            Some(prev) => {
                prev.window_generation != snap.window_generation
                    || prev.conversation_generation != snap.conversation_generation
                    || prev.verdict() != snap.verdict()
            }
        };
        if changed {
            self.revision += 1;
        }
        snap.revision = self.revision;
        self.last = Some(snap.clone());
        snap
    }
}
