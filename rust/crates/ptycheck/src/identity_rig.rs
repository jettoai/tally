//! What every `claude-identity` case shares: one supervised window with the control stand-in, the hook
//! inputs a case hands it, and the two outcomes of plan 9.3 (W, the window waits; S(X), the window moves
//! with X). The expected values come from the plan; nothing here asks the code under test what it thinks.

use crate::capresume::read;
use crate::drain;
use crate::handoffexit::{env_for, pty_run, wait_until, Outcome, Rig};
use crate::handoffunknown::{slug, Window};
pub(crate) use crate::handoffunknown::files_under;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// A conversation id the cases name: eight distinct leading characters, the shape Claude Code uses.
pub(crate) fn id(n: u32) -> String {
    format!("{:08x}-0000-4000-8000-{:012x}", 0x10000000u32 + n * 0x01010101, n)
}

/// What a wait closure may look at while `wait_until` holds the pty: paths only.
#[derive(Clone)]
pub(crate) struct P {
    pub(crate) log: PathBuf,
    pub(crate) events: PathBuf,
    pub(crate) ready: PathBuf,
    pub(crate) tally_dir: PathBuf,
    pub(crate) supervisor: i32,
    pub(crate) home: PathBuf,
    pub(crate) cwd: PathBuf,
}

pub(crate) fn p(w: &Window) -> P {
    P { log: w.r.tally_dir.join("handoff.log"), events: w.events.clone(), ready: w.r.ready.clone(), tally_dir: w.r.tally_dir.clone(), supervisor: w.supervisor, home: w.r.home.clone(), cwd: w.r.cwd.clone() }
}

impl P {
    pub(crate) fn log(&self) -> String {
        read(&self.log)
    }
    pub(crate) fn events(&self) -> String {
        read(&self.events)
    }
    pub(crate) fn lines(&self, prefix: &str) -> Vec<String> {
        self.events().lines().filter(|l| l.starts_with(prefix)).map(String::from).collect()
    }
    pub(crate) fn starts(&self) -> Vec<String> {
        self.lines("start")
    }
    pub(crate) fn on_b(&self) -> Vec<String> {
        self.starts().into_iter().filter(|l| l.contains(".claude-B")).collect()
    }
    /// Every `(id, path)` a child said it opened, in order (the stand-in logs one per start).
    pub(crate) fn sessions(&self) -> Vec<(String, String)> {
        self.lines("session id=").iter().filter_map(|l| l.strip_prefix("session id=")?.split_once(" path=").map(|(i, p)| (i.to_string(), p.to_string()))).collect()
    }
    pub(crate) fn project(&self, account: &str) -> PathBuf {
        self.home.join(account).join("projects").join(slug(&self.cwd))
    }
    pub(crate) fn state(&self) -> PathBuf {
        self.tally_dir.join("supervisor-state")
    }
    pub(crate) fn current(&self) -> serde_json::Value {
        serde_json::from_str(&read(&self.state().join(format!("{}.claude-current-v1", self.supervisor)))).unwrap_or_default()
    }
    pub(crate) fn pins(&self) -> Vec<PathBuf> {
        std::fs::read_dir(self.tally_dir.join("conversation-pins")).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.extension().is_some_and(|x| x == "json")).collect()
    }
    pub(crate) fn binds(&self) -> Vec<String> {
        self.log().lines().filter(|l| l.contains("identity=bind")).map(String::from).collect()
    }
    pub(crate) fn bound(&self, id: &str) -> usize {
        self.binds().iter().filter(|l| l.contains(&format!("session={} ", &id[..8]))).count()
    }
    pub(crate) fn rc(&self, name: &str) -> Option<String> {
        Some(read(&self.ready.join("hookin").join(format!("{name}.rc")))).filter(|s| !s.is_empty())
    }
    pub(crate) fn request(&self) -> PathBuf {
        self.tally_dir.join("switch").join(self.supervisor.to_string())
    }
    pub(crate) fn typed(&self) -> Vec<String> {
        self.lines("line ")
    }
    pub(crate) fn served(&self) -> Vec<String> {
        self.log().lines().filter(|l| l.contains("->") && l.contains(" reason=") && !l.contains("wait=identity")).map(String::from).collect()
    }
}

pub(crate) struct Launch<'a> {
    pub(crate) name: &'a str,
    /// What follows `tally`.
    pub(crate) command: String,
    pub(crate) extra: Vec<(&'static str, String)>,
    /// Files a case needs on the machine before the window starts.
    pub(crate) seed: &'a dyn Fn(&Rig),
    pub(crate) settle: u64,
}

/// One window on A under the control stand-in. The window's own conversation is `w.own` once it said it.
pub(crate) fn open(tally: &str, l: Launch, out: &mut Outcome) -> Option<Window> {
    let r = match Rig::new(tally, l.name) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return None;
        }
    };
    (l.seed)(&r);
    let events = r.root.join("events.log");
    let mut extra = vec![("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_MANAGED_SETTINGS", r.root.join("managed-settings.json").display().to_string()), ("FAKE_CTL", "1".into()), ("FAKE_CTL_A", r.a.display().to_string()), ("FAKE_SESSIONSTART", "1".into())];
    // `GATE`: the supervisor waits before it attaches the child until `$FAKE_READY/attach-gate` exists (Debug builds).
    if l.extra.iter().any(|(k, _)| *k == "GATE") {
        extra.push(("TALLY_TEST_ATTACH_GATE", r.ready.join("attach-gate").display().to_string()));
    }
    extra.extend(l.extra.into_iter().filter(|(k, _)| *k != "GATE"));
    let env = env_for(&r.home, &r.bin, &r.tmp, &extra);
    let mut kid = [pty_run(&r.cwd, &env, &format!("{}/tally {}", r.bin.display(), l.command))];
    let supervisor = kid[0].pid;
    drain(&mut kid, Duration::from_secs(l.settle), |_, _| {});
    let mut w = Window { r, kid, supervisor, env, events, own: None };
    w.own = p(&w).sessions().first().map(|(i, path)| (i.clone(), PathBuf::from(path)));
    Some(w)
}

/// The two lines of a conversation the way Claude Code writes them: its own records, main chain.
pub(crate) fn conversation(cwd: &Path, id: &str) -> String {
    let line = |kind: &str, text: &str| format!("{{\"type\":\"{kind}\",\"cwd\":{},\"sessionId\":\"{id}\",\"isSidechain\":false,\"message\":{{\"role\":\"{kind}\",\"content\":\"{text}\"}}}}\n", serde_json::json!(cwd.to_string_lossy()));
    line("user", "hello") + &line("assistant", "hi")
}

pub(crate) fn write_conversation(project: &Path, cwd: &Path, id: &str) -> PathBuf {
    let _ = std::fs::create_dir_all(project);
    let path = project.join(format!("{id}.jsonl"));
    let _ = std::fs::write(&path, conversation(cwd, id));
    path
}

/// The input Claude Code gives a SessionStart hook.
pub(crate) fn hook_input(source: &str, id: &str, path: &Path, cwd: &Path) -> String {
    serde_json::json!({"session_id": id, "transcript_path": path.to_string_lossy(), "cwd": cwd.to_string_lossy(), "hook_event_name": "SessionStart", "source": source}).to_string()
}

/// Hands one input to the stand-in and waits until its hook has returned (the reporter answers only after
/// the supervisor's channel took or refused the report). Returns what the stand-in recorded, `none` when no
/// hook ran.
pub(crate) fn send(w: &mut Window, name: &str, suffix: &str, body: &str, out: &mut Outcome) -> Option<String> {
    let dir = w.r.ready.join("hookin");
    let _ = std::fs::create_dir_all(&dir);
    let file = format!("{name}{suffix}");
    let (tmp, target) = (dir.join(format!("{file}.tmp")), dir.join(format!("{file}.json")));
    if std::fs::write(&tmp, body).and_then(|()| std::fs::rename(&tmp, &target)).is_err() {
        out.failures.push(format!("could not hand {file} to the window"));
        return None;
    }
    let q = p(w);
    let key = file.clone();
    if !wait_until(&mut w.kid, 40, || q.rc(&key).is_some()) {
        out.failures.push(format!("the hook for {file} never returned: events={:?}", q.events()));
        return None;
    }
    q.rc(&key)
}

pub(crate) fn wait_log(w: &mut Window, secs: u64, needle: String) -> bool {
    let q = p(w);
    wait_until(&mut w.kid, secs, || q.log().contains(&needle))
}

/// `identity=bind evidence=session_start session=<id8> ` has been logged (`n` times at least).
pub(crate) fn wait_bound(w: &mut Window, id: &str, n: usize, out: &mut Outcome) -> bool {
    let q = p(w);
    let ok = wait_until(&mut w.kid, 60, || q.bound(id) >= n);
    if !ok {
        out.failures.push(format!("the supervisor never bound {id}: log={:?} events={:?}", q.log().lines().rev().take(4).collect::<Vec<_>>(), q.lines("hook-ctl")));
    }
    ok
}

/// `wait_bound`, and then the record other readers see names it too: the supervisor writes the log line first
/// and publishes right after, so a reader of the record must not take the line as the record.
pub(crate) fn wait_published(w: &mut Window, id: &str, n: usize, out: &mut Outcome) -> bool {
    if !wait_bound(w, id, n, out) {
        return false;
    }
    let q = p(w);
    let ok = wait_until(&mut w.kid, 60, || q.current()["id"] == id);
    if !ok {
        out.failures.push(format!("{id} was bound and never published: current={}", q.current()));
    }
    ok
}

/// Asks for the move the way a shell in the window's folder does.
pub(crate) fn ask(w: &Window, args: &[&str], out: &mut Outcome) {
    match w.r.tally(&w.env, args) {
        Ok(o) if o.status.success() => out.notes.push(format!("tally {}: ok", args.join(" "))),
        Ok(o) => out.failures.push(format!("tally {} rc={:?}: {}", args.join(" "), o.status.code(), String::from_utf8_lossy(&o.stderr))),
        Err(e) => out.failures.push(format!("tally {} did not run: {e}", args.join(" "))),
    }
}

pub(crate) fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only asks whether the process exists.
    unsafe { libc::kill(pid, 0) == 0 }
}

/// What a waiting window must still have (plan 6.5).
pub(crate) struct Zero<'a> {
    /// Ids the window must never publish nor carry anywhere.
    pub(crate) forbid: &'a [String],
    /// The request is still there.
    pub(crate) request: bool,
}

/// W: the supervisor met the stimulus, refused for lack of a verified conversation, asked again twice more,
/// and in all that time did nothing (plan 6.5): the child lives, nothing else started, nothing served,
/// pinned, copied or typed, and no id it must not name is published.
pub(crate) fn assert_waiting(w: &mut Window, out: &mut Outcome, reason: &str, z: &Zero) {
    if !w.await_held(out, reason) {
        return;
    }
    let q = p(w);
    let a = w.a_pid();
    if a.is_none_or(|pid| !alive(pid)) || !alive(w.supervisor) {
        out.failures.push(format!("the child or the supervisor was stopped: a={a:?}"));
    }
    if q.starts().len() != 1 {
        out.failures.push(format!("a second child was started: {:?}", q.starts()));
    }
    if z.request != q.request().exists() {
        out.failures.push(format!("the request {} (want it {})", if q.request().exists() { "is there" } else { "is gone" }, if z.request { "kept" } else { "gone" }));
    }
    if !q.served().is_empty() || !q.pins().is_empty() || !q.typed().is_empty() {
        out.failures.push(format!("served={:?} pins={:?} typed={:?}", q.served(), q.pins(), q.typed()));
    }
    let copied = files_under(&q.home.join(".claude-B/projects"));
    if !copied.is_empty() {
        out.failures.push(format!("a transcript was copied into B: {copied:?}"));
    }
    let shown = serde_json::to_string(&q.current()).unwrap_or_default();
    let named = files_under(&q.tally_dir).into_iter().filter(|f| f.extension().is_none_or(|e| e != "jsonl" && e != "transcript") && !f.ends_with("events.log")).filter(|f| z.forbid.iter().any(|i| read(f).lines().any(|l| !l.contains(" model-gap=") && l.contains(i.as_str()))));
    if let Some(f) = named.into_iter().next() {
        out.failures.push(format!("a conversation the window may not be in was published or recorded in {}: current={shown}", f.display()));
    }
}

/// What S(X) needs besides the move itself.
pub(crate) struct Moved {
    /// Conversation pin files after the move.
    pub(crate) pins: usize,
    /// Lines typed into the children, all together.
    pub(crate) typed: usize,
    /// Bind lines for the old child and the new one, in all.
    pub(crate) binds: usize,
    pub(crate) request: bool,
}

/// S(X) after the stimulus: A's conversation is `x`; B starts once with `--resume x`, carries its history,
/// reports and is bound as a new generation, the request is spent once, and nothing is typed beyond `m.typed`.
pub(crate) fn assert_moved(w: &mut Window, out: &mut Outcome, x: &str, m: &Moved) {
    let q = p(w);
    let resumed = |q: &P| q.on_b().iter().filter(|l| l.contains(&format!("resume={x} "))).count();
    if !wait_until(&mut w.kid, 90, || resumed(&q) >= 1) {
        out.failures.push(format!("B never started with --resume {x}: starts={:?} log={:?}", q.starts(), q.log().lines().rev().take(4).collect::<Vec<_>>()));
        return;
    }
    wait_until(&mut w.kid, 40, || q.binds().len() >= m.binds);
    drain(&mut w.kid, Duration::from_secs(4), |_, _| {});
    let b = q.on_b();
    if b.len() != 1 || !b[0].contains(&format!("\"--resume\",\"{x}\"")) {
        out.failures.push(format!("B must start exactly once with --resume {x} in its arguments: {b:?}"));
    }
    for l in q.starts() {
        if l.matches("claude-session-hook").count() != 1 {
            out.failures.push(format!("the hook must be in each child's arguments exactly once: {l}"));
        }
    }
    if !m.request && q.request().exists() {
        out.failures.push("the request that was served is still there".into());
    }
    let history = files_under(&q.project(".claude-B")).into_iter().any(|f| f.file_stem().is_some_and(|s| *s == *x) || read(&f).contains(&format!("\"forkedFrom\":{{\"sessionId\":\"{x}\"")));
    if !history {
        out.failures.push(format!("B holds no history of {x}: {:?}", files_under(&q.project(".claude-B"))));
    }
    let (binds, sessions) = (q.binds(), q.sessions());
    let b_pid = b.first().and_then(|l| l.split("pid=").nth(1)).and_then(|s| s.split(' ').next()).and_then(|s| s.parse::<u64>().ok());
    let b_id = sessions.last().map(|(i, _)| i.clone()).unwrap_or_default();
    let cur = q.current();
    if binds.len() != m.binds || cur["state"] != "verified" || cur["id"] != b_id.as_str() || b_pid.is_none() || cur["child_pid"].as_u64() != b_pid {
        out.failures.push(format!("B must be bound as a new generation ({} binds, its own report published): binds={binds:?} current={cur} b_pid={b_pid:?} b_id={b_id}", m.binds));
    }
    if q.pins().len() != m.pins {
        out.failures.push(format!("{} conversation pin file(s), want {}", q.pins().len(), m.pins));
    }
    if q.typed().len() != m.typed {
        out.failures.push(format!("typed lines {:?}, want {}", q.typed(), m.typed));
    }
}
