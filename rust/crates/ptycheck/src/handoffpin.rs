//! The pin's life across supervisors (issue #29, package A) as `tally-ptycheck handoff-exit` cases: the
//! pin is durable before the request is consumed, a pin that cannot be written leaves the conversation
//! where it is, and `--auto`, a successful handoff and a cap move each end it. Moved here from
//! handoffexit.rs unchanged, to keep both files under the size cap.

use crate::capresume::{iso_s, newest_transcript, read};
use crate::drain;
use crate::handoffexit::{end_fakes, env_for, pty_run, reopen_lands_on_b, repoint_last_conversation, wait_until, Case, Outcome, Rig};
use std::path::Path;
use std::time::Duration;

/// The two cases that stop the move in the middle: the pin is durable before the request is consumed,
/// and a pin that cannot be written leaves the conversation where it is.
pub(crate) fn run_pin(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let name = format!("{case:?}").to_lowercase();
    let r = match Rig::new(tally, &name) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let (events, barrier) = (r.root.join("events.log"), r.root.join("barrier"));
    let mut extra = vec![("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_STATUSLINE", "1".into())];
    if case == Case::Barrier {
        extra.push(("TALLY_TEST_PIN_BARRIER", barrier.display().to_string()));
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
    if case == Case::WriteFails {
        // a plain file where the pin directory belongs, put there once the child's conversation is
        // adopted (its own report files a record in that folder): nothing can be created under it.
        // The window now HAS a key, so the move must stop at the failed pin write; without a key it
        // would go ahead with nothing to keep, and the "never moved" checks below would fail.
        let _ = std::fs::remove_dir_all(r.tally_dir.join("conversation-pins"));
        let _ = std::fs::write(r.tally_dir.join("conversation-pins"), "x");
    }
    let target = if case == Case::Already { ".claude-A" } else { ".claude-B" };
    let moved = r.tally(&env, &["account", target]);
    if !moved.as_ref().is_ok_and(|o| o.status.success()) {
        out.failures.push(format!("tally account failed: {moved:?}"));
    }
    let request = r.tally_dir.join("switch").join(supervisor.to_string());
    let started_b = || read(&events).lines().filter(|l| l.starts_with("start") && l.contains(".claude-B")).count();
    match case {
        Case::Barrier => {
            for _ in 0..40 {
                if barrier.exists() {
                    break;
                }
                drain(&mut kid, Duration::from_secs(1), |_, _| {});
            }
            if !barrier.exists() {
                out.failures.push("the supervisor never reached the point between the pin and the consumption".into());
            }
            // at that point the pin is on disk and the request is still there to be replayed
            let pins = std::fs::read_dir(r.tally_dir.join("conversation-pins")).map(|d| d.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count()).unwrap_or(0);
            if pins != 1 || !request.exists() {
                out.failures.push(format!("at the barrier: {pins} pin file(s), request file present: {} (want 1 and true)", request.exists()));
            }
            // SAFETY: killing the supervisor this case started.
            unsafe { libc::kill(supervisor, libc::SIGKILL) };
            drain(&mut kid, Duration::from_secs(5), |_, _| {});
            out.failures.extend(reopen_lands_on_b(&r, &id));
            // the killed supervisor never spawned B, and the reopens (one start each, checked above) replayed nothing
            if started_b() != 0 {
                out.failures.push(format!("B was started by the killed supervisor's image: {:?}", read(&events)));
            }
            if !request.exists() {
                out.failures.push("the killed supervisor's request file was consumed by someone else".into());
            }
        }
        Case::Already => {
            drain(&mut kid, Duration::from_secs(15), |_, _| {});
            let pins = pin_files(&r);
            if pins.len() != 1 || !pins[0].contains("\"account\":\"A\"") || !pins[0].contains(&id) {
                out.failures.push(format!("naming the account it is on must keep a pin for {id} on A: {pins:?}"));
            }
            if request.exists() {
                out.failures.push("the request was not consumed".into());
            }
            if started_b() != 0 {
                out.failures.push("nothing should have moved".into());
            }
        }
        _ => {
            drain(&mut kid, Duration::from_secs(25), |_, _| {});
            if started_b() != 0 {
                out.failures.push(format!("the conversation moved although its pin could not be kept: {:?}", read(&events)));
            }
            if !request.exists() {
                out.failures.push("the request was consumed although its pin could not be kept".into());
            }
            if !read(&events).lines().any(|l| l.starts_with("start") && l.contains(".claude-A")) {
                out.failures.push("the first child is gone".into());
            }
        }
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&kid[0].output).replace('\r', "")));
    }
    r.finish();
    out
}

fn pin_files(r: &Rig) -> Vec<String> {
    std::fs::read_dir(r.tally_dir.join("conversation-pins")).into_iter().flatten().flatten().filter_map(|e| std::fs::read_to_string(e.path()).ok()).collect()
}

/// The pin's whole life across supervisors. The conversation is moved to B by hand (pin saved). Then:
/// `StartMode`: the project pins A and the conversation is resumed WITHOUT an id on the command line,
/// so only the start mode knows it: B, and the new supervisor's context says pinned to B.
/// `Auto`, `Handoff`, `Cap`: the pin is ended by that route (file gone), and resuming the same id
/// afterwards goes where the headroom says (A), not back to B.
pub(crate) fn run_lifecycle(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let name = format!("{case:?}").to_lowercase();
    let r = match Rig::new(tally, &name) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", "1".into())]);
    let run = |args: &[&str]| r.tally(&env, args);
    if case == Case::StartMode {
        match run(&["project", "set", "--model", "opus", "--account", ".claude-A"]) {
            Ok(o) if o.status.success() => {}
            other => out.failures.push(format!("tally project set failed: {other:?}")),
        }
    }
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
    let on = |account: &str| read(&events).lines().filter(|l| l.starts_with("start") && l.contains(account) && l.contains(&format!("resume={id}"))).count();
    if !run(&["account", ".claude-B"]).is_ok_and(|o| o.status.success()) {
        out.failures.push("tally account .claude-B failed".into());
    }
    if !wait_until(&mut kid, 60, || on(".claude-B") == 1) {
        out.failures.push(format!("the conversation never moved to B: {:?}", read(&events)));
    }
    if pin_files(&r).len() != 1 {
        out.failures.push(format!("after the move there must be one pin file, found {}", pin_files(&r).len()));
    }
    let session_file = r.tally_dir.join("supervisor-state").join(format!("{supervisor}.session"));
    let says_b = |p: &Path| read(p).replace([' ', '\n'], "").contains("\"sessionPin\":\"B\"");
    if !wait_until(&mut kid, 15, || says_b(&session_file)) {
        out.failures.push(format!("the supervisor's context does not say pinned to B: {:?}", read(&session_file)));
    }
    let b_home = r.home.join(".claude-B");
    match case {
        Case::StartMode => {}
        Case::Auto => {
            if !run(&["account", "--auto"]).is_ok_and(|o| o.status.success()) {
                out.failures.push("tally account --auto failed".into());
            }
            if !wait_until(&mut kid, 30, || pin_files(&r).is_empty()) {
                out.failures.push("--auto left the pin on disk".into());
            }
        }
        Case::Handoff => {
            // The request file `tally account --handoff` writes for a supervisor that serves it. Written by
            // hand because this development CLI has no release version, so the command itself falls back
            // to a named switch (which pins A, and is not the move under test).
            let body = format!("{}\n--handoff\n\n\n", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis()));
            if std::fs::write(r.tally_dir.join("switch").join(supervisor.to_string()), body).is_err() {
                out.failures.push("could not write the handoff request".into());
            }
            if !wait_until(&mut kid, 60, || on(".claude-A") == 1) {
                out.failures.push(format!("the handoff never moved the conversation back to A: {:?}", read(&events)));
            }
            if !wait_until(&mut kid, 15, || pin_files(&r).is_empty()) {
                out.failures.push("a handoff that moved the conversation left the pin on disk".into());
            }
        }
        _ => {
            // the wall, on the account the conversation is pinned to
            if let Some(shared) = newest_transcript(&b_home) {
                let wall = format!(
                    "{{\"type\":\"assistant\",\"timestamp\":\"{}\",\"sessionId\":\"{id}\",\"isSidechain\":false,\"isApiErrorMessage\":true,\"error\":\"rate_limit\",\"message\":{{\"role\":\"assistant\",\"model\":\"<synthetic>\",\"content\":[{{\"type\":\"text\",\"text\":\"You've hit your weekly limit · resets 8pm (Asia/Taipei)\"}}]}}}}\n",
                    iso_s(0)
                );
                let mut f = std::fs::OpenOptions::new().append(true).open(&shared).unwrap();
                std::io::Write::write_all(&mut f, wall.as_bytes()).unwrap();
                // and a reading taken after the wall that says B has nothing left
                std::thread::sleep(Duration::from_secs(2));
                r.snapshot(90, 0);
            } else {
                out.failures.push("no transcript on B to put the wall in".into());
            }
            if !wait_until(&mut kid, 200, || on(".claude-A") == 1) {
                out.failures.push(format!("the cap never moved the conversation back to A: {:?}", read(&events)));
            }
            if !wait_until(&mut kid, 15, || pin_files(&r).is_empty()) {
                out.failures.push("a cap move left the pin on disk".into());
            }
        }
    }
    // the first supervisor and its child are gone; the conversation is resumed again
    // SAFETY: killing the supervisor this case started.
    unsafe { libc::kill(supervisor, libc::SIGKILL) };
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
    let (want, command) = if case == Case::StartMode {
        (".claude-B", format!("{}/tally claude --continue", r.bin.display()))
    } else {
        // the pointer cannot help either way: aim it elsewhere
        let _ = repoint_last_conversation(&r.tally_dir);
        (".claude-A", format!("{}/tally claude --resume {id}", r.bin.display()))
    };
    let mut again = [pty_run(&r.cwd, &again_env, &command)];
    drain(&mut again, Duration::from_secs(15), |_, _| {});
    let landed = read(&again_events);
    let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
    if starts.len() != 1 || !starts[0].contains(want) || !starts[0].contains(&format!("resume={id}")) {
        out.failures.push(format!("the reopen must start {want} once with --resume {id}: events={landed:?} pane={:?}", String::from_utf8_lossy(&again[0].output)));
    }
    if case == Case::StartMode {
        let reopened = r.tally_dir.join("supervisor-state").join(format!("{}.session", again[0].pid));
        if !wait_until(&mut again, 15, || says_b(&reopened)) {
            out.failures.push(format!("the reopened supervisor's context does not say pinned to B: {:?}", read(&reopened)));
        }
    } else if !pin_files(&r).is_empty() {
        out.failures.push("a pin came back after it was ended".into());
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&again[0].output).replace('\r', "")));
        out.notes.push(format!("handoff.log: {:?}", read(&r.tally_dir.join("handoff.log")).lines().rev().take(14).collect::<Vec<_>>()));
        out.notes.push(format!("pins left: {:?}", pin_files(&r)));
        for e in std::fs::read_dir(r.tally_dir.join("supervisor-state")).into_iter().flatten().flatten() {
            let text = read(&e.path());
            if text.len() < 700 && e.file_name().to_string_lossy().starts_with(&supervisor.to_string()) {
                out.notes.push(format!("{}: {text:?}", e.file_name().to_string_lossy()));
            }
        }
    }
    r.finish();
    out
}
