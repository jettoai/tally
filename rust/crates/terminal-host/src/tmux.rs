//! The one place tmux is run. Only queries a server that is already there: nothing here can start
//! a server (`display-message` against a missing socket fails, and the socket file is checked first).

use crate::binding::{Binding, Live, VERSION};
use crate::host::HostKind;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const TIMEOUT: Duration = Duration::from_secs(3);

/// `$TALLY_TMUX` when it names a file (a test seam: other code in a process may have replaced PATH),
/// else tmux on PATH, else where Homebrew and the system put it.
pub fn find() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("TALLY_TMUX").map(PathBuf::from).filter(|p| p.is_file()) {
        return Some(p);
    }
    let path = std::env::var_os("PATH").unwrap_or_default();
    let mut dirs: Vec<PathBuf> = std::env::split_paths(&path).collect();
    dirs.extend(["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].map(PathBuf::from));
    dirs.into_iter().map(|d| d.join("tmux")).find(|p| p.is_file())
}

/// Run `tmux -S <socket> args...` and return stdout, or why it could not (a stale-window message
/// quotes it, so the reason is never lost).
fn run(socket: &Path, args: &[&str]) -> Result<String, String> {
    let tmux = find().ok_or("tmux is not installed")?;
    let mut child = Command::new(tmux)
        .arg("-S")
        .arg(socket)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("tmux did not start: {e}"))?;
    let started = Instant::now();
    loop {
        match child.try_wait().map_err(|e| format!("tmux could not be waited for: {e}"))? {
            Some(_) => break,
            None if started.elapsed() > TIMEOUT => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("tmux did not answer in time".into());
            }
            None => std::thread::sleep(Duration::from_millis(5)),
        }
    }
    let output = child.wait_with_output().map_err(|e| format!("tmux output unreadable: {e}"))?;
    if !output.status.success() {
        let said = String::from_utf8_lossy(&output.stderr);
        return Err(format!("tmux said: {}", said.trim()));
    }
    String::from_utf8(output.stdout).map_err(|e| e.to_string())
}

/// Whether a tmux server is behind `socket`: Some(true) up, Some(false) gone (no socket file, or a file
/// nobody listens on), None when that cannot be told. Connecting is enough and starts no process: a
/// stopped or busy server still takes the connection into its listen queue, a dead one leaves its socket
/// file and refuses. Blind spot: macOS also refuses once ~127 connections sit unanswered in that queue
/// (tmux's own client then says "no server running" too), so a server stopped through that many asks
/// reads as gone; a launch asks at most ~48 times. Linux would block there instead.
pub fn alive(socket: &Path) -> Option<bool> {
    use std::io::ErrorKind::{ConnectionRefused, NotFound};
    match std::os::unix::net::UnixStream::connect(socket) {
        Ok(_) => Some(true),
        Err(e) if matches!(e.kind(), NotFound | ConnectionRefused) => Some(false),
        Err(_) => None,
    }
}

/// `|` between the fields, and the session name (the one free-text field) last. A control character
/// such as a tab is printed as `_` by a tmux client that is not in a UTF-8 locale, which is what a
/// supervisor started from a GUI or a hook has; a printable separator survives any locale.
pub(crate) const FORMAT: &str = "#{pid}|#{start_time}|#{session_id}|#{pane_id}|#{pane_pid}|#{pane_dead}|#{session_attached}|#{pane_tty}|#{session_name}";

/// What the server on `socket` says about `pane_id`; an error when the socket is gone, the server
/// does not answer, or it has no such pane.
pub fn probe(socket: &Path, pane_id: &str) -> Result<Live, String> {
    if !socket.exists() {
        return Err("its socket is gone".into());
    }
    let out = run(socket, &["display-message", "-p", "-t", pane_id, FORMAT])?;
    parse(out.trim_end_matches('\n')).ok_or_else(|| format!("tmux answered something unexpected: {out:?}"))
}

/// Only an attached client displaying this exact pane can already be its viewer.
pub fn pane_clients(binding: &Binding) -> Option<Vec<u32>> {
    let socket = Path::new(&binding.socket);
    let out = run(socket, &["list-clients", "-F", "#{pid}|#{start_time}|#{pane_id}|#{client_pid}"]).ok()?;
    let mut clients = Vec::new();
    for line in out.lines() {
        let mut fields = line.split('|');
        if fields.next()?.parse::<u32>().ok()? != binding.server_pid || fields.next()? != binding.server_start {
            return None;
        }
        if fields.next()? == binding.pane_id {
            clients.push(fields.next()?.parse().ok()?);
        }
    }
    Some(clients)
}

pub(crate) fn parse(line: &str) -> Option<Live> {
    let f: Vec<&str> = line.splitn(9, '|').collect();
    let [pid, start, sid, pane, pane_pid, dead, attached, tty, name] = f[..] else { return None };
    Some(Live {
        server_pid: pid.parse().ok()?,
        server_start: start.to_string(),
        session_name: name.to_string(),
        session_id: sid.to_string(),
        pane_id: pane.to_string(),
        pane_pid: pane_pid.parse().ok()?,
        pane_dead: dead == "1",
        pane_tty: tty.to_string(),
        attached: attached.parse().ok()?,
    })
}

/// The binding for the pane this process runs in. `$TMUX` is `<socket>,<server pid>,<session index>`
/// and both it and `$TMUX_PANE` are inherited, so they prove nothing alone: the pane's terminal
/// device must be the one this process runs on (`supervisor_tty`). A stale environment, a pane that
/// is somebody else's, or a server that answers differently all give None. A socket under
/// `hosts_dir` is one of ours; any other is the user's own tmux, held by the same rules.
pub fn capture(
    tmux_env: &str,
    pane_env: &str,
    hosts_dir: &Path,
    supervisor_pid: u32,
    supervisor_start: &str,
    supervisor_tty: &str,
) -> Option<Binding> {
    let mut parts = tmux_env.split(',');
    let socket = std::fs::canonicalize(parts.next()?).ok()?;
    let env_server_pid: u32 = parts.next()?.parse().ok()?;
    let live = probe(&socket, pane_env).ok()?;
    if live.server_pid != env_server_pid || live.pane_tty != supervisor_tty {
        return None;
    }
    let ours = std::fs::canonicalize(hosts_dir).is_ok_and(|h| socket.starts_with(h));
    Some(Binding {
        version: VERSION,
        supervisor_pid,
        supervisor_start: supervisor_start.to_string(),
        socket: socket.to_string_lossy().into_owned(),
        server_pid: live.server_pid,
        server_start: live.server_start,
        session: live.session_name,
        pane_id: live.pane_id,
        pane_pid: live.pane_pid,
        host: if ours { HostKind::TallyTmux } else { HostKind::UserTmux },
        pane_tty: Some(live.pane_tty),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A tmux client outside a UTF-8 locale prints a control character such as a tab as `_`, which
    /// joined a whole answer into one string when a supervisor suite ran the probe. The separator
    /// must be printable, and the one free-text field (the session name) must come last.
    #[test]
    fn the_probe_format_is_separated_by_a_printable_character() {
        assert!(!FORMAT.chars().any(char::is_control));
        assert!(FORMAT.ends_with("#{session_name}"));
    }

    #[test]
    fn a_reply_parses_into_its_fields_and_keeps_a_session_name_that_contains_the_separator() {
        let live = parse("5719|1796669178|$0|%0|5721|0|2|/dev/ttys004|a|b").unwrap();
        assert_eq!(
            (live.server_pid, live.server_start.as_str(), live.session_id.as_str(), live.pane_id.as_str()),
            (5719, "1796669178", "$0", "%0")
        );
        assert_eq!((live.pane_pid, live.pane_dead, live.attached, live.session_name.as_str()), (5721, false, 2, "a|b"));
        assert_eq!(live.pane_tty, "/dev/ttys004");
        assert!(parse("5719_1796669178_x").is_none());
    }
}
