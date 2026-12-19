//! The tmux command line that opens one `--keep-running` window: its own server on a random socket
//! under `~/.tally/hosts/`, one session, one pane running this very `tally` binary again with the
//! `--keep-running` flag gone. The server is started by this command, so the pane inherits the
//! launcher's environment and working directory and nothing has to be carried over separately.

use crate::{random_hex, write_private_atomic, Error};
use std::path::{Path, PathBuf};

/// Settings every host server gets, from a file because they cannot ride on the command line: a
/// `;` or a word ending in `;` among the pane's own arguments would be read by tmux as a command
/// separator. No `destroy-unattached`: closing the terminal only detaches.
const CONFIG: &str = "set-option -g status off\nset-option -g escape-time 0\n";

#[derive(Debug, PartialEq, Eq)]
pub struct Launch {
    pub socket: PathBuf,
    pub session: String,
    pub argv: Vec<String>,
}

/// `<home>/.tally/hosts`.
pub fn hosts_dir(home: &Path) -> PathBuf {
    home.join(".tally").join("hosts")
}

fn private_dir(dir: &Path) -> Result<(), Error> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    std::fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
    Ok(())
}

/// Create the hosts directory and the config, pick a fresh socket and session name, and return the
/// argv to exec. `tmux` is the binary, `exe` this tally, `inner_args` its arguments in the pane.
pub fn plan(tmux: &Path, hosts: &Path, exe: &str, cwd: &str, inner_args: &[String]) -> Result<Launch, Error> {
    let command = std::iter::once(exe).chain(inner_args.iter().map(String::as_str)).map(String::from).collect();
    build(tmux, hosts, cwd, command, false)
}

/// The size a window started with no terminal attached gets (tmux's default without a client is 80x24).
pub const DETACHED_COLS: &str = "120";
pub const DETACHED_ROWS: &str = "40";

/// `plan` for a window nobody is looking at yet (`tmux new-session -d`): the same command line plus
/// `-d` and a size, so a launch with no terminal at all (an ssh without a tty) can start one. Such a
/// launch comes from an ssh whose PATH is the four system folders, so the pane runs the person's
/// login shell, which `exec`s this tally once their profile has set the PATH up.
pub fn plan_detached(tmux: &Path, hosts: &Path, exe: &str, cwd: &str, inner_args: &[String]) -> Result<Launch, Error> {
    plan_detached_under(std::env::var("SHELL").ok().as_deref(), tmux, hosts, exe, cwd, inner_args)
}

/// `plan_detached` with the shell given: `shell` when it is an absolute path to a file, else `/bin/zsh`.
pub fn plan_detached_under(shell: Option<&str>, tmux: &Path, hosts: &Path, exe: &str, cwd: &str, inner_args: &[String]) -> Result<Launch, Error> {
    let shell = shell.filter(|s| s.starts_with('/') && Path::new(s).is_file()).unwrap_or("/bin/zsh");
    let words: Vec<String> = std::iter::once(exe).chain(inner_args.iter().map(String::as_str)).map(shell_quote).collect();
    build(tmux, hosts, cwd, vec![shell.into(), "-lic".into(), format!("exec {}", words.join(" "))], true)
}

/// One word for a POSIX shell: single-quoted, each embedded `'` closed, escaped and reopened.
pub fn shell_quote(word: &str) -> String {
    format!("'{}'", word.replace('\'', "'\\''"))
}

fn build(tmux: &Path, hosts: &Path, cwd: &str, command: Vec<String>, detached: bool) -> Result<Launch, Error> {
    private_dir(hosts)?;
    let config = hosts.join("tmux.conf");
    if std::fs::read_to_string(&config).ok().as_deref() != Some(CONFIG) {
        write_private_atomic(&config, CONFIG.as_bytes())?;
    }
    // Short on purpose: a unix socket path may not pass ~104 bytes.
    let socket = hosts.join(format!("{}.sock", random_hex(6)?));
    let session = format!("tally-{}", random_hex(4)?);
    let mut argv: Vec<String> = [
        tmux.to_string_lossy().as_ref(),
        "-S",
        socket.to_string_lossy().as_ref(),
        "-f",
        config.to_string_lossy().as_ref(),
        "new-session",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    if detached {
        argv.extend(["-d", "-x", DETACHED_COLS, "-y", DETACHED_ROWS].map(String::from));
    }
    // tmux expands `#` in `-c` like a format, so a folder named `C#Sharp` must go in as `C##Sharp`.
    argv.extend(["-s", &session, "-c", &cwd.replace('#', "##"), "--"].map(String::from));
    argv.extend(command);
    Ok(Launch { socket, session, argv })
}
