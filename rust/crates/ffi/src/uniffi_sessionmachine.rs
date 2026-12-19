//! UniFFI surface of `session-send::machine`: the one entry `tally session machine <op>` goes through.
//! Swift gathers the roster and hands it over as an op; what comes back is the document to print or the
//! error to say. A send is two calls (`delivered` None, then the document the exact send printed):
//! Rust registers the request before anything is queued and again when the result is stored.
//! A launch is two calls too: `LaunchBegin` validates and registers, then the caller runs its own
//! preflight in the directory it was told (`preflight_cwd`) and calls `LaunchRun` with the answer.
use crate::uniffi_sessionlist::{list_rows, FfiListRow};
use crate::uniffi_sessionsend::{FfiSendCandidate, FfiSendPin};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use tally_session_send as ss;
use tally_terminal_host as th;

#[derive(uniffi::Enum)]
pub enum FfiMachineOp {
    /// `tally session machine list --json`. `counter_dir` is `~/.tally/session-send`, where the node id lives.
    List {
        rows: Vec<FfiListRow>,
        self_supervisor_pid: Option<u32>,
        state_dir: String,
        counter_dir: String,
        cli_version: Option<String>,
        cli_build: Option<String>,
    },
    /// `tally session machine send --json`: `payload` is the stdin JSON, `delivered` the document the
    /// exact send printed (None on the first call).
    Send { payload: String, state_dir: String, counter_dir: String, max_line_bytes: u32, delivered: Option<String> },
    /// `tally session machine result --request <id> --json [--node <id>]`.
    Result { request_id: String, node_id: Option<String>, state_dir: String, counter_dir: String },
    /// `tally session machine launch --json`, first call: `payload` is the stdin JSON.
    LaunchBegin { payload: String, state_dir: String, counter_dir: String },
    /// Second call, once the preflight ran: `refusal` is its sentence (None when it passed), `home` the
    /// user's home (the window's private tmux server lives under `~/.tally/hosts`), `exe` this tally.
    LaunchRun { payload: String, state_dir: String, counter_dir: String, home: String, exe: String, refusal: Option<String> },
}

/// A line for Swift to type through the exact send with `pin`.
#[derive(uniffi::Record)]
pub struct FfiMachineDelivery {
    pub pin: FfiSendPin,
    pub line: String,
}

#[derive(uniffi::Record, Default)]
pub struct FfiMachineReply {
    /// The document, empty when `error` is set.
    pub body: String,
    pub error: Option<String>,
    /// Set instead of `body` while a send still has to be typed.
    pub deliver: Option<FfiMachineDelivery>,
    /// Set instead of `body` while a launch still has to pass its preflight, run in this directory.
    pub preflight_cwd: Option<String>,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64)
}

fn failed(what: &str, e: ss::Error) -> FfiMachineReply {
    FfiMachineReply { error: Some(format!("{what}: {e:?}")), ..Default::default() }
}

fn said(body: String) -> FfiMachineReply {
    FfiMachineReply { body, ..Default::default() }
}

/// The terminal-host crate as the launch core sees it: a detached private tmux server running
/// `exe claude --new`, found again through the host binding its supervisor publishes.
struct RealHost {
    hosts: PathBuf,
    exe: String,
    state_dir: PathBuf,
}

impl ss::machine_launch::Host for RealHost {
    fn plan(&self, cwd: &str) -> Result<ss::machine_launch::Planned, String> {
        let tmux = th::tmux::find().ok_or("tmux is not installed; `brew install tmux` provides it")?;
        let inner = ["claude", "--new"].map(String::from);
        let l = th::launch::plan_detached(&tmux, &self.hosts, &self.exe, cwd, &inner).map_err(|e| e.0)?;
        Ok(ss::machine_launch::Planned { socket: l.socket.to_string_lossy().into_owned(), session: l.session, argv: l.argv })
    }
    fn start(&self, argv: &[String]) -> Result<(), String> {
        // No terminal and no inherited stdio: the server must not keep the caller's ssh channel open.
        let status = Command::new(&argv[0]).args(&argv[1..]).env_remove("TMUX").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status();
        match status {
            Ok(s) if s.success() => Ok(()),
            Ok(s) => Err(format!("tmux exited with {s}")),
            Err(e) => Err(e.to_string()),
        }
    }
    fn server_alive(&self, socket: &str) -> Option<bool> {
        th::tmux::alive(Path::new(socket))
    }
    fn supervisor_of(&self, socket: &str) -> Option<(u32, String)> {
        th::binding::find_by_socket(&self.state_dir, socket).map(|b| (b.supervisor_pid, b.supervisor_start))
    }
}

#[uniffi::export]
pub fn ffi_session_machine(op: FfiMachineOp) -> FfiMachineReply {
    match op {
        FfiMachineOp::List { rows, self_supervisor_pid, state_dir, counter_dir, cli_version, cli_build } => {
            match ss::machine::node_id(Path::new(&counter_dir)) {
                Ok(node_id) => {
                    let who = ss::machine::LocalIdentity { node_id, cli_version, cli_build };
                    said(ss::machine::render_json(&list_rows(rows), self_supervisor_pid, Path::new(&state_dir), &who))
                }
                Err(e) => failed("Could not read or create this Mac's node id", e),
            }
        }
        FfiMachineOp::Send { payload, state_dir, counter_dir, max_line_bytes, delivered } => {
            let ctx = ss::machine_send::Ctx { counter_dir: Path::new(&counter_dir), state_dir: Path::new(&state_dir), max_line_bytes: max_line_bytes as usize };
            match delivered {
                None => match ss::machine_send::send_begin(&ctx, &payload, now_ms()) {
                    Ok(ss::machine_send::Step::Reply(body)) => said(body),
                    Ok(ss::machine_send::Step::Deliver { pin, line }) => {
                        FfiMachineReply { deliver: Some(FfiMachineDelivery { pin: pin.into(), line }), ..Default::default() }
                    }
                    Err(e) => failed("Could not register the request", e),
                },
                Some(document) => ss::machine_send::send_finish(&ctx, &payload, &document).map_or_else(|e| failed("Could not store the result", e), said),
            }
        }
        FfiMachineOp::Result { request_id, node_id, state_dir, counter_dir } => {
            let (ctx, host) = launch_parts(&state_dir, &counter_dir, "", "");
            ss::machine_launch::result_reply(&ctx, &host, &request_id, node_id.as_deref(), now_ms()).map_or_else(|e| failed("Could not read the request record", e), said)
        }
        FfiMachineOp::LaunchBegin { payload, state_dir, counter_dir } => {
            let (ctx, host) = launch_parts(&state_dir, &counter_dir, "", "");
            match ss::machine_launch::launch_begin(&ctx, &host, &payload, now_ms()) {
                Ok(ss::machine_launch::Step::Reply(body)) => said(body),
                Ok(ss::machine_launch::Step::Preflight { cwd }) => FfiMachineReply { preflight_cwd: Some(cwd), ..Default::default() },
                Err(e) => failed("Could not register the launch", e),
            }
        }
        FfiMachineOp::LaunchRun { payload, state_dir, counter_dir, home, exe, refusal } => {
            let (ctx, host) = launch_parts(&state_dir, &counter_dir, &home, &exe);
            ss::machine_launch::launch_run(&ctx, &host, &payload, refusal.as_deref(), now_ms()).map_or_else(|e| failed("Could not start the window", e), said)
        }
    }
}

/// Which window `tally session machine attach` may attach to: the Rust decision, `kind` set when none.
#[derive(uniffi::Record)]
pub struct FfiAttachPick {
    pub supervisor_pid: u32,
    pub supervisor_start: String,
    pub kind: Option<String>,
    /// The refusal sentence (starts with `kind`), or the node id error.
    pub message: String,
    pub exit_code: i32,
}

#[uniffi::export]
pub fn ffi_machine_attach_pick(
    candidates: Vec<FfiSendCandidate>,
    counter_dir: String,
    node_id: String,
    address: String,
    supervisor_pid: u32,
    supervisor_start: String,
) -> FfiAttachPick {
    let refused = |kind: &str, message: String, exit_code: i32| FfiAttachPick { supervisor_pid: 0, supervisor_start: String::new(), kind: Some(kind.into()), message, exit_code };
    let local = match ss::machine::node_id(Path::new(&counter_dir)) {
        Ok(local) => local,
        Err(e) => return refused("node_unreadable", format!("node_unreadable: could not read this Mac's node id ({e:?})"), 1),
    };
    let want = ss::machine_attach::Expected { node_id: &node_id, address: &address, supervisor_pid, supervisor_start: &supervisor_start };
    match ss::machine_attach::pick(&local, &crate::uniffi_sessionsend::rows(candidates), &want) {
        Ok(key) => FfiAttachPick { supervisor_pid: key.pid, supervisor_start: key.start, kind: None, message: String::new(), exit_code: 0 },
        Err(r) => refused(r.kind, r.message, r.exit_code),
    }
}

fn launch_parts<'a>(state_dir: &'a str, counter_dir: &'a str, home: &str, exe: &str) -> (ss::machine_launch::Ctx<'a>, RealHost) {
    let ctx = ss::machine_launch::Ctx { counter_dir: Path::new(counter_dir), state_dir: Path::new(state_dir), wait_ms: ss::machine_launch::WAIT_MS, poll_ms: ss::machine_launch::POLL_MS };
    (ctx, RealHost { hosts: th::launch::hosts_dir(Path::new(home)), exe: exe.into(), state_dir: PathBuf::from(state_dir) })
}

#[cfg(test)]
mod tests {
    use super::*;
    use ss::machine_launch as ml;

    /// The real host end to end with a real tmux and a fake `tally`: the window starts detached under
    /// the environment of a non-interactive ssh, its pane is a terminal, and its server outlives the
    /// call that started it. Only the server this test made is ever killed (by its own socket).
    #[test]
    fn a_launch_through_the_real_host_leaves_a_live_window_with_a_terminal() {
        let root = PathBuf::from(format!("/private/tmp/m8-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let (home, state, counter) = (root.join("home"), root.join("state"), root.join("counter"));
        std::fs::create_dir_all(&state).unwrap();
        let exe = root.join("fake-tally");
        let script = format!(
            "#!/bin/sh\n[ -t 0 ] && [ -t 1 ] && echo yes > {r}/tty || echo no > {r}/tty\nsock=${{TMUX%%,*}}\n\
             printf '{{\"version\":1,\"address\":\"t7\",\"supervisorPid\":%s,\"supervisorStart\":\"st\",\"provider\":\"claude\",\"checkout\":null,\"phase\":\"idle\",\"childPid\":1,\"childStart\":\"c\",\"conversationId\":null,\"bindingId\":\"bind-1\",\"exact\":true,\"interrupt\":true}}\\n' $$ > {s}/$$.send-address-v1.json\n\
             printf '{{\"version\":1,\"supervisorPid\":%s,\"supervisorStart\":\"st\",\"socket\":\"%s\",\"serverPid\":1,\"serverStart\":\"1\",\"session\":\"s\",\"paneId\":\"%%0\",\"panePid\":%s}}\\n' $$ \"$sock\" $$ > {s}/$$.terminal-host-v1.json\nexec sleep 300\n",
            r = root.display(),
            s = state.display()
        );
        std::fs::write(&exe, script).unwrap();
        std::fs::set_permissions(&exe, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        // What a non-interactive ssh gives: no TMUX, and a PATH with neither tmux nor claude on it.
        std::env::remove_var("TMUX");
        std::env::set_var("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
        let host = RealHost { hosts: th::launch::hosts_dir(&home), exe: exe.to_string_lossy().into_owned(), state_dir: state.clone() };
        let ctx = ml::Ctx { counter_dir: &counter, state_dir: &state, wait_ms: 10_000, poll_ms: 50 };
        let node = ss::machine::node_id(&counter).unwrap();
        let cwd = root.join("work dir");
        std::fs::create_dir_all(cwd.join(".git")).unwrap();
        let id = format!("{}-aaaaaaaa-bbbb-4ccc-8ddd-000000000001", now_ms());
        let payload = serde_json::json!({"nodeId": node, "requestId": id, "provider": "claude", "cwd": cwd}).to_string();
        let step = ml::launch_begin(&ctx, &host, &payload, now_ms()).unwrap();
        assert!(matches!(step, ml::Step::Preflight { .. }));
        let reply = ml::launch_run(&ctx, &host, &payload, None, now_ms()).unwrap();
        let socket = std::fs::read_dir(th::launch::hosts_dir(&home)).into_iter().flatten().flatten().map(|e| e.path()).find(|p| p.extension().is_some_and(|x| x == "sock"));
        let alive = socket.as_deref().and_then(th::tmux::alive) == Some(true);
        let doc: serde_json::Value = serde_json::from_str(&reply).unwrap();
        println!("launch reply: {reply}");
        let tty = std::fs::read_to_string(root.join("tty")).unwrap_or_default();
        if let Some(sock) = &socket {
            let _ = Command::new(th::tmux::find().unwrap()).arg("-S").arg(sock).arg("kill-server").stdin(Stdio::null()).output();
        }
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!((doc["state"].as_str(), doc["address"].as_str(), doc["bindingId"].as_str()), (Some("started"), Some("t7"), Some("bind-1")), "{doc}");
        assert!(alive, "the window's server ended with the call that started it");
        assert_eq!(tty.trim(), "yes", "the pane had no terminal");
    }
}
