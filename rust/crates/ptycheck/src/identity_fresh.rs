//! `tally session clear` moves a window whose account is nearly dry and opens an empty one on the other
//! account. It answers "moved" before the supervisor's last look (stage D close-out review, C3), so a window
//! the supervisor holds in doubt (a clear whose file is not there yet, a fork that may be the foreground) must
//! either really move or not say it did. An empty window carries no conversation, so the doubt cannot be a
//! reason to stop it: expected outcome is a real move, B opened once with nothing to resume and nothing copied.

use crate::capresume::iso_s;
use crate::claude_identity::shell;
use crate::handoffexit::{wait_until, Outcome};
use crate::identity_moves::fresh_named;
use crate::identity_rig::*;
use crate::{drain, handoffunknown::Window};
use std::time::Duration;

fn clear_it(w: &mut Window, out: &mut Outcome, c: Option<bool>) -> String {
    // the child is out of its turn, as a real one reports it, and A has nothing left while B has
    match c {
        Some(signed_in) => fleet(w, 0, 90, signed_in),
        None => w.r.snapshot(0, 90),
    }
    if let Some(a) = w.a_pid() {
        let _ = std::fs::write(w.r.a.join("sessions").join(format!("{a}.json")), format!("{{\"pid\":{a},\"status\":\"idle\",\"version\":\"2.1.300\"}}"));
        drain(&mut w.kid, Duration::from_secs(3), |_, _| {});
        match w.r.tally(&w.env, &["session", "clear", "--session", &a.to_string()]) {
            Ok(o) => return format!("rc={:?} {}", o.status.code(), String::from_utf8_lossy(&o.stdout).trim()),
            Err(e) => out.failures.push(format!("tally session clear did not run: {e}")),
        }
    } else {
        out.failures.push("the first child never started".into());
    }
    String::new()
}

/// `how`: `transition` (a clear whose file is not there), `ambiguous` (a fork), `verified` (no doubt at all).
fn one(tally: &str, how: &'static str) -> Outcome {
    let mut out = shell();
    let Some((mut w, x)) = fresh_named(tally, &format!("hookfreshclear-{how}"), &mut out) else { return out };
    let (q, y) = (p(&w), id(if how == "transition" { 24 } else { 25 }));
    let ypath = q.project(".claude-A").join(format!("{y}.jsonl"));
    match how {
        "transition" => {
            send(&mut w, "10-clear", "", &hook_input("clear", &y, &ypath, &q.cwd), &mut out);
        }
        "ambiguous" => {
            write_conversation(&q.project(".claude-A"), &q.cwd, &y);
            send(&mut w, "10-fork", "", &hook_input("fork", &y, &ypath, &q.cwd), &mut out);
        }
        _ => {}
    }
    if how != "verified" && !wait_until(&mut w.kid, 60, || q.log().contains("identity=hold")) {
        out.failures.push(format!("{how}: the window was never held: log={:?}", q.log().lines().rev().take(3).collect::<Vec<_>>()));
    }
    let answer = clear_it(&mut w, &mut out, None);
    let opened = wait_until(&mut w.kid, 90, || !q.on_b().is_empty());
    drain(&mut w.kid, Duration::from_secs(4), |_, _| {});
    let b = q.on_b();
    if !opened || b.len() != 1 || !b[0].contains("resume=- ") {
        out.failures.push(format!("{how}: the clear was answered ({answer}) and the window was not moved to an empty one on B: starts={:?}", q.starts()));
    }
    // B's own first records are its own; what must not be there is any history of the window it left
    let carried: Vec<_> = files_under(&q.home.join(".claude-B/projects")).into_iter().filter(|f| { let t = crate::capresume::read(f); t.contains(&x) || t.contains(&y) || t.contains("forkedFrom") }).collect();
    if !carried.is_empty() || !q.pins().is_empty() || !q.typed().is_empty() {
        out.failures.push(format!("{how}: a conversation was carried into the empty window: copied={carried:?} pins={:?} typed={:?}", q.pins(), q.typed()));
    }
    out.notes.push(format!("{how}: tally session clear: {answer}; held for {x}"));
    w.finish(&mut out);
    out
}

/// The three windows at once: held by a clear that has no file yet, held by a fork, and not held at all.
pub(crate) fn run(tally: &str, out: &mut Outcome) {
    let results: Vec<Outcome> = std::thread::scope(|s| {
        let hs: Vec<_> = ["transition", "ambiguous", "verified"].into_iter().map(|how| s.spawn(move || one(tally, how))).collect();
        hs.into_iter().map(|h| h.join().expect("clear case")).collect()
    });
    for o in results {
        out.failures.extend(o.failures);
        out.notes.extend(o.notes);
    }
}

/// The fleet with a third account C next to A and B: `a` and `b` percent left, C with its own launch home once signed in.
fn fleet(w: &Window, a: u32, b: u32, c_signed_in: bool) {
    let home = |n: &str| w.r.home.join(format!(".claude-{n}"));
    let _ = std::fs::create_dir_all(home("C"));
    let account = |id: &str, dir: Option<std::path::PathBuf>, left: u32| {
        let dir = dir.map(|d| format!("\"launchHome\":\"{}\",", d.display())).unwrap_or_default();
        format!("{{\"id\":\"{id}\",\"provider\":\"claude\",\"label\":\"Claude {id}\",{dir}\"sessionRemaining\":{left},\"weeklyRemaining\":{left},\"modelRemaining\":{left},\"sessionResetsAt\":\"{}\",\"weeklyResetsAt\":\"{}\",\"isStale\":false,\"refreshedAt\":\"{}\"}}", iso_s(3 * 3600), iso_s(90 * 3600), iso_s(0))
    };
    let list = [account("A", Some(w.r.a.clone()), a), account("B", Some(home("B")), b), account("C", c_signed_in.then(|| home("C")), 90)].join(",");
    let _ = std::fs::write(w.r.tally_dir.join("snapshot.json"), format!("{{\"version\":2,\"generatedAt\":\"{}\",\"accounts\":[{list}]}}", iso_s(0)));
}

/// `tally session clear` opens an empty window while a request asked in the window it leaves is still waiting:
/// a switch to C, signed out for now, asked while the window was in doubt (a clear whose file is not there
/// yet). The request was about the window that ends. Once the empty one is up on B and C is back, nothing may
/// carry it out: B is not restarted, nothing is pinned to C, and the request is gone.
pub(crate) fn old_request(tally: &str) -> Outcome {
    let mut out = shell();
    let Some((mut w, x)) = fresh_named(tally, "hookfresholdrequest", &mut out) else { return out };
    let (q, y) = (p(&w), id(26));
    let ypath = q.project(".claude-A").join(format!("{y}.jsonl"));
    fleet(&w, 90, 90, false);
    send(&mut w, "10-clear", "", &hook_input("clear", &y, &ypath, &q.cwd), &mut out);
    if !wait_until(&mut w.kid, 60, || q.log().contains("identity=hold")) {
        out.failures.push(format!("the window was never held: log={:?}", q.log().lines().rev().take(3).collect::<Vec<_>>()));
    }
    // a request to C, as asked in the window that is about to end (written the way `tally account` writes it)
    let _ = std::fs::create_dir_all(q.tally_dir.join("switch"));
    let _ = std::fs::write(q.request(), format!("{}\nC\n\n\n", crate::identity_moves::ms()));
    let answer = clear_it(&mut w, &mut out, Some(false));
    if !wait_until(&mut w.kid, 90, || !q.on_b().is_empty()) {
        out.failures.push(format!("the clear was answered ({answer}) and the window was never moved to B: starts={:?}", q.starts()));
    }
    // the new child reports its own conversation and C is back: only a request carried over could move it
    fleet(&w, 0, 90, true);
    wait_until(&mut w.kid, 60, || q.binds().len() >= 2);
    drain(&mut w.kid, Duration::from_secs(14), |_, _| {});
    if q.binds().len() < 2 || q.starts().len() != 2 || q.request().exists() || !q.log().contains("identity=void intents=switch") || !q.pins().is_empty() {
        out.failures.push(format!("the request of the window that was left outlived it: binds={:?} starts={:?} request={} pins={:?} log={:?}", q.binds(), q.starts(), q.request().exists(), q.pins(), q.log().lines().rev().take(4).collect::<Vec<_>>()));
    }
    out.notes.push(format!("tally session clear: {answer}; the request to C asked while held for {x} did not follow the window"));
    w.finish(&mut out);
    out
}
