//! c11 end to end: a window whose conversation nobody vouched for is never ended.
//!
//! The real `tally claude --new` supervises a fake `claude` on account A that NEVER reports through the
//! status line, and no request names a conversation. Whatever asks for the window to move (a switch, a
//! handoff, a cap, a policy pin), the supervisor must keep A, keep the request, and wait: no stop, no
//! B, no served record, no pin, no copy, no resume, nothing typed, no id of an unvouched file
//! published. Expected outcomes come from the c11 text of the design ruling, not from the code under
//! test:
//!
//! > for an operation meant to continue the conversation, until a trusted identity is had the source
//! > child is not stopped, no replacement is started, the request is not consumed and the pin is not
//! > changed.
//!
//! Every waiting case proves three things before it asserts the absence of B: the stimulus reached the
//! supervisor, the supervisor got to the identity refusal (`wait=identity` in handoff.log), and it looked
//! again at least three times (`<pid>.identity-wait` counts the decisions), so a case cannot pass by
//! sleeping through a supervisor that never considered the move.

use crate::capresume::{iso_s, newest_transcript, read};
use crate::drain;
use crate::handoffexit::{env_for, pty_run, wait_until, Case, Outcome, Rig};
use crate::Child;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub(crate) const SIBLING: &str = "5b1b1b1b-0000-4000-8000-000000000003";
const CHOSEN: &str = "c4c4c4c4-0000-4000-8000-000000000004";
const CLEARED: &str = "c1ea0000-0000-4000-8000-000000000005";

pub(crate) fn slug(cwd: &Path) -> String {
    cwd.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect()
}

pub(crate) fn files_under(dir: &Path) -> Vec<PathBuf> {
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

/// One window on A with nothing vouching for its conversation.
pub(crate) struct Window {
    pub(crate) r: Rig,
    pub(crate) kid: [Child; 1],
    pub(crate) supervisor: i32,
    pub(crate) env: Vec<(String, String)>,
    pub(crate) events: PathBuf,
    /// The id and path of the child's own file, when it wrote one.
    pub(crate) own: Option<(String, PathBuf)>,
}

fn open(tally: &str, name: &str, no_file: bool, picker: bool, registry: bool, out: &mut Outcome) -> Option<Window> {
    let r = match Rig::new(tally, name) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return None;
        }
    };
    let events = r.root.join("events.log");
    let mut extra = vec![("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string())];
    if no_file {
        extra.push(("FAKE_NO_FILE", "1".into()));
    }
    if registry {
        extra.push(("FAKE_REGISTRY", "real".into()));
    }
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    if picker {
        // two conversations on A that are older than this launch: a menu with something to choose from
        let folder = r.a.join("projects").join(slug(&r.cwd));
        let _ = std::fs::create_dir_all(&folder);
        for id in [CHOSEN, SIBLING] {
            let _ = std::fs::write(folder.join(format!("{id}.jsonl")), user_file(&r, id));
        }
    }
    let launch = if picker { "claude --resume --model sonnet" } else { "claude --new" };
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally {launch}", r.bin.display()))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let own = newest_transcript(&r.a).map(|p| (p.file_stem().unwrap().to_string_lossy().into_owned(), p));
    if !picker && own.is_none() != no_file {
        out.failures.push(format!("the first child's file is not as the case needs (no_file={no_file}): events={:?}", read(&events)));
        // SAFETY: killing the supervisor this case started.
        unsafe { libc::kill(supervisor, libc::SIGKILL) };
        r.finish();
        return None;
    }
    Some(Window { r, kid, supervisor, env, events, own })
}

/// What a wait closure may look at while `wait_until` holds the pty: paths only.
#[derive(Clone)]
pub(crate) struct Probe {
    tally_dir: PathBuf,
    events: PathBuf,
    supervisor: i32,
}

impl Probe {
    pub(crate) fn starts(&self) -> Vec<String> {
        read(&self.events).lines().filter(|l| l.starts_with("start")).map(String::from).collect()
    }
    fn checks(&self) -> u32 {
        let text = read(&self.tally_dir.join("supervisor-state").join(format!("{}.identity-wait", self.supervisor)));
        text.split("\"checks\":").nth(1).and_then(|s| s.trim().trim_end_matches('}').parse().ok()).unwrap_or(0)
    }
    fn log(&self) -> String {
        read(&self.tally_dir.join("handoff.log"))
    }
}

impl Window {
    pub(crate) fn probe(&self) -> Probe {
        Probe { tally_dir: self.r.tally_dir.clone(), events: self.events.clone(), supervisor: self.supervisor }
    }
    pub(crate) fn starts(&self) -> Vec<String> {
        self.probe().starts()
    }
    pub(crate) fn log(&self) -> String {
        self.probe().log()
    }
    pub(crate) fn a_pid(&self) -> Option<i32> {
        self.starts().first().and_then(|l| l.split("pid=").nth(1)).and_then(|s| s.split(' ').next()).and_then(|s| s.parse().ok())
    }
    fn alive(pid: i32) -> bool {
        // SAFETY: signal 0 only asks whether the process exists.
        unsafe { libc::kill(pid, 0) == 0 }
    }
    pub(crate) fn request(&self) -> PathBuf {
        self.r.tally_dir.join("switch").join(self.supervisor.to_string())
    }
    fn tally(&self, args: &[&str], out: &mut Outcome) {
        match self.r.tally(&self.env, args) {
            Ok(o) if o.status.success() => out.notes.push(format!("tally {}: {}", args.join(" "), String::from_utf8_lossy(&o.stdout).trim())),
            Ok(o) => out.failures.push(format!("tally {} rc={:?}: {}", args.join(" "), o.status.code(), String::from_utf8_lossy(&o.stderr))),
            Err(e) => out.failures.push(format!("tally {} did not run: {e}", args.join(" "))),
        }
    }
    /// Wait until the supervisor has refused THIS move (`reason`) for want of identity, then until it has
    /// looked again twice more: the wait counter is read from the supervisor's own state file.
    pub(crate) fn await_held(&mut self, out: &mut Outcome, reason: &str) -> bool {
        let p = self.probe();
        let said = format!("wait=identity reason={reason} ");
        let first = wait_until(&mut self.kid, 90, || p.log().contains(&said));
        let base = p.checks();
        let again = first && wait_until(&mut self.kid, 60, || p.checks() >= base + 2);
        if !again {
            out.failures.push(format!("the supervisor did not refuse and re-ask ({reason}): said={first} checks={} log={:?}", p.checks(), p.log().lines().rev().take(3).collect::<Vec<_>>()));
        }
        again
    }
    /// Nothing ended, started, consumed, pinned, copied, resumed, typed or published.
    pub(crate) fn assert_untouched(&mut self, out: &mut Outcome, want_request: bool) {
        let a = self.a_pid();
        if a.is_none_or(|p| !Self::alive(p)) {
            out.failures.push(format!("A's child was stopped or never ran: pid={a:?}"));
        }
        if !Self::alive(self.supervisor) {
            out.failures.push("the supervisor is gone".into());
        }
        let starts = self.starts();
        if starts.iter().skip(1).any(|l| l.contains(".claude-B") || l.contains("resume=") && !l.contains("resume=- ")) || starts.len() != 1 {
            out.failures.push(format!("a second child was started, or one resumed something: {starts:?}"));
        }
        if want_request && !self.request().exists() {
            out.failures.push("the request was consumed".into());
        }
        let log = self.log();
        if log.lines().any(|l| l.contains("->") && l.contains(" reason=") && !l.contains("wait=identity")) {
            out.failures.push(format!("a move was recorded as served: {:?}", log.lines().filter(|l| l.contains(" reason=") && !l.contains("wait=identity")).collect::<Vec<_>>()));
        }
        let pins = std::fs::read_dir(self.r.tally_dir.join("conversation-pins")).map(|d| d.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count()).unwrap_or(0);
        if pins != 0 {
            out.failures.push(format!("{pins} conversation pin file(s) written or kept for an unvouched conversation"));
        }
        let ids: Vec<String> = self.own.iter().map(|(id, _)| id.clone()).chain([SIBLING.to_string(), CHOSEN.to_string(), CLEARED.to_string()]).collect();
        let copied: Vec<_> = files_under(&self.r.home.join(".claude-B/projects")).into_iter().filter(|p| p.file_stem().is_some_and(|s| ids.iter().any(|i| *s == **i))).collect();
        if !copied.is_empty() {
            out.failures.push(format!("a transcript was copied into B: {copied:?}"));
        }
        let typed: Vec<String> = read(&self.events).lines().filter(|l| l.starts_with("line ")).map(String::from).collect();
        if !typed.is_empty() {
            out.failures.push(format!("something was typed into the child: {typed:?}"));
        }
        // `model-gap=` lines name the conversation the supervisor is LOOKING at (a diagnostic, no key).
        let hits = |text: &str| !text.contains(" model-gap=") && ids.iter().any(|i| text.contains(i.as_str()) || text.contains(&i[..8]));
        let named: Vec<(PathBuf, Vec<String>)> = files_under(&self.r.tally_dir)
            .into_iter()
            .filter(|p| p.file_name().is_some_and(|n| n != "events.log") && p.extension().is_none_or(|e| e != "jsonl"))
            .map(|p| {
                let lines = read(&p).lines().filter(|l| hits(l)).map(String::from).collect::<Vec<_>>();
                (p, lines)
            })
            .filter(|(_, lines)| !lines.is_empty())
            .collect();
        if !named.is_empty() {
            out.failures.push(format!("a conversation nobody vouched for was published or recorded: {named:?}"));
        }
    }
    /// The wall in the unvouched file was met and left alone: no cap recovery was raised or served for
    /// it, and no account was written into the quarantine every session shares.
    fn assert_wall_unrecorded(&self, out: &mut Outcome) {
        let log = self.log();
        if log.lines().any(|l| l.contains("reason=cap") || l.contains("cap hit")) {
            out.failures.push(format!("a cap recovery was raised for a wall nobody vouched for: {:?}", log.lines().filter(|l| l.contains("cap")).collect::<Vec<_>>()));
        }
        let recorded = files_under(&self.r.tally_dir.join("quarantine"));
        if !recorded.is_empty() {
            out.failures.push(format!("an account was quarantined on a wall nobody vouched for: {recorded:?}"));
        }
    }
    pub(crate) fn finish(mut self, out: &mut Outcome) {
        if !out.failures.is_empty() {
            out.notes.push(format!("events={:?}", read(&self.events)));
            out.notes.push(format!("input.log={:?}", read(&self.r.tally_dir.join("logs/input.log")).lines().rev().take(4).collect::<Vec<_>>()));
            out.notes.push(format!("handoff.log tail={:?}", self.log().lines().rev().take(6).collect::<Vec<_>>()));
            out.notes.push(format!("pane={:?}", String::from_utf8_lossy(&self.kid[0].output).replace('\r', "")));
        }
        // SAFETY: killing the supervisor this case started; its fakes are ended by `finish`.
        unsafe { libc::kill(self.supervisor, libc::SIGKILL) };
        drain(&mut self.kid, Duration::from_secs(2), |_, _| {});
        self.r.finish();
    }
}

/// The one operation that asks for an empty window: `tally session clear` on a window whose account is
/// nearly dry reopens it on the healthier account. Fresh is allowed here and only here: B starts once with
/// no `--resume`, and nothing of A's conversation is copied or pinned. The window reports its state
/// (`FAKE_REGISTRY=real`) so the clear is judged at a quiet moment, and nothing vouches for a conversation.
fn explicit_fresh(w: &mut Window, out: &mut Outcome) {
    w.r.snapshot(0, 90);
    let Some(a) = w.a_pid() else {
        out.failures.push(format!("the first child never started: {:?}", w.starts()));
        return;
    };
    // the child is out of its turn: the registry a real child keeps says `idle` (the fake leaves `starting`)
    let _ = std::fs::write(w.r.a.join("sessions").join(format!("{a}.json")), format!("{{\"pid\":{a},\"status\":\"idle\",\"version\":\"2.1.300\"}}"));
    drain(&mut w.kid, Duration::from_secs(3), |_, _| {});
    w.tally(&["session", "clear", "--session", &a.to_string()], out);
    let p = w.probe();
    if !wait_until(&mut w.kid, 90, || p.starts().iter().any(|l| l.contains(".claude-B"))) {
        out.failures.push(format!("the clear never reopened the window on B: {:?}", w.starts()));
        return;
    }
    drain(&mut w.kid, Duration::from_secs(5), |_, _| {});
    let on_b: Vec<String> = w.starts().into_iter().filter(|l| l.contains(".claude-B")).collect();
    if on_b.len() != 1 || !on_b[0].contains("resume=- ") {
        out.failures.push(format!("B must open once with nothing to resume: {on_b:?}"));
    }
    let ids: Vec<String> = w.own.iter().map(|(id, _)| id.clone()).collect();
    let copied: Vec<_> = files_under(&w.r.home.join(".claude-B/projects")).into_iter().filter(|f| f.file_stem().is_some_and(|s| ids.iter().any(|i| *s == **i))).collect();
    if !copied.is_empty() {
        out.failures.push(format!("a clear carried history into B: {copied:?}"));
    }
    let pins = std::fs::read_dir(w.r.tally_dir.join("conversation-pins")).map(|d| d.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).count()).unwrap_or(0);
    if pins != 0 {
        out.failures.push(format!("{pins} conversation pin file(s) inherited by the empty window"));
    }
}

/// The wall of a weekly limit in the window's own conversation, as Claude Code writes it.
fn wall(id: &str) -> String {
    format!(
        "{{\"type\":\"assistant\",\"timestamp\":\"{}\",\"sessionId\":\"{id}\",\"isSidechain\":false,\"isApiErrorMessage\":true,\"error\":\"rate_limit\",\"message\":{{\"role\":\"assistant\",\"model\":\"<synthetic>\",\"content\":[{{\"type\":\"text\",\"text\":\"You've hit your weekly limit · resets 8pm (Asia/Taipei)\"}}]}}}}\n",
        iso_s(0)
    )
}

pub(crate) fn user_file(r: &Rig, id: &str) -> String {
    format!("{{\"type\":\"user\",\"cwd\":\"{}\",\"sessionId\":\"{id}\",\"isSidechain\":false,\"message\":{{\"role\":\"user\",\"content\":\"hello\"}}}}\n", r.cwd.display())
}

pub(crate) fn run(tally: &str, case: Case) -> Outcome {
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let name = format!("{case:?}").to_lowercase();
    let no_file = matches!(case, Case::UnknownNoFile | Case::SiblingOnly);
    let picker = case == Case::PickerChosenSilent;
    let Some(mut w) = open(tally, &name, no_file, picker, case == Case::ExplicitFresh, &mut out) else { return out };
    if case == Case::ExplicitFresh {
        explicit_fresh(&mut w, &mut out);
        w.finish(&mut out);
        return out;
    }
    let ms = || std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
    let policy = |w: &Window, body: &str| {
        let _ = std::fs::write(w.r.tally_dir.join("state.json"), body);
    };
    match case {
        Case::SiblingFile | Case::SiblingOnly => {
            // a sibling window creates a newer conversation in the same folder (the only one, for `SiblingOnly`)
            let folder = w.own.as_ref().map(|(_, p)| p.parent().unwrap().to_path_buf()).unwrap_or_else(|| w.r.a.join("projects").join(slug(&w.r.cwd)));
            let _ = std::fs::create_dir_all(&folder);
            let _ = std::fs::write(folder.join(format!("{SIBLING}.jsonl")), user_file(&w.r, SIBLING));
            drain(&mut w.kid, Duration::from_secs(3), |_, _| {});
            w.tally(&["account", ".claude-B"], &mut out);
        }
        Case::UnknownSwitch | Case::UnknownNoFile | Case::UnknownLateReport | Case::UnknownLateRequest | Case::UnknownSuperseded => {
            w.tally(&["account", ".claude-B"], &mut out);
        }
        Case::UnknownClear => {
            // the old conversation went quiet ten minutes ago; the cleared one is being written right now
            let (_, path) = w.own.clone().unwrap();
            if let Ok(f) = std::fs::OpenOptions::new().write(true).open(&path) {
                let _ = f.set_modified(std::time::SystemTime::now() - Duration::from_secs(600));
            }
            let fresh = path.parent().unwrap().join(format!("{CLEARED}.jsonl"));
            let _ = std::fs::write(&fresh, user_file(&w.r, CLEARED));
            drain(&mut w.kid, Duration::from_secs(3), |_, _| {});
            if let Ok(mut f) = std::fs::OpenOptions::new().append(true).open(&fresh) {
                let _ = std::io::Write::write_all(&mut f, user_file(&w.r, CLEARED).as_bytes());
            }
            w.tally(&["account", ".claude-B"], &mut out);
        }
        Case::UnknownHandoff => {
            // the request `tally account --handoff` writes, by hand (this development CLI has no release version)
            let _ = std::fs::create_dir_all(w.r.tally_dir.join("switch"));
            if std::fs::write(w.request(), format!("{}\n--handoff\n\n\n", ms())).is_err() {
                out.failures.push("could not write the handoff request".into());
            }
        }
        Case::UnknownCap | Case::UnknownCapRecovered => {
            let (id, path) = w.own.clone().unwrap();
            if let Ok(mut f) = std::fs::OpenOptions::new().append(true).open(&path) {
                let _ = std::io::Write::write_all(&mut f, wall(&id).as_bytes());
            }
            // and a reading that says A has nothing left while B has
            w.r.snapshot(0, 90);
            // The wall is in a file nobody vouched for (a guess by mtime): the scan must have MET it
            // (`cap=withheld`), and then it is nobody's to write down.
            let p = w.probe();
            if !wait_until(&mut w.kid, 90, || p.log().contains("cap=withheld")) {
                out.failures.push(format!("the supervisor never met the wall: log={:?}", p.log().lines().rev().take(3).collect::<Vec<_>>()));
            } else if case == Case::UnknownCap {
                // looked at again, three ticks at least, by the held move beside it
                w.tally(&["account", ".claude-B"], &mut out);
            }
        }
        Case::PickerChosenSilent => {
            // a person moves in the menu and picks (keys, then the pick), and the child says nothing about it
            w.kid[0].send(b"j");
            drain(&mut w.kid, Duration::from_secs(1), |_, _| {});
            w.kid[0].send(b"j");
            let _ = std::fs::write(w.r.ready.join("pick"), CHOSEN);
            drain(&mut w.kid, Duration::from_secs(20), |_, _| {});
            w.tally(&["account", ".claude-B"], &mut out);
        }
        Case::UnknownPanel => {
            // the panel's global pin: B becomes the fleet's account while this window runs on A
            let b = w.r.home.join(".claude-B");
            policy(&w, &format!("{{\"launch\":{{\"claude\":{{\"mode\":\"manual\",\"pinnedAccountID\":\"B\",\"pinnedHome\":\"{}\"}}}}}}", b.display()));
        }
        _ => out.failures.push(format!("{case:?} is not a waiting case of this module")),
    }
    // The cap cases no longer wait on a cap handoff: the wall is left unread, so the only thing held in
    // `UnknownCap` is the switch beside it (which also proves the supervisor kept looking), and
    // `UnknownCapRecovered` holds nothing until the child reports.
    let reason = if case == Case::UnknownPanel { "pin" } else { "switch" };
    let held = if case == Case::UnknownCapRecovered { out.failures.is_empty() } else { w.await_held(&mut out, reason) };
    if held {
        w.assert_untouched(&mut out, !matches!(case, Case::UnknownCapRecovered | Case::UnknownPanel));
        if matches!(case, Case::UnknownCap | Case::UnknownCapRecovered) {
            w.assert_wall_unrecorded(&mut out);
        }
    }
    let own_id = w.own.as_ref().map(|(id, _)| id.clone()).unwrap_or_default();
    let probe = w.probe();
    let on_b_with = |id: &str| probe.starts().iter().any(|l| l.contains(".claude-B") && l.contains(&format!("resume={id}")));
    if held && out.failures.is_empty() {
        match case {
            // the child's own channel comes up: the held move goes ahead on that, and only that
            Case::UnknownLateReport | Case::UnknownCapRecovered | Case::UnknownLateRequest => {
                if case == Case::UnknownLateRequest {
                    // a request typed in this very window names the file the supervisor was already watching
                    let _ = std::fs::write(w.request(), format!("{}\nB\n{own_id}\nsession\n", ms()));
                } else {
                    let _ = std::fs::write(w.r.ready.join("report"), "1");
                }
                if !wait_until(&mut w.kid, 90, || on_b_with(&own_id)) {
                    out.failures.push(format!("the held move never ran once conversation {own_id} was vouched for: {:?}", w.starts()));
                }
                let on_b = w.starts().iter().filter(|l| l.contains(".claude-B")).count();
                if on_b != 1 {
                    out.failures.push(format!("B must start exactly once, started {on_b} times: {:?}", w.starts()));
                }
                // the wall held behind the witness is read once it comes, and only then written down
                if case == Case::UnknownCapRecovered && files_under(&w.r.tally_dir.join("quarantine")).is_empty() {
                    out.failures.push("the wall was never recorded after the file was vouched for".into());
                }
            }
            // the person changes their mind: the held move is withdrawn and the child was never touched
            Case::UnknownSuperseded => {
                w.tally(&["account", ".claude-A"], &mut out);
                let gone = wait_until(&mut w.kid, 60, || !probe.tally_dir.join("supervisor-state").join(format!("{}.identity-wait", probe.supervisor)).exists());
                if !gone {
                    out.failures.push("the identity wait outlived the request that asked for it".into());
                }
                drain(&mut w.kid, Duration::from_secs(8), |_, _| {});
                w.assert_untouched(&mut out, false);
            }
            // the panel's single-window pick comes after the global pin: held on its own account of the facts
            Case::UnknownPanel => {
                policy(&w, "{\"launch\":{\"claude\":{\"mode\":\"auto\"}}}");
                let _ = std::fs::create_dir_all(w.r.tally_dir.join("switch"));
                let _ = std::fs::write(w.request(), format!("{}\nB\n\npicker\n", ms()));
                if w.await_held(&mut out, "switch") {
                    w.assert_untouched(&mut out, true);
                }
            }
            _ => {}
        }
    }
    w.finish(&mut out);
    out
}
