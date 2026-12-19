//! The keeper: what a `tally claude|codex|start` typed in a terminal becomes instead of an `execv`.
//!
//! The Swift supervisor and the agent it starts share the shell's foreground process group and the
//! user's terminal. When the supervisor dies without running any code of its own (SIGKILL, a stack
//! overflow, a bad access) nothing is left to stop the agent: the shell takes the terminal back,
//! the agent keeps drawing on it and keeps the modes it switched on. So this process stays as the
//! job the shell is waiting for, spawns the supervisor in the same process group and blocks in
//! `waitpid`. The kernel wakes it when the supervisor ends, however it ended, and since the shell
//! has not got the terminal back yet it can still stop the leftovers and put the terminal right.
//!
//! No timer, no polling loop, no Foundation: the only waits are `waitpid` and, after an abnormal
//! end, a `kevent` per rung of the stop ladder. The process this replaces (the supervisor's 2 second
//! tick) is what leaked stack in the incident this exists for.
//!
//! Contracts with the Swift side: `TALLY_SUPERVISOR_PID` and `TALLY_SUPERVISOR_STARTED_AT` in the
//! agent's environment name the supervisor that started it (SupervisorRuntime.swift
//! `supervisedChildEnvironment`); `TALLY_KEEPER_PID` and `TALLY_KEEPER_STARTED_AT` below name this
//! process for the supervisor's own watch on it.
use crate::entry::{fail, swift_target, MISSING_RETRIES, MISSING_WAIT_US};
use std::ffi::{c_char, c_int, CStr, CString};
use std::io::Write;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::sync::atomic::{AtomicI32, Ordering};
use std::time::{Duration, Instant};
use tally_agent_census::env::{self, Env};
use tally_terminal_host::proc_tty::start_text;

const SUBCOMMANDS: [&[u8]; 3] = [b"claude", b"codex", b"start"];
pub const KEEPER_PID_ENV: &str = "TALLY_KEEPER_PID";
pub const KEEPER_STARTED_AT_ENV: &str = "TALLY_KEEPER_STARTED_AT";
const SUPERVISOR_PID_ENV: &str = "TALLY_SUPERVISOR_PID";
const SUPERVISOR_STARTED_AT_ENV: &str = "TALLY_SUPERVISOR_STARTED_AT";

/// The stop ladder: how long each signal gets before the next, 2.5 seconds at the worst. Claude
/// Code's SessionEnd hooks get their default 1.5 seconds inside the first rung.
const LADDER: [(c_int, u64); 3] = [(libc::SIGHUP, 1200), (libc::SIGTERM, 800), (libc::SIGKILL, 500)];

/// The supervisor's pid for the SIGTERM forwarder; 0 until it is spawned.
static SUPERVISOR: AtomicI32 = AtomicI32::new(0);

fn collect<'a>(argv: *const *const c_char) -> Vec<&'a [u8]> {
    let mut args = Vec::new();
    let mut at = argv;
    // SAFETY: `main` hands over a NULL-terminated vector of C strings that outlive the process.
    unsafe {
        while !at.is_null() && !(*at).is_null() {
            args.push(CStr::from_ptr(*at).to_bytes());
            at = at.add(1);
        }
    }
    args
}

/// Whether this invocation is an interactive agent launch. The supervisor's own `--internal-*`
/// re-entries are not, and neither is `claude -p`/`--print` read only before the first `--` (as the
/// Swift `optionsOnly` does; past it the word is the prompt). Codex's `-p` is `--profile`, and
/// `start` picks its provider later, so both lean toward a keeper. Not wanted stays a plain `execv`.
fn wanted(args: &[&[u8]], stdin_is_tty: bool) -> bool {
    let Some(sub) = args.get(1).filter(|s| SUBCOMMANDS.contains(s)) else { return false };
    let rest = &args[2..];
    let options = &rest[..rest.iter().position(|a| *a == b"--").unwrap_or(rest.len())];
    let printing = *sub == b"claude" && options.iter().any(|a| *a == b"-p" || *a == b"--print");
    stdin_is_tty && !printing && !options.iter().any(|a| a.starts_with(b"--internal-"))
}

pub fn wants(argv: *const *const c_char) -> bool {
    // SAFETY: isatty on fd 0 is always safe to ask.
    wanted(&collect(argv), unsafe { libc::isatty(0) } == 1)
}

/// The supervisor that ended, and the keeper's own place in the process table.
struct Dead {
    pid: i32,
    /// Its kernel start time as published (`proc_tty::start_text`); None when it could not be read,
    /// which no candidate can then match.
    start: Option<String>,
    own_pid: u32,
    own_pgid: u32,
}

/// What is known of one process of the table.
struct Candidate<'a> {
    pid: u32,
    pgid: u32,
    env_pid: &'a Env,
    env_start: &'a Env,
}

/// One candidate's verdict: a member of the keeper's process group whose environment names the dead
/// supervisor by pid AND start time (a reused pid is a different supervisor).
fn is_target(dead: &Dead, c: &Candidate) -> bool {
    c.pid != dead.own_pid
        && c.pgid == dead.own_pgid
        && dead.start.as_ref().is_some_and(|start| {
            *c.env_pid == Env::Value(dead.pid.to_string()) && matches!(c.env_start, Env::Value(v) if v == start)
        })
}

/// Every process of the keeper's group that the dead supervisor started.
fn targets(sup_pid: i32, sup_start: Option<String>) -> Vec<i32> {
    // SAFETY: plain getters.
    let dead = Dead { pid: sup_pid, start: sup_start, own_pid: unsafe { libc::getpid() as u32 }, own_pgid: unsafe { libc::getpgrp() as u32 } };
    // The fill call returns a COUNT of pids, clamped to the buffer (same walk as the census).
    let capacity = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    if capacity <= 0 {
        return vec![];
    }
    let mut pids = vec![0 as c_int; capacity as usize];
    let got = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), (pids.len() * std::mem::size_of::<c_int>()) as c_int) };
    pids.truncate((got.max(0) as usize).min(pids.len()));
    pids.into_iter()
        .filter(|p| *p > 0)
        .filter(|p| {
            let Some(info) = tally_terminal_host::proc_tty::bsd_info(*p as u32) else { return false };
            if info.pbi_pgid != dead.own_pgid || *p as u32 == dead.own_pid {
                return false;
            }
            let Some(buf) = env::read_procargs(*p as u32) else { return false };
            let (env_pid, env_start) = (env::value(&buf, SUPERVISOR_PID_ENV), env::value(&buf, SUPERVISOR_STARTED_AT_ENV));
            is_target(&dead, &Candidate { pid: *p as u32, pgid: info.pbi_pgid, env_pid: &env_pid, env_start: &env_start })
        })
        .collect()
}

/// Waits until every pid in `pending` has exited or `ms` have passed; returns those still alive.
/// `NOTE_EXIT` is registered before any signal goes out, so an exit cannot slip between the two.
fn wait_gone(kq: c_int, mut pending: Vec<i32>, ms: u64) -> Vec<i32> {
    let deadline = Instant::now() + Duration::from_millis(ms);
    while !pending.is_empty() {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break;
        }
        let timeout = libc::timespec { tv_sec: left.as_secs() as libc::time_t, tv_nsec: left.subsec_nanos() as libc::c_long };
        // SAFETY: a zeroed kevent is a valid out-parameter.
        let mut event: libc::kevent = unsafe { std::mem::zeroed() };
        let n = unsafe { libc::kevent(kq, std::ptr::null(), 0, &mut event, 1, &timeout) };
        if n > 0 {
            pending.retain(|p| *p as libc::uintptr_t != event.ident);
        } else if n == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            break;
        }
    }
    pending
}

/// Registers `NOTE_EXIT` for `pid`; false when the process is already gone.
fn watch_exit(kq: c_int, pid: i32) -> bool {
    // SAFETY: a zeroed kevent with the fields below set is a valid change record.
    let mut change: libc::kevent = unsafe { std::mem::zeroed() };
    change.ident = pid as libc::uintptr_t;
    change.filter = libc::EVFILT_PROC;
    change.flags = libc::EV_ADD | libc::EV_ONESHOT;
    change.fflags = libc::NOTE_EXIT;
    unsafe { libc::kevent(kq, &change, 1, std::ptr::null_mut(), 0, std::ptr::null()) == 0 }
}

fn stop(targets: &[i32]) {
    let kq = unsafe { libc::kqueue() };
    let mut pending: Vec<i32> = targets.iter().copied().filter(|p| kq < 0 || watch_exit(kq, *p)).collect();
    for (signal, ms) in LADDER {
        if pending.is_empty() {
            break;
        }
        for pid in &pending {
            unsafe { libc::kill(*pid, signal) };
        }
        pending = if kq < 0 { vec![] } else { wait_gone(kq, pending, ms) };
    }
    if kq >= 0 {
        unsafe { libc::close(kq) };
    }
}

/// Puts the terminal back as the shell handed it over. Only while this job still owns the terminal:
/// once the shell has it (the user backgrounded the job) its line editor is the one in charge.
fn restore(saved: Option<libc::termios>, resume: &str) {
    // SAFETY: plain syscalls on fd 0; SIGTTOU ignored so a late tcsetattr cannot stop this process.
    unsafe {
        if libc::tcgetpgrp(0) != libc::getpgrp() {
            return;
        }
        libc::signal(libc::SIGTTOU, libc::SIG_IGN);
    }
    let mut tty = std::fs::OpenOptions::new().write(true).open("/dev/tty").ok();
    if let Some(tty) = tty.as_mut() {
        let _ = tty.write_all(tally_terminal_host::viewer::RESET);
    }
    if let Some(attrs) = saved {
        unsafe { libc::tcsetattr(0, libc::TCSANOW, &attrs) };
    }
    // Whatever the agent's terminal answered before it died is not for the shell.
    unsafe { libc::tcflush(0, libc::TCIFLUSH) };
    if let Some(tty) = tty.as_mut() {
        let _ = writeln!(tty, "[tally] the previous supervisor in this window crashed; resume with: tally {resume}");
    }
}

extern "C" fn forward_term(signal: c_int) {
    let supervisor = SUPERVISOR.load(Ordering::Relaxed);
    if supervisor > 0 {
        // SAFETY: kill is async-signal-safe.
        unsafe { libc::kill(supervisor, signal) };
    }
}

extern "C" fn nothing(_: c_int) {}

/// Takes over `signal` unless the caller already ignores it. A handler (not SIG_IGN) because a
/// caught signal is reset to the default by `exec`, so the supervisor still starts with exactly the
/// dispositions this process was given, and no signal can find the keeper unprepared before the spawn.
fn catch(signal: c_int, handler: extern "C" fn(c_int)) {
    // SAFETY: zeroed sigaction structs are valid; the handler is async-signal-safe.
    unsafe {
        let mut old: libc::sigaction = std::mem::zeroed();
        if libc::sigaction(signal, std::ptr::null(), &mut old) == 0 && old.sa_sigaction == libc::SIG_DFL {
            let mut new: libc::sigaction = std::mem::zeroed();
            new.sa_sigaction = handler as usize;
            libc::sigemptyset(&mut new.sa_mask);
            libc::sigaction(signal, &new, std::ptr::null_mut());
        }
    }
}

fn spawn(target: &CString, argv: *const *const c_char, extra: &[(&str, String)]) -> Result<i32, c_int> {
    let mut env: Vec<CString> = std::env::vars_os()
        .filter(|(key, _)| !extra.iter().any(|(name, _)| key.as_bytes() == name.as_bytes()))
        .filter_map(|(key, value)| {
            let mut entry = key.into_vec();
            entry.push(b'=');
            entry.extend(value.into_vec());
            CString::new(entry).ok()
        })
        .collect();
    env.extend(extra.iter().filter_map(|(name, value)| CString::new(format!("{name}={value}")).ok()));
    let mut envp: Vec<*const c_char> = env.iter().map(|e| e.as_ptr()).collect();
    envp.push(std::ptr::null());
    let mut attempt = 0;
    loop {
        let mut pid: libc::pid_t = 0;
        // No attributes: the group, the mask and the dispositions stay exactly as received.
        let rc = unsafe { libc::posix_spawn(&mut pid, target.as_ptr(), std::ptr::null(), std::ptr::null(), argv as *const *mut c_char, envp.as_ptr() as *const *mut c_char) };
        if rc == 0 {
            return Ok(pid);
        }
        if rc == libc::ENOENT && attempt < MISSING_RETRIES {
            attempt += 1;
            unsafe { libc::usleep(MISSING_WAIT_US) };
            continue;
        }
        return Err(fail(&format!("cannot start {}: {}", target.to_string_lossy(), std::io::Error::from_raw_os_error(rc))));
    }
}

/// Runs the supervisor as this process's child and returns the exit code `main` should end with.
pub fn run(argv: *const *const c_char) -> c_int {
    let args = collect(argv);
    let resume = String::from_utf8_lossy(args[1]).into_owned();
    let target = match swift_target() {
        Ok(target) => target,
        Err(code) => return code,
    };
    // SAFETY: a zeroed termios is a valid out-parameter; tcgetattr fills it or fails.
    let saved = unsafe {
        let mut attrs: libc::termios = std::mem::zeroed();
        (libc::tcgetattr(0, &mut attrs) == 0).then_some(attrs)
    };
    for signal in [libc::SIGINT, libc::SIGQUIT, libc::SIGHUP] {
        catch(signal, nothing);
    }
    catch(libc::SIGTERM, forward_term);
    let own = unsafe { libc::getpid() };
    let mut extra = vec![(KEEPER_PID_ENV, own.to_string())];
    extra.extend(start_text(own as u32).map(|text| (KEEPER_STARTED_AT_ENV, text)));
    let supervisor = match spawn(&target, argv, &extra) {
        Ok(pid) => pid,
        Err(code) => return code,
    };
    SUPERVISOR.store(supervisor, Ordering::Relaxed);
    // Read now, while the supervisor is certain to exist: a dead one's start time cannot be asked.
    let started = start_text(supervisor as u32);
    let mut status: c_int = 0;
    loop {
        // SAFETY: waits for the one child this process has.
        let r = unsafe { libc::waitpid(supervisor, &mut status, 0) };
        if r == supervisor {
            break;
        }
        if r < 0 && std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            return fail("lost track of the Swift CLI");
        }
    }
    let signalled = libc::WIFSIGNALED(status);
    let code = if signalled { 128 + libc::WTERMSIG(status) } else { libc::WEXITSTATUS(status) };
    let left = targets(supervisor, started);
    if !signalled && left.is_empty() {
        return code;
    }
    stop(&left);
    restore(saved, &resume);
    code
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args<'a>(list: &[&'a str]) -> Vec<&'a [u8]> {
        list.iter().map(|a| a.as_bytes()).collect()
    }

    #[test]
    fn only_an_interactive_agent_launch_gets_a_keeper() {
        assert!(wanted(&args(&["tally", "claude"]), true));
        assert!(wanted(&args(&["tally", "codex", "--resume", "x"]), true));
        assert!(wanted(&args(&["tally", "start"]), true));
        assert!(!wanted(&args(&["tally", "claude"]), false), "stdin is not a terminal");
        assert!(!wanted(&args(&["tally", "claude", "-p", "hi"]), true));
        assert!(!wanted(&args(&["tally", "claude", "--print"]), true));
        assert!(wanted(&args(&["tally", "claude", "--", "-p"]), true), "past -- the word is the prompt");
        assert!(!wanted(&args(&["tally", "claude", "-p", "--", "x"]), true), "-p before -- is still print");
        assert!(wanted(&args(&["tally", "codex", "-p", "work"]), true), "codex -p is --profile");
        assert!(wanted(&args(&["tally", "start", "-p", "work"]), true), "start's provider is chosen later");
        assert!(!wanted(&args(&["tally", "codex", "--internal-codex-pty-child"]), true));
        assert!(wanted(&args(&["tally", "claude", "--", "--internal-codex-pty-child"]), true), "past -- an internal-looking word is the prompt");
        assert!(!wanted(&args(&["tally", "codex", "--internal-codex-pty-child", "--", "x"]), true), "before -- it is still the internal entry");
        assert!(!wanted(&args(&["tally", "status"]), true));
        assert!(!wanted(&args(&["tally"]), true));
        assert!(!wanted(&[], true));
    }

    fn verdict(candidate: u32, pgid: u32, pid: &str, start: &str) -> bool {
        let value = |v: &str| if v.is_empty() { Env::Absent } else { Env::Value(v.into()) };
        let dead = Dead { pid: 200, start: Some("7000001".into()), own_pid: 100, own_pgid: 100 };
        is_target(&dead, &Candidate { pid: candidate, pgid, env_pid: &value(pid), env_start: &value(start) })
    }

    #[test]
    fn a_target_is_in_the_group_and_names_the_supervisor_by_pid_and_start() {
        assert!(verdict(300, 100, "200", "7000001"));
        assert!(!verdict(300, 100, "200", "7000002"), "same pid, a different start: a reused pid");
        assert!(!verdict(300, 100, "201", "7000001"));
        assert!(!verdict(300, 100, "", ""), "a bystander of the group with no marker (a `tee`)");
        assert!(!verdict(300, 99, "200", "7000001"), "marked, but in another group");
        assert!(!verdict(100, 100, "200", "7000001"), "never the keeper itself");
        let unknown = Dead { pid: 200, start: None, own_pid: 100, own_pgid: 100 };
        let (pid, start) = (Env::Value("200".into()), Env::Value("7000001".into()));
        assert!(!is_target(&unknown, &Candidate { pid: 300, pgid: 100, env_pid: &pid, env_start: &start }), "no start time to compare: fail closed");
    }
}
