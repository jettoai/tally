//! `claude --resume daily`: a conversation resumed by NAME (P2-2). Claude Code resumes it in place and
//! writes under the conversation's own id, so the file is `<uuid>.jsonl` and no `daily.jsonl` ever
//! appears. Nothing vouches for that file but a prompt typed in this window, so the request a prompt hook
//! writes (it carries the uuid) is the only way to bind it. The supervisor used to treat `daily` as an id,
//! wait for the file of that name, and refuse that request for good.
//!
//! Three starting points for the same request, as the first look at the folder can land on the
//! conversation itself, on a sibling written later, or on nothing yet. Expected outcome in all three:
//! B starts exactly once and resumes THE conversation (never the sibling, never the word `daily`), and
//! the request is consumed. No real window is typed into; the request file is what the hook writes.

use crate::drain;
use crate::handoffexit::{env_for, pty_run, wait_until, Case, Outcome, Rig};
use crate::handoffunknown::{slug, user_file, Window, SIBLING};
use std::time::Duration;

/// The conversation `daily` names.
const NAMED: &str = "d41a1a1a-0000-4000-8000-0000000000d1";

pub(crate) fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let r = match Rig::new(tally, &format!("{case:?}").to_lowercase()) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let folder = r.a.join("projects").join(slug(&r.cwd));
    let _ = std::fs::create_dir_all(&folder);
    // written a week ago: only this child can have touched it since the launch
    let conversation = folder.join(format!("{NAMED}.jsonl"));
    let _ = std::fs::write(&conversation, user_file(&r, NAMED));
    if let Ok(f) = std::fs::OpenOptions::new().write(true).open(&conversation) {
        let _ = f.set_modified(std::time::SystemTime::now() - Duration::from_secs(7 * 86400));
    }
    let events = r.root.join("events.log");
    let mut extra = vec![("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_NAME_ID", NAMED.to_string())];
    if case == Case::NamedLate {
        extra.push(("FAKE_NAME_LATE", "1".into()));
    }
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally claude --resume daily --model sonnet", r.bin.display()))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let mut w = Window { r, kid, supervisor, env, events, own: None };
    if w.a_pid().is_none() {
        out.failures.push(format!("the first child never started: events={:?}", w.starts()));
        w.finish(&mut out);
        return out;
    }
    if case == Case::NamedSibling {
        // a sibling window writes a NEWER file in the same folder: the first look moves onto it
        let _ = std::fs::write(folder.join(format!("{SIBLING}.jsonl")), user_file(&w.r, SIBLING));
        drain(&mut w.kid, Duration::from_secs(3), |_, _| {});
    }
    // what the prompt hook of this very window writes: the request, carrying the conversation's id
    let ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
    let _ = std::fs::create_dir_all(w.r.tally_dir.join("switch"));
    let _ = std::fs::write(w.request(), format!("{ms}\nB\n{NAMED}\nsession\n"));
    if case == Case::NamedLate {
        // nothing has been written since the launch, so no witness may bind the file yet: the move waits
        // and the request stays; the child writing is what lets it go
        if w.await_held(&mut out, "switch") {
            w.assert_untouched(&mut out, true);
            let _ = std::fs::write(w.r.ready.join("write"), "1");
        }
    }
    let probe = w.probe();
    let on_b = |p: &crate::handoffunknown::Probe| p.starts().iter().filter(|l| l.contains(".claude-B")).count();
    if out.failures.is_empty() && !wait_until(&mut w.kid, 90, || on_b(&probe) >= 1) {
        out.failures.push(format!("the request naming {NAMED} was never served: starts={:?} log={:?}", w.starts(), w.log().lines().rev().take(3).collect::<Vec<_>>()));
    }
    if out.failures.is_empty() {
        drain(&mut w.kid, Duration::from_secs(5), |_, _| {});
        let starts = w.starts();
        let on_b: Vec<&String> = starts.iter().filter(|l| l.contains(".claude-B")).collect();
        if on_b.len() != 1 || !on_b[0].contains(&format!("resume={NAMED} ")) {
            out.failures.push(format!("B must start once and resume {NAMED}, never the sibling or the word daily: {on_b:?}"));
        }
        if w.request().exists() {
            out.failures.push("the request was served but never consumed".into());
        }
    }
    w.finish(&mut out);
    out
}
