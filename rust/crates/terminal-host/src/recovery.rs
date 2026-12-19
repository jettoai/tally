//! Opening a `--keep-running` Claude window's conversation again after its private tmux server died.
//!
//! A kept window leaves a small record in `~/.tally/recovery` (outside the supervisor-state sweep,
//! which deletes a dead pid's files): its address, account, directory, conversation, the kernel
//! identity (pid and start time) of its supervisor, child and tmux server, and the boot it ran in.
//! Nothing that could hold a credential goes in: the arguments are the allow-listed ones.
//!
//! A window that ends on its own retires its record (`retire`), so only a host that died leaves one.
//! `tally attach --recover tN` reopens a record only when ALL of these hold: the same boot; the
//! server, the supervisor and the child are each shown gone by pid AND start time; no live window
//! holds the conversation; the directory and the account are still there. An unreachable socket, a
//! missing pane or a detached client prove nothing and are not looked at. The reopen is the strict
//! `--resume <id>` of that conversation, and it never falls back to a new one.

use crate::{launch, proc_tty, write_private_atomic, Error};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const MAX_RECORDS: usize = 32;
/// How long a started attempt is the only one asked about before a new one may be made.
const ATTEMPT_LIVES_MS: u64 = 60_000;

pub fn dir(home: &Path) -> PathBuf {
    home.join(".tally").join("recovery")
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
pub struct Proc {
    pub pid: u32,
    pub start: String,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Record {
    pub version: u32,
    pub address: String,
    pub account: String,
    pub cwd: String,
    pub conversation: String,
    pub args: Vec<String>,
    pub supervisor: Proc,
    pub child: Option<Proc>,
    pub server: Proc,
    pub socket: String,
    pub boot: String,
    #[serde(default)]
    pub updated_ms: u64,
    /// A reopen was started at this time and has not been confirmed yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attempt_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovered_to: Option<String>,
}

pub struct Window<'a> {
    pub address: &'a str,
    pub account: &'a str,
    pub conversation: &'a str,
    pub supervisor_pid: u32,
    pub supervisor_start: &'a str,
    pub child_pid: Option<u32>,
    pub child_start: Option<&'a str>,
}

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

/// The kernel's boot time in seconds: a different value means the Mac restarted.
pub fn boot_id() -> Option<String> {
    let mut tv: libc::timeval = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::timeval>();
    let mut mib = [libc::CTL_KERN, libc::KERN_BOOTTIME];
    // SAFETY: `tv` is a plain struct of `len` bytes that the kernel fills in.
    let rc = unsafe { libc::sysctl(mib.as_mut_ptr(), 2, std::ptr::addr_of_mut!(tv).cast(), &mut len, std::ptr::null_mut(), 0) };
    (rc == 0).then(|| tv.tv_sec.to_string())
}

pub(crate) fn plain(s: &str) -> bool {
    !s.is_empty() && s.len() <= 64 && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
}

pub(crate) fn alive(p: &Proc) -> bool {
    proc_tty::start_text(p.pid).as_deref() == Some(p.start.as_str())
}

fn file(dir: &Path, address: &str) -> PathBuf {
    dir.join(format!("{address}.json"))
}

fn load(dir: &Path, address: &str) -> Option<Record> {
    let r: Record = serde_json::from_slice(&std::fs::read(file(dir, address)).ok()?).ok()?;
    (r.version == 1 && r.address == address).then_some(r)
}

fn save(dir: &Path, r: &Record) -> Result<(), Error> {
    let mut bytes = serde_json::to_vec(r).map_err(|e| Error(e.to_string()))?;
    bytes.push(b'\n');
    write_private_atomic(&file(dir, &r.address), &bytes)
}

fn all(dir: &Path) -> Vec<Record> {
    let names = std::fs::read_dir(dir).into_iter().flatten().flatten().filter_map(|e| e.file_name().to_str()?.strip_suffix(".json").map(String::from));
    names.filter_map(|a| load(dir, &a)).collect()
}

/// The `<pid>.launch` the supervisor wrote at start-up: its directory and allow-listed arguments.
#[derive(Deserialize)]
pub(crate) struct LaunchFile {
    pub(crate) cwd: String,
    #[serde(default)]
    pub(crate) args: Vec<String>,
}

pub(crate) fn launch_file(state_dir: &Path, supervisor_pid: u32) -> Option<LaunchFile> {
    serde_json::from_slice(&std::fs::read(state_dir.join(format!("{supervisor_pid}.launch"))).ok()?).ok()
}

/// The only arguments a reopen replays besides the conversation: the model and effort it ran with.
pub(crate) fn axes(args: &[String]) -> Vec<String> {
    let mut out = vec![];
    let mut it = args.iter().peekable();
    while let Some(a) = it.next() {
        if ["--model", "--effort"].contains(&a.split('=').next().unwrap_or("")) {
            out.push(a.clone());
            if !a.contains('=') && it.peek().is_some_and(|v| !v.starts_with('-')) {
                out.extend(it.next().cloned());
            }
        }
    }
    out
}

/// Keep the window's record in step with what the supervisor sees. Writes only when the identity or
/// the replayable content changed, so an idle window costs no write. Ok(false): nothing written
/// (not a Tally-owned tmux window, nothing to name, or nothing new).
pub fn record(dir: &Path, state_dir: &Path, w: &Window, boot: &str) -> Result<bool, Error> {
    if ![w.address, w.conversation].iter().all(|s| plain(s)) || w.account.is_empty() {
        return Ok(false);
    }
    let Some(b) = crate::binding::read(state_dir, w.supervisor_pid, w.supervisor_start).filter(|b| b.host == crate::host::HostKind::TallyTmux) else {
        return Ok(false);
    };
    let Some(server_start) = proc_tty::start_text(b.server_pid) else { return Ok(false) };
    let Some(launch) = launch_file(state_dir, w.supervisor_pid) else { return Ok(false) };
    let next = Record {
        version: 1,
        address: w.address.into(),
        account: w.account.into(),
        cwd: launch.cwd,
        conversation: w.conversation.into(),
        args: axes(&launch.args),
        supervisor: Proc { pid: w.supervisor_pid, start: w.supervisor_start.into() },
        child: w.child_pid.zip(w.child_start).map(|(pid, s)| Proc { pid, start: s.into() }),
        server: Proc { pid: b.server_pid, start: server_start },
        socket: b.socket,
        boot: boot.into(),
        updated_ms: 0,
        attempt_ms: None,
        recovered_to: None,
    };
    if load(dir, w.address).map(|old| Record { updated_ms: 0, ..old }) == Some(next.clone()) {
        return Ok(false);
    }
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    std::fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
    // A live window owns its conversation now: older records of it are moot.
    for old in all(dir).into_iter().filter(|r| r.conversation == w.conversation && r.address != w.address) {
        let _ = std::fs::remove_file(file(dir, &old.address));
    }
    let mut others = all(dir).into_iter().filter(|r| r.address != w.address).collect::<Vec<_>>();
    others.sort_by_key(|r| r.updated_ms);
    // The oldest finished windows go first; a window still running is never dropped for room.
    let mut over = (others.len() + 1).saturating_sub(MAX_RECORDS);
    for gone in others.iter().filter(|r| !alive(&r.supervisor)) {
        if over == 0 {
            break;
        }
        let _ = std::fs::remove_file(file(dir, &gone.address));
        over -= 1;
    }
    if over > 0 {
        return Err(Error(format!("{MAX_RECORDS} windows are still running and recorded")));
    }
    save(dir, &Record { updated_ms: now_ms(), ..next })?;
    Ok(true)
}

/// The window ended on its own (`/exit`, closed on purpose): there is nothing to come back to.
pub fn retire(dir: &Path, address: &str) {
    if plain(address) {
        let _ = std::fs::remove_file(file(dir, address));
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Sidecar {
    address: String,
    supervisor_pid: u32,
    supervisor_start: String,
    conversation_id: Option<String>,
    provider: Option<String>,
    checkout: Option<String>,
}

/// Every sidecar in `state_dir` that parses; an unreadable directory has none.
fn sidecars(state_dir: &Path) -> impl Iterator<Item = Sidecar> {
    std::fs::read_dir(state_dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().ends_with(".send-address-v1.json"))
        .filter_map(|e| serde_json::from_slice(&std::fs::read(e.path()).ok()?).ok())
}

/// The address of a live window that holds `conversation`, from the supervisors' own sidecars.
fn live_holder(state_dir: &Path, conversation: &str) -> Option<String> {
    held_except(state_dir, conversation, 0)
}

/// `live_holder` without the window of supervisor `except_pid`: a supervisor that exec'd itself
/// (self-update, hand-off) keeps its pid and its sidecar and must not find itself holding the conversation.
pub(crate) fn held_except(state_dir: &Path, conversation: &str, except_pid: u32) -> Option<String> {
    sidecars(state_dir)
        .find(|s| {
            s.supervisor_pid != except_pid
                && s.conversation_id.as_deref() == Some(conversation)
                && alive(&Proc { pid: s.supervisor_pid, start: s.supervisor_start.clone() })
        })
        .map(|s| s.address)
}

/// What a resume of a conversation does when a live window already holds it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Conflict {
    /// Nothing holds it: go on.
    Proceed,
    /// A reopen (`tally attach --recover`) is that conversation or nothing.
    Refuse,
    /// A hand-typed `--resume`: the flag is dropped and a new conversation opens, with a line saying so.
    Fresh,
    /// A pane's own conversation is held by a live window: say where, start nothing (`--new` opens a new one).
    Report,
}

pub fn resume_conflict(live_elsewhere: bool, strict: bool, from_pane: bool) -> Conflict {
    match (live_elsewhere, strict, from_pane) {
        (false, ..) => Conflict::Proceed,
        (true, _, true) => Conflict::Report,
        (true, true, false) => Conflict::Refuse,
        (true, false, false) => Conflict::Fresh,
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AccountChoice {
    NotRequested,
    /// Index into `available` of the account that had the conversation.
    Original(usize),
    Unavailable,
}

/// The reopen's account: the one that had the conversation, or none (never another).
pub fn strict_account_choice(want: Option<&str>, available: &[String]) -> AccountChoice {
    match want {
        None => AccountChoice::NotRequested,
        Some(w) => available.iter().position(|a| a == w).map_or(AccountChoice::Unavailable, AccountChoice::Original),
    }
}

/// The sentence a reopen ends with when it landed on an account other than `want`.
pub fn strict_account_refusal(want: Option<&str>, landed: &str) -> Option<String> {
    want.filter(|w| *w != landed).map(|w| format!("the account {w} that had this conversation is not available, so it was not opened on another"))
}

/// Which records a window that ended leaves behind: a hangup is a host that went away and keeps its
/// recovery record; any signal keeps the pane's restore record (a shutdown); a reopen retires neither.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Retire {
    pub recovery: bool,
    pub restore: bool,
}

pub fn retire_on_end(signal: i32, reopen: bool) -> Retire {
    Retire { recovery: !reopen && signal != libc::SIGHUP, restore: !reopen && signal == 0 }
}

/// `record` for what the supervisor has raw: only a Claude window with an address, an account and a conversation has one.
#[allow(clippy::too_many_arguments)]
pub fn record_if_eligible(dir: &Path, state_dir: &Path, provider: &str, address: Option<&str>, account: Option<&str>, conversation: Option<&str>, supervisor: (u32, &str), child: (Option<u32>, Option<&str>), boot: &str) -> Result<bool, Error> {
    let (true, Some(address), Some(account), Some(conversation)) = (provider == "claude", address, account, conversation) else { return Ok(false) };
    let w = Window { address, account, conversation, supervisor_pid: supervisor.0, supervisor_start: supervisor.1, child_pid: child.0, child_start: child.1 };
    record(dir, state_dir, &w, boot)
}

/// Why this record cannot be reopened, or None when every condition holds.
pub fn blocker(r: &Record, state_dir: &Path, boot: &str, accounts: &[String]) -> Option<String> {
    if let Some(to) = &r.recovered_to {
        return Some(format!("it was already reopened as {to}"));
    }
    if r.boot != boot {
        return Some("the Mac restarted since this window ran".into());
    }
    let running = |what: &str, p: &Proc| alive(p).then(|| format!("its {what} (pid {}) is still running", p.pid));
    if let Some(why) = running("tmux server", &r.server).or_else(|| running("supervisor", &r.supervisor)).or_else(|| r.child.as_ref().and_then(|c| running("provider", c))) {
        return Some(why);
    }
    if let Some(at) = live_holder(state_dir, &r.conversation) {
        return Some(format!("the conversation is open in window {at}"));
    }
    if !Path::new(&r.cwd).is_dir() {
        return Some(format!("its directory {} is gone", r.cwd));
    }
    (!accounts.contains(&r.account)).then(|| format!("its account {} is not available", r.account))
}

/// `tally attach --recover`: one line per record, then one per window with no record that is known
/// not to be recoverable, with the reason. Only what the supervisors' own files already say is read.
pub fn list(dir: &Path, state_dir: &Path, boot: &str, accounts: &[String]) -> String {
    let mut records = all(dir);
    records.sort_by_key(|r| std::cmp::Reverse(r.updated_ms));
    let line = |r: &Record| {
        let verdict = blocker(r, state_dir, boot, accounts).map_or("recoverable".to_string(), |why| format!("not recoverable: {why}"));
        format!("{}\t{}\t{}\t{verdict}\n", r.address, r.conversation, r.cwd)
    };
    let others = unrecoverable(&records, state_dir);
    if records.is_empty() && others.is_empty() {
        return "no windows to recover\n".into();
    }
    records.iter().map(line).chain(others).collect()
}

/// The windows the sidecars name that no record covers, with why each cannot be reopened. A window
/// whose provider or host cannot be told is not listed, and nothing is written for any of them.
fn unrecoverable(records: &[Record], state_dir: &Path) -> Vec<String> {
    use crate::host::{native_read, HostKind};
    let mut out = vec![];
    for s in sidecars(state_dir) {
        if records.iter().any(|r| r.address == s.address) || !plain(&s.address) {
            continue;
        }
        let host = crate::binding::read(state_dir, s.supervisor_pid, &s.supervisor_start)
            .map(|b| b.host)
            .or_else(|| native_read(state_dir, s.supervisor_pid, &s.supervisor_start).map(|n| n.kind));
        let why = match (s.provider.as_deref(), host) {
            // A Tally tmux window has its own record while it runs, and a window that ended on purpose retired it.
            (Some("claude"), Some(HostKind::TallyTmux)) => continue,
            (Some("claude"), None | Some(HostKind::Tty)) => "it runs in an ordinary terminal, which keeps nothing to reopen once it closes",
            (Some("claude"), Some(HostKind::HerdrCore | HostKind::HerdrTui)) => "it runs in herdr, which keeps its own terminals; reopen it there",
            (Some("claude"), Some(HostKind::UserTmux)) => "it runs in your own tmux, not a server Tally started",
            (Some("claude"), Some(HostKind::Unknown)) => "the terminal it started in could not be identified",
            (Some("codex"), _) => "Codex windows are not recorded, so their conversation cannot be reopened here",
            _ => continue,
        };
        let (conversation, cwd) = (s.conversation_id.as_deref().unwrap_or("-"), s.checkout.as_deref().unwrap_or("-"));
        out.push((s.address.clone(), format!("{}\t{conversation}\t{cwd}\tnot recoverable: {why}\n", s.address)));
    }
    out.sort();
    out.into_iter().map(|(_, l)| l).collect()
}

/// The arguments of the reopened window: the conversation, and the model and effort it ran with.
fn replay(r: &Record) -> Vec<String> {
    ["claude", "--resume", &r.conversation].map(String::from).into_iter().chain(r.args.iter().cloned()).collect()
}

pub struct Ctx<'a> {
    pub dir: &'a Path,
    pub state_dir: &'a Path,
    pub hosts_dir: &'a Path,
    pub tmux: &'a Path,
    pub exe: &'a str,
    pub boot: &'a str,
    pub accounts: &'a [String],
    pub wait: Duration,
}

/// The local lock of one conversation, held until the returned file is dropped.
fn lock(dir: &Path, conversation: &str) -> Option<std::fs::File> {
    use std::os::unix::io::AsRawFd;
    let f = std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(dir.join(format!("{conversation}.lock"))).ok()?;
    // SAFETY: flock on a descriptor this function owns.
    (unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0).then_some(f)
}

/// Reopen the conversation of the window at `address`; the address of the new window, or why not.
pub fn recover(c: &Ctx, address: &str) -> Result<String, String> {
    let Some(first) = plain(address).then(|| load(c.dir, address)).flatten() else { return Err(format!("there is no recovery record for {address}")) };
    let _held = lock(c.dir, &first.conversation).ok_or("another tally attach --recover of this conversation is running")?;
    // Everything above was read before the lock: what counts is what the lock sees.
    let mut r = load(c.dir, address).ok_or_else(|| format!("there is no recovery record for {address}"))?;
    let saved = |r: &Record| save(c.dir, r).map_err(|e| e.0);
    let done = |mut r: Record, at: String| -> Result<String, String> {
        (r.recovered_to, r.attempt_ms) = (Some(at.clone()), None);
        saved(&r).map(|()| at)
    };
    if let Some(started) = r.attempt_ms {
        // Only the attempt already made is asked about; a second window is never opened beside it.
        if let Some(at) = live_holder(c.state_dir, &r.conversation) {
            return done(r, at);
        }
        if now_ms().saturating_sub(started) < ATTEMPT_LIVES_MS {
            return Err("a reopen was started a moment ago and has not shown up yet; run the same command again in a few seconds".into());
        }
        r.attempt_ms = None;
        saved(&r)?;
        return Err("the earlier reopen never produced a window; run the same command again to try once more".into());
    }
    if let Some(why) = blocker(&r, c.state_dir, c.boot, c.accounts) {
        return Err(format!("{address} cannot be reopened: {why}"));
    }
    r.attempt_ms = Some(now_ms());
    saved(&r)?;
    let plan = launch::plan_detached(c.tmux, c.hosts_dir, c.exe, &r.cwd, &replay(&r)[..]).map_err(|e| e.0)?;
    let started = std::process::Command::new(&plan.argv[0])
        .args(&plan.argv[1..])
        .env("TALLY_STRICT_RESUME", "1")
        .env("TALLY_STRICT_ACCOUNT", &r.account)
        .env_remove("TMUX")
        .stdin(std::process::Stdio::null())
        .status();
    if !started.is_ok_and(|s| s.success()) {
        r.attempt_ms = None;
        saved(&r)?;
        return Err("tmux could not start the new window".into());
    }
    let began = Instant::now();
    while began.elapsed() < c.wait {
        if let Some(at) = live_holder(c.state_dir, &r.conversation) {
            return done(r.clone(), at);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Err("the new window was started but has not taken the conversation yet; run the same command again to check on it".into())
}
