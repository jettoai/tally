//! A smart clear is a short-lived, pinned supervisor request. Never address it by PID alone.
use crate::{address, ty_native, ErrorKind};
use serde_json::{json, Value};
use std::os::unix::fs::DirBuilderExt;
use std::{
    ffi::OsString,
    fs,
    io::{self, IsTerminal, Write},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use tally_session_send::guarded_clear;
use tally_session_send::reopen;
use tally_session_send::{
    monitoring::Monitor, permit::Clock, preflight, registry, request, store, tasks,
};
use tally_terminal_host::proc_tty::start_text;

pub const HELP: &str = r#"usage: ty clear <address|project/provider> [--dry-run | --yes] [--json]

  ty clear t7 --dry-run     Inspect an idle window without changing it
  ty clear t7               Review and confirm in a terminal

Ends the current context. The supervisor may switch accounts or reopen using
the project's default provider. A Codex window is always reopened as a fresh window. Busy windows,
active background tasks, stale bindings and uncertain state are refused.
If the preview shows receiverReady=false, upgrade the supervisor first.
Use --yes only to authorize these effects in a script. No deferred clear."#;

type Failure = (ErrorKind, &'static str);
type Check<T> = Result<T, Failure>;
const STALE: Failure = (
    ErrorKind::StaleTarget,
    "Window, account or binding changed. Preview again.",
);
const BUSY: Failure = (
    ErrorKind::TargetBusy,
    "Clear needs a verified idle window with no active background tasks.",
);
const UNSUPPORTED:Failure=(ErrorKind::UnsupportedTransport,"Clear is unavailable. Check the window's session hooks, supervisor version and project default provider.");
const USAGE: Failure = (ErrorKind::Usage, "Specify one window. See 'ty help clear'.");
const UNCONFIRMED: Failure = (
    ErrorKind::TargetUnavailable,
    "Clear result unconfirmed. Check the window before retrying.",
);

#[derive(PartialEq, Debug)]
struct Plan {
    root: PathBuf,
    pid: u32,
    child: u32,
    address: String,
    provider: String,
    account: String,
    conversation: String,
    binding: String,
    default: Option<String>,
    project: String,
    since: Value,
}

fn load(path: &Path) -> Check<Value> {
    serde_json::from_slice(&fs::read(path).map_err(|_| STALE)?).map_err(|_| STALE)
}
fn string(v: &Value) -> Check<String> {
    v.as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .ok_or(STALE)
}
fn project_default(root: &Path, project: &str) -> Check<Option<String>> {
    let path = root.join("project-policies.json");
    if !path.try_exists().map_err(|_| STALE)? {
        return Ok(None);
    }
    let policies = load(&path)?;
    let d = &policies["defaults"][project];
    match d.as_str() {
        Some("claude" | "codex") => Ok(Some(string(d)?)),
        None if d.is_null() => Ok(None),
        _ => Err(UNSUPPORTED),
    }
}

/// Whether a window of this provider and project default has no clear to offer.
fn reopen_unsupported(provider: &str, default: Option<&str>) -> bool {
    !matches!(provider, "claude" | "codex") || (provider == "codex" && reopen::clear_reopen_target(provider, default).is_none())
}

fn inspect(name: &str) -> Check<Plan> {
    let root = PathBuf::from(std::env::var_os("HOME").ok_or(STALE)?).join(".tally");
    if !root.is_absolute() {
        return Err(STALE);
    }
    let roster = ty_native::read(&["session", "list", "--json"])?;
    let w = ty_native::lookup(&roster, name)?;
    let addr = string(&w["address"])?;
    if address::parse(&addr).is_none() || ty_native::lookup(&roster, &addr)? != w {
        return Err(STALE);
    }
    if w["state"] != "idle" || w["backgroundTasksTotal"] != 0 {
        return Err(BUSY);
    }
    let status = ty_native::read(&["status", "--json"])?;
    let mut rows = status["sessions"]
        .as_array()
        .ok_or(STALE)?
        .iter()
        .filter(|s| s["address"] == addr);
    let s = rows.next().ok_or(STALE)?;
    if rows.next().is_some()
        || s["supervised"] != true
        || ["pid", "supervisorPid", "directory", "provider"]
            .iter()
            .any(|&k| s[k] != w[k])
    {
        return Err(STALE);
    }
    if s["state"] != "idle"
        || s["background"] != "absent"
        || s["stateObservation"]["stale"] != false
        || s["backgroundCount"].as_u64().is_some_and(|n| n != 0)
    {
        return Err(BUSY);
    }
    if !s["supportedActions"]
        .as_array()
        .is_some_and(|a| a.iter().any(|x| x == "clear"))
    {
        return Err(UNSUPPORTED);
    }
    let pid = u32::try_from(s["supervisorPid"].as_u64().ok_or(STALE)?).map_err(|_| STALE)?;
    let child = u32::try_from(s["pid"].as_u64().ok_or(STALE)?).map_err(|_| STALE)?;
    let project = string(&s["project"])?;
    let default = project_default(&root, &project)?;
    let provider = string(&s["provider"])?;
    if reopen_unsupported(&provider, default.as_deref()) {
        return Err(UNSUPPORTED);
    }
    let dir = root.join("supervisor-state");
    let r = registry::read(&dir, pid, &start_text(pid).ok_or(STALE)?).ok_or(STALE)?;
    let plan = Plan {
        root,
        pid,
        child,
        address: addr,
        provider,
        account: string(&s["accountID"])?,
        conversation: string(&s["transcriptSessionID"])?,
        binding: r.binding_id,
        default,
        project,
        since: s["stateSince"].clone(),
    };
    plan.verify(&dir)?;
    Ok(plan)
}

impl Plan {
    fn verify(&self, dir: &Path) -> Check<()> {
        let start = start_text(self.pid).ok_or(STALE)?;
        let r = registry::read(dir, self.pid, &start).ok_or(STALE)?;
        if !r.exact
            || r.address != self.address
            || r.provider != self.provider
            || r.child_pid != Some(self.child)
            || r.child_start.as_deref() != Some(start_text(self.child).ok_or(STALE)?.as_str())
            || r.binding_id != self.binding
        {
            return Err(STALE);
        }
        let state = load(&dir.join(format!("{}.state", self.pid)))?;
        let ver = state["supervisorVersion"].as_str().ok_or(UNSUPPORTED)?;
        let nums = ver
            .split('.')
            .map(str::parse::<u32>)
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| UNSUPPORTED)?;
        if nums.len() != 3 || nums.as_slice() < [0, 85, 36].as_slice() {
            return Err(UNSUPPORTED);
        }
        if state["accountID"] != self.account
            || state["childPid"] != self.child
            || project_default(&self.root, &self.project)? != self.default
        {
            return Err(STALE);
        }
        if state["state"] != "idle"
            || r.phase != "idle"
            || state["background"] != "absent"
            || !matches!(tasks::read(dir,self.pid,&start),Some(Some(t)) if t.total==0 && t.rows.is_empty())
        {
            return Err(BUSY);
        }
        if self.provider == "claude" {
            if r.conversation_id.as_ref() != Some(&self.conversation) || state["quiet"] != true {
                return Err(STALE);
            }
        } else if load(&dir.join(format!("{}.codex-binding", self.pid)))?["sessionID"]
            != self.conversation
        {
            return Err(STALE);
        }
        let start_pid = |n: i32| start_text(n as u32)?.parse::<i64>().ok();
        let monitor = Monitor::new(dir, &start_pid);
        if monitor.is_marked(&self.pid.to_string()) != (self.provider == "codex") {
            return Err(STALE);
        }
        preflight::line_admission(&monitor, &self.pid.to_string(), "/clear", true, &|| true)
            .map_err(|_| UNSUPPORTED)
    }
    fn preview(&self) -> Value {
        json!({"target":{"address":self.address,"provider":self.provider},"projectDefault":self.default,
            "receiverReady":guarded_clear::supported(&self.root.join("supervisor-state"),self.pid),"maySwitchAccount":true,"mayReopen":self.provider=="codex" || self.default.as_ref().is_some_and(|d|d!=&self.provider),
            "backgroundTasks":0,"state":"idle"})
    }
    fn execute(&self) -> Check<String> {
        let dir = self.root.join("supervisor-state");
        let input = self.root.join("input");
        if !guarded_clear::supported(&dir, self.pid) {
            return Err((
                ErrorKind::UnsupportedTransport,
                "Upgrade the supervisor to use guarded clear. Nothing was queued.",
            ));
        }
        if !input.try_exists().map_err(|_| UNSUPPORTED)? {
            fs::DirBuilder::new()
                .mode(0o700)
                .create(&input)
                .map_err(|_| UNSUPPORTED)?;
        }
        if !fs::symlink_metadata(&input).is_ok_and(|m| m.is_dir()) {
            return Err(UNSUPPORTED);
        }
        let clock = Clock::system();
        self.verify(&dir)?;
        let now = clock.wall_ms();
        let mut pin = request::pin(
            &dir,
            self.pid,
            &start_text(self.pid).ok_or(STALE)?,
            now,
            1000,
        )
        .ok_or(STALE)?;
        if pin.binding_id != self.binding || pin.address != self.address {
            return Err(STALE);
        }
        request::verify(
            &dir,
            &pin,
            clock.wall_ms(),
            start_text(self.pid).as_deref(),
            start_text(self.child).as_deref(),
        )
        .map_err(|_| STALE)?;
        // Same exact slot and composer gate as session clear, with a hard deadline
        // instead of the legacy 15 minute queue. Never replace another caller's request.
        pin.binding_id.insert_str(0, guarded_clear::PREFIX);
        let body = json!({"clearGuard":{"account":self.account,"project":self.project,"default":self.default,"conversation":self.conversation},"epoch":now,"text":"/clear","waitSeconds":4,"life":1,"composerOnly":true,
            "intent":"clear","pin":pin,"deadlineMs":pin.deadline_ms});
        let key = self.pid.to_string();
        store::enqueue_vacant(
            &input,
            store::Kind::Exact,
            &key,
            body.to_string().as_bytes(),
            now,
            900.,
            150.,
            &clock,
        )
        .map_err(|_| BUSY)?;
        let until = Instant::now() + Duration::from_secs(4);
        let slot = input.join(store::Kind::Exact.slot_name(&key));
        while Instant::now() < until {
            if let Some(data) = store::read_exact_answer(&input, &key, &pin.request_id, |_| false) {
                let answer: Value = serde_json::from_slice(&data).map_err(|_| UNCONFIRMED)?;
                if answer["epoch"] != now {
                    return Err(UNCONFIRMED);
                }
                store::clear_exact_answer(&input, &pin.request_id);
                store::clear_shared_answer(&input, &key, now);
                return match answer["outcome"].as_str() {
                    Some("submitted") => Ok("submitted".into()),
                    Some("moved-account") => Ok("account-move-requested".into()),
                    Some("reopened-provider") => Ok("reopen-requested".into()),
                    Some("stale-target") => Err(STALE),
                    Some("refused-dialog" | "refused-reopen-held") => Err((
                        ErrorKind::DialogOpen,
                        "Clear refused. Check for a dialog or draft.",
                    )),
                    Some("refused-expired") => Err(BUSY),
                    _ => Err(UNCONFIRMED),
                };
            }
            if clock.wall_ms() >= pin.deadline_ms || self.verify(&dir).is_err() {
                if let Ok(bytes) = fs::read(&slot) {
                    if serde_json::from_slice::<Value>(&bytes)
                        .is_ok_and(|v| v["pin"]["requestId"] == pin.request_id)
                        && store::withdraw(&input, store::Kind::Exact, &key, &bytes)
                    {
                        return Err(BUSY);
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        Err(UNCONFIRMED)
    }
}

fn run(args: &[OsString], json: bool) -> Check<()> {
    let name = args
        .first()
        .and_then(|v| v.to_str())
        .filter(|s| !s.starts_with('-'))
        .ok_or(USAGE)?;
    let (mut dry, mut yes, mut seen_json) = (false, false, false);
    for arg in &args[1..] {
        match arg.to_str() {
            Some("--dry-run") if !dry => dry = true,
            Some("--yes") if !yes => yes = true,
            Some("--json") if !seen_json => seen_json = true,
            _ => return Err(USAGE),
        }
    }
    if dry && yes {
        return Err(USAGE);
    }
    let plan = inspect(name)?;
    let mut preview = plan.preview();
    if !json {
        println!("{}  {}  idle, no background tasks. Clear context. The supervisor may switch accounts. Project default: {}.",
            plan.address,plan.provider,plan.default.as_deref().unwrap_or("none"));
        if plan.provider == "codex" {
            let target = reopen::clear_reopen_target(&plan.provider, plan.default.as_deref()).unwrap_or_default();
            println!("The supervisor reopens this window as a fresh {target} window.");
        } else if preview["mayReopen"] == true {
            println!("The supervisor may reopen this window as a fresh session.");
        }
    }
    if preview["receiverReady"] != true {
        if !json {
            println!("Preview only. This supervisor needs an upgrade for guarded clear.");
        }
        if !dry {
            return Err((
                ErrorKind::UnsupportedTransport,
                "Upgrade the supervisor to use guarded clear. Nothing was queued.",
            ));
        }
    }
    if dry {
        if json {
            preview["dryRun"] = json!(true);
            println!("{preview}");
        }
        return Ok(());
    }
    if !yes {
        if json || !io::stdin().is_terminal() || !io::stderr().is_terminal() {
            return Err((
                ErrorKind::Usage,
                "Preview with --dry-run. Confirmation required, use --yes to authorize the clear.",
            ));
        }
        eprint!("Clear {} now? [y/N] ", plan.address);
        io::stderr().flush().map_err(|_| STALE)?;
        let mut line = String::new();
        io::stdin().read_line(&mut line).map_err(|_| STALE)?;
        if !matches!(line.trim(), "y" | "Y" | "yes") {
            return Err((ErrorKind::TargetUnavailable, "Clear cancelled."));
        }
    }
    if inspect(name)? != plan {
        return Err(STALE);
    }
    let outcome = plan.execute()?;
    if json {
        preview["outcome"] = json!(outcome);
        println!("{preview}");
    } else {
        println!("{}  {outcome}", plan.address);
    }
    Ok(())
}

pub fn clear(args: &[OsString]) {
    let json = args.iter().any(|s| s == "--json");
    if let Err((kind, message)) = run(args, json) {
        if json {
            println!(
                "{}",
                json!({"error":{"kind":kind.as_str(),"message":message}})
            );
        } else {
            eprintln!("ty: {message}");
        }
        std::process::exit(kind.exit_code());
    }
}

#[cfg(all(test, target_os = "macos"))]
#[path = "ty_clear_tests.rs"]
mod tests;
