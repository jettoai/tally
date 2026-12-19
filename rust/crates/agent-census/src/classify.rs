//! Who started an agent, decided from three facts and never from a name (design 19.1 step 3):
//! 1. a live supervisor published this very process as its child (pid AND start time),
//! 2. the process inherited `TALLY_SUPERVISOR_PID` plus `TALLY_SUPERVISOR_STARTED_AT` naming a live
//!    supervisor that is not its parent (a `claude -p` or script run inside a Tally window),
//! 3. neither: it is external.

use crate::env::Env;
use crate::proc::{ancestors, Probe, ProcRow};
use crate::Supervisor;
use std::collections::HashMap;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Launcher {
    Tally,
    InsideTallyWindow,
    External,
}

impl Launcher {
    pub fn name(self) -> &'static str {
        match self {
            Launcher::Tally => "tally",
            Launcher::InsideTallyWindow => "inside_tally_window",
            Launcher::External => "external",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Launch {
    pub launcher: Launcher,
    pub evidence: &'static str,
    /// The address of the window an `inside_tally_window` agent was started in.
    pub parent: Option<String>,
    pub supervisor: Option<usize>,
}

/// A supervisor counts as alive only when its pid is in the table WITH the start time it published:
/// a reused pid is a different process.
fn alive(table: &HashMap<u32, &ProcRow>, s: &Supervisor) -> bool {
    table.get(&s.pid).is_some_and(|r| r.start_us == s.start_us)
}

pub fn launcher(probe: &dyn Probe, row: &ProcRow, table: &HashMap<u32, &ProcRow>, sups: &[Supervisor]) -> Launch {
    let found = |launcher, evidence, supervisor: Option<usize>| Launch {
        launcher,
        evidence,
        parent: (launcher == Launcher::InsideTallyWindow).then(|| sups[supervisor.unwrap_or(0)].address.clone()).flatten(),
        supervisor,
    };
    if let Some(i) = sups.iter().position(|s| alive(table, s) && s.child.is_some_and(|c| c.pid == row.pid && c.start_us == row.start_us)) {
        return found(Launcher::Tally, "child_identity", Some(i));
    }
    let pid = match probe.env_value(row.pid, "TALLY_SUPERVISOR_PID") {
        Env::Value(v) => v.parse::<u32>().ok(),
        Env::Absent => None,
        Env::Unreadable => return found(Launcher::External, "env_unreadable", None),
    };
    let Some(pid) = pid else { return found(Launcher::External, "no_supervisor", None) };
    let started = match probe.env_value(row.pid, "TALLY_SUPERVISOR_STARTED_AT") {
        Env::Value(v) => v.parse::<i64>().ok(),
        _ => None,
    };
    // Both halves must name one live supervisor; a pid alone could be a reused one.
    match started.and_then(|st| sups.iter().position(|s| s.pid == pid && s.start_us == st && alive(table, s))) {
        Some(i) => found(Launcher::InsideTallyWindow, "env_supervisor", Some(i)),
        None => found(Launcher::External, "env_supervisor_gone", None),
    }
}

/// Tally's own usage probes (`claude -p "/usage"`, `codex app-server`) run under the Tally app
/// process; the supervisor (a `tally` CLI) is not that app. Case-sensitive on purpose.
pub fn under_tally_app(row: &ProcRow, table: &HashMap<u32, &ProcRow>) -> bool {
    ancestors(row, table).any(|p| p.exe.as_deref().is_some_and(is_tally_app_exe))
}

fn is_tally_app_exe(exe: &str) -> bool {
    let mut parts = exe.rsplit('/');
    let (file, macos, contents, app) = (parts.next(), parts.next(), parts.next(), parts.next());
    file.is_some_and(|f| f.starts_with("Tally")) && macos == Some("MacOS") && contents == Some("Contents") && app.is_some_and(|a| a.starts_with("Tally") && a.ends_with(".app"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_app_process_is_a_tally_app() {
        assert!(is_tally_app_exe("/Applications/Tally.app/Contents/MacOS/Tally"));
        assert!(is_tally_app_exe("/x/Tally Dev.app/Contents/MacOS/Tally Dev"));
        assert!(!is_tally_app_exe("/Applications/Tally.app/Contents/MacOS/tally"));
        assert!(!is_tally_app_exe("/usr/local/bin/tally"));
        assert!(!is_tally_app_exe("/Applications/Other.app/Contents/MacOS/Tally"));
    }
}
