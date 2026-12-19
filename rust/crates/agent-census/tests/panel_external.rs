//! The Sessions page's outside windows: interactive Claude and Codex nobody at Tally started.
use tally_agent_census::catalog::{Kind, Provider};
use tally_agent_census::classify::Launcher;
use tally_agent_census::external::{panel_externals, PanelExternals};
use tally_agent_census::{Agent, Census, Observation};

fn agent(pid: u32, start: i64, provider: Provider, kind: Kind, launcher: Launcher) -> Agent {
    Agent {
        pid,
        process_start_us: start,
        provider,
        kind,
        launcher,
        launcher_evidence: "test",
        parent: None,
        address: None,
        directory: Some(format!("/w/{pid}")),
        cwd_mismatch: false,
        terminal: Some("/dev/ttys001".into()),
        terminal_host: "Terminal".into(),
        observation: Observation { state: "unknown", source: "none", detail_code: None, stale: true, background: false, rule_id: None, rule_version: None },
        send_capabilities: vec![],
        send_refusal: Some("not_tally_held"),
    }
}

fn found(c: &Census) -> Vec<(u32, i64)> {
    match panel_externals(Some(c)) {
        PanelExternals::Scanned(w) => w.iter().map(|w| (w.pid, w.process_start_us)).collect(),
        PanelExternals::NotScanned => panic!("a census was given"),
    }
}

#[test]
fn only_interactive_claude_and_codex_outside_tally_remain() {
    use Kind::*;
    use Launcher::*;
    use Provider::*;
    let census = Census {
        agents: vec![
            agent(1, 100, Claude, Interactive, External),
            agent(2, 100, Codex, Interactive, External),
            agent(3, 100, Claude, Interactive, InsideTallyWindow),
            agent(4, 100, Claude, Interactive, Tally),
            agent(5, 100, Claude, Headless, External),
            agent(6, 100, Codex, Service, External),
            agent(7, 100, Codex, DesktopApp, External),
            agent(8, 100, Gemini, Interactive, External),
        ],
        internal: vec![agent(9, 100, Claude, Interactive, External)],
    };
    assert_eq!(found(&census), [(1, 100), (2, 100)]);
}

#[test]
fn the_same_process_listed_twice_counts_once_and_a_reused_pid_counts_twice() {
    use Kind::*;
    use Launcher::*;
    use Provider::*;
    let census = Census {
        agents: vec![
            agent(1, 100, Claude, Interactive, External),
            agent(1, 100, Claude, Interactive, External),
            agent(1, 900, Claude, Interactive, External),
        ],
        internal: vec![],
    };
    assert_eq!(found(&census), [(1, 100), (1, 900)]);
}

#[test]
fn not_scanned_is_not_zero_found() {
    assert!(matches!(panel_externals(None), PanelExternals::NotScanned));
    assert!(matches!(panel_externals(Some(&Census::default())), PanelExternals::Scanned(w) if w.is_empty()));
}
