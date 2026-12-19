//! A real tmux on an isolated socket, and a fake provider that is just a long sleep.
//!
//! Every server these tests start lives under a scratch directory made here, and `kill-server` is
//! only ever sent to a socket inside it. Set TMPDIR to a short path: a unix socket path may not pass
//! about 104 bytes.
#![allow(dead_code)]
pub mod hostload;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};
use tally_terminal_host::host::{self, HostEnv, HostKind};
use tally_terminal_host::{launch, tmux};

static NEXT: AtomicU32 = AtomicU32::new(0);

pub fn scratch(_tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("h{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::SeqCst)));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::canonicalize(dir).unwrap()
}

pub fn tmux_bin() -> PathBuf {
    tmux::find().expect("these tests need tmux")
}

/// A command on `socket`, with the environment of a shell that is not inside any tmux.
pub fn tmux_cmd(socket: &Path) -> Command {
    let mut c = Command::new(tmux_bin());
    c.arg("-S").arg(socket).env_remove("TMUX").env_remove("TMUX_PANE");
    c
}

pub fn wait_for(what: &str, mut ok: impl FnMut() -> bool) {
    let started = Instant::now();
    while !ok() {
        assert!(started.elapsed() < Duration::from_secs(10), "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// `argv` on a real pty (`script` allocates one), outside any tmux: the attach a terminal window makes.
pub fn pty(argv: &[String]) -> Command {
    let mut c = Command::new("/usr/bin/script");
    c.args(["-q", "/dev/null"]).args(argv).env_remove("TMUX").env_remove("TMUX_PANE");
    c
}

pub fn alive(pid: u32) -> bool {
    Command::new("/bin/kill").args(["-0", &pid.to_string()]).stderr(Stdio::null()).status().unwrap().success()
}

/// One window the way `launch::plan` opens it, except detached (`-d`) because a test has no terminal.
pub struct Window {
    pub home: PathBuf,
    pub socket: PathBuf,
    pub session: String,
    pub pane_id: String,
    pub pid_file: PathBuf,
    pub state_dir: PathBuf,
}

impl Window {
    /// `provider_script_body` is what the fake provider runs after writing its pid to argv[1].
    pub fn start(tag: &str, provider_tail: &str) -> Window {
        Self::start_in(&scratch(tag), provider_tail)
    }

    pub fn start_in(home: &Path, provider_tail: &str) -> Window {
        let script = home.join(format!("provider-{}.sh", NEXT.fetch_add(1, Ordering::SeqCst)));
        std::fs::write(&script, format!("#!/bin/sh\necho $$ > \"$1\"\n{provider_tail}\n")).unwrap();
        std::fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        let pid_file = script.with_extension("pid");
        let hosts = launch::hosts_dir(home);
        let l = launch::plan(
            &tmux_bin(),
            &hosts,
            script.to_str().unwrap(),
            home.to_str().unwrap(),
            &[pid_file.to_string_lossy().into_owned()],
        )
        .unwrap();
        let mut argv = l.argv.clone();
        let at = argv.iter().position(|a| a == "new-session").unwrap();
        argv.insert(at + 1, "-d".into());
        let status = Command::new(&argv[0]).args(&argv[1..]).env_remove("TMUX").status().unwrap();
        assert!(status.success(), "new-session failed: {argv:?}");
        let state_dir = home.join(".tally").join("supervisor-state");
        wait_for("the fake provider to start", || std::fs::read_to_string(&pid_file).is_ok_and(|s| !s.trim().is_empty()));
        let out = tmux_cmd(&l.socket).args(["list-panes", "-a", "-F", "#{pane_id}"]).output().unwrap();
        let pane_id = String::from_utf8(out.stdout).unwrap().trim().to_string();
        Window { home: home.to_path_buf(), socket: l.socket, session: l.session, pane_id, pid_file, state_dir }
    }

    pub fn child_pid(&self) -> u32 {
        std::fs::read_to_string(&self.pid_file).unwrap().trim().parse().unwrap()
    }

    pub fn hosts(&self) -> PathBuf {
        launch::hosts_dir(&self.home)
    }

    /// What the supervisor in the pane would publish: the pane's own pid is the supervisor.
    pub fn publish(&self, supervisor_start: &str) -> bool {
        let server_pid = self.query("#{pid}");
        let env = HostEnv {
            tmux: Some(format!("{},{server_pid},0", self.socket.display())),
            tmux_pane: Some(self.pane_id.clone()),
            supervisor_tty: Some(self.query("#{pane_tty}")),
            ..HostEnv::default()
        };
        host::publish(&self.state_dir, &self.hosts(), self.child_pid(), supervisor_start, &env) == HostKind::TallyTmux
    }

    pub fn query(&self, format: &str) -> String {
        let out = tmux_cmd(&self.socket).args(["display-message", "-p", "-t", &self.pane_id, format]).output().unwrap();
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }

    pub fn attached(&self) -> u32 {
        self.query("#{session_attached}").parse().unwrap_or(0)
    }

    /// A client on a real pty: `script` allocates one, so this is the attach a terminal window makes.
    pub fn attach_client(&self, argv: &[String]) -> Client {
        let child = pty(argv).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
        wait_for("the client to attach", || self.attached() >= 1);
        Client(child)
    }

    /// The terminal window closing: the client goes away, the server does not care.
    pub fn detach_all(&self) {
        let out = tmux_cmd(&self.socket).args(["detach-client", "-s", &self.session]).output().unwrap();
        assert!(out.status.success());
        wait_for("the client to detach", || self.attached() == 0);
    }

    pub fn kill_server(&self) {
        let dir = self.home.canonicalize().unwrap();
        assert!(self.socket.starts_with(&dir), "refusing kill-server on {}", self.socket.display());
        let _ = tmux_cmd(&self.socket).arg("kill-server").output();
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        self.kill_server();
    }
}

pub struct Client(Child);

impl Client {
    pub fn wait_exit(&mut self) {
        wait_for("the client to exit", || self.0.try_wait().unwrap().is_some());
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// The user's own tmux: a server whose socket is not under `~/.tally/hosts`. Its panes are plain
/// `sleep`s; the pane's process stands in for a supervisor running in it.
pub struct User {
    pub home: PathBuf,
    pub socket: PathBuf,
    pub state_dir: PathBuf,
}

impl User {
    pub fn start() -> User {
        let home = scratch("user");
        let u = User { socket: home.join("user.sock"), state_dir: home.join("state"), home };
        u.boot();
        u
    }

    /// (Re)start a server on the same socket path with one session `work` and its first pane.
    pub fn boot(&self) {
        let ok = tmux_cmd(&self.socket)
            .args(["-f", "/dev/null", "new-session", "-d", "-s", "work", "-x", "100", "-y", "30", "exec sleep 600"])
            .status()
            .unwrap();
        assert!(ok.success());
    }

    pub fn tmux(&self, args: &[&str]) -> String {
        let out = tmux_cmd(&self.socket).args(args).output().unwrap();
        assert!(out.status.success(), "tmux {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }

    /// A new window (detached); its pane id.
    pub fn new_window(&self, name: &str) -> String {
        self.tmux(&["new-window", "-d", "-P", "-F", "#{pane_id}", "-n", name, "exec sleep 600"])
    }

    pub fn field(&self, pane: &str, format: &str) -> String {
        self.tmux(&["display-message", "-p", "-t", pane, format])
    }

    pub fn env_of(&self, pane: &str) -> HostEnv {
        HostEnv {
            tmux: Some(format!("{},{},0", self.socket.display(), self.field(pane, "#{pid}"))),
            tmux_pane: Some(pane.to_string()),
            supervisor_tty: Some(self.field(pane, "#{pane_tty}")),
            ..HostEnv::default()
        }
    }

    /// The supervisor in `pane` (its pane process) publishes; returns its pid and what it was bound as.
    pub fn publish(&self, pane: &str, start: &str) -> (u32, HostKind) {
        let pid: u32 = self.field(pane, "#{pane_pid}").parse().unwrap();
        (pid, host::publish(&self.state_dir, &launch::hosts_dir(&self.home), pid, start, &self.env_of(pane)))
    }

    /// `(client tty, pane the client shows)` for every client of the server.
    pub fn clients(&self) -> Vec<(String, String)> {
        self.tmux(&["list-clients", "-F", "#{client_tty}|#{pane_id}"])
            .lines()
            .filter_map(|l| l.split_once('|').map(|(a, b)| (a.to_string(), b.to_string())))
            .collect()
    }

    /// Run `argv` on a pty that stays attached; the pane of the one client it added.
    pub fn attach_new_client(&self, argv: &[String]) -> (Client, String) {
        let before = self.clients();
        let child = pty(argv).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
        let client = Client(child);
        wait_for("a new client", || self.clients().len() > before.len());
        // By terminal only: a client already attached follows the session when another attach moves its window.
        let added: Vec<_> = self.clients().into_iter().filter(|c| !before.iter().any(|b| b.0 == c.0)).collect();
        assert_eq!(added.len(), 1, "{added:?}");
        (client, added[0].1.clone())
    }

    pub fn kill_server(&self) {
        assert!(self.socket.starts_with(self.home.canonicalize().unwrap()), "refusing kill-server on {}", self.socket.display());
        let _ = tmux_cmd(&self.socket).arg("kill-server").output();
    }
}

impl Drop for User {
    fn drop(&mut self) {
        self.kill_server();
    }
}

/// Run `argv` on a pty to its end: its exit status and everything it printed. A command that stays
/// attached (the thing a refused attach must never do) is killed after 8 seconds and reported as -1.
pub fn run_in_pty(argv: &[String]) -> (i32, String) {
    let mut child = pty(argv).stdin(Stdio::null()).stdout(Stdio::piped()).spawn().unwrap();
    let started = Instant::now();
    while child.try_wait().unwrap().is_none() {
        if started.elapsed() > Duration::from_secs(8) {
            let _ = child.kill();
            let _ = child.wait();
            return (-1, "TIMED OUT: the command stayed attached".into());
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let out = child.wait_with_output().unwrap();
    (out.status.code().unwrap_or(-1), String::from_utf8_lossy(&out.stdout).into_owned())
}

pub fn pty_pair() -> (i32, i32) {
    let (mut master, mut slave) = (0, 0);
    // SAFETY: both out-pointers are valid; the two descriptors live to the end of the test.
    let rc = unsafe { libc::openpty(&mut master, &mut slave, std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut()) };
    assert_eq!(rc, 0);
    (master, slave)
}

pub fn termios(fd: i32) -> (u64, u64, u64, u64, Vec<u8>) {
    // SAFETY: tcgetattr fills the struct for a valid descriptor.
    let mut t: libc::termios = unsafe { std::mem::zeroed() };
    assert_eq!(unsafe { libc::tcgetattr(fd, &mut t) }, 0);
    // PENDIN is a status bit the kernel raises when a terminal leaves non-canonical mode with input
    // queued (seen on macOS as 0x20000000 after the viewer restored the settings): not a setting.
    (t.c_iflag as u64, t.c_oflag as u64, t.c_cflag as u64, (t.c_lflag & !libc::PENDIN) as u64, t.c_cc.to_vec())
}

pub fn drain(master: i32) -> Vec<u8> {
    let mut out = Vec::new();
    // SAFETY: the flags of a valid descriptor.
    unsafe { libc::fcntl(master, libc::F_SETFL, libc::O_NONBLOCK) };
    let mut buf = [0u8; 1024];
    loop {
        let n = unsafe { libc::read(master, buf.as_mut_ptr().cast(), buf.len()) };
        if n <= 0 {
            return out;
        }
        out.extend_from_slice(&buf[..n as usize]);
    }
}

/// A pty with output post-processing on (what a shell leaves), as the user's terminal.
pub fn cooked_pty() -> (i32, i32) {
    let (master, slave) = pty_pair();
    // SAFETY: tcgetattr/tcsetattr on a valid descriptor.
    unsafe {
        let mut t: libc::termios = std::mem::zeroed();
        libc::tcgetattr(slave, &mut t);
        t.c_oflag |= libc::OPOST | libc::ONLCR;
        libc::tcsetattr(slave, libc::TCSANOW, &t);
    }
    (master, slave)
}

/// Runs the case `name` (a test below that does nothing without `HERDR_CHILD`) in a new process.
pub fn child(name: &str, spec: String, env: &[(&str, Option<String>)]) -> std::process::Child {
    let mut c = std::process::Command::new(std::env::current_exe().unwrap());
    c.args(["--exact", name, "--nocapture", "--test-threads=1"]).env("HERDR_CHILD", spec);
    c.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    for (k, v) in env {
        match v {
            Some(v) => c.env(k, v),
            None => c.env_remove(k),
        };
    }
    c.spawn().unwrap()
}
pub mod herdr_core_fake;
