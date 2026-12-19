//! Regression tests of design 19 over a fixture process table and an in-memory registry; no real
//! process and no real file is read. The 30-window fleet mirrors the machine of 2026-12-08: 30
//! Claude windows under Tally supervisors (23 in tmux, 7 in herdr-core), registry files spread over
//! five config homes of which `.claude8` holds 7 and `.claude9` holds 1.

use crate::catalog::{Kind, Provider};
use crate::classify::Launcher;
use crate::env::Env;
use crate::proc::{Probe, ProcRow};
use crate::registry::{config_homes, format_proc_start, Fs};
use crate::{census, Child, Inputs, Supervisor};
use std::cell::RefCell;
use std::collections::HashMap;
use std::path::{Path, PathBuf};

const HOME: &str = "/Users/u";
const CLAUDE: &str = "/Users/u/.local/share/claude/ClaudeCode.app/Contents/MacOS/claude";
const TALLY_CLI: &str = "/usr/local/bin/tally";

pub fn row(pid: u32, ppid: u32, exe: &str, tty: bool) -> ProcRow {
    ProcRow { pid, ppid, uid: 501, start_us: i64::from(pid) * 1_000_000 + 1, tty_dev: tty.then_some(7), exe: Some(exe.into()), comm: exe.rsplit('/').next().unwrap_or(exe).into() }
}

#[derive(Default)]
pub struct FakeProbe {
    pub table: Vec<ProcRow>,
    pub argv1: HashMap<u32, String>,
    pub env: HashMap<(u32, String), Env>,
    /// pid -> (saved exec path, argument 0)
    pub heads: HashMap<u32, (String, String)>,
    /// pid -> terminal path, where a test needs two processes on one terminal (default `/dev/ttys<pid>`).
    pub ttys: HashMap<u32, String>,
}

impl Probe for FakeProbe {
    fn processes(&self) -> Vec<ProcRow> {
        self.table.clone()
    }
    fn argv1_matches(&self, pid: u32, test: &dyn Fn(&str) -> bool) -> bool {
        self.argv1.get(&pid).is_some_and(|a| test(a))
    }
    fn exec_head(&self, pid: u32) -> Option<(String, String)> {
        self.heads.get(&pid).cloned()
    }
    fn env_value(&self, pid: u32, key: &str) -> Env {
        self.env.get(&(pid, key.to_string())).cloned().unwrap_or(Env::Absent)
    }
    fn cwd(&self, _: u32) -> Option<String> {
        Some("/Users/u/work".into())
    }
    fn tty_path(&self, pid: u32) -> Option<String> {
        self.ttys.get(&pid).cloned().or_else(|| Some(format!("/dev/ttys{pid}")))
    }
}

/// A registry directory in memory that remembers every path it was asked to read.
#[derive(Default)]
struct MemFs {
    files: HashMap<PathBuf, Vec<u8>>,
    opened: RefCell<Vec<PathBuf>>,
}

impl Fs for MemFs {
    fn read(&self, path: &Path) -> std::io::Result<Vec<u8>> {
        self.opened.borrow_mut().push(path.to_path_buf());
        self.files.get(path).cloned().ok_or_else(|| std::io::ErrorKind::NotFound.into())
    }
}

impl MemFs {
    fn put_registry(&mut self, home: &str, pid: u32, start_us: i64, version: &str, status: &str, waiting_for: Option<&str>) {
        let waiting = waiting_for.map(|w| format!(r#","waitingFor":"{w}""#)).unwrap_or_default();
        let body = format!(
            r#"{{"pid":{pid},"procStart":"{}","version":"{version}","status":"{status}","cwd":"/Users/u/work","messagingSocketPath":"/tmp/cc-socks/{pid}.sock"{waiting}}}"#,
            format_proc_start(start_us / 1_000_000)
        );
        self.files.insert(PathBuf::from(format!("{HOME}/{home}/sessions/{pid}.json")), body.into_bytes());
        // The credential file that sits beside every registry file and must never be opened.
        self.files.insert(PathBuf::from(format!("{HOME}/{home}/sessions/{pid}.deadbeef.key")), b"SECRET".to_vec());
    }
}

// Plus the default ~/.claude, which `config_homes` always adds: five homes.
const ACCOUNTS: [&str; 4] = ["claude:.claude2", "claude:.claude3", "claude:.claude8", "claude:.claude9"];
// What a list that stopped at four homes would cover.
const FIRST_FOUR: [&str; 3] = ["claude:.claude2", "claude:.claude3", "claude:.claude4"];

fn homes(ids: &[&str]) -> Vec<PathBuf> {
    config_homes(Path::new(HOME), &ids.iter().map(|s| s.to_string()).collect::<Vec<_>>())
}

struct Fleet {
    probe: FakeProbe,
    fs: MemFs,
    sups: Vec<Supervisor>,
}

/// 30 windows: supervisor `1000+i` runs child `2000+i`; i<23 under tmux (100), the rest under herdr-core (101).
fn fleet() -> Fleet {
    let mut f = Fleet { probe: FakeProbe::default(), fs: MemFs::default(), sups: vec![] };
    f.probe.table.push(row(100, 1, "/opt/homebrew/bin/tmux", false));
    f.probe.table.push(row(101, 1, "/Users/u/.local/bin/herdr-core", false));
    for i in 0..30u32 {
        let (sup_pid, child_pid) = (1000 + i, 2000 + i);
        let mut sup = row(sup_pid, if i < 23 { 100 } else { 101 }, TALLY_CLI, true);
        sup.start_us = 6_000_000_000 + i64::from(i) * 1_000_000;
        let mut child = row(child_pid, sup_pid, CLAUDE, true);
        child.start_us = 7_000_000_000 + i64::from(i) * 1_000_000;
        f.sups.push(Supervisor {
            pid: sup_pid,
            start_us: sup.start_us,
            address: Some(format!("t{i}")),
            child: Some(Child { pid: child_pid, start_us: child.start_us }),
            send_capabilities: vec!["type".into()],
        });
        // The home each window's registry file lives in: 22 in the first three, 7 in .claude8, 1 in .claude9.
        let home = if i < 22 { [".claude", ".claude2", ".claude3"][i as usize % 3] } else if i < 29 { ".claude8" } else { ".claude9" };
        f.fs.put_registry(home, child_pid, child.start_us, "2.1.339", "busy", None);
        f.probe.table.push(sup);
        f.probe.table.push(child);
    }
    f
}

fn run(f: &Fleet, homes: &[PathBuf]) -> crate::Census {
    census(&f.probe, &f.fs, &Inputs { supervisors: &f.sups, config_homes: homes, home: HOME, uid: 501 })
}

#[test]
fn thirty_supervised_windows_are_all_launched_by_tally() {
    let f = fleet();
    let c = run(&f, &homes(&ACCOUNTS));
    assert_eq!(c.agents.len(), 30);
    assert!(c.agents.iter().all(|a| a.launcher == Launcher::Tally && a.provider == Provider::Claude && a.kind == Kind::Interactive));
    assert!(c.agents.iter().all(|a| a.address.is_some() && a.parent.is_none() && a.send_refusal.is_none() && a.send_capabilities == ["type"]));
    assert_eq!(c.agents.iter().filter(|a| a.terminal_host == "tmux").count(), 23);
    assert_eq!(c.agents.iter().filter(|a| a.terminal_host == "herdr_core").count(), 7);
}

#[test]
fn five_config_homes_see_all_thirty_and_four_see_twenty_two() {
    let f = fleet();
    let all = run(&f, &homes(&ACCOUNTS));
    assert_eq!(all.agents.iter().filter(|a| a.observation.source == "claude_native").count(), 30);
    let four = run(&f, &homes(&FIRST_FOUR));
    assert_eq!(four.agents.iter().filter(|a| a.observation.source == "none" && a.observation.detail_code == Some("no_source")).count(), 8);
    assert_eq!(four.agents.iter().filter(|a| a.observation.source == "claude_native").count(), 22);
}

#[test]
fn only_registry_json_files_are_ever_opened() {
    let f = fleet();
    run(&f, &homes(&ACCOUNTS));
    let opened = f.fs.opened.borrow();
    assert!(!opened.is_empty());
    assert!(opened.iter().all(|p| p.extension().is_some_and(|e| e == "json")), "{opened:?}");
    assert!(!opened.iter().any(|p| p.to_string_lossy().ends_with(".key")));
}

#[test]
fn a_probe_started_by_the_tally_app_is_internal_not_listed() {
    let mut p = FakeProbe::default();
    p.table.push(row(50, 1, "/Applications/Tally.app/Contents/MacOS/Tally", false));
    p.table.push(row(51, 50, CLAUDE, false));
    let c = census(&p, &MemFs::default(), &Inputs { supervisors: &[], config_homes: &[], home: HOME, uid: 501 });
    assert!(c.agents.is_empty());
    assert_eq!(c.internal.len(), 1);
    assert_eq!(c.internal[0].pid, 51);
}

fn external_claude(env: &[(&str, &str)]) -> (FakeProbe, Vec<Supervisor>) {
    let mut p = FakeProbe::default();
    let mut sup = row(300, 1, TALLY_CLI, true);
    sup.start_us = 9_000_000_001;
    p.table.push(sup);
    p.table.push(row(400, 1, CLAUDE, false));
    for (k, v) in env {
        p.env.insert((400, k.to_string()), Env::Value(v.to_string()));
    }
    let sups = vec![Supervisor { pid: 300, start_us: 9_000_000_001, address: Some("t3".into()), child: None, send_capabilities: vec![] }];
    (p, sups)
}

fn one(p: &FakeProbe, sups: &[Supervisor]) -> crate::Agent {
    let c = census(p, &MemFs::default(), &Inputs { supervisors: sups, config_homes: &[], home: HOME, uid: 501 });
    assert_eq!(c.agents.len(), 1);
    c.agents.into_iter().next().unwrap()
}

#[test]
fn an_agent_inheriting_a_live_supervisor_is_inside_its_window_a_dead_one_is_external() {
    let (p, sups) = external_claude(&[("TALLY_SUPERVISOR_PID", "300"), ("TALLY_SUPERVISOR_STARTED_AT", "9000000001")]);
    let a = one(&p, &sups);
    assert_eq!((a.launcher, a.parent.as_deref(), a.address), (Launcher::InsideTallyWindow, Some("t3"), None));
    // The same pid with another start time is a different supervisor, so nothing is inherited from it.
    let (p, sups) = external_claude(&[("TALLY_SUPERVISOR_PID", "300"), ("TALLY_SUPERVISOR_STARTED_AT", "8000000000")]);
    let a = one(&p, &sups);
    assert_eq!((a.launcher, a.launcher_evidence, a.parent), (Launcher::External, "env_supervisor_gone", None));
    // No start time at all: the pid alone proves nothing.
    let (p, sups) = external_claude(&[("TALLY_SUPERVISOR_PID", "300")]);
    assert_eq!(one(&p, &sups).launcher, Launcher::External);
    let (p, sups) = external_claude(&[]);
    assert_eq!(one(&p, &sups).launcher_evidence, "no_supervisor");
}

#[test]
fn a_supervisor_with_no_address_gives_its_agents_no_address_and_no_parent() {
    // Inside a window whose supervisor has published no address: still that window, but nothing to name it by.
    let (p, mut sups) = external_claude(&[("TALLY_SUPERVISOR_PID", "300"), ("TALLY_SUPERVISOR_STARTED_AT", "9000000001")]);
    sups[0].address = None;
    let a = one(&p, &sups);
    assert_eq!((a.launcher, a.parent, a.address), (Launcher::InsideTallyWindow, None, None));
    // A window Tally launched itself, same supervisor shape: its row has no address either.
    let mut f = fleet();
    f.sups[0].address = None;
    let c = run(&f, &homes(&ACCOUNTS));
    let a = c.agents.iter().find(|a| a.pid == 2000).unwrap();
    assert_eq!((a.launcher, a.address.clone()), (Launcher::Tally, None));
}

#[test]
fn a_reused_pid_is_not_the_supervisors_child() {
    let mut f = fleet();
    // Window 0's child died and its pid was reused by another claude started later.
    let reused = f.probe.table.iter_mut().find(|r| r.pid == 2000).unwrap();
    reused.start_us += 5_000_000;
    let c = run(&f, &homes(&ACCOUNTS));
    let a = c.agents.iter().find(|a| a.pid == 2000).unwrap();
    assert_eq!(a.launcher, Launcher::External);
    assert_eq!(c.agents.iter().filter(|a| a.launcher == Launcher::Tally).count(), 29);
}

#[test]
fn an_external_claude_waiting_on_a_person_is_blocked_on_thin_evidence_and_cannot_be_typed_into() {
    let (p, sups) = external_claude(&[]);
    let mut fs = MemFs::default();
    fs.put_registry(".claude", 400, 400 * 1_000_000 + 1, "2.1.339", "waiting", Some("input needed"));
    let homes = homes(&[]);
    let c = census(&p, &fs, &Inputs { supervisors: &sups, config_homes: &homes, home: HOME, uid: 501 });
    let a = &c.agents[0];
    assert_eq!((a.observation.state, a.observation.source, a.observation.detail_code), ("blocked", "claude_native", Some("registry_only")));
    // The registry names a messaging socket; that is not a window Tally holds.
    assert!(a.send_capabilities.is_empty());
    assert_eq!(a.send_refusal, Some("not_tally_held"));
}

#[test]
fn a_registry_file_one_second_off_the_kernel_start_is_not_this_process() {
    let (p, sups) = external_claude(&[]);
    let mut fs = MemFs::default();
    fs.put_registry(".claude", 400, 400 * 1_000_000 + 1 + 1_000_000, "2.1.339", "busy", None);
    let homes = homes(&[]);
    let c = census(&p, &fs, &Inputs { supervisors: &sups, config_homes: &homes, home: HOME, uid: 501 });
    assert_eq!((c.agents[0].observation.source, c.agents[0].observation.detail_code), ("none", Some("no_source")));
}

#[test]
fn other_users_processes_are_not_listed() {
    let mut p = FakeProbe::default();
    let mut other = row(60, 1, CLAUDE, true);
    other.uid = 0;
    p.table.push(other);
    let c = census(&p, &MemFs::default(), &Inputs { supervisors: &[], config_homes: &[], home: HOME, uid: 501 });
    assert!(c.agents.is_empty() && c.internal.is_empty());
}

fn census_of(p: &FakeProbe, fs: &MemFs, sups: &[Supervisor], homes: &[PathBuf]) -> crate::Census {
    census(p, fs, &Inputs { supervisors: sups, config_homes: homes, home: HOME, uid: 501 })
}

fn pids(agents: &[crate::Agent]) -> Vec<u32> {
    let mut v: Vec<u32> = agents.iter().map(|a| a.pid).collect();
    v.sort_unstable();
    v
}

/// A process whose `proc_pidpath` came back empty (the file under it was replaced by an upgrade).
fn pathless(pid: u32, ppid: u32, comm: &str, saved: &str, tty: bool) -> (ProcRow, (u32, (String, String))) {
    let mut r = row(pid, ppid, "unused", tty);
    (r.exe, r.comm) = (None, comm.into());
    (r, (pid, (saved.into(), comm.into())))
}

#[test]
fn a_codex_that_outlived_its_upgrade_is_listed_by_its_saved_path_and_a_lookalike_is_not() {
    let mut p = FakeProbe::default();
    p.table.push(row(900, 1, "/opt/homebrew/bin/node", false));
    let cases = [
        (25923, "codex", "/opt/homebrew/bin/codex", false),
        (77489, "codex", "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex", false),
        (500, "codex", "/tmp/codex", false),
        (501, "codex", "/opt/homebrew/Caskroom/codex/0.1/x/bin/codex", false),
        (502, "codex", "/opt/homebrew/Caskroom/codex/../bin/codex", false),
        (503, "codex-code-mode-host", "/opt/homebrew/bin/codex", false),
        (504, "node", "/opt/homebrew/bin/codex", false),
        (505, "codex", "/usr/local/bin/codex", false),
    ];
    for (pid, comm, saved, tty) in cases {
        let (r, head) = pathless(pid, 900, comm, saved, tty);
        p.table.push(r);
        p.heads.insert(head.0, head.1);
    }
    // Same shape but the kernel would not give the saved path at all.
    p.table.push(pathless(506, 900, "codex", "", false).0);
    let c = census_of(&p, &MemFs::default(), &[], &[]);
    assert_eq!(pids(&c.agents), [25923, 77489]);
    assert!(c.agents.iter().all(|a| a.provider == Provider::Codex && a.kind == Kind::Headless && a.launcher == Launcher::External && a.terminal.is_none()));
}

#[test]
fn a_restored_codex_still_tells_its_terminal_ui_from_its_service() {
    let mut p = FakeProbe::default();
    for (pid, tty) in [(10, true), (11, false)] {
        let (r, head) = pathless(pid, 1, "codex", "/opt/homebrew/bin/codex", tty);
        p.table.push(r);
        p.heads.insert(head.0, head.1);
    }
    p.argv1.insert(11, "app-server".into());
    let c = census_of(&p, &MemFs::default(), &[], &[]);
    let kinds: Vec<_> = c.agents.iter().map(|a| (a.pid, a.kind)).collect();
    assert_eq!(kinds, [(10, Kind::Interactive), (11, Kind::Service)]);
}

#[test]
fn the_ugrep_inside_claude_is_not_an_agent_but_a_claude_prompt_that_says_ugrep_is() {
    const V: &str = "/Users/u/.local/share/claude/versions/2.1.337";
    let mut p = FakeProbe::default();
    for (pid, argv0) in [(24553, "ugrep"), (26110, "ugrep"), (27000, "claude")] {
        p.table.push(row(pid, 1, V, false));
        p.heads.insert(pid, (V.into(), argv0.into()));
    }
    p.argv1.insert(26110, "-G".into());
    // A path-matched Claude whose arguments the kernel will not show stays listed.
    p.table.push(row(27001, 1, V, false));
    let mut fs = MemFs::default();
    for pid in [24553, 26110, 27000] {
        fs.put_registry(".claude", pid, i64::from(pid) * 1_000_000 + 1, "2.1.337", "idle", None);
    }
    let homes = homes(&[]);
    let c = census_of(&p, &fs, &[], &homes);
    assert_eq!(pids(&c.agents), [27000, 27001]);
    let opened = fs.opened.borrow();
    assert!(opened.iter().any(|f| f.to_string_lossy().contains("27000")), "the control Claude must reach the registry: {opened:?}");
    assert!(!opened.iter().any(|f| f.to_string_lossy().contains("24553") || f.to_string_lossy().contains("26110")), "{opened:?}");
}

#[test]
fn only_the_tally_app_process_makes_a_probe_internal_and_its_embedded_cli_does_not() {
    const APP: &str = "/Applications/Tally.app/Contents/MacOS/Tally";
    const EMBEDDED_CLI: &str = "/Applications/Tally.app/Contents/Helpers/swift/tally";
    let mut p = FakeProbe::default();
    // The app's usage probes: a Claude, its own descendant, and a Codex app-server.
    p.table.extend([row(35165, 1, APP, false), row(35170, 35165, CLAUDE, false), row(35171, 35170, CLAUDE, false)]);
    p.table.push(row(35172, 35165, "/opt/homebrew/bin/codex", false));
    p.argv1.insert(35172, "app-server".into());
    // A window the embedded CLI supervises, with a headless agent started inside it (23039 chain).
    let mut sup = row(74340, 100, EMBEDDED_CLI, true);
    sup.start_us = 9_000_000_001;
    p.table.extend([sup, row(32792, 74340, "/bin/zsh", true), row(23039, 32792, "/bin/zsh", true), row(23064, 23039, CLAUDE, false)]);
    for (k, v) in [("TALLY_SUPERVISOR_PID", "74340"), ("TALLY_SUPERVISOR_STARTED_AT", "9000000001")] {
        p.env.insert((23064, k.into()), Env::Value(v.into()));
    }
    let sups = [Supervisor { pid: 74340, start_us: 9_000_000_001, address: Some("t9".into()), child: None, send_capabilities: vec![] }];
    let c = census_of(&p, &MemFs::default(), &sups, &[]);
    assert_eq!(pids(&c.internal), [35170, 35171, 35172]);
    assert_eq!(pids(&c.agents), [23064]);
    assert_eq!(c.agents[0].launcher, Launcher::InsideTallyWindow);
}
