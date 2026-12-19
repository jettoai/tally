//! The machine-wide agent census (herdr table row 19): every Claude, Codex and Gemini process this
//! user runs, whoever started it, with who started it, where it runs and what it can be known to be
//! doing. `tally status` knows only the windows Tally supervises; this lists the rest honestly.
//!
//! - `proc`: the process table and four single answers about one process (the `Probe` seam).
//! - `catalog`: which executables are agents, by real path, never by process name.
//! - `env`: one environment variable or argument 1 out of `KERN_PROCARGS2`, never the whole thing.
//! - `external`: the Sessions page's outside interactive Claude and Codex windows, from `census_quiet`.
//! - `classify`: who started it (`tally`, `inside_tally_window`, `external`) and Tally's own probes.
//! - `registry`: Claude Code's own per-session file, read by exact name only (never the `.key` files).
//! - `host`: which terminal it runs in, from its ancestors.
//! - `direct`: whether a process runs directly under one supervised window's own agent (B-5936).
//!
//! A STATE IS ONLY GIVEN WHERE THERE IS A SOURCE. An external Claude with a matching registry file
//! gets the state that file says, marked `registry_only`; everything else is `unknown` with source
//! `none`. Rows launched by Tally carry the state the supervisor wrote (`.state`); the caller puts
//! that over what this crate returns for them. Read-only: no process is signalled.
//!
//! Wired into `tally session list --all` (session-send `listing`, through the ffi crate).
//!
//! Not here yet (design 19.1/19.3): the herdr-reported state
//! (`via_herdr`), the `tally_tmux` foreground check that would let a Tally tmux pane take a send, and
//! the ancestor-supplied `parent` of an agent whose environment was cleared (M8).

pub mod catalog;
pub mod classify;
pub mod direct;
pub mod env;
pub mod external;
pub mod gemini_screen;
pub mod host;
pub mod proc;
pub mod start;
pub mod registry;

use catalog::{Kind, Provider};
use classify::Launcher;
use proc::{Probe, ProcRow};
use registry::Fs;
use std::collections::HashMap;
use std::path::PathBuf;

/// A live supervisor and the child it published, as the caller read them from `~/.tally/supervisor-state`.
#[derive(Clone, Debug)]
pub struct Supervisor {
    pub pid: u32,
    /// The supervisor's own kernel start time (microseconds); also the `TALLY_SUPERVISOR_STARTED_AT` it stamps.
    pub start_us: i64,
    /// None while the supervisor has published no address yet.
    pub address: Option<String>,
    pub child: Option<Child>,
    /// What `sessions[]` says this window can be sent; copied onto its agent row, never recomputed here.
    pub send_capabilities: Vec<String>,
}

#[derive(Clone, Copy, Debug)]
pub struct Child {
    pub pid: u32,
    pub start_us: i64,
}

pub struct Inputs<'a> {
    pub supervisors: &'a [Supervisor],
    pub config_homes: &'a [PathBuf],
    pub home: &'a str,
    pub uid: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Observation {
    /// `working`, `blocked`, `idle` or `unknown`.
    pub state: &'static str,
    /// `claude_native` or `none`.
    pub source: &'static str,
    pub detail_code: Option<&'static str>,
    pub stale: bool,
    pub background: bool,
    /// The screen rule that decided `state` and the manifest it came from (`screen_manifest` only).
    pub rule_id: Option<String>,
    pub rule_version: Option<String>,
}

impl Observation {
    fn none() -> Self {
        Observation { state: "unknown", source: "none", detail_code: Some("no_source"), stale: true, background: false, rule_id: None, rule_version: None }
    }
}

#[derive(Clone, Debug)]
pub struct Agent {
    pub pid: u32,
    pub process_start_us: i64,
    pub provider: Provider,
    pub kind: Kind,
    pub launcher: Launcher,
    pub launcher_evidence: &'static str,
    pub parent: Option<String>,
    pub address: Option<String>,
    pub directory: Option<String>,
    /// Kernel cwd and registry cwd disagree (the kernel's is the one reported).
    pub cwd_mismatch: bool,
    pub terminal: Option<String>,
    pub terminal_host: String,
    pub observation: Observation,
    pub send_capabilities: Vec<String>,
    pub send_refusal: Option<&'static str>,
}

#[derive(Default, Debug)]
pub struct Census {
    pub agents: Vec<Agent>,
    /// Tally's own usage probes, kept apart for `--include-internal`.
    pub internal: Vec<Agent>,
}

fn observe(entry: Option<&registry::Entry>, tally_row: bool) -> Observation {
    let Some(e) = entry.filter(|e| registry::version_at_least(&e.version, registry::MIN_REGISTRY_VERSION)) else {
        return Observation::none();
    };
    let (state, background) = match e.status.as_str() {
        "busy" => ("working", false),
        "shell" => ("working", true),
        "idle" => ("idle", false),
        "waiting" if e.waiting_for.as_deref().is_some_and(|w| !w.is_empty()) => ("blocked", false),
        _ => ("unknown", false),
    };
    // Thinner than the supervisor's own reading (no hook, transcript or login axis): say so on rows it is all there is.
    Observation { state, source: "claude_native", detail_code: (!tally_row).then_some("registry_only"), stale: false, background, rule_id: None, rule_version: None }
}

pub fn census(probe: &dyn Probe, fs: &dyn Fs, inputs: &Inputs) -> Census {
    let all = probe.processes();
    let mine: Vec<&ProcRow> = all.iter().filter(|r| r.uid == inputs.uid).collect();
    let table: HashMap<u32, &ProcRow> = mine.iter().map(|r| (r.pid, *r)).collect();
    let mut out = Census::default();
    for row in &mine {
        let Some((provider, kind)) = catalog::identify_for_census(probe, row, inputs.home) else { continue };
        let launch = classify::launcher(probe, row, &table, inputs.supervisors);
        let tally_row = launch.launcher == Launcher::Tally;
        // Only a window Tally holds can be typed into: its supervisor pinned it. Anything else is
        // someone else's terminal, whatever messaging socket its registry file names.
        let held = launch.supervisor.filter(|_| tally_row).map(|i| &inputs.supervisors[i]);
        let start_sec = row.start_us / 1_000_000;
        let entry = (provider == Provider::Claude).then(|| registry::lookup(fs, inputs.config_homes, row.pid, start_sec)).flatten();
        let directory = probe.cwd(row.pid);
        let agent = Agent {
            pid: row.pid,
            process_start_us: row.start_us,
            provider,
            kind,
            launcher: launch.launcher,
            launcher_evidence: launch.evidence,
            parent: launch.parent,
            address: held.and_then(|s| s.address.clone()),
            cwd_mismatch: matches!((&directory, entry.as_ref().and_then(|e| e.cwd.as_ref())), (Some(k), Some(r)) if k != r),
            directory,
            terminal: row.tty_dev.and_then(|_| probe.tty_path(row.pid)),
            terminal_host: host::label(row, &table),
            observation: if provider == Provider::Claude { observe(entry.as_ref(), tally_row) } else { Observation::none() },
            send_capabilities: held.map(|s| s.send_capabilities.clone()).unwrap_or_default(),
            send_refusal: (!tally_row).then_some("not_tally_held"),
        };
        if !tally_row && classify::under_tally_app(row, &table) {
            out.internal.push(agent);
        } else {
            out.agents.push(agent);
        }
    }
    // Gemini relaunches itself (`node --no-warnings ...`) and waits for the copy it started: one
    // window, listed once as the copy that does the work. Only that shape: the copy's own parent is
    // the launcher and both are on the same terminal. A Gemini that a Gemini started through a shell
    // or a pty (a shell tool running `gemini -p`) is another window and stays.
    let copies: Vec<(u32, Option<String>)> =
        out.agents.iter().filter(|a| a.provider == Provider::Gemini).filter_map(|a| Some((table.get(&a.pid)?.ppid, a.terminal.clone()))).collect();
    let waits_for_a_copy = |a: &Agent| a.terminal.is_some() && copies.iter().any(|(parent, terminal)| *parent == a.pid && *terminal == a.terminal);
    out.agents.retain(|a| a.provider != Provider::Gemini || !waits_for_a_copy(a));
    out
}

/// The census of this machine without reading any screen: the real process table, the real registry
/// files, this user's processes. A Gemini row says `unknown` (`no_source`) until `gemini_screen` looks.
pub fn census_quiet(supervisors: &[Supervisor], account_ids: &[String], home: &str) -> Census {
    let homes = registry::config_homes(std::path::Path::new(home), account_ids);
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    census(&proc::SysProbe, &registry::StdFs, &Inputs { supervisors, config_homes: &homes, home, uid })
}

/// `census_quiet` plus what the screens of the herdr Geminis show.
pub fn census_here(supervisors: &[Supervisor], account_ids: &[String], home: &str) -> Census {
    let mut found = census_quiet(supervisors, account_ids, home);
    gemini_screen::observe(&mut found, &proc::SysProbe, &gemini_screen::Herdr, &std::time::Instant::now);
    found
}

#[cfg(test)]
mod tests;
#[cfg(test)]
mod gemini_tests;
#[cfg(test)]
mod gemini_gate_tests;
#[cfg(test)]
mod gemini_send_tests;
