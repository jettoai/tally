//! The Sessions page's outside windows: interactive Claude and Codex that neither Tally started nor
//! runs inside one of its windows, from `census_quiet` (no screen is read). Headless, service and
//! desktop-app processes, Gemini, and Tally's own usage probes (`Census::internal`) are left out.

use crate::catalog::{Kind, Provider};
use crate::classify::Launcher;
use crate::Census;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExternalWindow {
    pub pid: u32,
    pub process_start_us: i64,
    pub provider: Provider,
    pub directory: Option<String>,
    pub terminal: Option<String>,
    pub terminal_host: String,
    /// `working`, `blocked`, `idle` or `unknown`, as the census observed it.
    pub state: &'static str,
}

#[derive(Debug, PartialEq, Eq)]
pub enum PanelExternals {
    /// No census has been taken yet: show nothing, claim nothing.
    NotScanned,
    /// A census was taken; empty means it found none.
    Scanned(Vec<ExternalWindow>),
}

/// One entry per process (pid and start time: a reused pid is another process), by directory then pid.
pub fn panel_externals(scan: Option<&Census>) -> PanelExternals {
    let Some(census) = scan else { return PanelExternals::NotScanned };
    let mut found: Vec<ExternalWindow> = vec![];
    for a in &census.agents {
        let wanted = a.launcher == Launcher::External && a.kind == Kind::Interactive && matches!(a.provider, Provider::Claude | Provider::Codex);
        if wanted && !found.iter().any(|f| f.pid == a.pid && f.process_start_us == a.process_start_us) {
            found.push(ExternalWindow {
                pid: a.pid,
                process_start_us: a.process_start_us,
                provider: a.provider,
                directory: a.directory.clone(),
                terminal: a.terminal.clone(),
                terminal_host: a.terminal_host.clone(),
                state: a.observation.state,
            });
        }
    }
    found.sort_by(|a, b| (&a.directory, a.pid, a.process_start_us).cmp(&(&b.directory, b.pid, b.process_start_us)));
    PanelExternals::Scanned(found)
}
