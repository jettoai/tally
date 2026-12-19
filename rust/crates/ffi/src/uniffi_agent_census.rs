//! UniFFI surface of the agent census (rust/crates/agent-census). Swift hands over the live
//! supervisors it read from `~/.tally/supervisor-state` and the account ids Tally knows; every
//! decision (what is an agent, who started it, what it is doing) is made in that crate.
use tally_agent_census as ac;

/// One live supervisor and the child it published (`child_pid` and `child_start_us` come as a pair).
#[derive(uniffi::Record)]
pub struct FfiCensusSupervisor {
    pub pid: u32,
    /// Kernel start time in microseconds, the same unit as `TALLY_SUPERVISOR_STARTED_AT`.
    pub start_us: i64,
    /// None while the supervisor has published no address yet.
    pub address: Option<String>,
    pub child_pid: Option<u32>,
    pub child_start_us: Option<i64>,
    pub send_capabilities: Vec<String>,
}

#[derive(uniffi::Record)]
pub struct FfiAgent {
    pub pid: u32,
    pub process_start_us: i64,
    pub provider: String,
    pub kind: String,
    pub launcher: String,
    pub launcher_evidence: String,
    pub parent: Option<String>,
    pub address: Option<String>,
    pub directory: Option<String>,
    pub cwd_mismatch: bool,
    pub terminal: Option<String>,
    pub terminal_host: String,
    pub state: String,
    pub state_source: String,
    pub detail_code: Option<String>,
    pub stale: bool,
    pub background: bool,
    /// The screen rule and manifest version behind a `screen_manifest` state.
    pub rule_id: Option<String>,
    pub rule_version: Option<String>,
    pub send_capabilities: Vec<String>,
    pub send_refusal: Option<String>,
}

#[derive(uniffi::Record)]
pub struct FfiCensus {
    pub agents: Vec<FfiAgent>,
    /// Tally's own usage probes, for `--include-internal`.
    pub internal: Vec<FfiAgent>,
}

fn agent(a: ac::Agent) -> FfiAgent {
    FfiAgent {
        pid: a.pid,
        process_start_us: a.process_start_us,
        provider: a.provider.name().into(),
        kind: a.kind.name().into(),
        launcher: a.launcher.name().into(),
        launcher_evidence: a.launcher_evidence.into(),
        parent: a.parent,
        address: a.address,
        directory: a.directory,
        cwd_mismatch: a.cwd_mismatch,
        terminal: a.terminal,
        terminal_host: a.terminal_host,
        state: a.observation.state.into(),
        state_source: a.observation.source.into(),
        detail_code: a.observation.detail_code.map(Into::into),
        stale: a.observation.stale,
        background: a.observation.background,
        rule_id: a.observation.rule_id,
        rule_version: a.observation.rule_version,
        send_capabilities: a.send_capabilities,
        send_refusal: a.send_refusal.map(Into::into),
    }
}

/// Every Claude, Codex and Gemini process of this user, whoever started it. Read-only.
#[uniffi::export]
pub fn agent_census_run(supervisors: Vec<FfiCensusSupervisor>, account_ids: Vec<String>, home: String) -> FfiCensus {
    let c = ac::census_here(&census_supervisors(supervisors), &account_ids, &home);
    FfiCensus { agents: c.agents.into_iter().map(agent).collect(), internal: c.internal.into_iter().map(agent).collect() }
}

pub(crate) fn census_supervisors(supervisors: Vec<FfiCensusSupervisor>) -> Vec<ac::Supervisor> {
    supervisors
        .into_iter()
        .map(|s| ac::Supervisor {
            pid: s.pid,
            start_us: s.start_us,
            address: s.address,
            child: s.child_pid.zip(s.child_start_us).map(|(pid, start_us)| ac::Child { pid, start_us }),
            send_capabilities: s.send_capabilities,
        })
        .collect()
}

/// The window a process may call "you": `supervisor_pid` when `caller_pid` runs directly under that
/// window's own agent (`child_pid`), None otherwise or when any link cannot be read (agent-census
/// `direct`). `provider` is the window's. Read-only.
#[uniffi::export]
pub fn session_direct_self(caller_pid: u32, provider: String, supervisor_pid: Option<u32>, child_pid: Option<u32>, home: String) -> Option<u32> {
    ac::direct::direct_self(&ac::proc::SysProbe, caller_pid, &provider, supervisor_pid, child_pid, &home)
}

/// What `tally start <args>` does first: launch the directory's provider, exec Gemini with `argv`, or
/// say `message` and exit with `code`.
#[derive(uniffi::Enum)]
pub enum FfiStartPlan {
    Project,
    Gemini { argv: Vec<String> },
    Refused { message: String, code: i32 },
}

#[uniffi::export]
pub fn start_plan(path_var: String, args: Vec<String>) -> FfiStartPlan {
    match ac::start::plan_start(&path_var, &args) {
        ac::start::StartPlan::Project => FfiStartPlan::Project,
        ac::start::StartPlan::Gemini(argv) => FfiStartPlan::Gemini { argv },
        ac::start::StartPlan::Refused { message, code } => FfiStartPlan::Refused { message, code },
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn real_process_table_tells_a_direct_child_from_a_stranger() {
        let me = std::process::id();
        let parent = std::os::unix::process::parent_id();
        let grand = tally_terminal_host::proc_tty::bsd_info(parent).expect("parent readable").pbi_ppid;
        let started = std::time::Instant::now();
        let direct = session_direct_self(me, "claude".into(), Some(grand), Some(parent), "/nonexistent".into());
        eprintln!("session_direct_self took {:?}", started.elapsed());
        assert_eq!(direct, Some(grand));
        assert_eq!(session_direct_self(me, "claude".into(), Some(grand), Some(u32::MAX - 1), "/nonexistent".into()), None);
        assert_eq!(session_direct_self(me, "claude".into(), Some(grand + 1), Some(parent), "/nonexistent".into()), None);
    }
}
