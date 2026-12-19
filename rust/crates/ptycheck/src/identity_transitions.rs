//! `claude-identity`, the transitions: the window leaves the conversation it was bound to (clear, fork,
//! compact, a second channel that disagrees, a file that changes under it) and nothing planned for the old
//! conversation may reach the new one (plan 9.4: clear-twice, clear-old-request, fork, background-fork,
//! compact, conflict, last-look).

use crate::capresume::read;
use crate::claude_identity::{shell, IdCase};
use crate::handoffexit::{wait_until, Outcome, Rig};
use crate::handoffunknown::Window;
use crate::identity_moves::{fresh, wall};
use crate::identity_rig::*;
use crate::drain;
use std::path::Path;
use std::time::Duration;

/// The pre-spawn check runs between the plan and the pin; this one does `act` there, once, after `arm` exists.
fn prespawn(r: &Rig, act: &str) {
    let ready = r.ready.display();
    let script = format!("#!/bin/sh\nR='{ready}'\n[ -e \"$R/arm\" ] || exit 0\n[ -e \"$R/done\" ] && exit 0\n{act}\n: > \"$R/done\"\nexit 0\n");
    let check = r.root.join("prespawn.sh");
    let _ = std::fs::write(&check, script);
    let _ = std::fs::write(r.tally_dir.join("prespawn.json"), format!("{{\"claude\":{{\"command\":\"/bin/sh {}\",\"timeoutSeconds\":30}}}}", check.display()));
}

/// What a check does to clear the window into `y` in the middle of a move: the file, the report, and the wait for the hook to return.
const CLEAR_IN_CHECK: &str = "cp \"$R/y.jsonl\" \"$(cat \"$R/ytarget\")\"\ncp \"$R/clear.json\" \"$R/hookin/50-clear.json.tmp\" && mv \"$R/hookin/50-clear.json.tmp\" \"$R/hookin/50-clear.json\"\nwhile [ ! -s \"$R/hookin/50-clear.rc\" ]; do sleep 0.1; done";

fn fork_conversation(cwd: &Path, y: &str, x: &str) -> String {
    conversation(cwd, y).replace("\"isSidechain\":false,", &format!("\"isSidechain\":false,\"forkedFrom\":{{\"sessionId\":\"{x}\"}},"))
}

fn stays_put(w: &mut Window, out: &mut Outcome, what: &str) {
    drain(&mut w.kid, Duration::from_secs(12), |_, _| {});
    let q = p(w);
    if !q.on_b().is_empty() || !q.served().is_empty() || w.a_pid().is_none_or(|a| !alive(a)) {
        out.failures.push(format!("{what}: the window was moved or its child stopped: starts={:?} served={:?}", q.starts(), q.served()));
    }
}

/// After the window was cleared, and before the supervisor's look at it, a new request takes the place of the one
/// made for the old conversation (the case writes `newreq` and `reqpath` once the first request is on file).
const REPLACE_IN_CHECK: &str = "\nwhile [ ! -s \"$R/newreq\" ]; do sleep 0.1; done\nmv \"$R/newreq\" \"$(cat \"$R/reqpath\")\"";

/// The conversation the window is in is cleared in the middle of the move planned for the old one.
/// `replaced`: a new request is written into the same slot after the clear and before it is looked at; it is
/// about the conversation the window is in, and goes through.
fn clear_old(tally: &str, case: IdCase, cap: bool, replaced: bool, out: &mut Outcome) {
    let name = format!("{case:?}-{}", if cap { "cap" } else { "request" }).to_lowercase();
    let act = if replaced { format!("{CLEAR_IN_CHECK}{REPLACE_IN_CHECK}") } else { CLEAR_IN_CHECK.to_string() };
    let Some(mut w) = open(tally, Launch { name: &name, command: "claude --new".into(), extra: vec![], seed: &|r| prespawn(r, &act), settle: 8 }, out) else { return };
    let Some((x, xpath)) = w.own.clone() else {
        out.failures.push("the child opened no conversation".into());
        return w.finish(out);
    };
    if !wait_bound(&mut w, &x, 1, out) {
        return w.finish(out);
    }
    let (q, y) = (p(&w), id(31));
    let ypath = q.project(".claude-A").join(format!("{y}.jsonl"));
    let _ = std::fs::write(w.r.ready.join("y.jsonl"), conversation(&q.cwd, &y));
    let _ = std::fs::write(w.r.ready.join("ytarget"), ypath.display().to_string());
    let _ = std::fs::write(w.r.ready.join("clear.json"), hook_input("clear", &y, &ypath, &q.cwd));
    let _ = std::fs::write(w.r.ready.join("arm"), "1");
    if cap {
        if let Ok(mut f) = std::fs::OpenOptions::new().append(true).open(&xpath) {
            let _ = std::io::Write::write_all(&mut f, wall(&x).as_bytes());
        }
        w.r.snapshot(0, 90);
    } else {
        ask(&w, &["account", ".claude-B"], out);
        if replaced {
            // the same request again, a few milliseconds later: the epoch is what tells the two apart
            let body = read(&q.request());
            let (first, rest) = body.split_once('\n').unwrap_or(("0", ""));
            let _ = std::fs::write(w.r.ready.join("reqpath"), q.request().display().to_string());
            let _ = std::fs::write(w.r.ready.join("newreq.tmp"), format!("{}\n{rest}", first.trim().parse::<u128>().unwrap_or(0) + 5));
            let _ = std::fs::rename(w.r.ready.join("newreq.tmp"), w.r.ready.join("newreq"));
        }
    }
    let rq = q.clone();
    if !wait_until(&mut w.kid, 90, || rq.ready.join("done").exists()) || !wait_bound(&mut w, &y, 1, out) {
        out.failures.push(format!("the clear never happened in the middle of the move: log={:?}", q.log().lines().rev().take(4).collect::<Vec<_>>()));
        return w.finish(out);
    }
    if replaced {
        // the request that took the old one's place was made after the clear: it is the new conversation's, and runs
        assert_moved(&mut w, out, &y, &Moved { pins: 1, typed: 0, binds: 3, request: false });
        return w.finish(out);
    }
    // the move planned for the old conversation is not done for the new one, whatever else the window does
    stays_put(&mut w, out, if cap { "a cap of the old conversation" } else { "a request made for the old conversation" });
    if out.failures.is_empty() && !cap {
        // a request made now is about the conversation the window is in now, and goes through
        ask(&w, &["account", ".claude-B"], out);
        assert_moved(&mut w, out, &y, &Moved { pins: 1, typed: 0, binds: 3, request: false });
    }
    w.finish(out);
}

/// `claude --resume <x> --fork-session` or `claude --continue --fork-session`: only the new branch is vouched for.
fn fork_launch(tally: &str, name: &str, command: &str) -> Outcome {
    let mut out = shell();
    let (x, y) = (id(41), id(42));
    let seed = |r: &Rig| {
        write_conversation(&r.a.join("projects").join(crate::handoffunknown::slug(&r.cwd)), &r.cwd, &x);
    };
    let command = command.replace("<x>", &x);
    let Some(mut w) = open(tally, Launch { name, command, extra: vec![], seed: &seed, settle: 8 }, &mut out) else { return out };
    let q = p(&w);
    if q.current().is_object() || !q.binds().is_empty() {
        out.failures.push(format!("before any report the window published or bound something: current={} binds={:?}", q.current(), q.binds()));
    }
    let ypath = q.project(".claude-A").join(format!("{y}.jsonl"));
    let _ = std::fs::create_dir_all(ypath.parent().unwrap());
    let _ = std::fs::write(&ypath, fork_conversation(&q.cwd, &y, &x));
    send(&mut w, "10-fork", "", &hook_input("fork", &y, &ypath, &q.cwd), &mut out);
    if wait_published(&mut w, &y, 1, &mut out) {
        if q.bound(&x) != 0 || q.current()["id"] != y.as_str() {
            out.failures.push(format!("the parent was taken along: binds={:?} current={}", q.binds(), q.current()));
        }
        ask(&w, &["account", ".claude-B"], &mut out);
        assert_moved(&mut w, &mut out, &y, &Moved { pins: 1, typed: 0, binds: 2, request: false });
        let pinned = q.pins().iter().map(|f| read(f)).collect::<Vec<_>>();
        if pinned.iter().any(|t| t.contains(&x)) || q.on_b().iter().any(|l| l.contains(&format!("\"--resume\",\"{x}\""))) {
            out.failures.push(format!("the parent {x} was pinned or resumed on B: {pinned:?}"));
        }
    }
    w.finish(&mut out);
    out
}

pub(crate) fn run(tally: &str, case: IdCase) -> Outcome {
    let mut out = shell();
    let name = format!("{case:?}").to_lowercase();
    match case {
        IdCase::HookFork => {
            let (a, b) = std::thread::scope(|s| {
                let one = s.spawn(|| fork_launch(tally, "hookfork-named", "claude --resume <x> --fork-session"));
                let two = s.spawn(|| fork_launch(tally, "hookfork-continue", "claude --continue --fork-session"));
                (one.join().expect("named fork"), two.join().expect("continue fork"))
            });
            for (label, o) in [("named", a), ("continue", b)] {
                out.failures.extend(o.failures.into_iter().map(|f| format!("{label}: {f}")));
                out.notes.extend(o.notes);
            }
        }
        IdCase::HookClearOldRequest => {
            clear_old(tally, case, false, false, &mut out);
            clear_old(tally, case, true, false, &mut out);
        }
        IdCase::HookClearNewRequest => clear_old(tally, case, false, true, &mut out),
        IdCase::HookClearTwice => {
            let Some((mut w, x)) = fresh(tally, case, &mut out) else { return out };
            let (q, y, z) = (p(&w), id(21), id(22));
            let project = q.project(".claude-A");
            let (ypath, zpath) = (project.join(format!("{y}.jsonl")), project.join(format!("{z}.jsonl")));
            // X -> Y, Y's file not there yet; the window is in doubt, and a request meets that
            send(&mut w, "10-clear-y", "", &hook_input("clear", &y, &ypath, &q.cwd), &mut out);
            ask(&w, &["account", ".claude-B"], &mut out);
            let forbid = [y.clone(), z.clone()];
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &forbid, request: true });
            // Y -> Z, Z's file not there either; then Y's file turns up late: it is no longer the window's
            send(&mut w, "20-clear-z", "", &hook_input("clear", &z, &zpath, &q.cwd), &mut out);
            write_conversation(&project, &q.cwd, &y);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &forbid, request: true });
            if q.bound(&y) != 0 {
                out.failures.push(format!("Y was adopted after the window cleared into Z: {:?}", q.binds()));
            }
            write_conversation(&project, &q.cwd, &z);
            if out.failures.is_empty() && wait_bound(&mut w, &z, 1, &mut out) {
                assert_moved(&mut w, &mut out, &z, &Moved { pins: 1, typed: 0, binds: 3, request: false });
                let pinned = q.pins().iter().map(|f| read(f)).collect::<String>();
                if pinned.contains(&x) || pinned.contains(&y) {
                    out.failures.push(format!("a pin names a conversation the window left: {pinned:?}"));
                }
            }
            w.finish(&mut out);
            // and `tally session clear` on a window held in doubt, which must really move or not say it did (stage D, C3)
            crate::identity_fresh::run(tally, &mut out);
        }
        IdCase::HookBackgroundFork => {
            let Some((mut w, x)) = fresh(tally, case, &mut out) else { return out };
            let (q, f) = (p(&w), id(51));
            let fpath = q.project(".claude-A").join(format!("{f}.jsonl"));
            let _ = std::fs::write(&fpath, fork_conversation(&q.cwd, &f, &x));
            send(&mut w, "10-fork", "", &hook_input("fork", &f, &fpath, &q.cwd), &mut out);
            ask(&w, &["account", ".claude-B"], &mut out);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[f.clone()], request: true });
            if !q.log().contains("identity=hold reason=ambiguous") || q.bound(&f) != 0 {
                out.failures.push(format!("a background branch must leave the window in doubt and never be its conversation: {:?}", q.log().lines().filter(|l| l.contains("identity=")).collect::<Vec<_>>()));
            }
            // the window says it is in X again: the doubt ends and the move goes ahead on X
            let xpath = w.own.clone().unwrap().1;
            send(&mut w, "20-compact", "", &hook_input("compact", &x, &xpath, &q.cwd), &mut out);
            if out.failures.is_empty() {
                assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 3, request: false });
            }
            w.finish(&mut out);
        }
        IdCase::HookCompact => {
            let Some((mut w, x)) = fresh(tally, case, &mut out) else { return out };
            let q = p(&w);
            let path = w.own.clone().unwrap().1;

            if let Ok(mut f) = std::fs::OpenOptions::new().append(true).open(&path) {
                let _ = std::io::Write::write_all(&mut f, wall(&x).as_bytes());
            }
            w.r.snapshot(0, 0);
            // the wall is met once the account is written down as quarantined; nobody can take the window on (no account has anything left)
            let walled = |q: &P| files_under(&q.tally_dir.join("quarantine")).iter().map(|f| read(f)).collect::<Vec<_>>();
            if !wait_until(&mut w.kid, 60, || !walled(&q).is_empty()) {
                out.failures.push(format!("the wall in the bound conversation was never met: log={:?}", q.log().lines().rev().take(6).collect::<Vec<_>>()));
            }
            drain(&mut w.kid, Duration::from_secs(4), |_, _| {});
            let (before, revision, binds, cap_lines) = (walled(&q), q.current()["revision"].clone(), q.binds().len(), q.log().lines().filter(|l| l.contains("cap")).count());
            send(&mut w, "10-compact", "", &hook_input("compact", &x, &path, &q.cwd), &mut out);
            drain(&mut w.kid, Duration::from_secs(10), |_, _| {});
            // the same conversation said again is no change: no new binding, no second look at the wall
            if walled(&q) != before || q.current()["revision"] != revision || q.binds().len() != binds || q.current()["id"] != x.as_str() || q.log().lines().filter(|l| l.contains("cap")).count() != cap_lines {
                out.failures.push(format!("a compact of the same conversation changed something: revision {revision}->{}, binds {binds}->{}, quarantine {before:?}->{:?}", q.current()["revision"], q.binds().len(), walled(&q)));
            }
            if q.starts().len() != 1 {
                out.failures.push(format!("a child was started: {:?}", q.starts()));
            }
            out.notes.push(format!("log: {:?}", q.log().lines().rev().take(12).collect::<Vec<_>>()));
            w.finish(&mut out);
        }
        IdCase::HookConflict => {
            let Some((mut w, x)) = fresh(tally, case, &mut out) else { return out };
            let (q, y) = (p(&w), id(61));
            let ypath = write_conversation(&q.project(".claude-A"), &q.cwd, &y);
            // the status line says Y, the hook said X: two channels of the same child that disagree
            let sl = serde_json::json!({"session_id": y, "cwd": q.cwd.to_string_lossy(), "transcript_path": ypath.to_string_lossy()}).to_string();
            send(&mut w, "10-statusline-y", ".sl", &sl, &mut out);
            ask(&w, &["account", ".claude-B"], &mut out);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[y.clone()], request: true });
            if !q.log().contains("identity=hold reason=conflict") {
                out.failures.push(format!("the window was not held as a conflict: {:?}", q.log().lines().filter(|l| l.contains("identity=")).collect::<Vec<_>>()));
            }
            // it is confirmed again, and the confirmation agrees with the status line: now it is Y
            send(&mut w, "20-resume-y", "", &hook_input("resume", &y, &ypath, &q.cwd), &mut out);
            if out.failures.is_empty() && wait_bound(&mut w, &y, 1, &mut out) {
                assert_moved(&mut w, &mut out, &y, &Moved { pins: 1, typed: 0, binds: 3, request: false });
                if q.bound(&x) != 1 {
                    out.failures.push("X was bound again".into());
                }
            }
            w.finish(&mut out);
        }
        IdCase::HookLastLook => {
            let name = name.clone();
            let swap = "F=\"$(cat \"$R/target\")\"\ncp \"$F\" \"$F.swap\" && rm \"$F\" && mv \"$F.swap\" \"$F\"";
            let Some(mut w) = open(tally, Launch { name: &name, command: "claude --new".into(), extra: vec![], seed: &|r| prespawn(r, swap), settle: 8 }, &mut out) else { return out };
            let Some((x, xpath)) = w.own.clone() else {
                out.failures.push("the child opened no conversation".into());
                w.finish(&mut out);
                return out;
            };
            if !wait_bound(&mut w, &x, 1, &mut out) {
                w.finish(&mut out);
                return out;
            }
            let q = p(&w);
            let inode = |p: &Path| std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(p).unwrap());
            let before = inode(&xpath);
            let _ = std::fs::write(w.r.ready.join("target"), xpath.display().to_string());
            let _ = std::fs::write(w.r.ready.join("arm"), "1");
            ask(&w, &["account", ".claude-B"], &mut out);
            // the barrier is the check itself: the supervisor waits for it between the plan and the pin
            if !wait_until(&mut w.kid, 90, || q.ready.join("done").exists()) {
                out.failures.push("the file was never swapped in the middle of the move".into());
            } else if inode(&xpath) == before {
                out.failures.push("the swap did not change the file".into());
            } else {
                assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[], request: true });
                if !q.log().contains("identity=hold reason=replaced") {
                    out.failures.push(format!("the swapped file was not seen as replaced: {:?}", q.log().lines().filter(|l| l.contains("identity=")).collect::<Vec<_>>()));
                }
            }
            w.finish(&mut out);
        }
        _ => out.failures.push(format!("{case:?} is not a transition")),
    }
    out
}
