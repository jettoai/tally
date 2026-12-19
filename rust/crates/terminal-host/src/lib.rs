//! A window that outlives the terminal showing it: one private tmux server per `--keep-running`
//! window, the binding its supervisor publishes, and the check `tally attach` runs before it
//! reconnects.
//!
//! The Swift CLI (TallyCLI/TerminalHostCommand.swift) hands this crate what it read (the
//! environment, the state directory) and acts on what comes back (an argv to exec, or a refusal).
//!
//! - `launch`: the tmux command line that starts the window's own server (`~/.tally/hosts/`).
//! - `binding`: the sidecar `<pid>.terminal-host-v1.json` and the pure comparison against a live pane.
//! - `host`: which terminal a window runs in (a Tally tmux, the user's own tmux, herdr, or none)
//!   and what `tally status` says about it; a herdr Core terminal is also bound to its exact terminal.
//! - `tmux`: the only place tmux is run (queries a pane, never starts a server).
//! - `launch_args`: whether `--keep-running` may open a window, and the words of each refusal.
//! - `recovery`: the record a kept window leaves and `tally attach --recover`.
//! - `restore_store`: which conversation each herdr Core pane ran, kept across a reboot, and what a pane resumes.
//! - `claude_start`: the SessionStart hook a supervisor injects into one spawn of Claude Code, and the private socket that carries its report back.
//! - `resume_claim`: the one-writer lock of a conversation (provider and full id) and who holds it.
//! - `identity`: which evidence may name a conversation that is then written under (a file time never may).
//! - `start_mode`: the one reading of a launch's start mode (picker, id, continue, fork, print), what a relaunch carries, and the argument-arity table.
//! - `restart_request`: a switch or model request a dead supervisor left, taken over by the next window that resumes its conversation.
//! - `attach`: the decision `tally attach` ends in.
//! - `handoff`: the snapshot that commits an account hand-off as one unit (state machine, locked atomic writes, import and export of the old stores).
//! - `handoff_exit`: what the supervisor says when a conversation it moved to another account ends within seconds.
//! - `herdr_core`, `frame`, `viewer`, `proc_tty`: herdr Core over its own socket (never `hc`): the
//!   questions Tally asks it, the framed protocol, the viewer that reconnects a Core window after
//!   the identity of its terminal has been shown on the same connection, and what the kernel says.
//! - `herdr_tui`: a herdr TUI window, which tally only looks at: the one pane on the window's own terminal
//!   (found by device, never by the pane id it started with) and that pane's screen; no attach, no focus.
//! - `observe`, `sample`, `screen`: `tally read` and `tally wait-text`, which look at a window's screen
//!   and never type into it.
//!
//! A STALE BINDING IS NEVER REPAIRED OR GUESSED AT. If the server, its start time, the pane or the
//! pane's process is not exactly what the supervisor published, attach refuses with `stale_target`;
//! there is no "nearest window" to fall back to, because attaching to a neighbour shows someone
//! else's conversation under this address.

pub mod attach;
pub mod binding;
pub mod claude_start;
pub mod desktop;
pub mod frame;
pub mod handoff;
pub mod handoff_exit;
pub mod herdr_core;
pub mod herdr_tui;
pub mod herdr_write;
pub mod host;
pub mod identity;
pub mod launch;
pub mod launch_args;
pub mod observe;
pub mod proc_tty;
pub mod recovery;
pub mod restart_request;
pub mod restore_store;
pub mod resume_claim;
pub mod sample;
pub mod screen;
pub mod start_mode;
pub mod tmux;
pub mod viewer;

#[derive(Debug, PartialEq, Eq)]
pub struct Error(pub String);

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error(e.to_string())
    }
}

/// `n` random bytes as lowercase hex, from the kernel.
pub(crate) fn random_hex(n: usize) -> Result<String, Error> {
    use std::io::Read;
    let mut b = vec![0u8; n];
    std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b))?;
    Ok(b.iter().map(|x| format!("{x:02x}")).collect())
}

/// Temp file beside `target`, then rename over it; owner-only.
pub(crate) fn write_private_atomic(target: &std::path::Path, bytes: &[u8]) -> Result<(), Error> {
    use std::io::Write;
    let dir = target.parent().ok_or_else(|| Error("no parent directory".into()))?;
    let tmp = dir.join(format!(".tmp-{}", random_hex(8)?));
    let mut options = std::fs::OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut f = options.create_new(true).write(true).open(&tmp)?;
    let done = f.write_all(bytes).and_then(|()| std::fs::rename(&tmp, target));
    if let Err(e) = done {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}
