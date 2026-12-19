//! `tally-ptycheck handoff-exit <tally binary> orphan-switch` (jettoai/tally#29, package C2): window A
//! is asked to move its conversation to B and is gone before it reads the request; window B resumes
//! the same full conversation. The expected outcome is the reporter's: B's FIRST child is on the
//! requested account with the same full id, no child runs on A first, and the request takes effect
//! once. Against a build without the takeover the resume lands on A (the roomiest) and the request is
//! swept as an orphan later. `orphan-both` adds a legacy model request (the model flag rides in the
//! same first argv); the decoys are a live owner's request and another conversation's request.

use crate::capresume::{newest_transcript, read};
use crate::drain;
use crate::handoffexit::{end_fakes, env_for, pty_run, wait_until, Case, Outcome, Rig};
use crate::handofflastran::last_ran_files;
use std::path::Path;
use std::time::Duration;

fn now_ms() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0)
}

fn put(tally_dir: &Path, kind: &str, pid: u32, body: &str) {
    let dir = tally_dir.join(kind);
    let _ = std::fs::create_dir_all(&dir);
    let _ = std::fs::write(dir.join(pid.to_string()), body);
}

fn pin_count(r: &Rig) -> usize {
    std::fs::read_dir(r.tally_dir.join("conversation-pins")).map(|d| d.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count()).unwrap_or(0)
}

/// The two samples of the same case: the old one, where the dead window's child never reported itself
/// (the request names the conversation the test read off disk), and the new one, where the child's own
/// status line report was adopted first (the conversation the request names is one the supervisor holds).
pub(crate) fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    for reports in [false, true] {
        let one = scenario(tally, case, reports);
        let label = if reports { "reporting child" } else { "silent child" };
        out.failures.extend(one.failures.into_iter().map(|f| format!("[{label}] {f}")));
        out.notes.extend(one.notes);
    }
    out
}

pub(crate) fn run_strict(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    for reports in [false, true] {
        let one = strict_scenario(tally, case, reports);
        let label = if reports { "reporting child" } else { "silent child" };
        out.failures.extend(one.failures.into_iter().map(|f| format!("[{label}] {f}")));
        out.notes.extend(one.notes);
    }
    out
}

fn scenario(tally: &str, case: Case, reports: bool) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let with_model = case == Case::OrphanBoth;
    let r = match Rig::new(tally, &format!("{}{}", if with_model { "orphanboth" } else { "orphanswitch" }, if reports { "r" } else { "" })) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", if reports { "1" } else { "0" }.into())]);

    // 1. window A: the conversation starts on A (the roomiest), then A is gone without reading anything
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let window_a = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&r.a) else {
        out.failures.push(format!("the first child never came up on A: events={:?}", read(&events)));
        r.finish();
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    if reports {
        if let Err(e) = crate::handoffexit::await_adopted(&mut kid, &r, &id) {
            out.failures.push(e);
            r.finish();
            return out;
        }
    }
    // SAFETY: killing the supervisor this case started.
    unsafe {
        libc::kill(window_a, libc::SIGKILL);
        libc::waitpid(window_a, std::ptr::null_mut(), 0); // gone for real: a window closed by its shell is reaped
    }
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);

    // 2. what `tally switch` (the picker's format) and `tally model` left for A's pid, plus two decoys
    let (at, owner) = (now_ms(), window_a as u32);
    put(&r.tally_dir, "switch", owner, &format!("{at}\nB\n{id}\npicker\n"));
    if with_model {
        put(&r.tally_dir, "model", owner, &format!("{at}\nopus\n\n{id}\n"));
    }
    let live_owner = std::process::id();
    put(&r.tally_dir, "switch", live_owner, &format!("{}\nA\n{id}\npicker\n", at + 1_000));
    let other_conversation = "0a1b2c3d-1111-2222-3333-444455556666";
    put(&r.tally_dir, "switch", owner + 1_000_000, &format!("{at}\nA\n{other_conversation}\npicker\n"));

    // 3. window B resumes the same full conversation: its first child must be on B
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
    let mut again = [pty_run(&r.cwd, &again_env, &format!("{}/tally claude --resume {id}", r.bin.display()))];
    drain(&mut again, Duration::from_secs(15), |_, _| {});
    let landed = read(&again_events);
    let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
    if starts.first().is_none_or(|s| !s.contains(".claude-B") || !s.contains(&format!("resume={id}"))) {
        out.failures.push(format!("the first child of the resume must be on B with --resume {id}: events={landed:?}"));
    }
    if starts.iter().any(|s| s.contains(".claude-A")) {
        out.failures.push(format!("a child ran on A before or besides B: {landed:?}"));
    }
    if starts.len() != 1 {
        out.failures.push(format!("the request must take effect once: {} child start(s): {landed:?}", starts.len()));
    }
    if with_model {
        let argv = std::fs::read_dir(&r.ready).into_iter().flatten().flatten().map(|e| read(&e.path())).find(|t| t.contains(".claude-B")).unwrap_or_default();
        if !argv.contains("--model opus") {
            out.failures.push(format!("the first child's argv must carry the requested model: {argv:?}"));
        }
    }
    // 4. consumed: the requests of the gone window are not left to be swept as orphans, the decoys are untouched
    let gone = |kind: &str, pid: u32| !r.tally_dir.join(kind).join(pid.to_string()).exists();
    if !gone("switch", owner) || (with_model && !gone("model", owner)) {
        out.failures.push("the request of the gone window is still there after the first child started".into());
    }
    if gone("switch", live_owner) {
        out.failures.push("the request of a live owner was taken or removed".into());
    }
    if gone("switch", owner + 1_000_000) {
        out.failures.push("the request of another conversation was taken or removed".into());
    }
    let records: Vec<String> = std::fs::read_dir(r.tally_dir.join("restart-requests")).into_iter().flatten().flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).filter_map(|e| std::fs::read_to_string(e.path()).ok()).collect();
    if records.is_empty() || records.iter().any(|t| !t.contains("\"state\":\"done\"")) {
        out.failures.push(format!("every claim must end `done`: {records:?}"));
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&again[0].output).replace('\r', "")));
    }
    r.finish();
    out
}

/// A request written before the conversation's latest child started (here: A's own child, recorded by
/// its status line) is older than a choice already made: window B resumes on that account, never on the
/// request's, and nothing is pinned or claimed. B is the roomiest, so only the record can keep it on A.
pub(crate) fn run_superseded(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, "orphansuperseded") {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", "1".into())]);
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let window_a = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&r.a) else {
        out.failures.push(format!("the first child never came up on A: events={:?}", read(&events)));
        r.finish();
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    let last_ran = || last_ran_files(&r).iter().any(|f| f.contains("\"account\":\"A\"") && f.contains(&id));
    if !wait_until(&mut kid, 30, last_ran) {
        out.failures.push("nothing recorded that the conversation ran on A".into());
    }
    // SAFETY: killing the supervisor this case started, then reaping it.
    unsafe {
        libc::kill(window_a, libc::SIGKILL);
        libc::waitpid(window_a, std::ptr::null_mut(), 0);
    }
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    // the request names B and was written ten minutes before A's child (which has just run) started
    let owner = window_a as u32;
    put(&r.tally_dir, "switch", owner, &format!("{}\nB\n{id}\npicker\n", now_ms() - 600_000));
    put(&r.tally_dir, "model", owner, &format!("{}\nopus\n\n{id}\n", now_ms() - 600_000));
    r.snapshot(40, 95);
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
    let mut again = [pty_run(&r.cwd, &again_env, &format!("{}/tally claude --resume {id}", r.bin.display()))];
    drain(&mut again, Duration::from_secs(15), |_, _| {});
    let landed = read(&again_events);
    let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
    if starts.first().is_none_or(|s| !s.contains(".claude-A") || !s.contains(&format!("resume={id}"))) {
        out.failures.push(format!("the first child must stay on A, where the conversation last ran: events={landed:?}"));
    }
    if starts.iter().any(|s| s.contains(".claude-B")) {
        out.failures.push(format!("the older request moved the conversation to B: {landed:?}"));
    }
    let argv = std::fs::read_dir(&r.ready).into_iter().flatten().flatten().map(|e| read(&e.path())).filter(|t| t.contains(".claude-A")).last().unwrap_or_default();
    if argv.contains("--model opus") {
        out.failures.push(format!("the older model request was applied: {argv:?}"));
    }
    let pins = pin_count(&r);
    if pins != 0 {
        out.failures.push(format!("{pins} pin file(s): a request older than the last child must pin nothing"));
    }
    if ["switch", "model"].iter().any(|k| r.tally_dir.join(k).join(owner.to_string()).exists()) {
        out.failures.push("the older request is still there: it must be removed with the claim it voids".into());
    }
    if r.tally_dir.join("restart-requests").read_dir().is_ok_and(|d| d.flatten().any(|e| e.path().extension().is_some_and(|x| x == "json"))) {
        out.failures.push("a claim was recorded for a request that was already older than the last child".into());
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&again[0].output).replace('\r', "")));
    }
    r.finish();
    out
}

/// `tally attach --recover` (`TALLY_STRICT_ACCOUNT=A`) reopens a conversation for which a dead window left a
/// switch request to B: the environment names the account, so the request is neither taken nor pinned
/// (it stays where it is) and the first child is on A; taking it would pin B and the strict check refuse.
fn strict_scenario(tally: &str, case: Case, reports: bool) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, if reports { "orphanstrictr" } else { "orphanstrict" }) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into()), ("FAKE_STATUSLINE", if reports { "1" } else { "0" }.into())]);
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let window_a = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&r.a) else {
        out.failures.push(format!("the first child never came up on A: events={:?}", read(&events)));
        r.finish();
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    if reports {
        if let Err(e) = crate::handoffexit::await_adopted(&mut kid, &r, &id) {
            out.failures.push(e);
            r.finish();
            return out;
        }
    }
    // SAFETY: killing the supervisor this case started, then reaping it.
    unsafe {
        libc::kill(window_a, libc::SIGKILL);
        libc::waitpid(window_a, std::ptr::null_mut(), 0);
    }
    drain(&mut kid, Duration::from_secs(3), |_, _| {});
    end_fakes(&r);
    put(&r.tally_dir, "switch", window_a as u32, &format!("{}\nB\n{id}\npicker\n", now_ms()));
    let again_events = r.root.join("events-again.log");
    let again_env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", again_events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_USAGE", "1".into())]);
    let command = format!("TALLY_STRICT_RESUME=1 TALLY_STRICT_ACCOUNT='A' {}/tally claude --resume '{id}'", r.bin.display());
    let mut again = [pty_run(&r.cwd, &again_env, &format!("/bin/sh -c '{}'", command.replace('\'', "'\\''")))];
    drain(&mut again, Duration::from_secs(15), |_, _| {});
    let landed = read(&again_events);
    let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
    if starts.first().is_none_or(|s| !s.contains(".claude-A") || !s.contains(&format!("resume={id}"))) {
        out.failures.push(format!("the first child must be on A with --resume {id}: events={landed:?}"));
    }
    if starts.iter().any(|s| s.contains(".claude-B")) {
        out.failures.push(format!("a child ran on B, the dead window's request: {landed:?}"));
    }
    if !r.tally_dir.join("switch").join(window_a.to_string()).exists() {
        out.failures.push("the request was taken: a strict launch must leave it where it is".into());
    }
    let pins = pin_count(&r);
    if pins != 0 {
        out.failures.push(format!("{pins} pin file(s): a strict launch must pin nothing"));
    }
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&again[0].output).replace('\r', "")));
    }
    r.finish();
    out
}
