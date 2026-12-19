//! `claude-identity`, the moves: a window whose conversation the hook reported is carried to B by each door
//! that moves a window (plan 9.4: startup-switch, handoff, cap, panel, resume, picker, early-pid, late-file).

use crate::capresume::{iso_s, read};
use crate::claude_identity::{shell, IdCase};
use crate::handoffexit::{wait_until, Outcome};
use crate::handoffunknown::Window;
use crate::identity_rig::*;
use crate::drain;
use std::time::Duration;

pub(crate) fn ms() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis())
}

/// The wall of a weekly limit in the conversation, as Claude Code writes it.
pub(crate) fn wall(id: &str) -> String {
    format!("{{\"type\":\"assistant\",\"timestamp\":\"{}\",\"sessionId\":\"{id}\",\"isSidechain\":false,\"isApiErrorMessage\":true,\"error\":\"rate_limit\",\"message\":{{\"role\":\"assistant\",\"model\":\"<synthetic>\",\"content\":[{{\"type\":\"text\",\"text\":\"You've hit your weekly limit · resets 8pm (Asia/Taipei)\"}}]}}}}\n", iso_s(0))
}

pub(crate) fn nothing(_: &crate::handoffexit::Rig) {}

pub(crate) fn fresh(tally: &str, case: IdCase, out: &mut Outcome) -> Option<(Window, String)> {
    fresh_named(tally, &format!("{case:?}").to_lowercase(), out)
}

/// The same window under a rig name of its own (a case that runs several at once).
pub(crate) fn fresh_named(tally: &str, name: &str, out: &mut Outcome) -> Option<(Window, String)> {
    let mut w = open(tally, Launch { name, command: "claude --new".into(), extra: vec![], seed: &nothing, settle: 8 }, out)?;
    let Some((x, _)) = w.own.clone() else {
        out.failures.push(format!("the child opened no conversation: events={:?}", read(&w.events)));
        w.finish(out);
        return None;
    };
    if !wait_bound(&mut w, &x, 1, out) {
        w.finish(out);
        return None;
    }
    Some((w, x))
}

pub(crate) fn run(tally: &str, case: IdCase) -> Outcome {
    let mut out = shell();
    match case {
        IdCase::HookStartupSwitch | IdCase::HookHandoff | IdCase::HookCap | IdCase::HookPanel => {
            let Some((mut w, x)) = fresh(tally, case, &mut out) else { return out };
            let q = p(&w);
            match case {
                IdCase::HookStartupSwitch => {
                    ask(&w, &["account", ".claude-B"], &mut out);
                    assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
                    let pinned = q.pins().iter().map(|f| read(f)).collect::<Vec<_>>();
                    if pinned.len() != 1 || !pinned[0].contains(&x) {
                        out.failures.push(format!("the pin must name only the conversation the hook reported ({x}): {pinned:?}"));
                    }
                }
                IdCase::HookHandoff => {
                    // the quota is read when the request is served, not when the window started
                    w.r.snapshot(10, 90);
                    let _ = std::fs::create_dir_all(w.r.tally_dir.join("switch"));
                    let _ = std::fs::write(q.request(), format!("{}\n--handoff\n\n\n", ms()));
                    assert_moved(&mut w, &mut out, &x, &Moved { pins: 0, typed: 0, binds: 2, request: false });
                }
                IdCase::HookCap => {
                    if let Some((_, path)) = w.own.clone() {
                        if let Ok(mut f) = std::fs::OpenOptions::new().append(true).open(&path) {
                            let _ = std::io::Write::write_all(&mut f, wall(&x).as_bytes());
                        }
                    }
                    w.r.snapshot(0, 90);
                    assert_moved(&mut w, &mut out, &x, &Moved { pins: 0, typed: 0, binds: 2, request: false });
                }
                _ => {
                    // a global pin on B moves the window; the window's own pick moves it back; neither pins a conversation by itself
                    let b = w.r.home.join(".claude-B");
                    let _ = std::fs::write(w.r.tally_dir.join("state.json"), format!("{{\"launch\":{{\"claude\":{{\"mode\":\"manual\",\"pinnedAccountID\":\"B\",\"pinnedHome\":\"{}\"}}}}}}", b.display()));
                    assert_moved(&mut w, &mut out, &x, &Moved { pins: 0, typed: 0, binds: 2, request: false });
                    if out.failures.is_empty() {
                        let y = q.sessions().last().map(|(i, _)| i.clone()).unwrap_or_default();
                        let _ = std::fs::write(w.r.tally_dir.join("state.json"), "{\"launch\":{\"claude\":{\"mode\":\"auto\"}}}");
                        let _ = std::fs::create_dir_all(w.r.tally_dir.join("switch"));
                        let _ = std::fs::write(q.request(), format!("{}\nA\n\npicker\n", ms()));
                        let on_a = |q: &P| q.starts().iter().filter(|l| l.contains(".claude-A") && l.contains(&format!("resume={y} "))).count();
                        if !wait_until(&mut w.kid, 90, || on_a(&q) >= 1) {
                            out.failures.push(format!("the window's own pick never moved {y} back to A: starts={:?} log={:?}", q.starts(), q.log().lines().rev().take(4).collect::<Vec<_>>()));
                        }
                        drain(&mut w.kid, Duration::from_secs(3), |_, _| {});
                        // the global pin left no conversation pin (asserted above); the window's own pick is the one that pins, and only Y
                        let pinned = q.pins().iter().map(|f| read(f)).collect::<Vec<_>>();
                        let back = q.starts().iter().filter(|l| l.contains(".claude-A") && l.contains(&format!("\"--resume\",\"{y}\""))).count();
                        if pinned.len() != 1 || !pinned[0].contains(&y) || pinned[0].contains(&x) || q.on_b().len() != 1 || back != 1 {
                            out.failures.push(format!("the window's own pick must pin only {y}, start B once and A once more with it: pins={pinned:?} b={:?} back={back}", q.on_b()));
                        }
                        // the child that is back on A tells where it is, and is bound as a generation of its own
                        let a2 = q.starts().iter().rev().find(|l| l.contains(".claude-A")).and_then(|l| l.split("pid=").nth(1)).and_then(|s| s.split(' ').next()).and_then(|s| s.parse::<u64>().ok());
                        let ypath = q.project(".claude-A").join(format!("{y}.jsonl"));
                        send(&mut w, "80-back-on-a", "", &hook_input("resume", &y, &ypath, &q.cwd), &mut out);
                        if wait_published(&mut w, &y, 2, &mut out) && (q.current()["id"] != y.as_str() || q.current()["child_pid"].as_u64() != a2) {
                            out.failures.push(format!("the child back on A was not bound as its own generation: current={} a2={a2:?}", q.current()));
                        }
                    }
                }
            }
            w.finish(&mut out);
            if case == IdCase::HookCap {
                crate::identity_cap::run(tally, &mut out);
            }
        }
        IdCase::HookEarlyPid => {
            // The barrier is the supervisor itself: it is held before it attaches the child until this case opens the gate,
            // so the report below arrives while the child is not known yet, whatever the machine's scheduling does.
            let name = format!("{case:?}").to_lowercase();
            let Some(mut w) = open(tally, Launch { name: &name, command: "claude --new".into(), extra: vec![("GATE", String::new())], seed: &nothing, settle: 3 }, &mut out) else { return out };
            let Some((x, _)) = w.own.clone() else {
                out.failures.push(format!("the child opened no conversation: events={:?}", read(&w.events)));
                w.finish(&mut out);
                return out;
            };
            let q = p(&w);
            let returned = |q: &P| q.events().contains("session-start-hook source=startup rc=0");
            if !wait_until(&mut w.kid, 30, || returned(&q)) {
                out.failures.push(format!("the child's hook never returned while the supervisor was held: events={:?}", q.events()));
            }
            // reported, and not attached: nothing is published or bound, and the supervisor has not looked
            if q.ready.join("attach-gate").exists() || !q.binds().is_empty() || q.current().is_object() || q.log().contains("identity=") {
                out.failures.push(format!("before the child was attached something was bound or published: binds={:?} current={}", q.binds(), q.current()));
            }
            let _ = std::fs::write(w.r.ready.join("attach-gate"), "open");
            if out.failures.is_empty() && wait_published(&mut w, &x, 1, &mut out) {
                let a_pid = w.a_pid().map(|p| p as u64);
                if q.current()["id"] != x.as_str() || q.current()["child_pid"].as_u64() != a_pid {
                    out.failures.push(format!("the early report was not judged against the child once it was known: current={} a={a_pid:?}", q.current()));
                }
                ask(&w, &["account", ".claude-B"], &mut out);
                assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
            }
            w.finish(&mut out);
        }
        IdCase::HookLateFile => {
            let name = format!("{case:?}").to_lowercase();
            let Some(mut w) = open(tally, Launch { name: &name, command: "claude --new".into(), extra: vec![("FAKE_NO_FILE", "1".into())], seed: &nothing, settle: 8 }, &mut out) else { return out };
            let Some((x, _)) = w.own.clone() else {
                out.failures.push(format!("the child reported no conversation: events={:?}", read(&w.events)));
                w.finish(&mut out);
                return out;
            };
            let q = p(&w);
            // the id was reported and its file is not there: the window is in doubt, and a request meets that
            if !wait_log(&mut w, 60, "identity=hold".into()) {
                out.failures.push(format!("the report of a missing file did not put the window in doubt: log={:?}", q.log().lines().rev().take(3).collect::<Vec<_>>()));
            }
            ask(&w, &["account", ".claude-B"], &mut out);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[x.clone()], request: true });
            // the file arrives: nobody reports again, and the held move goes ahead on it
            write_conversation(&q.project(".claude-A"), &q.cwd, &x);
            if out.failures.is_empty() && wait_bound(&mut w, &x, 1, &mut out) {
                assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
            }
            w.finish(&mut out);
        }
        IdCase::HookResume => {
            let (a, b) = std::thread::scope(|s| {
                let one = s.spawn(|| resume_window(tally, "hookresume-named", "claude --resume <x>", false));
                let two = s.spawn(|| resume_window(tally, "hookresume-continue", "claude --continue", true));
                (one.join().expect("named resume"), two.join().expect("continue"))
            });
            for (label, o) in [("named", a), ("continue", b)] {
                out.failures.extend(o.failures.into_iter().map(|f| format!("{label}: {f}")));
                out.notes.extend(o.notes);
            }
        }
        IdCase::HookPicker => {
            let (x, s) = (id(71), id(72));
            let seed = |r: &crate::handoffexit::Rig| {
                let project = r.a.join("projects").join(crate::handoffunknown::slug(&r.cwd));
                let _ = std::fs::create_dir_all(&project);
                // the conversation to be chosen is older and not readable yet; a sibling's is newer and complete
                let _ = std::fs::write(project.join(format!("{x}.jsonl")), "");
                write_conversation(&project, &r.cwd, &s);
            };
            let Some(mut w) = open(tally, Launch { name: "hookpicker", command: "claude --resume".into(), extra: vec![], seed: &seed, settle: 8 }, &mut out) else { return out };
            let q = p(&w);
            let (xpath, tmp) = (q.project(".claude-A").join(format!("{x}.jsonl")), id(73));
            // the menu is open: its temporary id is not a choice
            send(&mut w, "10-menu", "", &hook_input("startup", &tmp, &q.project(".claude-A").join(format!("{tmp}.jsonl")), &q.cwd), &mut out);
            ask(&w, &["account", ".claude-B"], &mut out);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[tmp.clone(), s.clone()], request: true });
            // the person chooses X, whose file is not ready: still waiting, and the newer sibling is nobody's
            send(&mut w, "20-chosen", "", &hook_input("resume", &x, &xpath, &q.cwd), &mut out);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[s.clone()], request: true });
            let _ = std::fs::write(&xpath, conversation(&q.cwd, &x));
            if out.failures.is_empty() && wait_bound(&mut w, &x, 1, &mut out) {
                assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
                if q.bound(&s) != 0 || q.bound(&tmp) != 0 || files_under(&q.project(".claude-B")).iter().any(|f| f.to_string_lossy().contains(&s[..8])) {
                    out.failures.push("the sibling or the menu's temporary id was taken for the window's conversation".into());
                }
            }
            w.finish(&mut out);
        }
        _ => out.failures.push(format!("{case:?} is not written yet")),
    }
    out
}

/// `claude --resume <x>` or `claude --continue` on a conversation that is already there: the launch names it
/// (argv carries and pins, never publishes), and the window's own SessionStart report is what vouches for it.
fn resume_window(tally: &str, name: &str, command: &str, latest: bool) -> Outcome {
    let mut out = shell();
    let x = id(if latest { 82 } else { 81 });
    let seed = |r: &crate::handoffexit::Rig| {
        write_conversation(&r.a.join("projects").join(crate::handoffunknown::slug(&r.cwd)), &r.cwd, &x);
    };
    let Some(mut w) = open(tally, Launch { name, command: command.replace("<x>", &x), extra: vec![], seed: &seed, settle: 8 }, &mut out) else { return out };
    let q = p(&w);
    if q.current().is_object() || !q.binds().is_empty() {
        out.failures.push(format!("before any report the launch alone published or bound something: current={} binds={:?}", q.current(), q.binds()));
    }
    let xpath = q.project(".claude-A").join(format!("{x}.jsonl"));
    send(&mut w, "10-resume", "", &hook_input("resume", &x, &xpath, &q.cwd), &mut out);
    if wait_published(&mut w, &x, 1, &mut out) {
        let cur = q.current();
        if cur["state"] != "verified" || cur["id"] != x.as_str() {
            out.failures.push(format!("the verified conversation was not published: {cur}"));
        }
        ask(&w, &["account", ".claude-B"], &mut out);
        assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
    }
    w.finish(&mut out);
    out
}
