//! Where a window's terminal lives, decided once by its supervisor and published. Only tmux can be
//! reconnected to (`attach`); a herdr window is recorded with its native identity. A herdr Core
//! window is also bound to the exact terminal (`herdr_core::bind`, a direct socket read); nothing
//! here runs `hc` or `herdr`.

use crate::herdr_core::{self, BindFail};
use crate::herdr_tui;
use crate::{binding, tmux, write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const NATIVE_SUFFIX: &str = ".terminal-host-native-v1.json";

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum HostKind {
    /// A pane of a tmux server Tally started for a `--keep-running` window.
    #[default]
    #[serde(rename = "tally_tmux")]
    TallyTmux,
    /// A pane of the user's own tmux.
    #[serde(rename = "tmux")]
    UserTmux,
    #[serde(rename = "herdr_core")]
    HerdrCore,
    #[serde(rename = "herdr_tui")]
    HerdrTui,
    /// An ordinary terminal: nothing to come back to.
    #[serde(rename = "tty")]
    Tty,
    /// A host was claimed (an inherited `$TMUX`) and could not be shown to be this window's.
    #[serde(rename = "unknown")]
    Unknown,
}

impl HostKind {
    pub fn name(self) -> &'static str {
        match self {
            HostKind::TallyTmux => "tally_tmux",
            HostKind::UserTmux => "tmux",
            HostKind::HerdrCore => "herdr_core",
            HostKind::HerdrTui => "herdr_tui",
            HostKind::Tty => "tty",
            HostKind::Unknown => "unknown",
        }
    }
}

/// What the supervisor sees of its own surroundings, read from its environment by the caller.
#[derive(Default, Clone, Debug)]
pub struct HostEnv {
    pub tmux: Option<String>,
    pub tmux_pane: Option<String>,
    pub hc_terminal_id: Option<String>,
    pub hc_terminal_socket: Option<String>,
    pub herdr_env: Option<String>,
    pub herdr_socket_path: Option<String>,
    pub herdr_pane_id: Option<String>,
    pub herdr_workspace_id: Option<String>,
    /// `ttyname(stdin)` of the supervisor.
    pub supervisor_tty: Option<String>,
}

/// The private record of a window that is not a reconnectable tmux pane: which host it claims and,
/// for herdr, its own name for the terminal.
#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Native {
    pub version: u32,
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub kind: HostKind,
    pub socket: Option<String>,
    /// Core: `t5`. TUI: `w1:p2`.
    pub terminal: Option<String>,
    pub workspace: Option<String>,
    /// Core only, once the terminal was shown to be this supervisor's (`herdr_core::bind`): the
    /// core's permanent id, the pid and creation time of the terminal's program, and the terminal
    /// device the supervisor runs on. A record without them cannot be reconnected to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub core_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_pid: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tty: Option<String>,
}

impl Native {
    /// A Core window whose terminal was shown to be this supervisor's: `tally attach` can reconnect.
    pub fn core_bound(&self) -> bool {
        self.kind == HostKind::HerdrCore && self.core_id.is_some()
    }
}

pub fn native_path(state_dir: &Path, pid: u32) -> PathBuf {
    state_dir.join(format!("{pid}{NATIVE_SUFFIX}"))
}

pub fn native_read(state_dir: &Path, pid: u32, supervisor_start: &str) -> Option<Native> {
    let n: Native = serde_json::from_slice(&std::fs::read(native_path(state_dir, pid)).ok()?).ok()?;
    (n.version == 1 && n.supervisor_pid == pid && n.supervisor_start == supervisor_start).then_some(n)
}

fn native_write(state_dir: &Path, n: &Native) -> Result<(), Error> {
    std::fs::create_dir_all(state_dir)?;
    let mut bytes = serde_json::to_vec(n).map_err(|e| Error(e.to_string()))?;
    bytes.push(b'\n');
    write_private_atomic(&native_path(state_dir, n.supervisor_pid), &bytes)
}

/// Keep this supervisor's host record in step: nothing to do once a host is recorded (an `Unknown`
/// one is tried again, since the tmux that could not be asked a moment ago may answer now). A tmux
/// pane is claimed only when its terminal device is this process's own; nested hosts therefore
/// resolve to the innermost one the supervisor really runs in. A herdr Core terminal is claimed from
/// the environment and then asked about on its socket: a terminal that is not on this supervisor's
/// own device is `Unknown`, one that cannot be asked yet (no core listening) stays recorded
/// unbound and is asked again on the next publish. herdr TUI is recorded from its environment alone.
pub fn publish(state_dir: &Path, hosts_dir: &Path, pid: u32, start: &str, env: &HostEnv) -> HostKind {
    publish_with(state_dir, hosts_dir, pid, start, env, &herdr_core::REAL)
}

pub fn publish_with(state_dir: &Path, hosts_dir: &Path, pid: u32, start: &str, env: &HostEnv, world: &herdr_core::World) -> HostKind {
    if let Some(b) = binding::read(state_dir, pid, start) {
        return b.host;
    }
    let settled = |n: &Native| n.kind != HostKind::Unknown && (n.kind != HostKind::HerdrCore || n.core_bound());
    if let Some(n) = native_read(state_dir, pid, start).filter(settled) {
        return n.kind;
    }
    let tmux_claimed = env.tmux.is_some() && env.tmux_pane.is_some();
    if let (Some(t), Some(p), Some(tty)) = (&env.tmux, &env.tmux_pane, &env.supervisor_tty) {
        if let Some(b) = tmux::capture(t, p, hosts_dir, pid, start, tty) {
            return if binding::write(state_dir, &b).is_ok() { b.host } else { HostKind::Unknown };
        }
    }
    let native = |kind, socket: &Option<String>, terminal: &Option<String>| Native {
        version: 1,
        supervisor_pid: pid,
        supervisor_start: start.to_string(),
        kind,
        socket: socket.clone(),
        terminal: terminal.clone(),
        workspace: env.herdr_workspace_id.clone(),
        core_id: None,
        terminal_pid: None,
        created_ms: None,
        tty: None,
    };
    let mut found = match (&env.hc_terminal_id, &env.hc_terminal_socket, &env.herdr_env, &env.herdr_socket_path, &env.herdr_pane_id) {
        (Some(_), Some(_), ..) => native(HostKind::HerdrCore, &env.hc_terminal_socket, &env.hc_terminal_id),
        (_, _, Some(on), Some(_), Some(_)) if on == "1" => native(HostKind::HerdrTui, &env.herdr_socket_path, &env.herdr_pane_id),
        _ if tmux_claimed => native(HostKind::Unknown, &None, &None),
        _ => return HostKind::Tty,
    };
    if let (HostKind::HerdrCore, Some(socket), Some(address), Some(tty)) = (found.kind, &found.socket, &found.terminal, &env.supervisor_tty) {
        match herdr_core::bind(Path::new(socket), address, pid, tty, world) {
            Ok(b) => (found.core_id, found.terminal_pid, found.created_ms, found.tty) = (Some(b.core_id), Some(b.pid), Some(b.created_ms), Some(b.tty)),
            Err(BindFail::NotThis(_)) => found.kind = HostKind::Unknown,
            Err(BindFail::Unreachable(_)) => {}
        }
    }
    if native_write(state_dir, &found).is_ok() { found.kind } else { HostKind::Unknown }
}

/// What `tally status --json` says about a window's host. Reads the sidecars and checks that a tmux
/// socket is still there; runs nothing (status calls it for every window).
#[derive(PartialEq, Eq, Debug)]
pub struct Description {
    pub host: HostKind,
    /// `tally attach` can reconnect right now (a tmux socket that exists).
    pub attach: bool,
    /// `tally read` and `tally wait-text` can look at its screen: only a Tally-owned tmux, whose
    /// socket this crate may query.
    pub read_screen: bool,
    pub native_state: bool,
    pub screen_state: bool,
}

pub fn describe(state_dir: &Path, pid: u32, start: &str) -> Description {
    describe_with(state_dir, pid, start, &herdr_core::REAL)
}

/// How long `describe` waits on a herdr TUI server for one answer.
const TUI_ASK: Duration = Duration::from_millis(500);

/// The pane a herdr TUI window is on right now: the one pane on the supervisor's own terminal
/// device, None when there is not exactly one or herdr cannot be asked.
pub fn tui_pane(n: &Native, supervisor_pid: u32, world: &herdr_core::World) -> Option<herdr_tui::Pane> {
    let (socket, tty) = (n.socket.as_deref().filter(|s| Path::new(s).exists())?, (world.tty_of)(supervisor_pid)?);
    herdr_tui::locate(Path::new(socket), &tty, n.terminal.as_deref(), world, TUI_ASK)
}

pub fn describe_with(state_dir: &Path, pid: u32, start: &str, world: &herdr_core::World) -> Description {
    let quiet = |host, attach, read_screen| Description { host, attach, read_screen, native_state: false, screen_state: false };
    if let Some(b) = binding::read(state_dir, pid, start) {
        let there = Path::new(&b.socket).exists();
        return quiet(b.host, there, there && b.host == HostKind::TallyTmux);
    }
    let Some(n) = native_read(state_dir, pid, start) else { return quiet(HostKind::Tty, false, false) };
    // A herdr TUI window is looked at, never reconnected: its screen is readable when exactly one
    // pane is on its terminal, and herdr's own agent status is worth reading once it names an agent.
    if n.kind == HostKind::HerdrTui {
        let pane = tui_pane(&n, pid, world);
        let screen_state = pane.is_some();
        return Description {
            native_state: pane.is_some_and(|p| p.agent_status != "unknown"),
            screen_state,
            ..quiet(HostKind::HerdrTui, false, false)
        };
    }
    // A bound Core window is reconnected to over its socket: there when the socket file is.
    quiet(n.kind, n.core_bound() && n.socket.as_deref().is_some_and(|s| Path::new(s).exists()), false)
}

/// The sentence for a herdr TUI window whose pane was found by its terminal device: the CURRENT
/// pane id and workspace, which may differ from the ones published (a moved pane gets a new id).
pub fn tui_refusal(pane: &herdr_tui::Pane) -> String {
    format!(
        "this window runs in herdr pane {} (workspace {}); open herdr and select that pane (tally cannot reconnect a herdr pane)",
        pane.pane_id, pane.workspace_id
    )
}

/// The sentence `tally attach` refuses a herdr or unidentified window with.
pub fn native_refusal(n: &Native) -> String {
    let id = n.terminal.as_deref().unwrap_or("?");
    match n.kind {
        HostKind::HerdrCore => format!(
            "this window runs in herdr core terminal {id} on {}; reconnect with: hc attach {id} (tally has not verified it is still there)",
            n.socket.as_deref().unwrap_or("?")
        ),
        HostKind::HerdrTui => format!(
            "this window runs in herdr pane {id} (workspace {}); open herdr and select that pane (tally has not verified it is still there)",
            n.workspace.as_deref().unwrap_or("?")
        ),
        _ => "the terminal this window started in could not be identified".into(),
    }
}
