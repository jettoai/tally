//! Whether a process runs directly under one supervised window, so that window may be called "you"
//! (B-5936). The marker a process inherits names the window it DESCENDS from, which an agent nested
//! inside that window shares; only the process tree tells the two apart.

use crate::catalog::identify;
use crate::proc::{Probe, ProcRow};
use std::collections::HashSet;

/// `supervisor` when `caller` descends from that window's own agent (`child`) without crossing another
/// agent process on the way, else None. None also when any link cannot be read: a window left out of
/// "you" is listed with the others, while a wrong "you" sends into another conversation. `provider`
/// is the window's. A conversation id is deliberately not an input: a live process witness decides,
/// and an id that lags behind `/clear` could only reject a direct window.
pub fn direct_self(probe: &dyn Probe, caller: u32, provider: &str, supervisor: Option<u32>, child: Option<u32>, home: &str) -> Option<u32> {
    let (supervisor, child) = (supervisor?, child?);
    let mut at = probe.process(caller)?.ppid;
    let mut seen = HashSet::new();
    while at > 1 && seen.insert(at) && seen.len() <= 64 {
        let row = probe.process(at)?;
        if row.pid == child {
            return (row.ppid == supervisor).then_some(supervisor);
        }
        if is_agent(probe, &row, home) {
            // Codex's npm launcher (node) is the published child and spawns the native binary.
            let launcher = (provider == "codex" && row.ppid == child).then(|| probe.process(child)).flatten();
            return launcher.filter(|l| basename(l) == "node" && l.ppid == supervisor).map(|_| supervisor);
        }
        at = row.ppid;
    }
    None
}

/// An agent boundary: what the catalog recognises by path, any executable whose name says claude or
/// codex, or one whose path cannot be read. The name half over-matches on purpose: a nested agent at a
/// path the catalog does not know must still stop the walk, or the walk would pass it and reach the
/// outer child. Over-matching only costs a "you", which is the safe side.
fn is_agent(probe: &dyn Probe, row: &ProcRow, home: &str) -> bool {
    let name = basename(row).to_ascii_lowercase();
    row.exe.is_none() || name.contains("codex") || name.contains("claude") || identify(probe, row, home).is_some()
}

fn basename(row: &ProcRow) -> &str {
    row.exe.as_deref().map_or("", |e| e.rsplit('/').next().unwrap_or(e))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::{row, FakeProbe};

    const HOME: &str = "/Users/u";
    const TALLY: &str = "/usr/local/bin/tally";
    const SH: &str = "/bin/sh";
    const ZSH: &str = "/bin/zsh";
    const CLAUDE: &str = "/Users/u/.local/share/claude/versions/2.1.336";
    const CODEX: &str = "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex";
    const NODE: &str = "/opt/homebrew/bin/node";
    const TMUX: &str = "/opt/homebrew/bin/tmux";

    fn probe(rows: &[(u32, u32, &str)]) -> FakeProbe {
        FakeProbe { table: rows.iter().map(|(p, pp, e)| row(*p, *pp, e, true)).collect(), ..Default::default() }
    }

    fn run(p: &FakeProbe, caller: u32, provider: &str, sup: u32, child: u32) -> Option<u32> {
        direct_self(p, caller, provider, Some(sup), Some(child), HOME)
    }

    #[test]
    fn c1_claude_hook_spawned_by_the_child() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (12, 11, TALLY)]);
        assert_eq!(run(&p, 12, "claude", 10, 11), Some(10));
    }

    #[test]
    fn c2_claude_hook_behind_a_sh_wrapper() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (13, 11, SH), (12, 13, TALLY)]);
        assert_eq!(run(&p, 12, "claude", 10, 11), Some(10));
    }

    #[test]
    fn c3_session_list_run_from_the_windows_shell() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (14, 11, ZSH), (15, 14, TALLY)]);
        assert_eq!(run(&p, 15, "claude", 10, 11), Some(10));
    }

    #[test]
    fn c4_bare_claude_started_in_a_shell_of_the_window_is_not_the_window() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (20, 11, ZSH), (21, 20, CLAUDE), (22, 21, TALLY)]);
        assert_eq!(run(&p, 22, "claude", 10, 11), None);
    }

    #[test]
    fn c5_a_daemonised_tmux_pane_never_reaches_the_child() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (30, 1, TMUX), (31, 30, ZSH), (33, 31, TALLY)]);
        assert_eq!(run(&p, 33, "claude", 10, 11), None);
    }

    #[test]
    fn c6_nested_claude_at_a_path_the_catalog_does_not_know_still_stops_the_walk() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (20, 11, ZSH), (21, 20, "/tmp/work/claude"), (22, 21, TALLY)]);
        assert_eq!(run(&p, 22, "claude", 10, 11), None);
    }

    #[test]
    fn c7_nested_claude_version_binary_is_known_by_path_not_by_name() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (20, 11, ZSH), (21, 20, "/Users/u/.local/share/claude/versions/2.1.400"), (22, 21, TALLY)]);
        assert_eq!(run(&p, 22, "claude", 10, 11), None);
    }

    #[test]
    fn c8_a_child_that_is_not_under_the_supervisor_is_not_the_window() {
        let p = probe(&[(99, 1, TALLY), (11, 99, CLAUDE), (12, 11, TALLY)]);
        assert_eq!(run(&p, 12, "claude", 10, 11), None);
    }

    #[test]
    fn c9_any_unreadable_link_is_none() {
        let p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (12, 11, TALLY)]);
        assert_eq!(run(&p, 77, "claude", 10, 11), None, "caller missing");
        assert_eq!(direct_self(&p, 12, "claude", Some(10), None, HOME), None, "child unpublished");
        assert_eq!(direct_self(&p, 12, "claude", None, Some(11), HOME), None, "no supervisor");
        let gap = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (12, 50, TALLY)]);
        assert_eq!(run(&gap, 12, "claude", 10, 11), None, "ancestor vanished");
    }

    #[test]
    fn c10_an_ancestor_whose_path_cannot_be_read_is_a_boundary() {
        let mut p = probe(&[(10, 1, TALLY), (11, 10, CLAUDE), (20, 11, ZSH), (22, 20, TALLY)]);
        p.table[2].exe = None;
        assert_eq!(run(&p, 22, "claude", 10, 11), None);
    }

    fn codex_tree() -> FakeProbe {
        let mut p = probe(&[(100, 1, TALLY), (200, 100, NODE), (300, 200, CODEX), (400, 300, SH), (500, 400, TALLY)]);
        p.argv1.insert(200, "/x/@openai/codex/bin/codex.js".into());
        p
    }

    #[test]
    fn x1_codex_npm_launcher_is_the_child() {
        assert_eq!(run(&codex_tree(), 500, "codex", 100, 200), Some(100));
    }

    #[test]
    fn x2_codex_native_binary_is_the_child() {
        assert_eq!(run(&codex_tree(), 500, "codex", 200, 300), Some(200));
    }

    #[test]
    fn x3_launcher_under_another_supervisor() {
        assert_eq!(run(&codex_tree(), 500, "codex", 99, 200), None);
    }

    #[test]
    fn x4_nested_native_codex_does_not_claim_the_outer_launcher() {
        let mut p = codex_tree();
        p.table.push(row(600, 400, CODEX, true));
        p.table.push(row(700, 600, TALLY, true));
        assert_eq!(run(&p, 700, "codex", 100, 200), None);
    }

    #[test]
    fn x5_nested_npm_launcher() {
        let mut p = codex_tree();
        p.table.extend([row(600, 400, NODE, true), row(700, 600, CODEX, true), row(800, 700, TALLY, true)]);
        p.argv1.insert(600, "/x/@openai/codex/bin/codex.js".into());
        assert_eq!(run(&p, 800, "codex", 100, 200), None);
    }

    #[test]
    fn x6_a_launcher_that_is_not_node() {
        let mut p = codex_tree();
        p.table[1].exe = Some("/usr/bin/python3".into());
        assert_eq!(run(&p, 500, "codex", 100, 200), None);
    }

    #[test]
    fn x7_the_npm_exception_is_codex_only() {
        assert_eq!(run(&codex_tree(), 500, "claude", 100, 200), None);
    }
}
