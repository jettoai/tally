//! `claude-identity`, the settings the window was started with: the hook is merged into one inline
//! `--settings` and nothing else, the user's own keys survive, and every form that cannot be merged safely
//! is passed through byte for byte (plan 9.4: settings-inline, settings-path, settings-unsafe,
//! statusline-coexist).

use crate::claude_identity::{shell, IdCase};
use crate::handoffexit::Outcome;
use crate::identity_moves::nothing;
use crate::identity_rig::*;
use serde_json::{json, Value};
use std::time::Duration;

/// The arguments a `start` line of the stand-in recorded.
fn args_of(line: &str) -> Vec<String> {
    line.split_once(" args=").and_then(|(_, a)| serde_json::from_str::<Vec<String>>(a).ok()).unwrap_or_default()
}

/// The inline settings value in the arguments, parsed.
fn settings_of(args: &[String]) -> Value {
    args.iter().position(|a| a == "--settings").and_then(|i| args.get(i + 1)).and_then(|t| serde_json::from_str(t).ok()).unwrap_or_default()
}

fn ours(v: &Value) -> usize {
    v["hooks"]["SessionStart"].as_array().into_iter().flatten().filter(|g| g.to_string().contains("claude-session-hook")).count()
}

/// The user's own settings, which the window must still have after the supervisor's hook went in.
fn original() -> Value {
    json!({
        "statusLine": {"type": "command", "command": "echo mine"},
        "env": {"KEEP": "1"},
        "permissions": {"allow": ["Bash(ls:*)"]},
        "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "echo stopped"}]}],
            "SessionStart": [{"hooks": [{"type": "command", "command": "echo mine-too"}]}]
        }
    })
}

/// A window started with `command`: what the stand-in was handed, and what the supervisor says about it.
fn started(tally: &str, name: &str, command: &str, out: &mut Outcome) -> Option<(crate::handoffunknown::Window, String, Vec<String>)> {
    let w = crate::identity_rig::open(tally, Launch { name, command: command.into(), extra: vec![], seed: &nothing, settle: 8 }, out)?;
    let Some((x, _)) = w.own.clone() else {
        out.failures.push(format!("the child opened no conversation: events={:?}", p(&w).events()));
        w.finish(out);
        return None;
    };
    let args = p(&w).starts().first().map(|l| args_of(l)).unwrap_or_default();
    Some((w, x, args))
}

/// A form the supervisor cannot merge into: every original word reaches the child in order and untouched, the
/// hook is not added anywhere, the supervisor says why, and with no report of its own the window waits.
fn passes_through(tally: &str, name: &str, command: &str, words: &[&str], why: &str) -> Outcome {
    let mut out = shell();
    let Some((mut w, x, args)) = started(tally, name, command, &mut out) else { return out };
    let q = p(&w);
    let at = args.iter().position(|a| a == words[0]);
    if at.is_none_or(|i| args[i..].iter().take(words.len()).map(String::as_str).ne(words.iter().copied())) || args.iter().any(|a| a.contains("claude-session-hook")) {
        out.failures.push(format!("the arguments were changed or the hook was added: {args:?}"));
    }
    if !q.log().contains(&format!("identity=channel-off why={why}")) {
        out.failures.push(format!("the supervisor did not say why nothing was added ({why}): {:?}", q.log().lines().filter(|l| l.contains("identity=")).collect::<Vec<_>>()));
    }
    if !q.binds().is_empty() {
        out.failures.push(format!("something was bound without any report: {:?}", q.binds()));
    }
    ask(&w, &["account", ".claude-B"], &mut out);
    assert_waiting(&mut w, &mut out, "switch", &Zero { forbid: &[x], request: true });
    w.finish(&mut out);
    out
}

pub(crate) fn run(tally: &str, case: IdCase) -> Outcome {
    let mut out = shell();
    let name = format!("{case:?}").to_lowercase();
    match case {
        IdCase::HookSettingsInline => {
            let orig = original();
            let command = format!("claude --new --settings '{orig}'");
            let Some((mut w, x, args)) = started(tally, &name, &command, &mut out) else { return out };
            let q = p(&w);
            let kept = |v: &Value| ["statusLine", "env", "permissions"].iter().all(|k| v[k] == orig[k]) && v["hooks"]["Stop"] == orig["hooks"]["Stop"] && v["hooks"]["SessionStart"][0] == orig["hooks"]["SessionStart"][0] && v["hooks"]["SessionStart"].as_array().map(Vec::len) == Some(2) && ours(v) == 1;
            let sent = settings_of(&args);
            if !kept(&sent) {
                out.failures.push(format!("the user's settings were not kept whole beside one hook of ours: {sent}"));
            }
            if wait_bound(&mut w, &x, 1, &mut out) {
                ask(&w, &["account", ".claude-B"], &mut out);
                assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
                // the next child is built from the user's words again, so the hook is not added up
                for l in q.starts() {
                    let v = settings_of(&args_of(&l));
                    if !kept(&v) {
                        out.failures.push(format!("a later child's settings: {v}"));
                    }
                }
            }
            w.finish(&mut out);
        }
        IdCase::HookSettingsPath => {
            let (rel, space) = std::thread::scope(|s| {
                let a = s.spawn(|| passes_through(tally, "hooksettingspath-relative", "claude --new --settings ./relative/s.json", &["--settings", "./relative/s.json"], "PathForm"));
                let b = s.spawn(|| passes_through(tally, "hooksettingspath-space", "claude --new --settings 'dir with space/s.json'", &["--settings", "dir with space/s.json"], "PathForm"));
                (a.join().expect("relative"), b.join().expect("space"))
            });
            for (label, o) in [("relative", rel), ("space", space)] {
                out.failures.extend(o.failures.into_iter().map(|f| format!("{label}: {f}")));
            }
        }
        IdCase::HookSettingsUnsafe => {
            type Form = (&'static str, &'static str, &'static [&'static str], &'static str);
            let forms: [Form; 5] = [
                ("duplicate-key", "claude --new --settings '{\"a\":1,\"a\":2}'", &["--settings", "{\"a\":1,\"a\":2}"], "Unsafe"),
                ("wrong-type", "claude --new --settings '{\"hooks\":5}'", &["--settings", "{\"hooks\":5}"], "Unsafe"),
                ("not-json", "claude --new --settings '{oops'", &["--settings", "{oops"], "Unsafe"),
                ("twice", "claude --new --settings '{\"a\":1}' --settings '{\"b\":2}'", &["--settings", "{\"a\":1}", "--settings", "{\"b\":2}"], "Multiple"),
                ("no-value", "claude --new --settings", &["--settings"], "PathForm"),   // tally adds flags after it, and the next word is what Claude Code takes as its value
            ];
            let results: Vec<(&str, Outcome)> = std::thread::scope(|s| {
                let hs: Vec<_> = forms.iter().map(|(label, command, words, why)| (*label, s.spawn(move || passes_through(tally, &format!("hooksettingsunsafe-{label}"), command, words, why)))).collect();
                hs.into_iter().map(|(l, h)| (l, h.join().expect("form"))).collect()
            });
            for (label, o) in results {
                out.failures.extend(o.failures.into_iter().map(|f| format!("{label}: {f}")));
            }
        }
        IdCase::HookStatuslineCoexist => {
            let orig = json!({"statusLine": {"type": "command", "command": "echo mine"}});
            let command = format!("claude --new --settings '{orig}'");
            let Some((mut w, x, args)) = started(tally, &name, &command, &mut out) else { return out };
            let q = p(&w);
            if settings_of(&args)["statusLine"] != orig["statusLine"] || ours(&settings_of(&args)) != 1 {
                out.failures.push(format!("the user's status line was not kept beside one hook of ours: {args:?}"));
            }
            if wait_bound(&mut w, &x, 1, &mut out) {
                // the status line reports the same conversation the hook did: two channels that agree
                let xpath = w.own.clone().unwrap().1;
                let sl = json!({"session_id": x, "cwd": q.cwd.to_string_lossy(), "transcript_path": xpath.to_string_lossy()}).to_string();
                send(&mut w, "10-statusline", ".sl", &sl, &mut out);
                crate::drain(&mut w.kid, Duration::from_secs(8), |_, _| {});
                let sidecar = q.state().join(format!("{}.transcript", w.supervisor));
                if !sidecar.exists() || q.log().contains("identity=hold") || q.binds().len() != 1 {
                    out.failures.push(format!("two channels that agree changed the window: sidecar={} binds={:?} log={:?}", sidecar.exists(), q.binds(), q.log().lines().filter(|l| l.contains("identity=")).collect::<Vec<_>>()));
                }
                ask(&w, &["account", ".claude-B"], &mut out);
                assert_moved(&mut w, &mut out, &x, &Moved { pins: 1, typed: 0, binds: 2, request: false });
            }
            w.finish(&mut out);
        }
        _ => {
            out.failures.push(format!("{case:?} is not a settings case"));
        }
    }
    out
}
