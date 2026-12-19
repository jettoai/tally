//! `tally-ptycheck handoff-exit <tally binary> [case|all]`: a named move whose resumed child ends
//! at once (jettoai/tally#29), end to end and offline.
//! The real `tally claude --new` supervises a fake `claude` on account A (isolated HOME, snapshot
//! with A and B). `tally account .claude-B` moves the conversation; the fake, started with
//! `--resume`, then exits 17, exits 0, or dies by SIGKILL inside the alternate screen
//! (`FAKE_RESUME_EXIT`). The expected outcome is taken from the issue and the brief, not from the
//! code under test: the pane says so with the exit code or signal, `handoff.log` gets one
//! `handoff-resume-exit` line, `session.ended` and the supervisor's own exit code are what they were, B was started once, and the one command the pane prints reopens the same conversation on B.

use crate::capresume::{iso_s, newest_transcript, read};
use crate::{drain, Child};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Case {
    Exit17,
    Exit0,
    Kill9,
    /// The supervisor is killed between "the pin is kept" and "the request is consumed".
    Barrier,
    /// The pin cannot be written: the move must not happen.
    WriteFails,
    /// Naming the account the conversation is already on is a pin as well.
    Already,
    /// The project pins A, the conversation was moved to B: a default resume (no `--resume`) lands on B.
    StartMode,
    /// `tally account --auto`, a successful `--handoff` and a cap move each end the conversation's pin.
    Auto,
    Handoff,
    Cap,
    /// The window is two minutes (package B): a child ending at 42 s, at 120 s, past it, with an unknown wait status.
    Late,
    Edge120,
    Edge121,
    Unreaped,
    /// A deliberate stop says nothing; a spawn that fails says so.
    Term,
    SpawnFail,
    /// The move folds a self-update in; the image that continues it reports the resumed child's end.
    SelfUpdate,
    /// The audit log cannot be written: the pane still says it, and the exit status is the child's.
    LogFails,
    /// The printed command, run: supervised on B with the pin, and refused for each way it could be wrong.
    Retry,
    /// The Codex image a move execs into: exit 17, SIGKILL, a token for another folder, a child past the window.
    CodexExit,
    CodexKill,
    CodexMismatch,
    CodexLate,
    /// Resumed again after the directory's pointer was overwritten and B became the roomiest: the first child is on A, where it last ran.
    ResumeLastRan,
    /// Continued with nothing pickable: the pin's account must not be claimed on a bare launch.
    BarePin,
    /// Window A was asked to move the conversation (and to change its model) and is gone before it read it: window B resumes it on that account.
    OrphanSwitch,
    OrphanBoth,
    /// `TALLY_STRICT_ACCOUNT` names the account: a dead window's switch request is left where it is, not taken.
    OrphanStrict,
    /// The request is older than the conversation's latest child: it is not applied.
    OrphanSuperseded,
    /// `TALLY_STRICT_ACCOUNT` names the account: the last-ran record of the conversation does not outrank it.
    StrictLastRan,
    /// `TALLY_STRICT_ACCOUNT` names the account: the conversation's own pin (moved to B by hand) does not outrank it.
    StrictPin,
    /// jettoai/tally#30: moved while the `--resume` menu is open (no id, no stray word), and after picking one (that id).
    ResumePicker,
    /// A sibling window creates a newer file in the folder and nothing reports: no file time names a conversation, so nothing is pinned, shared, resumed, typed or published.
    SiblingFile,
    /// c11 waiting cases (handoffunknown.rs): no trusted identity, so nothing ends the child.
    UnknownSwitch,
    UnknownHandoff,
    UnknownCap,
    UnknownNoFile,
    SiblingOnly,
    UnknownLateReport,
    UnknownPanel,
    UnknownLateRequest,
    UnknownSuperseded,
    UnknownCapRecovered,
    PickerChosenSilent,
    /// A window cleared (old file quiet, new file working) and nothing reports: a switch still waits, and the old id is never resumed.
    UnknownClear,
    /// The one operation that asks for an empty window (`tally session clear` on a nearly dry account) may open one: nothing copied, nothing pinned.
    ExplicitFresh,
    /// `claude --resume daily` (a NAME, not an id): the file is `<uuid>.jsonl`, so a request naming that uuid is what binds it. The guess lands on it, on a newer sibling instead, or on nothing yet.
    NamedGuess,
    NamedSibling,
    NamedLate,
    HookBind,
    HookHold,
    HookClear,
}

pub const ALL: [Case; 52] = [
    Case::Exit17, Case::Exit0, Case::Kill9, Case::Barrier, Case::WriteFails, Case::Already, Case::StartMode, Case::Auto, Case::Handoff, Case::Cap,
    Case::Late, Case::Edge120, Case::Edge121, Case::Unreaped, Case::Term, Case::SpawnFail, Case::SelfUpdate, Case::LogFails, Case::Retry,
    Case::CodexExit, Case::CodexKill, Case::CodexMismatch, Case::CodexLate, Case::ResumeLastRan, Case::BarePin, Case::OrphanSwitch, Case::OrphanBoth, Case::OrphanSuperseded, Case::StrictLastRan, Case::OrphanStrict, Case::StrictPin, Case::ResumePicker, Case::SiblingFile, Case::UnknownSwitch, Case::UnknownHandoff, Case::UnknownCap, Case::UnknownNoFile, Case::SiblingOnly, Case::UnknownLateReport, Case::UnknownPanel, Case::UnknownLateRequest, Case::UnknownSuperseded, Case::UnknownCapRecovered, Case::PickerChosenSilent, Case::UnknownClear, Case::ExplicitFresh, Case::NamedGuess, Case::NamedSibling, Case::NamedLate, Case::HookBind, Case::HookClear, Case::HookHold,
];

pub fn parse(name: &str) -> Option<Case> {
    Some(match name {
        "exit17" => Case::Exit17,
        "exit0" => Case::Exit0,
        "kill9" => Case::Kill9,
        "barrier" => Case::Barrier,
        "writefails" => Case::WriteFails,
        "already" => Case::Already,
        "startmode" => Case::StartMode,
        "auto" => Case::Auto,
        "handoff" => Case::Handoff,
        "cap" => Case::Cap,
        "late" => Case::Late,
        "edge120" => Case::Edge120,
        "edge121" => Case::Edge121,
        "unreaped" => Case::Unreaped,
        "term" => Case::Term,
        "spawnfail" => Case::SpawnFail,
        "selfupdate" => Case::SelfUpdate,
        "logfails" => Case::LogFails,
        "retry" => Case::Retry,
        "codexexit" => Case::CodexExit,
        "codexkill" => Case::CodexKill,
        "codexmismatch" => Case::CodexMismatch,
        "codexlate" => Case::CodexLate,
        "resume-last-ran" => Case::ResumeLastRan,
        "bare-pin" => Case::BarePin,
        "orphan-switch" => Case::OrphanSwitch,
        "orphan-both" => Case::OrphanBoth,
        "orphan-strict" => Case::OrphanStrict,
        "orphan-superseded" => Case::OrphanSuperseded,
        "strict-last-ran" => Case::StrictLastRan,
        "strict-pin" => Case::StrictPin,
        "resume-picker" => Case::ResumePicker,
        "sibling-file" => Case::SiblingFile,
        "unknown-switch" => Case::UnknownSwitch,
        "unknown-handoff" => Case::UnknownHandoff,
        "unknown-cap" => Case::UnknownCap,
        "unknown-no-file" => Case::UnknownNoFile,
        "sibling-only" => Case::SiblingOnly,
        "unknown-late-report" => Case::UnknownLateReport,
        "unknown-panel" => Case::UnknownPanel,
        "unknown-late-request" => Case::UnknownLateRequest,
        "unknown-superseded" => Case::UnknownSuperseded,
        "unknown-cap-recovered" => Case::UnknownCapRecovered,
        "picker-chosen-silent" => Case::PickerChosenSilent,
        "unknown-clear" => Case::UnknownClear,
        "explicit-fresh" => Case::ExplicitFresh,
        "named-guess" => Case::NamedGuess,
        "named-sibling" => Case::NamedSibling,
        "named-late" => Case::NamedLate,
        "hook-bind" => Case::HookBind,
        "hook-clear" => Case::HookClear,
        "hook-hold" => Case::HookHold,
        _ => return None,
    })
}

pub struct Outcome {
    pub case: Case,
    pub failures: Vec<String>,
    pub notes: Vec<String>,
}

pub(crate) fn env_for(home: &Path, bin: &Path, tmp: &Path, extra: &[(&str, String)]) -> Vec<(String, String)> {
    let mut env = vec![
        ("HOME".to_string(), home.display().to_string()),
        ("CFFIXED_USER_HOME".into(), home.display().to_string()),
        ("PATH".into(), format!("{}:/usr/bin:/bin", bin.display())),
        ("TERM".into(), "xterm-256color".into()),
        ("LANG".into(), "en_US.UTF-8".into()),
        ("TMPDIR".into(), tmp.display().to_string()),
        ("TALLY_MCP_GRANT_SEEDING".into(), "0".into()),
    ];
    env.extend(extra.iter().map(|(k, v)| (k.to_string(), v.clone())));
    env
}

/// `sh -c "cd <cwd> && exec env -i <env> <command>"` on a pty of its own.
pub(crate) fn pty_run(cwd: &Path, env: &[(String, String)], command: &str) -> Child {
    let assignments: Vec<String> = env.iter().map(|(k, v)| format!("{k}={v}")).collect();
    Child::spawn(&["/bin/sh", "-c", &format!("cd {} && exec env -i {} {command}", cwd.display(), assignments.join(" "))])
}

/// One isolated machine: HOME, a project folder, accounts A (90% left) and B (60%), the real `tally`
/// and a fake `claude` on PATH.
pub(crate) struct Rig {
    pub(crate) root: std::path::PathBuf,
    pub(crate) home: std::path::PathBuf,
    pub(crate) cwd: std::path::PathBuf,
    pub(crate) bin: std::path::PathBuf,
    pub(crate) tmp: std::path::PathBuf,
    pub(crate) ready: std::path::PathBuf,
    pub(crate) tally_dir: std::path::PathBuf,
    pub(crate) a: std::path::PathBuf,
}

impl Rig {
    pub(crate) fn new(tally: &str, name: &str) -> Result<Rig, String> {
        let fake = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("tally-fakeclaude")));
        let Some(fake) = fake.filter(|p| p.exists()) else { return Err("tally-fakeclaude is not built next to tally-ptycheck".into()) };
        let root = std::fs::canonicalize(std::env::temp_dir()).unwrap_or_default().join(format!("tally-handoffexit-{}-{name}", std::process::id()));
        let (home, cwd, bin, tmp, ready) = ["home", "cwd", "bin", "tmp", "ready"].map(|d| root.join(d)).into();
        for d in [&home, &cwd, &bin, &tmp, &ready] {
            let _ = std::fs::create_dir_all(d);
        }
        let _ = std::fs::copy(tally, bin.join("tally"));
        let _ = std::fs::copy(&fake, bin.join("claude"));
        let (a, b) = (home.join(".claude-A"), home.join(".claude-B"));
        for (dir, mail) in [(&a, "a@example.test"), (&b, "b@example.test")] {
            let _ = std::fs::create_dir_all(dir);
            let _ = std::fs::write(dir.join(".claude.json"), format!("{{\"oauthAccount\":{{\"emailAddress\":\"{mail}\"}}}}"));
        }
        let tally_dir = home.join(".tally");
        let _ = std::fs::create_dir_all(&tally_dir);
        let rig = Rig { root, home, cwd, bin, tmp, ready, tally_dir, a };
        rig.snapshot(90, 60);
        Ok(rig)
    }

    /// The fleet as the snapshot says it: A and B with this much of their windows left.
    pub(crate) fn snapshot(&self, a_left: u32, b_left: u32) {
        self.snapshot_with(a_left, b_left, false);
    }

    /// The same fleet, with B signed out (no launch home) when asked.
    pub(crate) fn snapshot_with(&self, a_left: u32, b_left: u32, b_signed_out: bool) {
        let account = |id: &str, dir: Option<&Path>, left: u32| {
            let home = dir.map(|d| format!("\"launchHome\":\"{}\",", d.display())).unwrap_or_default();
            format!(
                "{{\"id\":\"{id}\",\"provider\":\"claude\",\"label\":\"Claude {id}\",{home}\"sessionRemaining\":{left},\"weeklyRemaining\":{left},\"modelRemaining\":{left},\"sessionResetsAt\":\"{}\",\"weeklyResetsAt\":\"{}\",\"isStale\":false,\"refreshedAt\":\"{}\"}}",
                iso_s(3 * 3600), iso_s(90 * 3600), iso_s(0)
            )
        };
        let b_home = self.home.join(".claude-B");
        let _ = std::fs::write(
            self.tally_dir.join("snapshot.json"),
            format!("{{\"version\":2,\"generatedAt\":\"{}\",\"accounts\":[{},{}]}}", iso_s(0), account("A", Some(&self.a), a_left), account("B", (!b_signed_out).then_some(b_home.as_path()), b_left)),
        );
    }

    /// `tally <args>` run once to completion in the project folder, with exactly `env`.
    pub(crate) fn tally(&self, env: &[(String, String)], args: &[&str]) -> std::io::Result<std::process::Output> {
        Command::new(self.bin.join("tally")).args(args).current_dir(&self.cwd).env_clear().envs(env.iter().map(|(k, v)| (k.as_str(), v.as_str()))).stdin(Stdio::null()).output()
    }

    /// Kill the fake children still running from this rig.
    fn kill_fakes(&self) {
        for e in std::fs::read_dir(&self.ready).into_iter().flatten().flatten() {
            let pid = e.file_name().to_string_lossy().trim_end_matches(".txt").to_string();
            let command = Command::new("/bin/ps").args(["-o", "command=", "-p", &pid]).output().map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
            if command.contains(self.root.to_str().unwrap()) {
                let _ = Command::new("/bin/kill").arg(&pid).status();
            }
        }
    }

    /// Kill the fake children still running from this rig and remove it.
    pub(crate) fn finish(self) {
        self.kill_fakes();
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// The exit code a shell would report for a raw wait status (128 + signal for a killed child).
pub(crate) fn rc_of(status: i32) -> i32 {
    if status & 0x7f == 0 { (status >> 8) & 0xff } else { 128 + (status & 0x7f) }
}

pub fn run(tally: &str, case: Case) -> Outcome {
    if matches!(case, Case::StartMode | Case::Auto | Case::Handoff | Case::Cap) {
        return crate::handoffpin::run_lifecycle(tally, case);
    }
    if case == Case::OrphanStrict {
        return crate::handofforphan::run_strict(tally, case);
    }
    if case == Case::OrphanSuperseded {
        return crate::handofforphan::run_superseded(tally, case);
    }
    if matches!(case, Case::OrphanSwitch | Case::OrphanBoth) {
        return crate::handofforphan::run(tally, case);
    }
    if matches!(case, Case::SiblingFile | Case::UnknownSwitch | Case::UnknownHandoff | Case::UnknownCap | Case::UnknownNoFile | Case::SiblingOnly | Case::UnknownLateReport | Case::UnknownPanel | Case::UnknownLateRequest | Case::UnknownSuperseded | Case::UnknownCapRecovered | Case::PickerChosenSilent | Case::UnknownClear | Case::ExplicitFresh) {
        return crate::handoffunknown::run(tally, case);
    }
    if matches!(case, Case::NamedGuess | Case::NamedSibling | Case::NamedLate) {
        return crate::handoffnamed::run(tally, case);
    }
    if matches!(case, Case::HookBind | Case::HookClear | Case::HookHold) {
        return crate::handoffhook::run(tally, case);
    }
    if case == Case::ResumePicker {
        return crate::handoffpicker::run(tally, case);
    }
    if case == Case::StrictLastRan {
        return crate::handofflastran::run_strict_last_ran(tally, case);
    }
    if case == Case::StrictPin {
        return crate::handofflastran::run_strict_pin(tally, case);
    }
    if case == Case::BarePin {
        return crate::handofflastran::run_bare_pin(tally, case);
    }
    if case == Case::ResumeLastRan {
        return crate::handofflastran::run(tally, case);
    }
    if matches!(case, Case::Barrier | Case::WriteFails | Case::Already) {
        return crate::handoffpin::run_pin(tally, case);
    }
    if !matches!(case, Case::Exit17 | Case::Exit0 | Case::Kill9) {
        return crate::handoffresume::run(tally, case);
    }
    let mut out = Outcome { case, failures: vec![], notes: vec![] };
    let name = format!("{case:?}").to_lowercase();
    let rig = match Rig::new(tally, &name) {
        Ok(r) => r,
        Err(e) => {
            out.failures.push(e);
            return out;
        }
    };
    let Rig { root, home, cwd, bin, tmp, ready, tally_dir, a } = &rig;
    let (events, events_again) = (root.join("events.log"), root.join("events-again.log"));
    let (mode, want_rc, want_said, want_log) = match case {
        Case::Exit17 => ("exit:17", 17, "exit code 17", " exit=17 "),
        Case::Exit0 => ("exit:0", 0, "exit code 0", " exit=0 "),
        Case::Kill9 => ("kill9", 137, "signal 9", " signal=9 "),
        _ => unreachable!("run_pin, run_lifecycle"),
    };
    let env = env_for(&home, &bin, &tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", ready.display().to_string()), ("FAKE_RESUME_EXIT", mode.into()), ("FAKE_STATUSLINE", "1".into())]);
    let mut kid = [pty_run(&cwd, &env, &format!("{}/tally claude --new", bin.display()))];
    let supervisor = kid[0].pid;

    // 1. the first child comes up on A and writes its transcript, and stays quiet long enough to be moved
    drain(&mut kid, Duration::from_secs(12), |_, _| {});
    let Some(transcript) = newest_transcript(&a) else {
        out.failures.push(format!("the first child never came up on A: events={:?} pane={:?}", read(&events), String::from_utf8_lossy(&kid[0].output)));
        return out;
    };
    let id = transcript.file_stem().unwrap().to_string_lossy().into_owned();
    if let Err(e) = crate::handoffexit::await_adopted(&mut kid, &rig, &id) {
        out.failures.push(e);
        rig.finish();
        return out;
    }

    // 2. the named move, from the same folder, through the command `/tally <account>` shares
    let moved = Command::new(bin.join("tally")).args(["account", ".claude-B"]).current_dir(&cwd).env_clear().envs(env.iter().map(|(k, v)| (k.as_str(), v.as_str()))).stdin(Stdio::null()).output();
    match moved {
        Ok(o) if o.status.success() => out.notes.push(format!("tally account: {}", String::from_utf8_lossy(&o.stdout).trim())),
        Ok(o) => out.failures.push(format!("tally account rc={:?}: {}", o.status.code(), String::from_utf8_lossy(&o.stderr))),
        Err(e) => out.failures.push(format!("tally account did not run: {e}")),
    }

    // 3. the resumed child ends; the supervisor leaves with the child's own code
    drain(&mut kid, Duration::from_secs(60), |_, _| {});
    if kid[0].open {
        out.failures.push("the supervisor never ended after the resumed child did".into());
        out.notes.push(format!("pane: {:?}", String::from_utf8_lossy(&kid[0].output)));
        return out;
    }
    let status = kid[0].wait();
    let pane = String::from_utf8_lossy(&kid[0].output).replace('\r', "");
    // the supervisor's rc and its session.ended event stay as they were
    let rc = rc_of(status);
    if rc != want_rc {
        out.failures.push(format!("supervisor rc {rc}, want {want_rc}"));
    }
    let ended = read(&tally_dir.join("events/spool.jsonl")).lines().filter(|l| l.contains("session.ended")).collect::<Vec<_>>().join("\n");
    let want_event = if case == Case::Kill9 { "\"childSignal\":9".to_string() } else { format!("\"childExitCode\":{want_rc}") };
    if !ended.contains(&want_event) {
        out.failures.push(format!("session.ended lacks {want_event}: {ended:?}"));
    }
    if std::fs::read_dir(tally_dir.join("supervisor-state")).map(|d| d.flatten().any(|e| { let n = e.file_name().to_string_lossy().into_owned(); n == supervisor.to_string() || n == format!("{supervisor}.state") })).unwrap_or(false) {
        out.failures.push("the supervisor's `<pid>` and `<pid>.state` files were not removed".into());
    }
    // B started once, with the full id
    let started_b = read(&events).lines().filter(|l| l.starts_with("start") && l.contains(".claude-B") && l.contains(&format!("resume={id}"))).count();
    if started_b != 1 {
        out.failures.push(format!("B started {started_b} times with --resume {id}, want 1: {:?}", read(&events)));
    }

    // 4. the pane says what happened, once, and the log has the one line
    let short = &id[..8];
    let said = pane.lines().filter(|l| l.contains("Claude Code exited") && l.contains(&format!("after resuming conversation {short} on Claude B ({want_said})."))).count();
    if said != 1 {
        out.failures.push(format!("the pane said it {said} times, want 1: {pane:?}"));
    }
    let log = read(&tally_dir.join("handoff.log"));
    let exits: Vec<&str> = log.lines().filter(|l| l.contains("handoff-resume-exit")).collect();
    if exits.len() != 1 || !exits[0].contains(want_log) || !exits[0].contains(&format!("session={short} pid={supervisor} ")) {
        out.failures.push(format!("handoff.log has {} handoff-resume-exit line(s), want 1 with{want_log}: {exits:?}", exits.len()));
    }
    let audit = read(&tally_dir.join("logs/handoff-resume-exit.log"));
    let audits: Vec<&str> = audit.lines().collect();
    if audits.len() != 1 || !audits[0].contains(want_log) || !audits[0].contains(&format!("provider=claude session={short} pid={supervisor} ")) || !audits[0].contains("from=A to=B ") || !audits[0].ends_with(" pin=saved") {
        out.failures.push(format!("logs/handoff-resume-exit.log has {} line(s), want 1 with{want_log}from=A to=B and pin=saved: {audits:?}", audits.len()));
    }
    if case == Case::Kill9 {
        // the alternate screen the dead child left is put away before the words
        let (screen, words) = (pane.rfind("\x1b[?1049l"), pane.find("Claude Code exited"));
        if screen.zip(words).is_none_or(|(s, w)| s > w) {
            out.failures.push("the alternate screen was not left before the notice".into());
        }
    }

    // 5. the printed command, run on its own, lands on B with the same full id
    let command = pane.lines().find(|l| l.starts_with("TALLY_STRICT_RESUME=1 ")).map(str::to_string);
    match command {
        None => out.failures.push("no reopen command in the pane".into()),
        Some(command) => {
            if !command.contains(&format!("--resume '{id}'")) || !command.contains("TALLY_STRICT_ACCOUNT='B'") || command.contains("--account") {
                out.failures.push(format!("the command names another account or conversation: {command}"));
            }
            let again_env = env_for(&home, &bin, &tmp, &[("FAKE_EVENTS", events_again.display().to_string()), ("FAKE_READY", ready.display().to_string()), ("FAKE_RESUME_EXIT", "exit:0".into())]);
            let mut again = [pty_run(&cwd, &again_env, &format!("/bin/sh -c '{}'", command.replace('\'', "'\\''")))];
            drain(&mut again, Duration::from_secs(40), |_, _| {});
            let landed = read(&events_again);
            if !landed.lines().any(|l| l.starts_with("start") && l.contains(".claude-B") && l.contains(&format!("resume={id}"))) {
                out.failures.push(format!("the command did not land on B with --resume {id}: events={landed:?} pane={:?}", String::from_utf8_lossy(&again[0].output)));
            }
        }
    }
    // 6. the move was by hand, so the conversation stays on B: opened again with the directory's
    // pointer aimed at an unrelated conversation (and A the roomier account), twice, it starts on B
    out.failures.extend(reopen_lands_on_b(&rig, &id));
    if !out.failures.is_empty() {
        out.notes.push(format!("pane: {pane:?}"));
        out.notes.push(format!("handoff.log: {:?}", log.lines().rev().take(4).collect::<Vec<_>>()));
    }
    rig.finish();
    out
}

pub(crate) const UNRELATED: &str = "0a1b2c3d-1111-4222-8333-444455556666";

/// Point every last-conversation record of the machine at an unrelated conversation; how many.
pub(crate) fn repoint_last_conversation(tally_dir: &Path) -> usize {
    std::fs::read_dir(tally_dir.join("last-conversation")).into_iter().flatten().flatten().filter(|e| std::fs::write(e.path(), format!("{UNRELATED}\n")).is_ok()).count()
}

/// `tally claude --resume <id>` typed again, twice, after the window is gone: both must start B with
/// the full id, whatever the directory's pointer says. The pin file is private.
pub(crate) fn reopen_lands_on_b(r: &Rig, id: &str) -> Vec<String> {
    let mut failures = vec![];
    if repoint_last_conversation(&r.tally_dir) == 0 {
        failures.push("no last-conversation record to point elsewhere: the check below would prove nothing".into());
    }
    for n in 1..=2 {
        let events = r.root.join(format!("events-reopen{n}.log"));
        let env = env_for(&r.home, &r.bin, &r.tmp, &[("FAKE_EVENTS", events.display().to_string()), ("FAKE_READY", r.ready.display().to_string()), ("FAKE_RESUME_EXIT", "exit:0".into())]);
        let mut again = [pty_run(&r.cwd, &env, &format!("{}/tally claude --resume {id}", r.bin.display()))];
        drain(&mut again, Duration::from_secs(40), |_, _| {});
        let landed = read(&events);
        let starts: Vec<&str> = landed.lines().filter(|l| l.starts_with("start")).collect();
        if starts.len() != 1 || !starts[0].contains(".claude-B") || !starts[0].contains(&format!("resume={id}")) {
            failures.push(format!("reopen {n} must start B once with --resume {id}: events={landed:?} pane={:?}", String::from_utf8_lossy(&again[0].output)));
        }
    }
    // the pin files only: a child that reports itself also files its "ran on" record in a folder there
    let pins: Vec<_> = std::fs::read_dir(r.tally_dir.join("conversation-pins")).into_iter().flatten().flatten().filter(|e| e.path().extension().is_some_and(|x| x == "json")).collect();
    let private = pins.iter().all(|e| std::os::unix::fs::PermissionsExt::mode(&e.metadata().unwrap().permissions()) & 0o777 == 0o600);
    if pins.len() != 1 || !private {
        failures.push(format!("want one private pin file, found {} (private: {private})", pins.len()));
    }
    failures
}

/// Poll `ok` once a second for `secs`, reading the pty meanwhile.
pub(crate) fn wait_until(kid: &mut [Child], secs: u64, mut ok: impl FnMut() -> bool) -> bool {
    for _ in 0..secs {
        if ok() {
            return true;
        }
        drain(kid, Duration::from_secs(1), |_, _| {});
        std::thread::sleep(Duration::from_millis(200));
    }
    ok()
}

/// The fake children still running from this rig, ended (their conversation is then free to resume).
pub(crate) fn end_fakes(r: &Rig) {
    r.kill_fakes();
    std::thread::sleep(Duration::from_secs(1));
}


/// Wait, on a condition and not a fixed sleep, until the supervisor holds `id` as the conversation of
/// this window's current child: its status line report was adopted (checked against the child's pid
/// and start time), which is what files the "this conversation ran on A" record. Nothing else names a
/// conversation a switch may carry (a file's time never does), so a case that moves a window it
/// expects to be carried waits here first.
pub(crate) fn await_adopted(kid: &mut [Child], r: &Rig, id: &str) -> Result<(), String> {
    let adopted = || crate::handofflastran::last_ran_files(r).iter().any(|f| f.contains(id));
    if wait_until(kid, 40, adopted) {
        return Ok(());
    }
    Err(format!("the supervisor never adopted {id} from the child's status line report: {:?}", read(&r.root.join("events.log"))))
}
