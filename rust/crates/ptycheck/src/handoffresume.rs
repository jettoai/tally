//! Package B of issue #29, end to end and offline: a conversation moved to B whose resumed Claude Code
//! ends after 42 s, at the 120 s edge, past it, with an unknown wait status, by a deliberate stop, or
//! never starts; the same through a self-update exec; and the retry command the pane prints, run.
//!
//! Time is injected (`TALLY_TEST_HANDOFF_ELAPSED_MS`, `TALLY_TEST_HANDOFF_UNREAPED`, inert unless set,
//! TallyCLI/HandoffExit.swift), so no case waits two minutes. The expected words and fields are taken
//! from the plan and the brief, not from the code under test.

use crate::capresume::{iso_s, newest_transcript, read};
use crate::handoffexit::{end_fakes, env_for, pty_run, rc_of, repoint_last_conversation, wait_until, Case, Outcome, Rig};
use crate::{drain, Child};
use std::path::Path;
use std::time::Duration;

fn plist(contents: &Path, version: &str) {
    let body = format!("<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>{version}</string></dict></plist>");
    let _ = std::fs::write(contents.join("Info.plist"), body);
}

/// `tally` as an installed app's helper (`Tally.app/Contents/Helpers/tally`) at version 1.0.0, with
/// `bin/tally` a link to it: the supervisor then sees a newer installed build once the plist changes.
fn bundle(r: &Rig) -> std::path::PathBuf {
    let contents = r.root.join("Tally.app/Contents");
    let helpers = contents.join("Helpers");
    let _ = std::fs::create_dir_all(&helpers);
    let _ = std::fs::copy(r.bin.join("tally"), helpers.join("tally"));
    let _ = std::fs::remove_file(r.bin.join("tally"));
    let _ = std::os::unix::fs::symlink(helpers.join("tally"), r.bin.join("tally"));
    plist(&contents, "1.0.0");
    contents
}

/// (the words the pane must say once, a field the audit line must carry) or None: say nothing.
fn expectation(case: Case, short: &str) -> Option<(String, &'static str)> {
    let said = |tail: &str| format!("after resuming conversation {short} on Claude B ({tail}).");
    Some(match case {
        Case::Late | Case::SelfUpdate | Case::LogFails => (format!("Claude Code exited 42.0s {}", said("exit code 0")), " elapsed=42000ms exit=0 "),
        Case::Edge120 => (format!("Claude Code exited 120.0s {}", said("exit code 17")), " elapsed=120000ms exit=17 "),
        Case::Unreaped => (format!("Claude Code ended {}", said("exit status unavailable")), " status=unavailable "),
        Case::SpawnFail => (format!("Could not start Claude Code on Claude B to resume conversation {short}."), " status=launch-failed "),
        _ => return None,
    })
}

pub fn run(tally: &str, case: Case) -> Outcome {
    if case == Case::Retry {
        return retry(tally);
    }
    if matches!(case, Case::CodexExit | Case::CodexKill | Case::CodexMismatch | Case::CodexLate) {
        return codex(tally, case);
    }
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, &format!("{case:?}").to_lowercase()) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    // (elapsed the child is said to have lived, the wait comes back ECHILD, how the resumed child ends, the rc of the supervisor)
    let (elapsed, unreaped, mode, want_rc): (Option<&str>, bool, Option<&str>, Option<i32>) = match case {
        Case::Late | Case::SelfUpdate | Case::LogFails => (Some("42000"), false, Some("exit:0"), Some(0)),
        Case::Edge120 => (Some("120000"), false, Some("exit:17"), Some(17)),
        Case::Edge121 => (Some("120001"), false, Some("exit:17"), Some(17)),
        Case::Unreaped => (Some("5000"), true, Some("exit:17"), Some(17)),
        Case::SpawnFail => (None, false, None, Some(127)),
        _ => (None, false, None, None),
    };
    let events = r.root.join("events.log");
    let mut extra = vec![("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_STATUSLINE", "1".into())];
    if let Some(ms) = elapsed {
        extra.push(("TALLY_TEST_HANDOFF_ELAPSED_MS", ms.into()));
    }
    if unreaped {
        extra.push(("TALLY_TEST_HANDOFF_UNREAPED", "1".into()));
    }
    if let Some(m) = mode {
        extra.push(("FAKE_RESUME_EXIT", m.into()));
    }
    let contents = (case == Case::SelfUpdate).then(|| bundle(&r));
    if case == Case::LogFails {
        // a plain file where the log directory belongs: the audit line cannot be written
        let _ = std::fs::write(r.tally_dir.join("logs"), "x");
    }
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&r.a) else {
        out.failures.push(format!("the first child never came up on A: events={:?}", read(&events)));
        r.finish();
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    if let Err(e) = crate::handoffexit::await_adopted(&mut kid, &r, &id) {
        out.failures.push(e);
        r.finish();
        return out;
    }
    let short = id[..8].to_string();

    // what a later move finds: a newer installed build, or a claude that can no longer be started
    if let Some(c) = &contents {
        plist(c, "1.0.1");
    }
    if case == Case::SpawnFail {
        let _ = std::fs::set_permissions(r.bin.join("claude"), std::os::unix::fs::PermissionsExt::from_mode(0o000));
    }
    let moved = r.tally(&env, &["account", ".claude-B"]);
    if !moved.as_ref().is_ok_and(|o| o.status.success()) {
        out.failures.push(format!("tally account failed: {moved:?}"));
    }
    let started_b = || read(&events).lines().filter(|l| l.starts_with("start") && l.contains(".claude-B") && l.contains(&format!("resume={id}"))).count();
    if case == Case::Term {
        if !wait_until(&mut kid, 40, || started_b() == 1) {
            out.failures.push(format!("B never started: {:?}", read(&events)));
        }
        // SAFETY: stopping the supervisor this case started.
        unsafe { libc::kill(supervisor, libc::SIGTERM) };
    }
    drain(&mut kid, Duration::from_secs(60), |_, _| {});
    if kid[0].open {
        out.failures.push(format!("the supervisor never ended: pane={:?}", String::from_utf8_lossy(&kid[0].output)));
        r.finish();
        return out;
    }
    let status = kid[0].wait();
    let pane = String::from_utf8_lossy(&kid[0].output).replace('\r', "");
    let rc = rc_of(status);
    if want_rc.is_some_and(|w| w != rc) {
        out.failures.push(format!("supervisor rc {rc}, want {want_rc:?}"));
    }
    let said: Vec<&str> = pane.lines().filter(|l| l.contains("Claude Code exited") || l.contains("Claude Code ended after") || l.contains("Could not start Claude Code")).collect();
    let audits: Vec<String> = read(&r.tally_dir.join("logs/handoff-resume-exit.log")).lines().map(str::to_string).collect();
    let handoff_log = read(&r.tally_dir.join("handoff.log"));
    let exits: Vec<&str> = handoff_log.lines().filter(|l| l.contains("handoff-resume-exit")).collect();
    match expectation(case, &short) {
        Some((words, field)) => {
            if said.len() != 1 || !said[0].contains(&words) {
                out.failures.push(format!("the pane must say once {words:?}, said {said:?}"));
            }
            if exits.len() != 1 || !exits[0].contains(field.trim_end()) {
                out.failures.push(format!("handoff.log must have one handoff-resume-exit line with{field}: {exits:?}"));
            }
            let want_audits = if case == Case::LogFails { 0 } else { 1 };
            if audits.len() != want_audits || audits.iter().any(|a| !a.contains(field) || !a.contains(&format!("provider=claude session={short} pid={supervisor} ")) || !a.contains(" from=A to=B ") || !a.ends_with(" pin=saved")) {
                out.failures.push(format!("logs/handoff-resume-exit.log must have {want_audits} line(s) with{field}from=A to=B and pin=saved: {audits:?}"));
            }
            if case == Case::LogFails && !r.tally_dir.join("logs").is_file() {
                out.failures.push("the log directory stand-in was replaced".into());
            }
            if case != Case::SpawnFail && case != Case::Unreaped {
                // the supervisor's rc and the event it leaves are the child's, as before
                let ended = read(&r.tally_dir.join("events/spool.jsonl")).lines().filter(|l| l.contains("session.ended")).collect::<Vec<_>>().join("\n");
                if !ended.contains(&format!("\"childExitCode\":{rc}")) {
                    out.failures.push(format!("session.ended lacks childExitCode {rc}: {ended:?}"));
                }
            }
        }
        None => {
            if !said.is_empty() || !audits.is_empty() || !exits.is_empty() {
                out.failures.push(format!("nothing may be said for {case:?}: pane {said:?}, audit {audits:?}, handoff.log {exits:?}"));
            }
        }
    }
    if case != Case::SpawnFail && started_b() != 1 {
        out.failures.push(format!("B started {} times with --resume {id}, want 1: {:?}", started_b(), read(&events)));
    }
    if case == Case::SelfUpdate && !pane.contains("tally updated to 1.0.1") {
        out.failures.push("the move did not fold the self-update in, so this case proved nothing about the exec".into());
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {pane:?}"));
        out.notes.push(format!("handoff.log tail: {:?}", handoff_log.lines().rev().take(4).collect::<Vec<_>>()));
    }
    r.finish();
    out
}

/// The printed command, run: it starts B once, supervised (the session context names the pin), and
/// is refused, with nothing spawned, when another window writes the conversation, when the login is
/// gone, when the folder is another one, and when the transcript is gone.
fn retry(tally: &str) -> Outcome {
    let mut out = Outcome { case: Case::Retry, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, "retry") {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let first = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_RESUME_EXIT", "exit:17".into()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", "1".into())]);
    let mut kid = [pty_run(&r.cwd, &first, &format!("{}/tally claude --new", r.bin.display()))];
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&r.a) else {
        out.failures.push(format!("the first child never came up on A: events={:?}", read(&events)));
        r.finish();
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    if let Err(e) = crate::handoffexit::await_adopted(&mut kid, &r, &id) {
        out.failures.push(e);
        r.finish();
        return out;
    }
    let moved = r.tally(&first, &["account", ".claude-B"]);
    if !moved.as_ref().is_ok_and(|o| o.status.success()) {
        out.failures.push(format!("tally account failed: {moved:?}"));
    }
    drain(&mut kid, Duration::from_secs(60), |_, _| {});
    let pane = String::from_utf8_lossy(&kid[0].output).replace('\r', "");
    let Some(command) = pane.lines().find(|l| l.starts_with("TALLY_STRICT_RESUME=1 ")).map(str::to_string) else {
        out.failures.push(format!("no retry command in the pane: {pane:?}"));
        r.finish();
        return out;
    };
    if !command.contains(&format!("--resume '{id}'")) || command.contains("--account") {
        out.failures.push(format!("the command must name the full id and no --account: {command}"));
    }
    end_fakes(&r);
    // the pointer cannot help: only the saved pin can put the retry on B
    if repoint_last_conversation(&r.tally_dir) == 0 {
        out.failures.push("no last-conversation record to point elsewhere".into());
    }
    let shell = format!("/bin/sh -c '{}'", command.replace('\'', "'\\''"));
    let events_of = |n: &str| r.root.join(format!("events-{n}.log"));
    let starts = |n: &str| read(&events_of(n)).lines().filter(|l| l.starts_with("start")).count();
    let spawn = |cwd: &Path, n: &str| -> Child {
        let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events_of(n).display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
        pty_run(cwd, &env, &shell)
    };
    // refused: nothing started, the supervisor-less process ended, and the pane says why
    let refuse = |out: &mut Outcome, what: &str, cwd: &Path, n: &str, says: &str| {
        let mut kid = [spawn(cwd, n)];
        drain(&mut kid, Duration::from_secs(15), |_, _| {});
        let pane = String::from_utf8_lossy(&kid[0].output).replace('\r', "");
        if starts(n) != 0 || kid[0].open || !pane.contains(says) {
            out.failures.push(format!("{what}: want a refusal saying {says:?} and no start; starts={} open={} pane={pane:?}", starts(n), kid[0].open));
        }
    };

    // 1. the command lands on B once, with the full id, and the supervisor holds the pin
    let mut live = [spawn(&r.cwd, "run")];
    let landed = wait_until(&mut live, 40, || starts("run") >= 1);
    let lines = read(&events_of("run"));
    let on_b: Vec<&str> = lines.lines().filter(|l| l.starts_with("start")).collect();
    if !landed || on_b.len() != 1 || !on_b[0].contains(".claude-B") || !on_b[0].contains(&format!("resume={id}")) {
        out.failures.push(format!("the command must start B once with --resume {id}: {lines:?} pane={:?}", String::from_utf8_lossy(&live[0].output)));
    }
    let contexts = || -> Vec<String> {
        std::fs::read_dir(r.tally_dir.join("supervisor-state")).into_iter().flatten().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".session")).map(|e| read(&e.path()).replace([' ', '\n'], "")).collect()
    };
    if !wait_until(&mut live, 15, || contexts().iter().any(|c| c.contains("\"sessionPin\":\"B\""))) {
        let listing: Vec<String> = std::fs::read_dir(r.tally_dir.join("supervisor-state")).into_iter().flatten().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        out.failures.push(format!("the supervisor the command started does not hold the pin on B: {:?} files={listing:?} pane={:?}", contexts(), String::from_utf8_lossy(&live[0].output)));
    }
    // 2. another window writes the conversation now
    refuse(&mut out, "another writer", &r.cwd, "writer", "that conversation is running in");
    // ending the supervisor this case started (named by its state file, inside this rig's own HOME), then its child
    for e in std::fs::read_dir(r.tally_dir.join("supervisor-state")).into_iter().flatten().flatten() {
        if let Some(pid) = e.file_name().to_string_lossy().strip_suffix(".session").and_then(|p| p.parse::<i32>().ok()) {
            // SAFETY: a supervisor of this rig.
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
    }
    // SAFETY: the shell of the case's own pty.
    unsafe { libc::kill(live[0].pid, libc::SIGKILL) };
    drain(&mut live, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    // 3. B's login is gone
    r.snapshot_with(90, 60, true);
    refuse(&mut out, "target signed out", &r.cwd, "signedout", "signed out");
    r.snapshot(90, 60);
    // 4. another folder
    let elsewhere = r.root.join("elsewhere");
    let _ = std::fs::create_dir_all(&elsewhere);
    refuse(&mut out, "another folder", &elsewhere, "folder", "");
    // 5. the transcript is gone from B
    let copy = std::fs::read_dir(r.home.join(".claude-B/projects")).into_iter().flatten().flatten().map(|d| d.path().join(format!("{id}.jsonl"))).find(|p| p.exists());
    match copy {
        Some(file) => {
            let _ = std::fs::remove_file(file);
        }
        None => out.failures.push(format!("no copy of {id} on B to remove")),
    }
    refuse(&mut out, "transcript removed", &r.cwd, "gone", "not available on Claude B");
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {pane:?}"));
    }
    r.finish();
    out
}

/// The image a Codex move execs into, run on its own: the previous image's token arrives in the
/// environment, the fake `codex` ends at once (exit 17, or SIGKILL), and the supervisor says how.
/// Verified against the real account, thread and folder: a token for another folder says nothing,
/// and so does a child past the window (`CodexLate`, by the injected clock).
fn codex(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, &format!("{case:?}").to_lowercase()) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let thread = "019b0000-0000-7000-8000-00000000c0de";
    let (a, b) = (r.home.join(".codex-A"), r.home.join(".codex-B"));
    let _ = std::fs::create_dir_all(a.join("sessions/2026/12/15"));
    let _ = std::fs::create_dir_all(&b);
    let _ = std::fs::write(a.join(format!("sessions/2026/12/15/rollout-2026-12-15T00-00-00-{thread}.jsonl")), "{}\n");
    let _ = std::os::unix::fs::symlink(a.join("sessions"), b.join("sessions"));
    let account = |id: &str, label: &str, dir: &Path, left: u32| {
        format!(
            "{{\"id\":\"{id}\",\"provider\":\"codex\",\"label\":\"{label}\",\"launchHome\":\"{}\",\"sessionRemaining\":{left},\"weeklyRemaining\":{left},\"modelRemaining\":{left},\"sessionResetsAt\":\"{}\",\"weeklyResetsAt\":\"{}\",\"isStale\":false,\"refreshedAt\":\"{}\"}}",
            dir.display(), iso_s(3 * 3600), iso_s(90 * 3600), iso_s(0)
        )
    };
    let _ = std::fs::write(
        r.tally_dir.join("snapshot.json"),
        format!("{{\"version\":2,\"generatedAt\":\"{}\",\"accounts\":[{},{}]}}", iso_s(0), account("CA", "Codex A", &a, 90), account("CB", "Codex B", &b, 60)),
    );
    let fake = if case == Case::CodexKill { "#!/bin/sh\nkill -9 $$\n" } else { "#!/bin/sh\nexit 17\n" };
    let _ = std::fs::write(r.bin.join("codex"), fake);
    let _ = std::fs::set_permissions(r.bin.join("codex"), std::os::unix::fs::PermissionsExt::from_mode(0o755));
    let folder = if case == Case::CodexMismatch { "/nowhere".to_string() } else { r.cwd.display().to_string() };
    let token = r.root.join("moved-token");
    let _ = std::fs::write(&token, format!("{{\"from\":\"CA\",\"to\":\"CB\",\"resume\":\"{thread}\",\"cwd\":\"{folder}\"}}"));
    let mut extra: Vec<(&str, String)> = vec![];
    if case == Case::CodexLate {
        extra.push(("TALLY_TEST_HANDOFF_ELAPSED_MS", "120001".into()));
    }
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    let command = format!("TALLY_CODEX_MOVED=\"$(cat {})\" {}/tally codex --account .codex-B resume {thread} -c 'tui.resume_cwd=\"session\"'", token.display(), r.bin.display());
    let mut kid = [pty_run(&r.cwd, &env, &command)];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(40), |_, _| {});
    if kid[0].open {
        out.failures.push(format!("the supervisor never ended: pane={:?}", String::from_utf8_lossy(&kid[0].output)));
        r.finish();
        return out;
    }
    let status = kid[0].wait();
    let pane = String::from_utf8_lossy(&kid[0].output).replace('\r', "");
    let (want_rc, ended, words, field) = if case == Case::CodexKill {
        (137, "\"childSignal\":9", "after resuming conversation 019b0000 on Codex B (signal 9).", " signal=9 ")
    } else {
        (17, "\"childExitCode\":17", "after resuming conversation 019b0000 on Codex B (exit code 17).", " exit=17 ")
    };
    if rc_of(status) != want_rc {
        out.failures.push(format!("supervisor rc {}, want {want_rc}", rc_of(status)));
    }
    let spool = read(&r.tally_dir.join("events/spool.jsonl"));
    if !spool.lines().any(|l| l.contains("session.ended") && l.contains(ended)) {
        out.failures.push(format!("session.ended lacks {ended}: {spool:?}"));
    }
    let said: Vec<&str> = pane.lines().filter(|l| l.contains("Codex exited") || l.contains("Codex ended after") || l.contains("Could not start Codex")).collect();
    let audits: Vec<String> = read(&r.tally_dir.join("logs/handoff-resume-exit.log")).lines().map(str::to_string).collect();
    let handoff_log = read(&r.tally_dir.join("handoff.log"));
    let exits: Vec<&str> = handoff_log.lines().filter(|l| l.contains("handoff-resume-exit")).collect();
    if matches!(case, Case::CodexMismatch | Case::CodexLate) {
        if !said.is_empty() || !audits.is_empty() || !exits.is_empty() {
            out.failures.push(format!("nothing may be said for {case:?}: pane {said:?}, audit {audits:?}, handoff.log {exits:?}"));
        }
    } else {
        if said.len() != 1 || !said[0].contains(words) {
            out.failures.push(format!("the pane must say once {words:?}, said {said:?}"));
        }
        let want_command = format!("TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT='CB' tally codex --account '.codex-B' resume '{thread}' -c 'tui.resume_cwd=\"session\"'");
        if !pane.lines().any(|l| l == want_command) || !pane.contains("Run this command from the same directory to resume on Codex B.") {
            out.failures.push(format!("the pane must print the one-shot resume command {want_command:?}"));
        }
        if audits.len() != 1 || !audits[0].contains(field) || !audits[0].contains(&format!("provider=codex session=019b0000 pid={supervisor} ")) || !audits[0].contains(" from=CA to=CB ") || !audits[0].ends_with(" pin=n/a") {
            out.failures.push(format!("logs/handoff-resume-exit.log must have one codex line with{field}from=CA to=CB: {audits:?}"));
        }
        if exits.len() != 1 || !exits[0].contains(field.trim_end()) {
            out.failures.push(format!("handoff.log must have one handoff-resume-exit line with{field}: {exits:?}"));
        }
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {pane:?}"));
    }
    r.finish();
    out
}
