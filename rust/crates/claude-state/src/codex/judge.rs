//! One Codex window's state, from Codex's own reports only: the lifecycle reports on its terminal
//! output (osc.rs) and the turn records of its bound rollout (rollout.rs). No screen text, no clock.
//!
//! The rules that hold the verdict together:
//! - A dialog Codex reports as blocked (trust, hook review, update, an approval) is a wait for a person
//!   until Codex withdraws that same record. A hook notice is a hint only and never raises one.
//! - Evidence belongs to one child process. A new child starts from nothing.
//! - A turn that ended does not end its background work. With a turn behind it, "nothing runs in the
//!   background" needs the rollout fully read and no call that starts such work in it; anything less
//!   is unknown, never idle.

use super::osc::{Kind, OscParser, Report, Status};
use super::rollout::{AgentEdge, Rollout};
use crate::{Background, Card, Foreground};
use std::collections::BTreeMap;

pub const NO_STATUS: &str = "Codex session status is not available.";
pub const BACKGROUND_UNKNOWN: &str = "Codex background activity is unknown.";
pub const SIGN_IN: &str = "Codex sign-in required.";

/// Which child process the evidence is for; compared whole.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct ChildStamp {
    pub pid: u32,
    pub start: Option<String>,
}

/// What the caller knows this tick.
#[derive(Clone, Debug)]
pub struct Observation {
    pub child: ChildStamp,
    /// A new conversation, not a resume or a fork: Codex's first idle report is the whole truth.
    pub fresh_launch: bool,
    /// A rollout is bound for this child and every byte of it has been fed.
    pub rollout_caught_up: bool,
    /// A permission hook fired and no turn record has closed it. It may have been auto-approved.
    pub permission_hook_pending: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Verdict {
    pub card: Card,
    pub foreground: Foreground,
    pub background: Background,
    pub reason: Option<&'static str>,
    /// Why this card, one fixed code per branch of `observe`.
    pub reason_code: &'static str,
    /// How many subagents the rollout says are running; only when it can stand behind the number.
    pub background_count: Option<u32>,
    pub background_tasks: Vec<AgentEdge>,
}

/// One approval dialog Codex reported on its root record (0.177.3 sends no id for it). `since_ms` is
/// when it was first heard; `open: false` is the same dialog closing (same ordinal, same `since_ms`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Approval {
    pub ordinal: u32,
    pub since_ms: i64,
    pub open: bool,
}

/// What `Window::take_approvals` hands over: each open or close since the last call, in order, the
/// dialog standing now, and when the newest one closed (a hook at or before that was its own).
#[derive(Debug, Default)]
pub struct Approvals {
    pub edges: Vec<Approval>,
    pub standing: Option<Approval>,
    pub closed_ms: Option<i64>,
}

#[derive(Default, serde::Serialize, serde::Deserialize)]
pub struct Window {
    approval: Option<Approval>,
    approval_edges: Vec<Approval>,
    approval_closed_ms: Option<i64>,
    /// Counts every approval of this window across its children, so two ids never repeat.
    approval_ordinal: u32,
    /// Epoch seconds this launch began (rollout records older than it are a previous process's).
    since: f64,
    child: Option<ChildStamp>,
    osc: OscParser,
    root: Option<Status>,
    dialogs: BTreeMap<String, Kind>,
    rollout: Rollout,
    /// A turn has started in this child (the root reported working, or the rollout showed one).
    turn_ever: bool,
    /// A rollout this child once read showed a call that may have left work running.
    background_ever: bool,
    /// What Tally typed into this resumed window at launch; the turn it opens is not counted.
    init_prompt: Option<String>,
}

impl Window {
    pub fn snapshot_ready(&self) -> bool { self.rollout.snapshot_ready() }

    pub fn new(since: f64) -> Self {
        Self { since, rollout: Rollout::new(since), ..Self::default() }
    }

    pub fn set_initialization(&mut self, prompt: Option<String>) {
        self.rollout = Rollout::new(self.since).with_initialization(prompt.clone());
        self.init_prompt = prompt;
    }

    /// Evidence from another child is dropped, not downgraded: its dialogs and background died with it.
    fn adopt(&mut self, child: &ChildStamp) {
        if self.child.as_ref() != Some(child) {
            let prompt = self.init_prompt.take();
            *self = Self { child: Some(child.clone()), approval_ordinal: self.approval_ordinal, ..Self::new(self.since) };
            self.set_initialization(prompt);
        }
    }

    /// Root turns that ended in the bound rollout since the last call. Nothing leaves before the
    /// caller's own proof that this is the window's verified root file (`verified`) and that every
    /// byte of it has been fed (`caught_up`); until then they wait, they are not dropped. OSC reports
    /// never count: Codex's `done` says a turn finished, not which one.
    pub fn turn_ends(&mut self, child: &ChildStamp, conversation: &str, verified: bool, caught_up: bool) -> Vec<crate::NativeTurnEnd> {
        self.adopt(child);
        if verified && caught_up { self.rollout.root_turn_ends(conversation) } else { vec![] }
    }

    /// The child's terminal output, in order, as the relay copies it.
    pub fn feed_output(&mut self, child: &ChildStamp, bytes: &[u8]) {
        self.feed_output_at(child, bytes, 0);
    }

    /// `observed_ms` is the caller's clock when these bytes arrived; every report in them shares it.
    pub fn feed_output_at(&mut self, child: &ChildStamp, bytes: &[u8], observed_ms: i64) {
        self.adopt(child);
        for report in self.osc.feed(bytes) {
            match report {
                Report::Set { status, id: None } => {
                    self.turn_ever |= status == Status::Working;
                    self.root = Some(status);
                }
                Report::Set { status: Status::Blocked(kind), id: Some(id) } => {
                    self.dialogs.insert(id, kind);
                }
                // A dialog id with any other status is not something Codex sends; ignore it.
                Report::Set { .. } => {}
                Report::Clear { id: None } => self.root = None,
                Report::Clear { id: Some(id) } => {
                    self.dialogs.remove(&id);
                }
            }
            // The approval dialog is the root record being blocked on a permission; each report may open or close it.
            match (self.approval, self.root == Some(Status::Blocked(Kind::Permission))) {
                (None, true) => {
                    self.approval_ordinal += 1;
                    let open = Approval { ordinal: self.approval_ordinal, since_ms: observed_ms, open: true };
                    self.approval = Some(open);
                    self.approval_edges.push(open);
                }
                (Some(a), false) => {
                    self.approval = None;
                    self.approval_closed_ms = Some(observed_ms);
                    self.approval_edges.push(Approval { open: false, ..a });
                }
                _ => {}
            }
        }
    }

    /// Opens and closes of the root approval dialog since the last call (see `Approvals`).
    pub fn take_approvals(&mut self) -> Approvals {
        Approvals { edges: std::mem::take(&mut self.approval_edges), standing: self.approval, closed_ms: self.approval_closed_ms }
    }

    /// New bytes of the bound rollout, in file order.
    pub fn feed_rollout(&mut self, child: &ChildStamp, bytes: &[u8]) {
        self.adopt(child);
        self.rollout.feed(bytes);
    }

    /// The bound file changed under the reader (replaced, truncated, rebound): what was read is void.
    pub fn reset_rollout(&mut self, child: &ChildStamp) {
        self.adopt(child);
        // The turns it held happened even though the file that said so is gone.
        self.turn_ever |= self.rollout.turn_seen();
        self.background_ever |= self.rollout.background_call_seen() || self.rollout.exec_unanswered();
        self.rollout = Rollout::new(self.since).with_initialization(self.init_prompt.clone());
    }

    /// The child's output stops at a control-sequence boundary, so a report is not half read.
    pub fn osc_at_boundary(&self) -> bool {
        self.osc.at_boundary()
    }

    /// The only report so far is Codex's first idle of a fresh launch: no turn ever started and no
    /// dialog is open. With nothing typed it is the whole truth about an empty window.
    pub fn fresh_idle(&self, fresh_launch: bool) -> bool {
        fresh_launch && !self.turn_ever && !self.rollout.turn_seen() && self.dialogs.is_empty() && self.root == Some(Status::Idle)
    }

    pub fn observe(&mut self, now: &Observation) -> Verdict {
        self.adopt(&now.child);
        let rollout_whole = now.rollout_caught_up && !self.rollout.incomplete();
        let turn_open = self.rollout.turn_open();
        let turn_ever = self.turn_ever || self.rollout.turn_seen();

        // Both sources can only say "working" for certain, so either saying it is enough.
        // Idle needs the rollout's agreement (its last turn ended and it is read to the end), except
        // for the first report of a fresh launch, which Codex made before any turn could exist.
        let corroborated = rollout_whole && self.rollout.turn_seen();
        let idle_proven = match self.root {
            Some(Status::Idle | Status::Done | Status::Error) => now.fresh_launch || corroborated,
            None => corroborated,
            Some(Status::Working | Status::Blocked(_)) => false,
        };
        let foreground = if self.root == Some(Status::Working) || turn_open {
            Foreground::Running
        } else if idle_proven && !now.permission_hook_pending {
            Foreground::Idle
        } else {
            Foreground::Unknown
        };

        // No turn has ever started, so nothing can be running behind one. After one, only a rollout
        // read to its end that holds no call that starts untracked work can say "none".
        let background_call = self.background_ever || self.rollout.background_call_seen();
        // The subagent activity records name what is running; they speak only for a rollout that has
        // never been voided, and never for exec work the log does not show the end of.
        let agents = if rollout_whole && !self.background_ever { self.rollout.agents() } else { None };
        let (background, background_tasks) = match agents {
            Some(live) if turn_ever && live.is_empty() => (Background::None, live),
            Some(live) if turn_ever => (Background::Present, live),
            _ if !turn_ever || (rollout_whole && !background_call) => (Background::None, vec![]),
            _ => (Background::Unknown, vec![]),
        };
        let background_count = (background == Background::Present && !background_tasks.is_empty()).then_some(background_tasks.len() as u32);

        // Any open dialog needs a person; with several open, the first by id names the card.
        let blocked = self.dialogs.values().next().copied().or(match self.root {
            Some(Status::Blocked(kind)) => Some(kind),
            _ => None,
        });
        // The code is chosen in the branch that chooses the card, never read back from it.
        let (card, reason, reason_code) = match blocked {
            Some(Kind::Permission) => (Card::Permission, None, "osc_permission"),
            Some(Kind::Question) => (Card::Question, None, "osc_question"),
            Some(Kind::Auth) => (Card::Question, Some(SIGN_IN), "osc_auth"),
            None => match (foreground, background) {
                (Foreground::Running, _) if self.root == Some(Status::Working) => (Card::Running, None, "osc_working"),
                (Foreground::Running, _) => (Card::Running, None, "rollout_open_turn"),
                (Foreground::Idle, Background::None) if corroborated => (Card::IdleReady, None, "rollout_turn_ended"),
                (Foreground::Idle, Background::None) => (Card::IdleReady, None, "osc_fresh_idle"),
                (Foreground::Idle, Background::Present) => (Card::RunningWithBackground, None, "rollout_background_present"),
                (Foreground::Idle, _) => (Card::Unknown, Some(BACKGROUND_UNKNOWN), "background_unknown"),
                _ if self.rollout.incomplete() => (Card::Unknown, Some(NO_STATUS), "rollout_incomplete"),
                _ if now.permission_hook_pending => (Card::Unknown, Some(NO_STATUS), "permission_hook_pending"),
                _ => (Card::Unknown, Some(NO_STATUS), "evidence_unavailable"),
            },
        };
        Verdict { card, foreground, background, reason, reason_code, background_count, background_tasks }
    }
}

/// Whether a window may be replaced by a newer supervisor image now. Every input is evidence that
/// must be positive: an unknown is a no. A bound window needs its conversation proven idle; an
/// empty one needs the first-idle report, a composer on screen and no human input ever seen.
#[allow(clippy::too_many_arguments)]
pub fn self_update_quiet(
    idle_ready: bool, first_idle: bool, osc_at_boundary: bool, gate_open: bool, bound: bool,
    fresh_composer: bool, saw_human_input: bool, idle_for: f64, keyboard_quiet_for: f64, bar: f64,
) -> bool {
    idle_ready
        && osc_at_boundary
        && gate_open
        && idle_for >= bar
        && keyboard_quiet_for >= bar
        && (bound || (first_idle && fresh_composer && !saw_human_input))
}

#[cfg(test)]
mod quiet_tests {
    use super::*;
    use crate::codex::osc::OscParser;

    fn quiet(bound: bool, first_idle: bool, composer: bool, saw: bool) -> bool {
        self_update_quiet(true, first_idle, true, true, bound, composer, saw, 120.0, 120.0, 120.0)
    }

    #[test]
    fn bound_needs_only_the_common_evidence() {
        assert!(quiet(true, false, false, true));
        assert!(!self_update_quiet(false, false, true, true, true, false, false, 130.0, 130.0, 120.0));
        assert!(!self_update_quiet(true, false, false, true, true, false, false, 130.0, 130.0, 120.0));
        assert!(!self_update_quiet(true, false, true, false, true, false, false, 130.0, 130.0, 120.0));
        assert!(!self_update_quiet(true, false, true, true, true, false, false, 119.9, 130.0, 120.0));
        assert!(!self_update_quiet(true, false, true, true, true, false, false, 130.0, 119.9, 120.0));
    }

    #[test]
    fn empty_window_needs_every_piece_of_evidence() {
        assert!(quiet(false, true, true, false));
        assert!(!quiet(false, false, true, false), "no first idle");
        assert!(!quiet(false, true, false, false), "no composer");
        assert!(!quiet(false, true, true, true), "a person typed");
    }

    #[test]
    fn first_idle_is_the_launch_report_alone() {
        let child = ChildStamp { pid: 1, start: None };
        let report = |w: &mut Window, text: &str| w.feed_output(&child, text.as_bytes());
        let mut w = Window::new(0.0);
        w.adopt(&child);
        assert!(!w.fresh_idle(true), "nothing reported yet");
        report(&mut w, "\x1b]7501;state=idle:app=codex\x1b\\");
        assert!(w.fresh_idle(true) && !w.fresh_idle(false));
        report(&mut w, "\x1b]7501;state=blocked:app=codex:kind=permission:id=startup/trust\x1b\\");
        assert!(!w.fresh_idle(true), "an open dialog");
        report(&mut w, "\x1b]7501;state=clear:id=startup/trust\x1b\\\x1b]7501;state=working:app=codex\x1b\\\x1b]7501;state=idle:app=codex\x1b\\");
        assert!(!w.fresh_idle(true), "a turn started once");
        let mut half = Window::new(0.0);
        report(&mut half, "\x1b]7501;state=idle:app=codex\x1b\\\x1b]7501;state=idl");
        assert!(!half.osc_at_boundary() && half.fresh_idle(true));
        report(&mut half, "e:app=codex\x1b\\");
        assert!(half.osc_at_boundary());
        assert!(OscParser::default().at_boundary());
    }
}
