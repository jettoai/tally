//! `tally-ptycheck handoff-exit <tally binary> resume-picker`: jettoai/tally#30, end to end and offline.
//!
//! The real `tally claude --resume --model sonnet` supervises a fake `claude` on account A (isolated
//! HOME, snapshot with A and B) while a sibling window's transcript is the newest file in the same
//! project folder. `tally account .claude-B` is then run from a shell, as in the report, while the
//! conversation menu is still open. The expected outcome is taken from the issue and the brief, not
//! from the code under test: B starts once with the menu again (`["--resume","--model","sonnet"]`),
//! no conversation id, no extra word, the audit line says `session=unknown`, nothing is shared into
//! B and no conversation pin is written. The control group picks a conversation first (the fake's
//! status line names an OLD one) and must land on exactly that id, never on the sibling.

use crate::capresume::read;
use crate::drain;
use crate::fakeclaude::slug;
use crate::handoffexit::{env_for, pty_run, wait_until, Case, Outcome, Rig};
use std::os::unix::fs::PermissionsExt;
use std::time::Duration;

const SIBLING: &str = "5b1b1b1b-0000-4000-8000-000000000001";
const CHOSEN: &str = "c4c4c4c4-0000-4000-8000-000000000002";

/// The `start` lines of a fake's events log, each with the account home it ran on and its argv JSON,
/// without the `--settings <json>` pair the supervisor puts in front of the original arguments (the
/// case is about WHICH arguments a relaunch carries, not about the hook).
fn starts(events: &str) -> Vec<(String, String)> {
    let original = |argv: &str| match serde_json::from_str::<Vec<String>>(argv) {
        Ok(v) if v.first().is_some_and(|a| a == "--settings") => serde_json::to_string(&v[2..]).unwrap_or_default(),
        _ => argv.to_string(),
    };
    events
        .lines()
        .filter(|l| l.starts_with("start"))
        .map(|l| (l.split(" config=").nth(1).and_then(|r| r.split(' ').next()).unwrap_or("").to_string(), original(l.split(" args=").nth(1).unwrap_or(""))))
        .collect()
}

pub(crate) fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let results: Vec<(Vec<String>, Vec<String>)> = std::thread::scope(|s| {
        let both = [false, true].map(|chosen| s.spawn(move || scenario(tally, chosen)));
        both.map(|h| h.join().expect("scenario panicked")).into()
    });
    for (failures, notes) in results {
        out.failures.extend(failures);
        out.notes.extend(notes);
    }
    out
}

/// One machine, one move. `chosen`: the person picked a conversation from the menu before the move.
fn scenario(tally: &str, chosen: bool) -> (Vec<String>, Vec<String>) {
    let label = if chosen { "picker chosen first" } else { "picker still open" };
    let (mut failures, mut notes) = (vec![], vec![]);
    let r = match Rig::new(tally, if chosen { "pickerchosen" } else { "pickeropen" }) {
        Ok(r) => r,
        Err(e) => return (vec![format!("{label}: {e}")], notes),
    };
    // A switch with an open picker has no transcript to carry. Both paths still
    // start a replacement process on B and must notify the isolated home.
    let notify = r.home.join("notify");
    std::fs::write(&notify, "#!/bin/sh\n/bin/cat >> \"$HOME/local-events\"\n").unwrap();
    std::fs::set_permissions(&notify, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(r.tally_dir.join("hooks.json"),
        r#"{"hooks":[{"on":"account.switched","run":"~/notify"},{"on":"session.relaunched","run":"~/notify"}]}"#).unwrap();
    let events = r.root.join("events.log");
    let mut extra = vec![("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string())];
    if chosen {
        extra.push(("FAKE_STATUSLINE", "1".into()));
    }
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    // The folder both conversations live in on A: the chosen one is OLD (older than the launch, so no
    // mtime guess would ever pick it), the sibling's is written now, which is the newest file there.
    let folder = r.a.join("projects").join(slug(&r.cwd));
    let _ = std::fs::create_dir_all(&folder);
    let line = |id: &str| format!("{{\"type\":\"user\",\"cwd\":\"{}\",\"sessionId\":\"{id}\",\"isSidechain\":false,\"message\":{{\"role\":\"user\",\"content\":\"hello\"}}}}\n", r.cwd.display());
    let _ = std::fs::write(folder.join(format!("{CHOSEN}.jsonl")), line(CHOSEN));
    let _ = std::process::Command::new("/usr/bin/touch").args(["-t", "202501010000"]).arg(folder.join(format!("{CHOSEN}.jsonl"))).status();
    let _ = std::fs::write(folder.join(format!("{SIBLING}.jsonl")), line(SIBLING));

    // 1. the picker comes up on A with the argv of the report, and stays open
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --resume --model sonnet", r.bin.display()))];
    let supervisor = kid[0].pid;
    let came_up = wait_until(&mut kid, 20, || starts(&read(&events)).len() == 1);
    let first = starts(&read(&events));
    if !came_up || !first[0].0.contains(".claude-A") {
        failures.push(format!("{label}: the picker never came up on A: events={:?} pane={:?}", read(&events), String::from_utf8_lossy(&kid[0].output)));
        // SAFETY: killing the supervisor this scenario started.
        unsafe { libc::kill(supervisor, libc::SIGKILL) };
        r.finish();
        return (failures, notes);
    }
    let first_argv = first[0].1.clone();
    // Tally adds its own launch defaults after what was typed, to every child alike; the typed words lead.
    if !first_argv.starts_with(r#"["--resume","--model","sonnet""#) {
        failures.push(format!("{label}: the first child was started with {first_argv}, not the report's argv"));
    }
    // 2. a person picks (the control group) and the status line says so; the child ages past the quiet bar
    if chosen {
        let _ = std::fs::write(r.ready.join("pick"), CHOSEN);
        let published = wait_until(&mut kid, 30, || std::fs::read_dir(r.tally_dir.join("supervisor-state")).into_iter().flatten().flatten().any(|e| e.file_name().to_string_lossy().ends_with(".transcript") && read(&e.path()).contains(CHOSEN)));
        if !published {
            failures.push(format!("{label}: the supervisor never heard which conversation was picked"));
        }
    }
    drain(&mut kid, Duration::from_secs(8), |_, _| {});

    // 3. `tally account .claude-B` from a shell, as in the report
    match r.tally(&env, &["account", ".claude-B"]) {
        Ok(o) if o.status.success() => notes.push(format!("{label}: tally account: {}", String::from_utf8_lossy(&o.stdout).trim())),
        Ok(o) => failures.push(format!("{label}: tally account rc={:?}: {}", o.status.code(), String::from_utf8_lossy(&o.stderr))),
        Err(e) => failures.push(format!("{label}: tally account did not run: {e}")),
    }
    let moved = wait_until(&mut kid, 40, || starts(&read(&events)).iter().any(|(config, _)| config.contains(".claude-B")));
    drain(&mut kid, Duration::from_secs(4), |_, _| {});

    // 4. B starts once, with what the person had asked for
    let all = starts(&read(&events));
    let local = read(&r.home.join("local-events"));
    for kind in ["account.switched", "session.relaunched"] {
        let hits = local.lines().filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
            .filter(|e| e["kind"] == kind && e["test"] == false && e["fields"]["account_id"] == "B"
                && e["fields"]["session"] == supervisor.to_string() && e["fields"]["state"] == "spawned")
            .count();
        if hits != 1 {
            failures.push(format!("{label}: expected one {kind} event on B, got {hits}"));
        }
        // What the move says about itself: where it came from, why, and the child that replaced the old one.
        let event = local.lines().filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
            .find(|e| e["kind"] == kind && e["test"] == false && e["fields"]["account_id"] == "B");
        if let Some(e) = event {
            let f = &e["fields"];
            let pid_ok = f["child_pid"].as_str().is_some_and(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()));
            if f["from_account_id"].as_str().is_none_or(str::is_empty) || f["to_account_id"] != "B" || f["reason"].as_str().is_none_or(str::is_empty) || !pid_ok {
                failures.push(format!("{label}: {kind} lacks from_account_id, to_account_id=B, reason or a numeric child_pid: {f}"));
            }
        }
    }
    let on_b: Vec<_> = all.iter().filter(|(config, _)| config.contains(".claude-B")).collect();
    // The same argv the first child had (so no extra word and no dropped flag), with the picked id after `--resume` or none.
    let want = if chosen { first_argv.replacen(r#"["--resume","#, &format!(r#"["--resume","{CHOSEN}","#), 1) } else { first_argv.clone() };
    if !moved || on_b.len() != 1 || on_b[0].1 != want {
        failures.push(format!("{label}: B must start once with {want}, got {on_b:?}"));
    }
    if all.iter().skip(1).any(|(_, argv)| argv.contains(SIBLING)) || (!chosen && all.iter().skip(1).any(|(_, argv)| argv.contains(CHOSEN))) {
        failures.push(format!("{label}: a conversation nobody picked was resumed: {all:?}"));
    }
    let typed: Vec<String> = read(&events).lines().filter(|l| l.starts_with("line ")).map(String::from).collect();
    if !typed.is_empty() {
        failures.push(format!("{label}: something was typed into the child: {typed:?}"));
    }
    // 5. what the move wrote
    let log = read(&r.tally_dir.join("handoff.log"));
    let moves: Vec<&str> = log.lines().filter(|l| l.contains("manual-switch")).collect();
    let (want_session, other) = if chosen { (&CHOSEN[..8], &SIBLING[..8]) } else { ("unknown", &SIBLING[..8]) };
    if moves.len() != 1 || !moves[0].contains(&format!("session={want_session} ")) || log.contains(other) {
        failures.push(format!("{label}: handoff.log must have one manual-switch line with session={want_session} and never the sibling: {moves:?}"));
    }
    let b_folder = r.home.join(".claude-B/projects").join(slug(&r.cwd));
    let shared = |id: &str| b_folder.join(format!("{id}.jsonl")).exists();
    if shared(SIBLING) || shared(CHOSEN) != chosen {
        failures.push(format!("{label}: B's folder holds the wrong transcripts: sibling={} chosen={} (chosen wanted {chosen})", shared(SIBLING), shared(CHOSEN)));
    }
    let pins = std::fs::read_dir(r.tally_dir.join("conversation-pins")).map(|d| d.flatten().count()).unwrap_or(0);
    if (pins > 0) != chosen {
        failures.push(format!("{label}: {pins} conversation pin file(s); a pin belongs to a picked conversation only (picked = {chosen})"));
    }
    let pending = std::fs::read_dir(r.tally_dir.join("switch")).map(|d| d.flatten().filter(|e| !e.file_name().to_string_lossy().starts_with('.')).count()).unwrap_or(0);
    if pending != 0 {
        failures.push(format!("{label}: the switch request was not consumed ({pending} file(s) left)"));
    }
    if !failures.is_empty() {
        notes.push(format!("{label}: events={:?}", read(&events)));
        notes.push(format!("{label}: handoff.log tail={:?}", log.lines().rev().take(4).collect::<Vec<_>>()));
        notes.push(format!("{label}: pane={:?}", String::from_utf8_lossy(&kid[0].output).replace('\r', "")));
    }
    // SAFETY: killing the supervisor this scenario started; its fakes are ended by `finish`.
    unsafe { libc::kill(supervisor, libc::SIGKILL) };
    drain(&mut kid, Duration::from_secs(2), |_, _| {});
    r.finish();
    (failures, notes)
}
