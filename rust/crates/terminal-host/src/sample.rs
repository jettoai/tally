//! One reading of a window's screen: the only code that captures a pane.
//!
//! A SAMPLE IS ONLY AS GOOD AS THE PANE IT WAS TAKEN FROM. Before the capture and again after it the
//! window is checked against what its supervisor published (the sidecar unchanged, the socket the
//! same file, the server, session, pane and pane process the same, the pane alive, the screen mode
//! and size unchanged). Either check failing drops the whole sample: nothing it captured is
//! returned, because a pane that changed in between may be showing someone else's conversation.
//!
//! Reading never types: the tmux client runs with `-N` (never starts a server), `-S <socket>` (only
//! that socket), `-t %N` (only that pane) and one of two subcommands, `display-message -p` and
//! `capture-pane -p`, with stdin closed.

use crate::binding::{self, Binding, Live, Verdict};
use crate::screen;
use crate::tmux;
use std::io::Read;
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// The most one capture may print: 200 rows of an 800-column pane is far under it.
const MAX_STDOUT: usize = 8 * 1024 * 1024;
const MAX_STDERR: usize = 4 * 1024;

/// Why a sample was not delivered.
#[derive(Debug, PartialEq, Eq)]
pub enum Fail {
    /// No private host holds this window (an ordinary terminal, another tmux).
    Unsupported(String),
    /// The window this address named is gone or is not the same one any more.
    Stale(String),
    /// Could not tell: tmux would not answer, said something unreadable, or took too long.
    Failed(String),
}

/// The window an address named, fixed at the start: every sample is compared with it.
pub struct Target {
    binding: Binding,
    state_dir: PathBuf,
    socket: PathBuf,
    socket_id: (u64, u64),
}

impl Target {
    pub fn open(state_dir: &Path, hosts_dir: &Path, supervisor_pid: u32, supervisor_start: &str) -> Result<Target, Fail> {
        let Some(binding) = binding::read(state_dir, supervisor_pid, supervisor_start) else {
            return Err(Fail::Unsupported(
                "this window runs in an ordinary terminal or another tmux, which tally cannot read; \
                 windows started with `tally claude --keep-running` can be read"
                    .into(),
            ));
        };
        let socket = PathBuf::from(&binding.socket);
        let hosts = std::fs::canonicalize(hosts_dir).map_err(|_| Fail::Unsupported("tally has no private tmux hosts directory".into()))?;
        if !socket.starts_with(&hosts) || !valid_pane(&binding.pane_id) {
            return Err(Fail::Unsupported("the published host is not one of tally's own".into()));
        }
        let socket_id = socket_identity(&socket)?;
        Ok(Target { binding, state_dir: state_dir.to_path_buf(), socket, socket_id })
    }
}

fn valid_pane(id: &str) -> bool {
    id.strip_prefix('%').is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
}

fn socket_identity(socket: &Path) -> Result<(u64, u64), Fail> {
    match std::fs::symlink_metadata(socket) {
        Ok(m) if m.file_type().is_socket() => Ok((m.dev(), m.ino())),
        Ok(_) => Err(Fail::Stale("the host's socket path is not a socket any more".into())),
        Err(_) => Err(Fail::Stale("the host's socket is gone".into())),
    }
}

/// `alternate_on`, the pane's size and its scrollback length; everything `tmux::probe` asks follows.
const GEOMETRY: &str = "#{alternate_on}|#{pane_height}|#{pane_width}|#{history_size}";

#[derive(PartialEq, Eq, Debug)]
struct Geometry {
    alternate: bool,
    height: usize,
    width: usize,
    history: usize,
}

fn parse_probe(line: &str) -> Option<(Live, Geometry)> {
    let f: Vec<&str> = line.splitn(5, '|').collect();
    let [alt, h, w, hist, rest] = f[..] else { return None };
    let geometry = Geometry { alternate: alt == "1", height: h.parse().ok()?, width: w.parse().ok()?, history: hist.parse().ok()? };
    Some((tmux::parse(rest)?, geometry))
}

enum RunError {
    Timeout,
    TooLarge,
    Exited(String),
    Other(String),
}

impl RunError {
    /// tmux itself saying the server or pane is not there is a determinate answer; anything else
    /// (no tmux, a hang, an oversized or unreadable reply) is not evidence about the window.
    fn into_fail(self) -> Fail {
        match self {
            RunError::Exited(said)
                if ["no server running", "error connecting", "can't find", "no current"].iter().any(|k| said.contains(k)) =>
            {
                Fail::Stale(format!("the tmux server or pane that held this window is gone ({said})"))
            }
            RunError::Exited(said) => Fail::Failed(format!("tmux said: {said}")),
            RunError::Timeout => Fail::Failed("tmux did not answer within the time for one reading".into()),
            RunError::TooLarge => Fail::Failed("the screen was larger than one reading may be".into()),
            RunError::Other(why) => Fail::Failed(why),
        }
    }
}

/// `tmux -N -u -S <socket> <args>` until it ends or `deadline`, stdout and stderr both drained as it
/// runs (a reply larger than a pipe would otherwise wait for a reader that is waiting for it), the
/// client killed and reaped when it overruns. `args[0]` must be one of the two reading subcommands.
fn run(socket: &Path, args: &[&str], deadline: Instant) -> Result<Vec<u8>, RunError> {
    assert!(matches!(args.first(), Some(&"display-message" | &"capture-pane")), "reading runs only display-message and capture-pane");
    let tmux = tmux::find().ok_or_else(|| RunError::Other("tmux is not installed".into()))?;
    let mut child = Command::new(tmux)
        .args(["-N", "-u", "-S"])
        .arg(socket)
        .args(args)
        .env_remove("TMUX")
        .env_remove("TMUX_PANE")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| RunError::Other(format!("tmux did not start: {e}")))?;
    let (mut out, mut err) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
    let too_large = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = too_large.clone();
    let out_thread = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = (&mut out).take(MAX_STDOUT as u64 + 1).read_to_end(&mut buf);
        flag.store(buf.len() > MAX_STDOUT, std::sync::atomic::Ordering::SeqCst);
        buf
    });
    let err_thread = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = (&mut err).take(MAX_STDERR as u64).read_to_end(&mut buf);
        let _ = std::io::copy(&mut err, &mut std::io::sink());
        buf
    });
    let stop = |child: &mut std::process::Child| {
        let _ = child.kill();
        let _ = child.wait();
    };
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() >= deadline => {
                stop(&mut child);
                return Err(RunError::Timeout);
            }
            Ok(None) if too_large.load(std::sync::atomic::Ordering::SeqCst) => {
                // The reader stopped before the client did: it printed more than may be kept.
                stop(&mut child);
                return Err(RunError::TooLarge);
            }
            Ok(None) => std::thread::sleep(std::time::Duration::from_millis(3)),
            Err(e) => {
                stop(&mut child);
                return Err(RunError::Other(format!("tmux could not be waited for: {e}")));
            }
        }
    };
    let stdout = out_thread.join().unwrap_or_default();
    let stderr = err_thread.join().unwrap_or_default();
    if !status.success() {
        return Err(RunError::Exited(String::from_utf8_lossy(&stderr).trim().to_string()));
    }
    if stdout.len() > MAX_STDOUT {
        return Err(RunError::TooLarge);
    }
    Ok(stdout)
}

/// The window must still be the one published, and alive; its geometry as it is now.
fn check(t: &Target, deadline: Instant) -> Result<(Live, Geometry), Fail> {
    if binding::read(&t.state_dir, t.binding.supervisor_pid, &t.binding.supervisor_start).as_ref() != Some(&t.binding) {
        return Err(Fail::Stale("the host this window published changed".into()));
    }
    if socket_identity(&t.socket)? != t.socket_id {
        return Err(Fail::Stale("the tmux server's socket was replaced".into()));
    }
    let format = format!("{GEOMETRY}|{}", tmux::FORMAT);
    let out = run(&t.socket, &["display-message", "-p", "-t", &t.binding.pane_id, &format], deadline).map_err(RunError::into_fail)?;
    let text = String::from_utf8_lossy(&out);
    let (live, geometry) =
        parse_probe(text.trim_end_matches('\n')).ok_or_else(|| Fail::Failed("tmux answered something unexpected".into()))?;
    match binding::verify(&t.binding, &live) {
        Verdict::Match { .. } => Ok((live, geometry)),
        Verdict::Stale(why) => Err(Fail::Stale(why.into())),
    }
}

pub struct Sample {
    pub screen: Vec<String>,
    /// Oldest first; empty when none was asked for or available.
    pub history: Vec<String>,
    /// False on the alternate screen, which keeps no scrollback.
    pub history_available: bool,
    pub captured_at_ms: u128,
}

/// The screen (every row of the pane as it is now) and, when `history` > 0 and there is any, up to
/// that many scrollback rows. Nothing is returned unless the window passed both checks.
pub fn sample(t: &Target, history: usize, deadline: Instant) -> Result<Sample, Fail> {
    let (live, before) = check(t, deadline)?;
    let pane = t.binding.pane_id.as_str();
    let capture = |args: &[&str]| run(&t.socket, args, deadline).map_err(RunError::into_fail);
    let screen_raw = capture(&["capture-pane", "-p", "-t", pane, "-S", "0"])?;
    let want = if history > 0 && !before.alternate && before.history > 0 { history.min(before.history) } else { 0 };
    let history_raw = if want > 0 {
        capture(&["capture-pane", "-p", "-t", pane, "-S", &format!("-{want}"), "-E", "-1"])?
    } else {
        Vec::new()
    };
    let (after_live, after) = check(t, deadline)?;
    if after_live.session_id != live.session_id {
        return Err(Fail::Stale("the session was replaced while the screen was read".into()));
    }
    if (after.alternate, after.height, after.width) != (before.alternate, before.height, before.width) {
        return Err(Fail::Failed("the screen changed mode or size while it was read".into()));
    }
    let screen = screen::rows(&screen_raw);
    if screen.len() != before.height {
        return Err(Fail::Failed(format!("tmux printed {} rows for a pane of {}", screen.len(), before.height)));
    }
    let mut history_rows = screen::rows(&history_raw);
    if history_rows.len() > want {
        history_rows.drain(..history_rows.len() - want);
    }
    let captured_at_ms = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis());
    Ok(Sample { screen, history: history_rows, history_available: !before.alternate, captured_at_ms })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reply_parses_with_its_geometry_and_a_session_name_holding_the_separator() {
        let (live, g) = parse_probe("1|24|80|312|5719|1796669178|$0|%3|5721|0|0|/dev/ttys004|a|b").unwrap();
        assert_eq!((live.pane_id.as_str(), live.session_name.as_str()), ("%3", "a|b"));
        assert_eq!(g, Geometry { alternate: true, height: 24, width: 80, history: 312 });
        assert!(parse_probe("1|24|80|312|5719|1796669178|$0|%3|5721|0|0").is_none());
    }

    #[test]
    fn only_a_percent_and_digits_name_a_pane() {
        assert!(valid_pane("%0") && valid_pane("%12"));
        for bad in ["", "%", "0", "%a", "%1;x", "$1", "%-1", "%1 "] {
            assert!(!valid_pane(bad), "{bad:?}");
        }
    }
}
