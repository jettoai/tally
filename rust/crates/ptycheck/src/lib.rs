//! Runs child processes on real pseudo terminals and reads all their output until a deadline.
pub mod live_upgrade;
use std::ffi::CString;
use std::time::{Duration, Instant};

pub mod codex_first_prompt;
pub mod codex_image_replacement;
pub mod codex_osc_capture;
pub mod codex_selfupdate;

/// One child on its own pty (40 rows by 120 columns, set before exec). Dropping it kills and reaps it.
pub struct Child {
    pub pid: libc::pid_t,
    pub fd: i32,
    pub open: bool,
    pub output: Vec<u8>,
    status: Option<i32>,
}

impl Child {
    pub fn spawn(argv: &[&str]) -> Child {
        let args: Vec<CString> = argv.iter().map(|a| CString::new(*a).unwrap()).collect();
        let mut ptrs: Vec<*const libc::c_char> = args.iter().map(|a| a.as_ptr()).collect();
        ptrs.push(std::ptr::null());
        let mut fd = 0;
        let mut size = libc::winsize { ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0 };
        // SAFETY: forkpty gets valid out-pointers; the child only calls async-signal-safe execv/_exit.
        let pid = unsafe { libc::forkpty(&mut fd, std::ptr::null_mut(), std::ptr::null_mut(), &mut size) };
        assert!(pid >= 0, "forkpty failed: {}", std::io::Error::last_os_error());
        if pid == 0 {
            unsafe {
                libc::execv(ptrs[0], ptrs.as_ptr());
                libc::_exit(127);
            }
        }
        Child { pid, fd, open: true, output: Vec::new(), status: None }
    }

    /// `spawn` in `cwd` with exactly the environment `env` (the caller's own is not inherited).
    pub fn spawn_with(argv: &[&str], cwd: &std::path::Path, env: &[(String, String)]) -> Child {
        let args: Vec<CString> = argv.iter().map(|a| CString::new(*a).unwrap()).collect();
        let mut ptrs: Vec<*const libc::c_char> = args.iter().map(|a| a.as_ptr()).collect();
        ptrs.push(std::ptr::null());
        let vars: Vec<CString> = env.iter().map(|(k, v)| CString::new(format!("{k}={v}")).unwrap()).collect();
        let mut envp: Vec<*const libc::c_char> = vars.iter().map(|v| v.as_ptr()).collect();
        envp.push(std::ptr::null());
        let dir = CString::new(cwd.to_str().unwrap()).unwrap();
        let mut fd = 0;
        let mut size = libc::winsize { ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0 };
        // SAFETY: forkpty gets valid out-pointers; the child only calls async-signal-safe chdir/execve/_exit.
        let pid = unsafe { libc::forkpty(&mut fd, std::ptr::null_mut(), std::ptr::null_mut(), &mut size) };
        assert!(pid >= 0, "forkpty failed: {}", std::io::Error::last_os_error());
        if pid == 0 {
            unsafe {
                libc::chdir(dir.as_ptr());
                libc::execve(ptrs[0], ptrs.as_ptr(), envp.as_ptr());
                libc::_exit(127);
            }
        }
        Child { pid, fd, open: true, output: Vec::new(), status: None }
    }

    /// Read what the child printed, waiting at most `ms` for it; a window nobody reads from would stop at a full pty.
    pub fn pump(&mut self, ms: i32) {
        if !self.open {
            return;
        }
        let mut poll = libc::pollfd { fd: self.fd, events: libc::POLLIN, revents: 0 };
        // SAFETY: one valid pollfd, and a buffer of the length passed.
        unsafe { libc::poll(&mut poll, 1, ms) };
        if poll.revents != 0 {
            let mut buf = [0u8; 4096];
            let n = unsafe { libc::read(self.fd, buf.as_mut_ptr().cast(), buf.len()) };
            if n > 0 {
                self.output.extend_from_slice(&buf[..n as usize]);
            } else {
                self.open = false;
            }
        }
    }

    pub fn send(&self, bytes: &[u8]) {
        // SAFETY: a valid descriptor and buffer.
        unsafe { libc::write(self.fd, bytes.as_ptr().cast(), bytes.len()) };
    }

    /// The raw waitpid status (0 = exited with 0). Blocks until the child ends.
    pub fn wait(&mut self) -> i32 {
        *self.status.get_or_insert_with(|| {
            let mut status = 0;
            // SAFETY: waits for our own child.
            unsafe { libc::waitpid(self.pid, &mut status, 0) };
            status
        })
    }
}

impl Drop for Child {
    fn drop(&mut self) {
        // SAFETY: kill and wait only while not yet reaped (a reaped pid may be reused); close our own descriptor.
        if self.status.is_none() {
            unsafe { libc::kill(self.pid, libc::SIGKILL) };
            self.wait();
        }
        unsafe { libc::close(self.fd) };
    }
}

/// Reads every child's output until all hit EOF or EIO, or `limit` passes. `tick` runs every 100 ms with the
/// time since the start (to type into a child).
pub fn drain(children: &mut [Child], limit: Duration, mut tick: impl FnMut(Duration, &[Child])) {
    let start = Instant::now();
    while children.iter().any(|c| c.open) && start.elapsed() < limit {
        tick(start.elapsed(), children);
        let mut polls: Vec<libc::pollfd> =
            children.iter().filter(|c| c.open).map(|c| libc::pollfd { fd: c.fd, events: libc::POLLIN, revents: 0 }).collect();
        // SAFETY: polls is a valid array of pollfd.
        unsafe { libc::poll(polls.as_mut_ptr(), polls.len() as libc::nfds_t, 100) };
        for p in polls.iter().filter(|p| p.revents != 0) {
            let c = children.iter_mut().find(|c| c.fd == p.fd).unwrap();
            let mut buf = [0u8; 4096];
            // SAFETY: a valid descriptor and buffer.
            let n = unsafe { libc::read(c.fd, buf.as_mut_ptr().cast(), buf.len()) };
            if n > 0 {
                c.output.extend_from_slice(&buf[..n as usize]);
            } else {
                c.open = false;
            }
        }
    }
}

pub mod capresume;
pub mod fakeclaude;
pub mod fakegemini;
pub mod geminisend;
pub mod handoffexit;
pub mod handofflastran;
pub mod handofforphan;
pub mod handoffpicker;
pub mod handoffunknown;
pub mod handoffnamed;
pub mod handoffhook;
pub mod handoffpin;
pub mod handoffresume;
pub mod loginclaim;
pub mod claude_probe;
pub mod claude_sandbox;
pub mod claude_settings_matrix;
pub mod promptcwd;
pub mod window_status;
pub mod window_status_support;

/// One case's report: PASS or FAIL, then its notes and failures, one per line. Returns the failure count.
fn print_outcome(case: &dyn std::fmt::Debug, notes: &[String], failures: &[String]) -> usize {
    println!("{} {case:?}", if failures.is_empty() { "PASS" } else { "FAIL" });
    for n in notes {
        println!("    note: {n}");
    }
    for f in failures {
        println!("    FAIL: {f}");
    }
    failures.len()
}

/// `tally-ptycheck cap-resume <tally binary> <case|all>`: the cases run in parallel (each has its own
/// root, HOME and tmux socket); prints one line per check and returns 0 only if every case passed.
pub fn capresume_cli(tally: &str, which: &str) -> i32 {
    let cases: Vec<capresume::Case> = if which == "all" { capresume::ALL.to_vec() } else { capresume::parse(which).into_iter().collect() };
    if cases.is_empty() {
        eprintln!("unknown case {which}");
        return 2;
    }
    let started = Instant::now();
    let handles: Vec<_> = cases.into_iter().map(|c| { let t = tally.to_string(); std::thread::spawn(move || capresume::run(&t, c)) }).collect();
    let mut bad = 0;
    for h in handles {
        let o = h.join().expect("case panicked");
        bad += print_outcome(&o.case, &o.notes, &o.failures);
    }
    println!("cap-resume: {} failure(s) in {:.0}s", bad, started.elapsed().as_secs_f64());
    i32::from(bad != 0)
}

/// `tally-ptycheck gemini-send <tally binary> [case|all]`: the cases run one after another (each has its
/// own root, HOME and fake herdr socket); prints one line per case and returns 0 only if every case passed.
pub fn geminisend_cli(tally: &str, which: &str) -> i32 {
    let cases: Vec<geminisend::Case> = if which == "all" { geminisend::ALL.to_vec() } else { geminisend::parse(which).into_iter().collect() };
    if cases.is_empty() {
        eprintln!("unknown case {which}");
        return 2;
    }
    let (started, mut bad) = (Instant::now(), 0);
    for case in cases {
        // A case that hangs ends the run with a line saying which one, not a silent wait.
        let name = format!("{case:?}");
        let done = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = done.clone();
        std::thread::spawn(move || {
            for _ in 0..150 {
                std::thread::sleep(Duration::from_secs(1));
                if flag.load(std::sync::atomic::Ordering::SeqCst) {
                    return;
                }
            }
            println!("FAIL {name}\n    FAIL: the case did not finish in 150 s");
            std::process::exit(124);
        });
        let o = geminisend::run(tally, case);
        done.store(true, std::sync::atomic::Ordering::SeqCst);
        bad += print_outcome(&o.case, &o.notes, &o.failures);
    }
    println!("gemini-send: {} failure(s) in {:.0}s", bad, started.elapsed().as_secs_f64());
    i32::from(bad != 0)
}

/// `tally-ptycheck handoff-exit <tally binary> [case|all]`: the cases run in parallel (each has its own
/// root, HOME and cwd); prints one line per case and returns 0 only if every case passed.
pub fn handoffexit_cli(tally: &str, which: &str) -> i32 {
    let cases: Vec<handoffexit::Case> = if which == "all" { handoffexit::ALL.to_vec() } else { handoffexit::parse(which).into_iter().collect() };
    if cases.is_empty() {
        eprintln!("unknown case {which}");
        return 2;
    }
    let started = Instant::now();
    let handles: Vec<_> = cases.into_iter().map(|c| { let t = tally.to_string(); std::thread::spawn(move || handoffexit::run(&t, c)) }).collect();
    let mut bad = 0;
    for h in handles {
        let o = h.join().expect("case panicked");
        bad += print_outcome(&o.case, &o.notes, &o.failures);
    }
    println!("handoff-exit: {} failure(s) in {:.0}s", bad, started.elapsed().as_secs_f64());
    i32::from(bad != 0)
}

/// `tally-ptycheck login-claim <tally binary> [case|all]`: the cases run in parallel (each has its own
/// root, HOME and cwd); prints one line per case and returns 0 only if every case passed.
pub fn loginclaim_cli(tally: &str, which: &str) -> i32 {
    let cases: Vec<loginclaim::Case> = if which == "all" { loginclaim::ALL.to_vec() } else { loginclaim::parse(which).into_iter().collect() };
    if cases.is_empty() {
        eprintln!("unknown case {which}");
        return 2;
    }
    let started = Instant::now();
    let handles: Vec<_> = cases.into_iter().map(|c| { let t = tally.to_string(); std::thread::spawn(move || loginclaim::run(&t, c)) }).collect();
    let mut bad = 0;
    for h in handles {
        let o = h.join().expect("case panicked");
        bad += print_outcome(&o.case, &o.notes, &o.failures);
    }
    println!("login-claim: {} failure(s) in {:.0}s", bad, started.elapsed().as_secs_f64());
    i32::from(bad != 0)
}

pub mod claude_identity;
pub mod fake_hook_control;
pub(crate) mod identity_moves;
pub(crate) mod identity_reject;
pub(crate) mod identity_rig;
pub(crate) mod identity_settings;
pub(crate) mod identity_transitions;
pub(crate) mod identity_cap;
pub(crate) mod identity_fresh;
