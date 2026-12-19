//! A read-only census of this machine: counts per provider, kind and launcher, plus how the registry
//! `startedAt` (ms) sits against the kernel start time (design M6). Supervisors are read from
//! `~/.tally/supervisor-state/<pid>.child` and `.account`; nothing is written and no process is signalled.
//!
//!   cargo run -p tally_agent_census --example census

use std::collections::BTreeMap;
use std::path::PathBuf;
use tally_agent_census::proc::{Probe, SysProbe};
use tally_agent_census::{census, registry, Child, Inputs, Supervisor};

fn main() {
    let home = std::env::var("HOME").expect("HOME");
    let state = PathBuf::from(&home).join(".tally/supervisor-state");
    let probe = SysProbe;
    let table = probe.processes();
    let start_of = |pid: u32| table.iter().find(|r| r.pid == pid).map(|r| r.start_us);
    let (mut sups, mut accounts) = (vec![], vec![]);
    for e in std::fs::read_dir(&state).expect("state dir").flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let Some(pid) = name.strip_suffix(".child").and_then(|p| p.parse::<u32>().ok()) else { continue };
        let child = std::fs::read_to_string(e.path()).ok().and_then(|s| s.trim().parse::<u32>().ok());
        if let Some(a) = std::fs::read_to_string(state.join(format!("{pid}.account"))).ok().map(|s| s.trim().to_string()) {
            accounts.push(a);
        }
        let Some(start_us) = start_of(pid) else { continue };
        let child = child.and_then(|c| Some(Child { pid: c, start_us: start_of(c)? }));
        sups.push(Supervisor { pid, start_us, address: Some(format!("pid{pid}")), child, send_capabilities: vec![] });
    }
    accounts.sort();
    accounts.dedup();
    let homes = registry::config_homes(std::path::Path::new(&home), &accounts);
    let uid = unsafe { libc::getuid() };
    let c = census(&probe, &registry::StdFs, &Inputs { supervisors: &sups, config_homes: &homes, home: &home, uid });
    println!("supervisors read: {}  config homes: {:?}", sups.len(), homes);
    let mut counts: BTreeMap<String, usize> = BTreeMap::new();
    for a in &c.agents {
        let key = format!("{} {} {} host={} source={}", a.provider.name(), a.kind.name(), a.launcher.name(), a.terminal_host, a.observation.source);
        *counts.entry(key).or_default() += 1;
    }
    for (k, n) in &counts {
        println!("{n:3}  {k}");
    }
    println!("agents: {}  internal: {}", c.agents.len(), c.internal.len());
    // M6: registry startedAt (ms) minus the kernel start (ms), for every Claude row that has a registry file.
    let mut diffs: Vec<i64> = vec![];
    for a in c.agents.iter().filter(|a| a.provider.name() == "claude" && a.observation.source == "claude_native") {
        for h in &homes {
            let Ok(text) = std::fs::read_to_string(h.join("sessions").join(format!("{}.json", a.pid))) else { continue };
            if let Some(ms) = serde_json::from_str::<serde_json::Value>(&text).ok().and_then(|v| v["startedAt"].as_i64()) {
                diffs.push(ms - a.process_start_us / 1000);
            }
        }
    }
    diffs.sort();
    println!("registry startedAt minus kernel start, ms ({} rows): {:?}", diffs.len(), diffs);
}
