//! `claude-identity`, what is refused: reports that do not come from this spawn's own child, are old, are
//! malformed, or that Claude Code would never have sent (plan 9.4: old-generation, other-child, invalid-report,
//! disabled, managed-only). A window with no hook of its own has no evidence: it waits (W) however many
//! reports of that kind arrive, and a valid one afterwards still binds.

use crate::claude_identity::{shell, IdCase};
use crate::handoffexit::{Outcome, Rig};
use crate::handoffunknown::{slug, Window};
use crate::identity_moves::{fresh, nothing};
use crate::identity_rig::*;
use std::path::Path;

/// A window whose own stand-in sends no hook report at all (`hook` false), so every report in the case is the case's.
fn silent(tally: &str, name: &str, command: &str, extra: Vec<(&'static str, String)>, seed: &dyn Fn(&Rig), hook: bool, out: &mut Outcome) -> Option<(Window, String)> {
    let mut extra = extra;
    extra.push(("FAKE_SESSIONSTART", if hook { "1" } else { "0" }.into()));
    let w = open(tally, Launch { name, command: command.into(), extra, seed, settle: 8 }, out)?;
    let Some((x, _)) = w.own.clone() else {
        out.failures.push(format!("the child opened no conversation: events={:?}", crate::capresume::read(&w.events)));
        w.finish(out);
        return None;
    };
    Some((w, x))
}

/// Nothing was bound or published, however it got there.
fn assert_no_identity(q: &P, out: &mut Outcome, what: &str) {
    if !q.binds().is_empty() || q.current().is_object() && q.current()["state"] == "verified" {
        out.failures.push(format!("{what}: something was bound or published: binds={:?} current={}", q.binds(), q.current()));
    }
}

pub(crate) fn run(tally: &str, case: IdCase) -> Outcome {
    let mut out = shell();
    let name = format!("{case:?}").to_lowercase();
    match case {
        IdCase::HookOldGeneration => {
            let Some((mut w, x)) = fresh(tally, case, &mut out) else { return out };
            let q = p(&w);
            ask(&w, &["account", ".claude-B"], &mut out);
            assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
            if !out.failures.is_empty() {
                w.finish(&mut out);
                return out;
            }
            // B is a new generation. A report made with the word of the first one, or sent to its socket, is not B's
            let (y2, z, z2) = (q.sessions().last().map(|(i, _)| i.clone()).unwrap_or_default(), id(91), id(92));
            let zpath = write_conversation(&q.project(".claude-B"), &q.cwd, &z);
            let z2path = write_conversation(&q.project(".claude-B"), &q.cwd, &z2);
            let (before, revision) = (q.binds(), q.current()["revision"].clone());
            send(&mut w, "60-old-word", ".oldnonce", &hook_input("clear", &z, &zpath, &q.cwd), &mut out);
            send(&mut w, "61-old-socket", ".oldsock", &hook_input("clear", &z, &zpath, &q.cwd), &mut out);
            // a report of this generation about ANOTHER conversation, queued behind them: when it has bound, the two above were met
            send(&mut w, "70-now", "", &hook_input("clear", &z2, &z2path, &q.cwd), &mut out);
            if wait_bound(&mut w, &z2, 1, &mut out) {
                let after = q.binds();
                if after[..before.len()] != before[..] || after.len() != before.len() + 1 || q.bound(&z) != 0 || q.current()["id"] != z2.as_str() || q.current()["revision"].as_u64() != revision.as_u64().map(|r| r + 1) || q.log().contains("identity=hold") {
                    out.failures.push(format!("an older generation's report changed the window (it was {y2}): binds={after:?} current={}", q.current()));
                }
            }
            w.finish(&mut out);
        }
        IdCase::HookOtherChild => {
            let Some((mut w, x)) = silent(tally, &name, "claude --new", vec![], &nothing, false, &mut out) else { return out };
            let q = p(&w);
            let xpath = q.project(".claude-A").join(format!("{x}.jsonl"));
            let input = hook_input("startup", &x, &xpath, &q.cwd);
            // a process that is not below the child at all, with the real word and socket
            let outsider = std::process::Command::new(w.r.bin.join("tally")).arg("claude-session-hook").env_clear()
                .env("TALLY_CLAUDE_LAUNCH_NONCE", crate::capresume::read(&w.r.ready.join("gen1-nonce")))
                .env("TALLY_CLAUDE_HOOK_SOCKET", crate::capresume::read(&w.r.ready.join("gen1-socket")))
                .stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).spawn();
            match outsider {
                Ok(mut c) => {
                    if let Some(mut s) = c.stdin.take() {
                        let _ = std::io::Write::write_all(&mut s, input.as_bytes());
                    }
                    let _ = c.wait();
                }
                Err(e) => out.failures.push(format!("the outsider did not run: {e}")),
            }
            // one that stands too far below the child to be the hook Claude Code runs (a wrapper of wrappers)
            send(&mut w, "20-deep", ".deep3", &input, &mut out);
            assert_no_identity(&q, &mut out, "reports from processes that are not the hook");
            ask(&w, &["account", ".claude-B"], &mut out);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[x.clone()], request: true });
            // the child's own hook, from where Claude Code runs it, is what binds
            send(&mut w, "30-own", "", &input, &mut out);
            wait_bound(&mut w, &x, 1, &mut out);
            w.finish(&mut out);
        }
        IdCase::HookInvalidReport => {
            let Some((mut w, x)) = silent(tally, &name, "claude --new", vec![], &nothing, false, &mut out) else { return out };
            let q = p(&w);
            let project = q.project(".claude-A");
            let (xpath, cwd) = (project.join(format!("{x}.jsonl")), q.cwd.clone());
            let b_path = q.project(".claude-B").join(format!("{x}.jsonl"));   // names B's folder; nothing is written there
            let (evil, x2) = (q.home.join(".claude-A/projects/evil"), id(95));
            let elsewhere = q.home.join("elsewhere");
            write_conversation(&elsewhere, &cwd, &x);
            let _ = std::os::unix::fs::symlink(&elsewhere, &evil);
            let _ = std::os::unix::fs::symlink(&xpath, project.join(format!("{x2}.jsonl")));
            let j = |source: &str, id: &str, path: &Path, cwd: &Path| hook_input(source, id, path, cwd);
            let mut rejects: Vec<(&str, String)> = vec![
                ("prefix", j("startup", &x[..20], &project.join(format!("{}.jsonl", &x[..20])), &cwd)),
                ("other-home", j("clear", &x, &b_path, &cwd)),
                ("other-cwd", j("startup", &x, &xpath, Path::new("/private/tmp"))),
                ("traversal", j("startup", &x, &project.join("..").join("..").join(format!("{x}.jsonl")), &cwd)),
                ("outside-projects", j("resume", &x, &evil.join(format!("{x}.jsonl")), &cwd)),
                ("basename", j("clear", &x, &project.join(format!("{}.jsonl", id(96))), &cwd)),
                ("symlink-file", j("startup", &x2, &project.join(format!("{x2}.jsonl")), &cwd)),
                ("relative", j("startup", &x, Path::new(&format!("projects/{}/{x}.jsonl", slug(&cwd))), &cwd)),
                ("not-json", "{this is not json".to_string()),
                ("other-event", j("startup", &x, &xpath, &cwd).replace("SessionStart", "Stop")),
                ("no-cwd", format!("{{\"session_id\":\"{x}\",\"transcript_path\":\"{}\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\"}}", xpath.display())),
            ];
            rejects.push(("unknown-source", j("teleport", &x, &xpath, &cwd)));
            for (i, (label, body)) in rejects.iter().enumerate() {
                send(&mut w, &format!("{:02}-{label}", i + 1), "", body, &mut out);
            }
            // every report above is in the supervisor's queue (each hook returned only once its channel had answered),
            // so a request made now is judged after all of them: it waits only if none was taken for the window's own
            ask(&w, &["account", ".claude-B"], &mut out);
            assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[x.clone(), x2.clone()], request: true });
            assert_no_identity(&q, &mut out, "invalid reports");
            if q.bound(&x2) != 0 {
                out.failures.push(format!("the symlinked file was taken for a conversation: {:?}", q.binds()));
            }
            // the same conversation, reported the way Claude Code reports it, binds
            send(&mut w, "90-valid", "", &j("startup", &x, &xpath, &cwd), &mut out);
            wait_bound(&mut w, &x, 1, &mut out);
            w.finish(&mut out);
        }
        IdCase::HookDisabled => {
            let (cli, user, local) = std::thread::scope(|s| {
                let a = s.spawn(|| disabled(tally, "hookdisabled-cli", "claude --new --settings '{\"disableAllHooks\":true}'", "cli", &nothing));
                let b = s.spawn(|| disabled(tally, "hookdisabled-user", "claude --new", "user", &|r: &Rig| {
                    let _ = std::fs::write(r.a.join("settings.json"), "{\"disableAllHooks\":true}");
                }));
                let c = s.spawn(|| disabled(tally, "hookdisabled-local", "claude --new", "project", &|r: &Rig| {
                    let _ = std::fs::create_dir_all(r.cwd.join(".claude"));
                    let _ = std::fs::write(r.cwd.join(".claude/settings.local.json"), "{\"disableAllHooks\":true}");
                }));
                (a.join().expect("cli"), b.join().expect("user"), c.join().expect("local"))
            });
            for (label, o) in [("cli", cli), ("user", user), ("local", local)] {
                out.failures.extend(o.failures.into_iter().map(|f| format!("{label}: {f}")));
                out.notes.extend(o.notes);
            }
        }
        IdCase::HookManagedOnly => {
            // what a managed policy that lets only managed hooks run would say; the stand-in honours it as Claude Code does
            let o = disabled(tally, "hookmanagedonly", "claude --new", "managed", &|r: &Rig| {
                let _ = std::fs::write(r.root.join("managed-settings.json"), "{\"allowManagedHooksOnly\":true}");
            });
            out.failures.extend(o.failures);
            out.notes.extend(o.notes);
        }
        _ => out.failures.push(format!("{case:?} is not a refusal")),
    }
    out
}

/// Hooks are turned off by `by`: the stand-in runs none, nothing binds, and the window waits.
fn disabled(tally: &str, name: &str, command: &str, by: &str, seed: &dyn Fn(&Rig)) -> Outcome {
    let mut out = shell();
    let Some((mut w, x)) = silent(tally, name, command, vec![], seed, true, &mut out) else { return out };
    let q = p(&w);
    if !q.events().contains(&format!("session-start-hook disabled by={by}")) {
        out.failures.push(format!("hooks were not off by {by}: events={:?}", q.lines("session-start-hook")));
    }
    let args = q.starts().first().cloned().unwrap_or_default();
    let ours = args.matches("claude-session-hook").count();
    // the user's own `--settings` is left alone; user and project settings are not the supervisor's to read, so it adds its hook
    if (by == "cli") == (ours != 0) || (by != "cli" && ours != 1) {
        out.failures.push(format!("{by}: the hook was {ours} time(s) in the arguments: {args}"));
    }
    if by == "cli" && !args.contains("{\\\"disableAllHooks\\\":true}") {
        out.failures.push(format!("the user's settings were changed: {args}"));
    }
    assert_no_identity(&q, &mut out, "hooks turned off");
    ask(&w, &["account", ".claude-B"], &mut out);
    assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[x], request: true });
    w.finish(&mut out);
    out
}
