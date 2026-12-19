//! Which supervisors are monitored Codex registrations, what each one can be sent, and why not.
//!
//! Swift still writes the registration (`SessionMonitoring.write`) and the other sidecars; this module
//! only reads them, so the capability and every refusal sentence have one home. A registration is
//! three files beside each other in the supervisor state dir: `<pid>` (presence, written last),
//! `<pid>.monitoring` (JSON metadata) and `<pid>.account` (`codex:...`). A damaged or old registration
//! keeps its marker, so it can never be relabelled as Claude.
//!
//! The kernel start time of a process is injected (`start`): the FFI hands in the real probe, tests a table.

use crate::result::{ErrorKind, Refusal};
use serde::Deserialize;
use std::path::{Path, PathBuf};

const SUFFIX: &str = ".monitoring";
const PRESENCE_PREFIX: &str = "monitoring:";

/// The registration JSON as `SessionMonitoring` encodes it. Required keys and their types follow the
/// Swift `Codable` (a missing or mistyped key makes the registration unreadable); extra keys are ignored.
#[derive(Deserialize, Debug, Clone)]
#[allow(dead_code)]
pub struct Metadata {
    pub provider: String,
    #[serde(rename = "supervisorPID")]
    pub supervisor_pid: i32,
    #[serde(rename = "supervisorStart")]
    pub supervisor_start: i64,
    #[serde(rename = "childPID")]
    pub child_pid: Option<i32>,
    #[serde(rename = "childStart")]
    pub child_start: Option<i64>,
    #[serde(rename = "inputTTY")]
    pub input_tty: Option<String>,
    #[serde(rename = "windowId")]
    pub window_id: Option<String>,
    pub nonce: String,
    pub home: String,
    /// The supervisor judges this window's composer open to one first prompt (`preflight::first_prompt_open`).
    /// Omitted by every build that predates it, which reads as false.
    #[serde(rename = "firstPromptReady", default)]
    pub first_prompt_ready: bool,
}

pub struct Monitor<'a> {
    dir: &'a Path,
    start: &'a dyn Fn(i32) -> Option<i64>,
}

impl<'a> Monitor<'a> {
    pub fn new(dir: &'a Path, start: &'a dyn Fn(i32) -> Option<i64>) -> Self {
        Monitor { dir, start }
    }

    fn file(&self, name: String) -> PathBuf {
        self.dir.join(name)
    }

    fn text(&self, name: String) -> Option<String> {
        std::fs::read_to_string(self.file(name)).ok()
    }

    /// Any of the three markers: the metadata file exists, the presence file starts `monitoring:`, or
    /// the account sidecar starts `codex:`. Existence alone counts for the metadata file.
    pub fn is_marked(&self, pid: &str) -> bool {
        if self.file(format!("{pid}{SUFFIX}")).exists() {
            return true;
        }
        if self.text(pid.to_string()).is_some_and(|p| p.starts_with(PRESENCE_PREFIX)) {
            return true;
        }
        self.text(format!("{pid}.account")).is_some_and(|a| a.starts_with("codex:"))
    }

    /// The metadata of a registration whose supervisor (and child, when it has one) are still the
    /// processes that wrote it. A child that cannot be read but was never given a start compares equal,
    /// as `Optional` equality does in the Swift this replaces.
    pub fn read(&self, pid: &str) -> Option<Metadata> {
        let bytes = std::fs::read(self.file(format!("{pid}{SUFFIX}"))).ok()?;
        let m: Metadata = serde_json::from_slice(&bytes).ok()?;
        if m.supervisor_pid.to_string() != pid {
            return None;
        }
        let supervisor_live = (self.start)(m.supervisor_pid) == Some(m.supervisor_start);
        let child_live = m.child_pid.is_none() || m.child_pid.and_then(self.start) == m.child_start;
        (supervisor_live && child_live).then_some(m)
    }

    /// Unmarked sessions have no presence to check. A marked one is live only when its metadata is
    /// readable and the presence file names the very generation the metadata does.
    pub fn presence_is_live(&self, pid: &str) -> bool {
        if !self.is_marked(pid) {
            return true;
        }
        let (Some(m), Some(presence)) = (self.read(pid), self.text(pid.to_string())) else { return false };
        presence == format!("{PRESENCE_PREFIX}{}", m.supervisor_start)
    }

    /// Whether a monitored Codex registration can accept a line at its own terminal. Narrower than
    /// liveness: a legacy registration proves its process exists but has no verified terminal address.
    pub fn supports_direct_send(&self, pid: &str) -> bool {
        let Some(m) = self.read(pid) else { return false };
        m.provider == "codex"
            && self.presence_is_live(pid)
            && m.child_pid.is_some()
            && m.child_start.is_some()
            && valid_input_tty(m.input_tty.as_deref())
    }

    /// Whether this window's supervisor, still the process that wrote its registration with the same child,
    /// says its composer is open to one first prompt, and no conversation is bound to the window yet. Only
    /// an absent binding file counts: a dangling link or a file that cannot be read means a binding exists.
    pub fn first_prompt_ready(&self, pid: &str) -> bool {
        let Some(m) = self.read(pid) else { return false };
        let unbound = matches!(
            std::fs::symlink_metadata(self.file(format!("{pid}.codex-binding"))),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound
        );
        m.provider == "codex" && m.first_prompt_ready && m.child_pid.is_some() && m.child_start.is_some() && self.presence_is_live(pid) && unbound
    }

    /// Why this session's account, model or reload cannot be changed, or None for an unmarked (Claude) one.
    pub fn control_refusal(&self, pid: &str) -> Option<Refusal> {
        if !self.is_marked(pid) {
            return None;
        }
        let message = if self.supports_direct_send(pid) {
            "This Codex session supports monitoring and direct input, not model or reload controls; `tally account <codex account> --session <pid>` hands it to another Codex account, and `tally session clear` reopens it only when this project's default provider is set. Restart with the desired launch settings. Nothing was queued."
        } else {
            "This session supports monitoring only. Restart it to change its account, model, or supervisor version. Nothing was queued."
        };
        Some(Refusal::new(ErrorKind::TargetUnavailable, 3, message))
    }

    /// Why a line cannot be typed into this session, or None when it can. Also what `tally session
    /// clear` asks, since a Codex clear is a reopen that rides the send capability.
    pub fn send_refusal(&self, pid: &str) -> Option<Refusal> {
        if !self.is_marked(pid) || self.supports_direct_send(pid) {
            return None;
        }
        let message = if !self.file(format!("{pid}.codex-binding")).exists() {
            NO_CONVERSATION_YET
        } else if self.first_turn_running(pid) {
            // The hook already bound this child, so trust is not the problem: the terminal is
            // published only after the first native turn completes.
            FIRST_TURN_RUNNING
        } else {
            NO_VERIFIED_TERMINAL
        };
        Some(Refusal::new(ErrorKind::TargetUnavailable, 3, message))
    }

    fn first_turn_running(&self, pid: &str) -> bool {
        let Ok(bytes) = std::fs::read(self.file(format!("{pid}.state"))) else { return false };
        let Ok(serde_json::Value::Object(state)) = serde_json::from_slice(&bytes) else { return false };
        state.get("state").and_then(|s| s.as_str()) == Some("working")
    }

    /// The actions `tally status` advertises. A Codex registration never inherits Claude's account,
    /// model or reload; it lists clear only when `codex_clears` says a clear would reopen it (asked
    /// only then, because answering reads the project default).
    pub fn supported_actions(&self, pid: &str, codex_clears: &dyn Fn() -> bool) -> Vec<&'static str> {
        if !self.is_marked(pid) {
            return vec!["account", "model", "send", "clear", "reload"];
        }
        if !self.supports_direct_send(pid) {
            return if self.first_prompt_ready(pid) { vec!["first_prompt"] } else { vec![] };
        }
        if codex_clears() { vec!["send", "clear"] } else { vec!["send"] }
    }
}

fn valid_input_tty(path: Option<&str>) -> bool {
    let Some(rest) = path.and_then(|p| p.strip_prefix("/dev/")) else { return false };
    !rest.is_empty() && !rest.chars().any(|c| matches!(c, '\0' | '\n' | '\r'))
}

pub const FIRST_TURN_RUNNING: &str =
    "This Codex session's first turn is still running; direct input becomes available once it finishes. Nothing was queued.";

pub const NO_CONVERSATION_YET: &str = "This Codex window has no verified conversation yet. If you have not sent a prompt in that window, send its first prompt there and wait for the turn to finish. If it has already answered, ask the window owner to review the Tally session hooks in Codex with /hooks and reopen the conversation through Tally. Run tally session list to check whether the window now offers type. Nothing was queued.";

pub const NO_VERIFIED_TERMINAL: &str = "Tally could not verify this Codex window's terminal and native turn lifecycle. Let any current turn finish and check SEND in tally session list. If type is still unavailable, ask the window owner to review the Tally session hooks in Codex with /hooks and reopen the conversation through Tally. Nothing was queued.";
