//! UniFFI surface of the terminal-host crate (rust/crates/terminal-host). Swift reads the
//! environment and the state directory, hands them over, and execs the argv that comes back; every
//! decision about whether a window can be reconnected is made in that crate.
use crate::uniffi_sessionsend::FfiSendCandidate;
use crate::uniffi_terminalhost_helpers::{answer, observe_resolution, read_answer};
use std::path::Path;
use tally_session_send as ss;
use tally_terminal_host as th;

use th::desktop::spaces::{Route, Space};

#[derive(uniffi::Record, Debug)]
pub struct FfiHerdrSpace {
    pub id: Option<String>,
    pub name: String,
    pub folder: String,
    pub project: String,
}

impl From<Space> for FfiHerdrSpace {
    fn from(s: Space) -> Self {
        Self { id: s.id, name: s.name, folder: s.folder, project: s.project }
    }
}

/// A desktop click never treats a Tally address as a Herdr address. Only the explicit
/// reconnect action can create a tab. A tab request is not proof of a successful attach.
#[derive(uniffi::Enum, Debug)]
pub enum FfiDesktopJump {
    Direct,
    Pane { id: String },
    Reconnect { address: String, spaces: Vec<FfiHerdrSpace> },
    Document { path: String },
    Requested,
    Unavailable,
}

#[derive(uniffi::Enum)]
pub enum FfiDesktopAction {
    Inspect,
    Confirm,
    Focus,
    Document { address: String, helper: String },
    Open { address: String, space: FfiHerdrSpace, helper: String },
}

#[uniffi::export]
pub fn terminal_host_desktop(
    state_dir: String, home: String, supervisor: u32, start: String, child: u32, app_pid: u32, action: FfiDesktopAction,
) -> FfiDesktopJump {
    use FfiDesktopJump::*;
    use th::{attach, binding, host, proc_tty};
    let dir = Path::new(&state_dir);
    let app = th::desktop::Desktop { home: Path::new(&home), pid: app_pid };
    let tmux = binding::path(dir, supervisor).exists();
    let native = host::native_read(dir, supervisor, &start);
    if !tmux && !host::native_path(dir, supervisor).exists() { return Direct }
    if proc_tty::start_text(supervisor).as_ref() != Some(&start) { return Unavailable }
    if !tmux && native.as_ref().is_some_and(|n| n.kind == host::HostKind::Tty) { return Direct }
    let Some(record) = ss::registry::read(dir, supervisor, &start) else { return Unavailable };
    if record.child_pid != Some(child) || record.child_start.is_none()
        || record.child_start != proc_tty::start_text(child) || !proc_tty::is_same_or_descendant(child, supervisor) {
        return Unavailable;
    }
    if let FfiDesktopAction::Document { address, helper } = action {
        if address == record.address && matches!(attach::plan(dir, supervisor, &start, None), attach::Plan::Exec(_) | attach::Plan::HerdrCore) {
            return th::desktop::attach_document(Path::new(&helper), &address).map_or(Unavailable, |path| Document { path });
        }
        return Unavailable;
    }
    if tmux {
        // A second click must see the space the first one created. Rebuild the
        // candidates here, never trust a menu's old id or its proposed folder.
        static OPEN: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let _guard = if matches!(action, FfiDesktopAction::Open { .. }) {
            let Ok(lock) = OPEN.try_lock() else { return Unavailable };
            Some(lock)
        } else { None };
        let Some(bound) = binding::read(dir, supervisor, &start) else { return Unavailable };
        if !matches!(attach::plan(dir, supervisor, &start, None), attach::Plan::Exec(_)) { return Unavailable }
        let route = app.route(dir, &bound, record.checkout.as_deref(),
            |pid, generation| ss::registry::read(dir, pid, generation)?.checkout,
            matches!(action, FfiDesktopAction::Focus));
        if let FfiDesktopAction::Open { address, space, helper } = action {
            let Some(Route::Choose(choices)) = route else { return Unavailable };
            let target = Space { id: space.id, name: space.name, folder: space.folder, project: space.project };
            if address == record.address && app.reconnect(&choices, &target, Path::new(&helper), &address) {
                return Requested;
            }
            return Unavailable;
        }
        return match route {
            Some(Route::Pane(id)) if matches!(action, FfiDesktopAction::Confirm) && !app.focused(&id) => Unavailable,
            Some(Route::Pane(id)) => Pane { id },
            Some(Route::Choose(choices)) => Reconnect {
                address: record.address, spaces: choices.into_iter().map(Into::into).collect(),
            },
            None => Reconnect { address: record.address, spaces: vec![] },
        };
    }
    if matches!(action, FfiDesktopAction::Open { .. }) { return Unavailable }
    let Some(n) = native.filter(|n| n.kind == host::HostKind::HerdrCore && n.core_bound()) else { return Unavailable };
    match app.pane(&n, supervisor, matches!(action, FfiDesktopAction::Focus)) {
        Some(id) if matches!(action, FfiDesktopAction::Confirm) && !app.focused(&id) => Unavailable,
        Some(id) => Pane { id },
        None => Reconnect { address: record.address, spaces: vec![] },
    }
}

#[uniffi::export]
pub fn terminal_host_preferred(preference: String, previous: Option<String>, system: Option<String>, available: Vec<String>) -> Option<String> {
    th::desktop::preferred(&preference, previous.as_deref(), system.as_deref(), &available).map(str::to_owned)
}

#[derive(uniffi::Record)]
pub struct FfiHostLaunch {
    /// The command line to exec; empty when `error` is set.
    pub argv: Vec<String>,
    pub error: Option<String>,
}

/// The tmux command line that opens one `--keep-running` window running `exe inner_args` in `cwd`.
#[uniffi::export]
pub fn terminal_host_plan_launch(home: String, exe: String, cwd: String, inner_args: Vec<String>) -> FfiHostLaunch {
    let Some(tmux) = th::tmux::find() else {
        return FfiHostLaunch { argv: vec![], error: Some("tmux is not installed; `brew install tmux` provides it".into()) };
    };
    match th::launch::plan(&tmux, &th::launch::hosts_dir(Path::new(&home)), &exe, &cwd, &inner_args) {
        Ok(l) => FfiHostLaunch { argv: l.argv, error: None },
        Err(e) => FfiHostLaunch { argv: vec![], error: Some(e.0) },
    }
}

/// What the supervisor sees of its own surroundings (its environment and its own terminal device).
#[derive(uniffi::Record)]
pub struct FfiHostEnv {
    pub tmux: Option<String>,
    pub tmux_pane: Option<String>,
    pub hc_terminal_id: Option<String>,
    pub hc_terminal_socket: Option<String>,
    pub herdr_env: Option<String>,
    pub herdr_socket_path: Option<String>,
    pub herdr_pane_id: Option<String>,
    pub herdr_workspace_id: Option<String>,
    pub supervisor_tty: Option<String>,
}

/// Record which terminal this supervisor runs in; returns the host name `tally status` will say.
/// Best-effort and cheap when there is nothing to do.
#[uniffi::export]
pub fn terminal_host_publish(
    state_dir: String,
    hosts_dir: String,
    supervisor_pid: u32,
    supervisor_start: String,
    env: FfiHostEnv,
) -> String {
    let env = th::host::HostEnv {
        tmux: env.tmux,
        tmux_pane: env.tmux_pane,
        hc_terminal_id: env.hc_terminal_id,
        hc_terminal_socket: env.hc_terminal_socket,
        herdr_env: env.herdr_env,
        herdr_socket_path: env.herdr_socket_path,
        herdr_pane_id: env.herdr_pane_id,
        herdr_workspace_id: env.herdr_workspace_id,
        supervisor_tty: env.supervisor_tty,
    };
    th::host::publish(Path::new(&state_dir), Path::new(&hosts_dir), supervisor_pid, &supervisor_start, &env)
        .name()
        .to_string()
}

#[derive(uniffi::Record)]
pub struct FfiHostDescription {
    /// `tally_tmux`, `tmux`, `herdr_core`, `herdr_tui`, `tty` or `unknown`.
    pub host: String,
    pub attach: bool,
    pub read_screen: bool,
    pub native_state: bool,
    pub screen_state: bool,
}

/// What `tally status --json` says about the window's host: sidecars and a socket check, no tmux run.
#[uniffi::export]
pub fn terminal_host_describe(state_dir: String, supervisor_pid: u32, supervisor_start: String) -> FfiHostDescription {
    let d = th::host::describe(Path::new(&state_dir), supervisor_pid, &supervisor_start);
    FfiHostDescription {
        host: d.host.name().to_string(),
        attach: d.attach,
        read_screen: d.read_screen,
        native_state: d.native_state,
        screen_state: d.screen_state,
    }
}

#[derive(uniffi::Enum, Clone, Copy, PartialEq, Eq, Debug)]
pub enum FfiHostRefusal {
    UnsupportedHost,
    StaleTarget,
}

#[derive(uniffi::Record)]
pub struct FfiAttachPlan {
    /// The command line to exec; empty when refused.
    pub argv: Vec<String>,
    pub refusal: Option<FfiHostRefusal>,
    /// A herdr Core window: no argv, the caller runs `terminal_host_attach_herdr_core`.
    pub herdr_core: bool,
    /// The sentence a refusal is reported with, starting with its name.
    pub message: String,
    pub exit_code: i32,
}

/// What `tally attach` does for the window whose supervisor is `supervisor_pid`.
#[uniffi::export]
pub fn terminal_host_plan_attach(
    state_dir: String,
    supervisor_pid: u32,
    supervisor_start: String,
    current_tmux: Option<String>,
) -> FfiAttachPlan {
    match th::attach::plan(Path::new(&state_dir), supervisor_pid, &supervisor_start, current_tmux.as_deref()) {
        th::attach::Plan::Exec(argv) => FfiAttachPlan { argv, refusal: None, herdr_core: false, message: String::new(), exit_code: 0 },
        th::attach::Plan::HerdrCore => FfiAttachPlan { argv: vec![], refusal: None, herdr_core: true, message: String::new(), exit_code: 0 },
        th::attach::Plan::Refused(kind, message) => FfiAttachPlan {
            argv: vec![],
            refusal: Some(match kind {
                th::attach::Refusal::UnsupportedHost => FfiHostRefusal::UnsupportedHost,
                th::attach::Refusal::StaleTarget => FfiHostRefusal::StaleTarget,
            }),
            herdr_core: false,
            message,
            exit_code: kind.exit_code(),
        },
    }
}

#[derive(uniffi::Record)]
pub struct FfiViewerEnd {
    pub exit_code: i32,
    /// What to tell the user after the terminal is back to normal; empty for a plain end.
    pub message: String,
}

/// `tally attach` for a herdr Core window: Tally's own viewer, on this process's terminal, until the
/// user detaches or the stream ends. Blocks. Never starts a core.
#[uniffi::export]
pub fn terminal_host_attach_herdr_core(
    state_dir: String,
    supervisor_pid: u32,
    supervisor_start: String,
    caller: Option<String>,
) -> FfiViewerEnd {
    let end = th::viewer::attach(
        Path::new(&state_dir),
        supervisor_pid,
        &supervisor_start,
        caller.as_deref(),
        &th::viewer::TERMINAL,
        &th::herdr_core::REAL,
    );
    FfiViewerEnd { exit_code: end.exit_code, message: end.message }
}

#[derive(uniffi::Record)]
pub struct FfiHerdrAnswer {
    /// `ok`, `gone` (no core answers at that socket) or `failed` (the core said something else).
    pub status: String,
    /// The screen (`terminal_host_herdr_read`) or the terminal's record as JSON (`terminal_host_herdr_get`).
    pub text: String,
}

/// The current screen of a herdr Core terminal, read over its socket: nothing is run, so a core that
/// is not there stays not there.
#[uniffi::export]
pub fn terminal_host_herdr_read(socket: String, terminal: String, timeout_ms: u32) -> FfiHerdrAnswer {
    read_answer(th::herdr_core::read_screen(Path::new(&socket), &terminal, 0, std::time::Duration::from_millis(timeout_ms.into())))
}

/// What `hc get <terminal> --json` prints, read over the socket instead.
#[uniffi::export]
pub fn terminal_host_herdr_get(socket: String, terminal: String, timeout_ms: u32) -> FfiHerdrAnswer {
    answer(th::herdr_core::terminal_json(Path::new(&socket), &terminal, std::time::Duration::from_millis(timeout_ms.into())))
}

#[derive(uniffi::Record)]
pub struct FfiObserveResult {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
}


/// `tally read` (`verb` = "read") and `tally wait-text` (`verb` = "wait-text"): `args` are the words
/// after the verb, `candidates` the roster the address is resolved against.
#[uniffi::export]
pub fn terminal_host_observe(
    verb: String,
    args: Vec<String>,
    state_dir: String,
    hosts_dir: String,
    candidates: Vec<FfiSendCandidate>,
) -> FfiObserveResult {
    let rows = crate::uniffi_sessionsend::rows(candidates);
    let out = th::observe::run_with(&verb, &args, Path::new(&state_dir), Path::new(&hosts_dir), |address| {
        observe_resolution(&rows, address, Path::new(&state_dir))
    });
    FfiObserveResult { exit_code: out.exit_code, stdout: out.stdout, stderr: out.stderr }
}

#[derive(uniffi::Record)]
pub struct FfiKeepRunning {
    /// `not_requested`, `refused` (say `text`, exit 2) or `keep` (the pane runs `inner`).
    pub kind: String,
    pub text: String,
    pub inner: Vec<String>,
}

/// Whether `arguments` ask for a window that outlives its terminal, and if so whether it may be opened.
#[uniffi::export]
pub fn terminal_host_keep_running(arguments: Vec<String>, interactive: bool) -> FfiKeepRunning {
    let (kind, text, inner) = match th::launch_args::decide(&arguments, interactive) {
        th::launch_args::Decision::NotRequested => ("not_requested", String::new(), vec![]),
        th::launch_args::Decision::Refused(text) => ("refused", text, vec![]),
        th::launch_args::Decision::Keep(inner) => ("keep", String::new(), inner),
    };
    FfiKeepRunning { kind: kind.into(), text, inner }
}

/// The sentence a `--keep-running` launch that no supervisor will watch is refused with (exit 2), or None.
#[uniffi::export]
pub fn terminal_host_keep_running_unsupervised(supervision: String, route: String) -> Option<String> {
    th::launch_args::unsupervised(&supervision, &route)
}

/// `tally codex model-resolve ...` (`provider` is the effective one): a tool that answers, not a session.
#[uniffi::export]
pub fn terminal_host_codex_tool_command(provider: String, args: Vec<String>) -> bool {
    th::launch_args::codex_tool_command(&provider, &args)
}

#[derive(uniffi::Record)]
pub struct FfiKeepRunningRefusal {
    pub text: String,
    pub exit_code: i32,
}

/// The sentence and exit code that end a `--keep-running` launch of a tool command, or None.
#[uniffi::export]
pub fn terminal_host_keep_running_tool_refusal(provider: String, args: Vec<String>) -> Option<FfiKeepRunningRefusal> {
    th::launch_args::keep_running_tool_refusal(&provider, &args).map(|(text, exit_code)| FfiKeepRunningRefusal { text, exit_code })
}

/// This process runs in a herdr Core terminal `tally attach` can come back to, shown on the core's socket.
#[uniffi::export]
pub fn terminal_host_inside_bound_core(terminal: Option<String>, socket: Option<String>) -> bool {
    th::launch_args::inside_bound_core(terminal.as_deref(), socket.as_deref())
}

/// The window ended on its own: its recovery record goes.
#[uniffi::export]
pub fn terminal_host_recovery_retire(recovery_dir: String, address: String) {
    th::recovery::retire(Path::new(&recovery_dir), &address);
}

/// A herdr Core pane's record of the conversation it runs, kept in step with what its supervisor
/// sees; true when it was written.
#[uniffi::export]
pub fn terminal_host_restore_record(
    restore_dir: String,
    state_dir: String,
    provider: String,
    conversation: String,
    account: String,
    supervisor_pid: u32,
    supervisor_start: String,
) -> bool {
    let Some(boot) = th::recovery::boot_id() else { return false };
    let w = th::restore_store::Window {
        provider: &provider,
        conversation: &conversation,
        account: &account,
        supervisor_pid,
        supervisor_start: &supervisor_start,
    };
    th::restore_store::record(Path::new(&restore_dir), Path::new(&state_dir), &w, &boot).unwrap_or(false)
}

/// The window ended on its own: its pane's record goes (only if this supervisor wrote it).
#[uniffi::export]
pub fn terminal_host_restore_retire(restore_dir: String, state_dir: String, supervisor_pid: u32, supervisor_start: String) {
    th::restore_store::retire(Path::new(&restore_dir), Path::new(&state_dir), supervisor_pid, &supervisor_start);
}

/// `tally attach --recover`: what can and cannot be reopened, one line each.
#[uniffi::export]
pub fn terminal_host_recovery_list(recovery_dir: String, state_dir: String, accounts: Vec<String>) -> String {
    match th::recovery::boot_id() {
        Some(boot) => th::recovery::list(Path::new(&recovery_dir), Path::new(&state_dir), &boot, &accounts),
        None => "the boot time of this Mac cannot be read, so no window can be shown to predate it\n".into(),
    }
}

#[derive(uniffi::Record)]
pub struct FfiRecovered {
    /// The address of the window that now holds the conversation; empty when `error` is set.
    pub address: String,
    pub error: Option<String>,
}

/// `tally attach --recover <address>`: reopen that window's conversation in a new private tmux.
#[uniffi::export]
pub fn terminal_host_recovery_run(
    recovery_dir: String,
    hosts_dir: String,
    state_dir: String,
    exe: String,
    address: String,
    accounts: Vec<String>,
    wait_ms: u32,
) -> FfiRecovered {
    let fail = |why: String| FfiRecovered { address: String::new(), error: Some(why) };
    let (Some(boot), Some(tmux)) = (th::recovery::boot_id(), th::tmux::find()) else {
        return fail("tmux is not installed, or the boot time of this Mac cannot be read".into());
    };
    let ctx = th::recovery::Ctx {
        dir: Path::new(&recovery_dir),
        state_dir: Path::new(&state_dir),
        hosts_dir: Path::new(&hosts_dir),
        tmux: &tmux,
        exe: &exe,
        boot: &boot,
        accounts: &accounts,
        wait: std::time::Duration::from_millis(wait_ms.into()),
    };
    match th::recovery::recover(&ctx, &address) {
        Ok(address) => FfiRecovered { address, error: None },
        Err(why) => fail(why),
    }
}

