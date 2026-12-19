//! `tally-ptycheck handoff-exit <tally binary> resume-last-ran` (jettoai/tally#29, package C1): a
//! conversation that ran on A with no pin, whose directory pointer was then overwritten by another
//! conversation, while B is the roomiest account, is resumed again. The expected outcome is taken
//! from the issue ("it starts on the account that conversation last ran on ... it never runs the
//! best-account pick"), not from the code under test: the FIRST fake child of the resume is on A.
//! Against a build without the record the ranking picks B (the failure of the 2321 -> 10468 case).

use crate::capresume::{newest_transcript, read};
use crate::drain;
use crate::handoffexit::{end_fakes, env_for, pty_run, repoint_last_conversation, wait_until, Case, Outcome, Rig};
use std::time::Duration;

pub(crate) fn last_ran_files(r: &Rig) -> Vec<String> {
    std::fs::read_dir(r.tally_dir.join("conversation-pins").join("last-ran")).into_iter().flatten().flatten().filter_map(|e| std::fs::read_to_string(e.path()).ok()).collect()
}

pub(crate) fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, "resumelastran") {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", "1".into())]);

    // 1. no pin, no move: the conversation simply starts on A (the roomiest then) and its child reports itself
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&r.a) else {
        out.failures.push(format!("the first child never came up on A: events={:?}", read(&events)));
        r.finish();
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    let recorded = wait_until(&mut kid, 30, || last_ran_files(&r).iter().any(|f| f.contains("\"account\":\"A\"") && f.contains(&id)));
    if !recorded {
        out.failures.push(format!("nothing recorded that {id} ran on A (child reports, then the record): {:?}", last_ran_files(&r)));
    }
    let pins = std::fs::read_dir(r.tally_dir.join("conversation-pins")).map(|d| d.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count()).unwrap_or(0);
    if pins != 0 {
        out.failures.push(format!("{pins} pin file(s): where a conversation ran is a record, never a pin"));
    }

    // 2. the supervisor is replaced: it and its child are gone, the directory's pointer now names
    // another conversation, and B is the roomiest account
    // SAFETY: killing the supervisor this case started.
    unsafe { libc::kill(supervisor, libc::SIGKILL) };
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    if repoint_last_conversation(&r.tally_dir) == 0 {
        out.failures.push("no last-conversation record to overwrite: the check below would prove nothing".into());
    }
    r.snapshot(40, 95);

    // 3. the same conversation again: the first child must be on A
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
    let mut again = [pty_run(&r.cwd, &again_env, &format!("{}/tally claude --resume {id}", r.bin.display()))];
    drain(&mut again, Duration::from_secs(15), |_, _| {});
    let landed = read(&again_events);
    let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
    if starts.first().is_none_or(|s| !s.contains(".claude-A") || !s.contains(&format!("resume={id}"))) {
        out.failures.push(format!("the first child of the resume must be on A with --resume {id}: events={landed:?}"));
    }
    if starts.iter().any(|s| s.contains(".claude-B")) {
        out.failures.push(format!("a child ran on B (the ranking's pick) before or besides A: {landed:?}"));
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&again[0].output).replace('\r', "")));
        out.notes.push(format!("last-ran files: {:?}", last_ran_files(&r)));
    }
    r.finish();
    out
}

/// P2-101526: a conversation pinned to B is continued while no account can be picked (both are out of
/// room), so the launch goes bare on the default config home. The screen must not say it runs on B
/// unless the child really is on B; the expected outcome is "what is printed is what happens".
pub(crate) fn run_bare_pin(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, "barepin") {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", "1".into())]);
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
    let moved = r.tally(&env, &["account", ".claude-B"]);
    if !moved.as_ref().is_ok_and(|o| o.status.success()) {
        out.failures.push(format!("tally account failed: {moved:?}"));
    }
    let on_b = || read(&events).lines().any(|l| l.starts_with("start") && l.contains(".claude-B") && l.contains(&format!("resume={id}")));
    if !wait_until(&mut kid, 60, on_b) {
        out.failures.push(format!("the conversation never moved to B: {:?}", read(&events)));
    }
    // the supervisor is gone, nothing can be picked, and the default home sees the same conversations
    // SAFETY: killing the supervisor this case started.
    unsafe { libc::kill(supervisor, libc::SIGKILL) };
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    r.snapshot(0, 0);
    let default_home = r.home.join(".claude");
    let _ = std::fs::create_dir_all(&default_home);
    let _ = std::os::unix::fs::symlink(r.a.join("projects"), default_home.join("projects"));
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string())]);
    let mut again = [pty_run(&r.cwd, &again_env, &format!("{}/tally claude --continue", r.bin.display()))];
    // a condition, not a fixed span: a loaded machine takes longer to reach the child
    wait_until(&mut again, 60, || read(&again_events).lines().any(|l| l.starts_with("start")));
    let pane = String::from_utf8_lossy(&again[0].output).replace('\r', "");
    let landed = read(&again_events);
    let first = landed.lines().find(|l| l.starts_with("start")).unwrap_or("").to_string();
    let claims_b = pane.lines().any(|l| l.contains("→ Claude B (pinned for this conversation)"));
    if claims_b != first.contains(".claude-B") {
        out.failures.push(format!("what is printed is not what runs: pane claims B = {claims_b}, first child: {first:?}"));
    } else if first.is_empty() {
        out.failures.push(format!("no child started: pane={pane:?} events={landed:?}"));
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {pane:?}"));
    }
    r.finish();
    out
}

/// P2-101621: `tally attach --recover` reopens a conversation with `TALLY_STRICT_ACCOUNT=A` (the account
/// that had it) while the last-ran record says B and both accounts can run. The environment names the
/// account, so the first child must be on A and nothing is refused; the typed `--resume` path used to
/// take the record's B first and then be refused by the strict check. B is the roomiest, so neither
/// the record nor the ranking can land on A by luck.
pub(crate) fn run_strict_last_ran(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, "strictlastran") {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", "1".into())]);
    // 1. B is the roomiest: the conversation starts on B and its child reports itself, so the record says B
    r.snapshot(40, 95);
    let b_home = r.home.join(".claude-B");
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&b_home) else {
        out.failures.push(format!("the first child never came up on B: events={:?}", read(&events)));
        r.finish();
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    if !wait_until(&mut kid, 30, || last_ran_files(&r).iter().any(|f| f.contains("\"account\":\"B\"") && f.contains(&id))) {
        out.failures.push(format!("nothing recorded that {id} ran on B: {:?}", last_ran_files(&r)));
    }
    // SAFETY: killing the supervisor this case started.
    unsafe { libc::kill(supervisor, libc::SIGKILL) };
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    // 2. the conversation is readable on A too (the strict check refuses a resume that cannot read it)
    let on_a = r.a.join("projects").join(transcript.parent().and_then(|p| p.file_name()).unwrap_or_default());
    let _ = std::fs::create_dir_all(&on_a);
    if std::fs::copy(&transcript, on_a.join(transcript.file_name().unwrap())).is_err() {
        out.failures.push("could not make the transcript readable on A".into());
    }
    // 3. the printed recovery form: strict resume on A
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
    let command = format!("TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT='A' {}/tally claude --resume '{id}'", r.bin.display());
    let mut again = [pty_run(&r.cwd, &again_env, &format!("/bin/sh -c '{}'", command.replace('\'', "'\\''")))];
    drain(&mut again, Duration::from_secs(20), |_, _| {});
    let landed = read(&again_events);
    let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
    if starts.first().is_none_or(|s| !s.contains(".claude-A") || !s.contains(&format!("resume={id}"))) {
        out.failures.push(format!("the first child must be on A with --resume {id}: events={landed:?}"));
    }
    if starts.iter().any(|s| s.contains(".claude-B")) {
        out.failures.push(format!("a child ran on B, where the record says it last ran: {landed:?}"));
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&again[0].output).replace('\r', "")));
    }
    r.finish();
    out
}

/// `tally attach --recover` (`TALLY_STRICT_ACCOUNT=A`) reopens a conversation that was moved to B by hand,
/// so its conversation pin names B. The environment names the account, so the pin does not take part:
/// the first child must be on A and no child runs on B (taking the pin's B first made the strict check
/// refuse the launch). B is the roomiest, so neither the pin nor the ranking can land on A by luck.
pub(crate) fn run_strict_pin(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, "strictpin") {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", "1".into())]);
    // 1. the conversation starts on A, then is moved to B by hand: the pin names B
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
    let moved = r.tally(&env, &["account", ".claude-B"]);
    if !moved.as_ref().is_ok_and(|o| o.status.success()) {
        out.failures.push(format!("tally account failed: {moved:?}"));
    }
    let on_b = || read(&events).lines().any(|l| l.starts_with("start") && l.contains(".claude-B") && l.contains(&format!("resume={id}")));
    if !wait_until(&mut kid, 60, on_b) {
        out.failures.push(format!("the conversation never moved to B: {:?}", read(&events)));
    }
    let pinned = std::fs::read_dir(r.tally_dir.join("conversation-pins")).map(|d| d.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count()).unwrap_or(0);
    if pinned == 0 {
        out.failures.push("no pin file after the move: the check below would prove nothing".into());
    }
    // SAFETY: killing the supervisor this case started.
    unsafe { libc::kill(supervisor, libc::SIGKILL) };
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    r.snapshot(40, 95);
    // 2. the printed recovery form: strict resume on A (the transcript was written on A, so A can read it)
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
    let command = format!("TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT='A' {}/tally claude --resume '{id}'", r.bin.display());
    let mut again = [pty_run(&r.cwd, &again_env, &format!("/bin/sh -c '{}'", command.replace('\'', "'\\''")))];
    drain(&mut again, Duration::from_secs(20), |_, _| {});
    let landed = read(&again_events);
    let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
    if starts.first().is_none_or(|s| !s.contains(".claude-A") || !s.contains(&format!("resume={id}"))) {
        out.failures.push(format!("the first child must be on A with --resume {id}: events={landed:?}"));
    }
    if starts.iter().any(|s| s.contains(".claude-B")) {
        out.failures.push(format!("a child ran on B, where the pin says it belongs: {landed:?}"));
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&again[0].output).replace('\r', "")));
    }
    r.finish();
    out
}
