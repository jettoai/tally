//! A window with NO status line and only the SessionStart hook the supervisor injected: the supervisor
//! must adopt the conversation that hook reported and carry it through one move (package 1B, stage D).
//!
//! The real `tally claude --new` supervises a fake `claude` (isolated HOME, accounts A and B) that never
//! renders a status line but runs the hook command found in its own `--settings` argument, as Claude Code
//! does. Expected outcomes come from the plan (6.1, 6.4, 6.5, 4.4), not from the code under test:
//! - the hook was injected into the spawn and the child's hook ran and was accepted;
//! - the supervisor says it bound that conversation (`identity=bind evidence=session_start`) and
//!   published `<supervisor pid>.claude-current-v1` (0600, the full id, no nonce), with no `.transcript`
//!   report in the state folder at all;
//! - one `tally account .claude-B` then moves that conversation: B starts once and resumes the id, the
//!   request is consumed, and the hook is in the arguments of every child exactly once (never added up).

use crate::capresume::{newest_transcript, read};
use crate::drain;
use crate::handoffexit::{env_for, pty_run, wait_until, Case, Outcome, Rig};
use crate::handoffunknown::Window;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// What a case reads of a running window, by path: a wait closure holds this, never the window itself
/// (its pty is borrowed by `wait_until`). Kept here so the case does not depend on the visibility of
/// `handoffunknown`'s own helpers.
struct Look {
    log: PathBuf,
    events: PathBuf,
}

impl Look {
    fn of(w: &Window) -> Look {
        Look { log: w.r.tally_dir.join("handoff.log"), events: w.events.clone() }
    }
    fn log(&self) -> String {
        read(&self.log)
    }
    fn starts(&self) -> Vec<String> {
        read(&self.events).lines().filter(|l| l.starts_with("start")).map(String::from).collect()
    }
}

fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only asks whether the process exists.
    unsafe { libc::kill(pid, 0) == 0 }
}

/// `tally <args>` once in the window's own environment; a failure is the case's failure.
fn ask(w: &Window, args: &[&str], out: &mut Outcome) {
    match w.r.tally(&w.env, args) {
        Ok(o) if o.status.success() => out.notes.push(format!("tally {}: {}", args.join(" "), String::from_utf8_lossy(&o.stdout).trim())),
        Ok(o) => out.failures.push(format!("tally {} rc={:?}: {}", args.join(" "), o.status.code(), String::from_utf8_lossy(&o.stderr))),
        Err(e) => out.failures.push(format!("tally {} did not run: {e}", args.join(" "))),
    }
}

fn files_under(dir: &Path) -> Vec<PathBuf> {
    let mut found = vec![];
    for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let p = e.path();
        if p.is_dir() {
            found.extend(files_under(&p));
        } else {
            found.push(p);
        }
    }
    found
}

pub(crate) fn run(tally: &str, case: Case) -> Outcome {
    if matches!(case, Case::HookClear | Case::HookHold) {
        return run_clear(tally, case);
    }
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, &format!("{case:?}").to_lowercase()) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let extra = [("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_SESSIONSTART", "1".to_string())];
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let own = newest_transcript(&r.a).map(|p| (p.file_stem().unwrap().to_string_lossy().into_owned(), p));
    let mut w = Window { r, kid, supervisor, env, events, own };
    let Some((id, _)) = w.own.clone() else {
        out.failures.push(format!("the child wrote no conversation: events={:?}", read(&w.events)));
        w.finish(&mut out);
        return out;
    };
    let state = w.r.tally_dir.join("supervisor-state");
    let probe = Look::of(&w);
    let want = format!("identity=bind evidence=session_start session={} ", &id[..8]);
    if !wait_until(&mut w.kid, 60, || probe.log().contains(&want)) {
        out.failures.push(format!("the supervisor never bound the reported conversation {id}: log={:?} events={:?}", probe.log().lines().rev().take(4).collect::<Vec<_>>(), read(&w.events)));
    }
    let hooked = read(&w.events).lines().filter(|l| l.starts_with("session-start-hook") && l.contains("rc=0")).count();
    if hooked != 1 {
        out.failures.push(format!("the injected SessionStart hook must run once and end 0: {hooked}"));
    }
    if state.join(format!("{supervisor}.transcript")).exists() {
        out.failures.push("a status line report exists: this case must have no status line at all".into());
    }
    let current = state.join(format!("{supervisor}.claude-current-v1"));
    let body = read(&current);
    if !(body.contains("\"state\":\"verified\"") && body.contains(&id)) || body.contains("nonce") {
        out.failures.push(format!("the verified record is missing, wrong, or carries the nonce: {body:?}"));
    }
    if std::fs::metadata(&current).map(|m| m.permissions().mode() & 0o777).ok() != Some(0o600) {
        out.failures.push("the published record is not private (0600)".into());
    }
    if out.failures.is_empty() {
        ask(&w, &["account", ".claude-B"], &mut out);
        let on_b = |p: &Look| p.starts().iter().filter(|l| l.contains(".claude-B") && l.contains(&format!("resume={id} "))).count();
        if !wait_until(&mut w.kid, 90, || on_b(&probe) >= 1) {
            out.failures.push(format!("the move never ran on the reported conversation: starts={:?} log={:?}", w.starts(), w.log().lines().rev().take(3).collect::<Vec<_>>()));
        }
    }
    if out.failures.is_empty() {
        drain(&mut w.kid, Duration::from_secs(5), |_, _| {});
        let starts = w.starts();
        if starts.iter().filter(|l| l.contains(".claude-B")).count() != 1 {
            out.failures.push(format!("B must start exactly once: {starts:?}"));
        }
        if w.request().exists() {
            out.failures.push("the request was served but never consumed".into());
        }
        // the hook is in each child's own arguments once; the original intent was never rewritten
        for l in starts.iter().filter(|l| l.contains("args=")) {
            if l.matches("claude-session-hook").count() != 1 {
                out.failures.push(format!("the SessionStart hook must be in each child's arguments exactly once: {l}"));
            }
        }
    }
    w.finish(&mut out);
    out
}

/// The conversation is cleared into another one AFTER the supervisor planned a move of the first and
/// BEFORE it writes anything for it: the user's pre-spawn check (which the supervisor runs in between)
/// triggers the `/clear` and waits for the hook's report to be accepted. Expected (plan 6.3 step 9, 6.5):
/// the move of the conversation that no longer is the window's is not done, so B never resumes it, and the
/// request made for it is void (plan 6.1: a request made for X is never applied to the Y the window cleared into);
/// a request made after the clear is about Y and moves it.
fn run_clear(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, &format!("{case:?}").to_lowercase()) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let events = r.root.join("events.log");
    let extra = [("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_SESSIONSTART", "1".to_string()), ("FAKE_CLEAR_ON", "1".to_string()), ("FAKE_CLEAR_LATE", if case == Case::HookHold { "1" } else { "0" }.to_string())];
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    let check = r.root.join("prespawn.sh");
    let script = format!("#!/bin/sh\n[ -e '{0}/arm' ] || exit 0\n[ -e '{0}/clear-now' ] || : > '{0}/clear-now'\nwhile [ ! -e '{0}/cleared' ]; do sleep 0.1; done\nexit 0\n", r.ready.display());
    let _ = std::fs::write(&check, script);
    let _ = std::fs::write(r.tally_dir.join("prespawn.json"), format!("{{\"claude\":{{\"command\":\"/bin/sh {}\",\"timeoutSeconds\":30}}}}", check.display()));
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --new", r.bin.display()))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let own = newest_transcript(&r.a).map(|p| (p.file_stem().unwrap().to_string_lossy().into_owned(), p));
    let mut w = Window { r, kid, supervisor, env, events, own };
    let Some((first, _)) = w.own.clone() else {
        out.failures.push(format!("the child wrote no conversation: events={:?}", read(&w.events)));
        w.finish(&mut out);
        return out;
    };
    let probe = Look::of(&w);
    let bound = format!("identity=bind evidence=session_start session={} ", &first[..8]);
    if !wait_until(&mut w.kid, 60, || probe.log().contains(&bound)) {
        out.failures.push(format!("the first conversation was never bound: log={:?}", probe.log().lines().rev().take(3).collect::<Vec<_>>()));
    }
    if out.failures.is_empty() {
        let _ = std::fs::write(w.r.ready.join("arm"), "1");   // from now the pre-spawn check acts
        ask(&w, &["account", ".claude-B"], &mut out);
        let cleared = || read(&probe.events).lines().find_map(|l| l.strip_prefix("cleared id=").map(String::from));
        if !wait_until(&mut w.kid, 90, || cleared().is_some()) {
            out.failures.push(format!("the pre-spawn check never ran, so the clear never came: starts={:?} log={:?}", w.starts(), w.log().lines().rev().take(3).collect::<Vec<_>>()));
        } else if let Some(second) = cleared() {
            if case == Case::HookHold {
                hold_then_release(&mut w, &mut out, &second);
                w.finish(&mut out);
                return out;
            }
            let saw = format!("session={} ", &second[..8]);
            if !wait_until(&mut w.kid, 60, || probe.log().lines().any(|l| l.contains("identity=") && l.contains(&saw))) {
                out.failures.push(format!("the supervisor never took the clear into account: log={:?}", probe.log().lines().rev().take(4).collect::<Vec<_>>()));
            }
            // plan 6.1: the request made for the conversation the window left is not done for the one it is in
            // now, and one made after the clear is
            drain(&mut w.kid, Duration::from_secs(12), |_, _| {});
            if w.starts().iter().any(|l| l.contains(".claude-B")) || w.request().exists() || !probe.log().contains("identity=void intents=switch") {
                out.failures.push(format!("the request made for {first} was served for {second}, or is left to be: starts={:?} request={} log={:?}", w.starts(), w.request().exists(), probe.log().lines().rev().take(4).collect::<Vec<_>>()));
            }
            ask(&w, &["account", ".claude-B"], &mut out);
            wait_until(&mut w.kid, 90, || probe.starts().iter().any(|l| l.contains(".claude-B")));
            drain(&mut w.kid, Duration::from_secs(4), |_, _| {});
            let on_b: Vec<String> = w.starts().into_iter().filter(|l| l.contains(".claude-B")).collect();
            if on_b.len() != 1 || !on_b[0].contains(&format!("resume={second} ")) {
                out.failures.push(format!("B must start once on the conversation the window is in ({second}): {on_b:?}"));
            }
        }
    }
    w.finish(&mut out);
    out
}

/// The clear is reported before its file exists, at the moment the supervisor is about to write for the
/// first conversation: the window is in doubt, so nothing is done. The old child, the request and the
/// pin stay (plan 6.5), the supervisor says it waits, and once the file exists the request made for the
/// conversation the window left is void (plan 6.1) and one made now moves the conversation it is in.
fn hold_then_release(w: &mut Window, out: &mut Outcome, second: &str) {
    let probe = Look::of(&w);
    if !wait_until(&mut w.kid, 60, || probe.log().contains("identity=hold")) {
        out.failures.push(format!("the supervisor never held the window: log={:?}", probe.log().lines().rev().take(4).collect::<Vec<_>>()));
        return;
    }
    if !w.await_held(out, "switch") {
        return;
    }
    // what other readers are told: held, with no conversation to fall back on (plan 6.4)
    let shown = read(&w.r.tally_dir.join("supervisor-state").join(format!("{}.claude-current-v1", w.supervisor)));
    if !(shown.contains("\"state\":\"held\"") && shown.contains("\"id\":null") && shown.contains("\"transcript_path\":null")) {
        out.failures.push(format!("a held window must publish that it is held and name no conversation: {shown:?}"));
    }
    let a = w.a_pid();
    let (starts, log) = (w.starts(), w.log());
    if a.is_none_or(|p| !alive(p)) || starts.len() != 1 || !w.request().exists() || log.lines().any(|l| l.contains("->") && l.contains(" reason=") && !l.contains("wait=identity")) {
        out.failures.push(format!("a window in doubt must keep its child, its request and its pin: a={a:?} starts={starts:?} request={}", w.request().exists()));
        return;
    }
    // 6.5: no transcript copy, no pin, nothing typed
    let copied = files_under(&w.r.home.join(".claude-B/projects"));
    let pins = std::fs::read_dir(w.r.tally_dir.join("conversation-pins")).map(|d| d.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count()).unwrap_or(0);
    let typed: Vec<String> = read(&w.events).lines().filter(|l| l.starts_with("line ")).map(String::from).collect();
    if !copied.is_empty() || pins != 0 || !typed.is_empty() {
        out.failures.push(format!("while held: copied={copied:?} pins={pins} typed={typed:?}"));
    }
    out.notes.push(format!("handoff.log while held: {:?}", w.log().lines().filter(|l| l.contains("identity=") || l.contains("wait=")).collect::<Vec<_>>()));
    let _ = std::fs::write(w.r.ready.join("write-clear"), "1");
    // once the file exists the window is in `second`: the request made while it was in the first is void (plan 6.1)
    // and a request made now goes through
    if !wait_until(&mut w.kid, 60, || probe.log().contains("identity=void intents=switch")) {
        out.failures.push(format!("the request made for the conversation the window left was not voided: log={:?}", w.log().lines().rev().take(4).collect::<Vec<_>>()));
    }
    drain(&mut w.kid, Duration::from_secs(8), |_, _| {});
    if w.starts().iter().any(|l| l.contains(".claude-B")) || w.request().exists() {
        out.failures.push(format!("the old request moved the new conversation, or is left to be: starts={:?} request={}", w.starts(), w.request().exists()));
    }
    ask(w, &["account", ".claude-B"], out);
    let on_b = |p: &Look| p.starts().iter().filter(|l| l.contains(".claude-B") && l.contains(&format!("resume={second} "))).count();
    if !wait_until(&mut w.kid, 90, || on_b(&probe) >= 1) {
        out.failures.push(format!("a request made after the clear never ran on {second}: starts={:?} log={:?}", w.starts(), w.log().lines().rev().take(3).collect::<Vec<_>>()));
    }
}
