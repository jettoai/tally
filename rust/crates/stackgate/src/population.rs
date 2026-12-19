//! `population REPO_ROOT`: reconcile TARGETS and EXCLUDED with the sleeping/polling loops found in TallyCLI/.
use std::collections::BTreeSet;
use std::io::Write;
use std::process::Command;

/// (symbol key, source file, why). key = the demangled name up to its first "(" ("X #1 () in Y" for a nested
/// function), "specialized " ignored. Every key must resolve to at least one symbol; the file is for the census.
pub const TARGETS: &[(&str, &str, &str)] = &[
    ("runSupervised", "TallyCLI/SupervisorChild.swift", "the Claude session's whole life, outer relaunch loop included (the loop is SupervisorSession.run, inlined into this symbol)"),
    ("SupervisorSession.init", "TallyCLI/Supervisor.swift", "the session setup, once inside runSupervised (before the split that symbol held 36 loop heads, now 5); it runs under the resident loop"),
    ("SupervisorSession.startChild", "TallyCLI/SupervisorChild.swift", "the start of each child pass, called again for every relaunch of the session"),
    ("SupervisorSession.performHandoff", "TallyCLI/SupervisorHandoff.swift", "the account move, called from the resident loop on every handoff"),
    ("pumpClaudeSupervisor", "TallyCLI/SupervisorPump.swift", "the Claude poll loop, every 2 s for the life of the child"),
    ("runCodexSupervised", "TallyCLI/CodexSupervisor.swift", "the Codex session's whole life"),
    ("pumpCodexSupervisor", "TallyCLI/CodexSupervisorPump.swift", "the Codex poll loop, 4-50 passes a second"),
    ("CodexInputRelay.pump", "TallyCLI/CodexInputRelay.swift", "called on every Codex pump pass"),
    ("idleSleepWaitForEnter", "TallyCLI/SupervisorIdleSleep.swift", "after the child ends, waits for Enter for hours"),
    ("followSessionWaitEvents", "TallyCLI/EventsFollow.swift", "`tally session wait --follow` stays up"),
    ("pump #1 () in followSessionWaitEvents", "TallyCLI/EventsFollow.swift", "its per-wake pump (part of the row above)"),
    ("deliverPendingEvents", "TallyCLI/EventDelivery.swift", "the event deliverer process the supervisors spawn"),
];

macro_rules! one_shot {
    ($($more:literal)?) => {
        concat!("single command: runs to completion or a deadline, then the process exits" $(, $more)?)
    };
}

/// Files the census finds that are not resident loops, one line of reason each. A new file in the census
/// must be put in TARGETS or here, with a reason: that is the gate's reconciliation.
pub const EXCLUDED: &[(&str, &str)] = &[
    ("TallyCLI/AgentRoster.swift", "bounded lock retry (agentRosterLockPause), not a loop that outlives a call"),
    ("TallyCLI/ChromeRun.swift", one_shot!("; the `while true` is a pipe reader that ends at EOF")),
    ("TallyCLI/ClaudeNativeMessage.swift", "one poll(2) with a timeout inside a single request"),
    ("TallyCLI/CodexHandoffCommand.swift", one_shot!()),
    ("TallyCLI/CodexInterruptServe.swift", "serves one claimed interrupt request per call: the `while true` fills one fact per pass \
        (Rust interrupt_gate asks for each of at most 11 facts once), then the call returns or tries one Esc write"),
    ("TallyCLI/CodexReceipt.swift", one_shot!(" (the receipt wait inside one `tally message`, to a deadline)")),
    ("TallyCLI/CodexSessionHook.swift", "hook command: a bounded wait, then exit"),
    ("TallyCLI/CodexSessionInput.swift", "injected typing delays inside one send"),
    ("TallyCLI/CodexStartupChoiceCommand.swift", one_shot!()),
    ("TallyCLI/CodexSubmitWrites.swift", "one poll(POLLOUT) bounded by the permit's deadline inside a single write (waitWritable); \
        the write loop is Rust's WritePermit::write and the settle loop stays in CodexInputRelay.submit"),
    ("TallyCLI/CodexUpdatePreflight.swift", "bounded preflight waits (deadline), then the launch continues"),
    ("TallyCLI/ConversationPin.swift", "test seam only (TALLY_TEST_PIN_BARRIER): a bounded wait, at most 300 x 100 ms, inert in normal runs"),
    ("TallyCLI/AccountRevocation.swift", "pre-exec revocation re-read: a bounded wait, at most 3 x 40 ms, before the child is launched, not a supervising loop"),
    ("TallyCLI/ForensicsCommand.swift", one_shot!(" (pickup and answer deadlines)")),
    ("TallyCLI/HandoffKill.swift", "deadline-bounded waits for a child to die"),
    ("TallyCLI/IdleSleepEvidence.swift", "bounded backwards file scan (the window doubles up to a ceiling)"),
    ("TallyCLI/LaunchResume.swift", "bounded tail read (the window doubles up to a ceiling)"),
    ("TallyCLI/MCPServe.swift", "resident stdio MCP server per client; blocking line reads, NOT covered by the \
        first version of this gate (follow-up candidate, not part of the B-5936 eight)"),
    ("TallyCLI/MessageVerb.swift", "injected sleeper default (usleep) for the receipt wait inside one `tally message`"),
    ("TallyCLI/NativeMessage.swift", "injected sleeper default (usleep) for the receipt wait inside one `tally message`"),
    ("TallyCLI/NativePick.swift", "one poll(2) with a timeout inside a single pick"),
    ("TallyCLI/PreSpawnHook.swift", "bounded wait before the spawn"),
    ("TallyCLI/RedeemCommand.swift", one_shot!(" (deadline)")),
    ("TallyCLI/SessionInput.swift", "injected typing delay inside one send"),
    ("TallyCLI/SessionInterruptCommand.swift", one_shot!()),
    ("TallyCLI/SessionInterruptServe.swift", "serves one claimed interrupt request per call: the `while true` fills one fact per pass \
        (Rust interrupt_gate asks for each of at most 8 facts once), then the call returns or tries one Esc write"),
    ("TallyCLI/SessionModelPick.swift", one_shot!()),
    ("TallyCLI/SessionOwnerCopy.swift", "injected typing delay inside one send"),
    ("TallyCLI/SessionOwnerDialogDrive.swift", one_shot!()),
    ("TallyCLI/SessionSendTurnWait.swift", one_shot!(" (deadline)")),
    ("TallyCLI/SessionSendWait.swift", one_shot!(" (deadline)")),
    ("TallyCLI/SupervisorIdentity.swift", "test seam only (TALLY_TEST_ATTACH_GATE, #if DEBUG): a bounded wait, at most 400 x 50 ms, absent from release builds"),
    ("TallyCLI/TerminalHandover.swift", "injected sleeper inside one handover"),
    ("TallyCLI/UpdateCommand.swift", one_shot!()),
    ("TallyCLI/WorktreeKill.swift", one_shot!()),
    ("TallyCLI/WorktreeMenu.swift", "interactive menu: one key read per pass, ends on Enter or Esc"),
    ("TallyCLI/WorktreeTeardown.swift", one_shot!("; the `while true` asks Rust's next_removal_step for the next fact, \
        each pass either moves the stage on or returns, and a step it does not know is a refusal")),
];

const CENSUS_PATTERN: &str = r"usleep\(|nanosleep\(|Thread\.sleep|poll\(&|\bpoll\(\[|while true|while child\.isRunning";

/// Files with a hit in `git grep -n` output (`file:line:text`). Comment-only lines are not loops, judged as
/// the original did: on the text after the first ":" inside the line's own text, when it has one.
pub fn census_files(grep_stdout: &str) -> Result<BTreeSet<String>, String> {
    let mut files = BTreeSet::new();
    for line in grep_stdout.lines() {
        let mut p = line.splitn(3, ':');
        let (Some(file), Some(_), Some(text)) = (p.next(), p.next(), p.next()) else {
            return Err(format!("stackgate: cannot read a git grep line: {line}"));
        };
        let judged = text.split_once(':').map_or(text, |(_, after)| after);
        if !judged.trim_start().starts_with("//") {
            files.insert(file.to_string());
        }
    }
    Ok(files)
}

/// UNACCOUNTED, STALE and MISSING problem lines, in that order, each sorted.
pub fn reconcile(files: &BTreeSet<String>, exists: impl Fn(&str) -> bool) -> Vec<String> {
    let targets: BTreeSet<&str> = TARGETS.iter().map(|t| t.1).collect();
    let excluded: BTreeSet<&str> = EXCLUDED.iter().map(|e| e.0).collect();
    let mut problems = Vec::new();
    for f in files.iter().filter(|f| !targets.contains(f.as_str()) && !excluded.contains(f.as_str())) {
        problems.push(format!("UNACCOUNTED {f}: loops/sleeps found, in neither TARGETS nor EXCLUDED"));
    }
    for f in excluded.iter().filter(|f| !files.contains(**f)) {
        problems.push(format!("STALE {f}: in EXCLUDED but the census no longer finds it"));
    }
    for f in targets.iter().filter(|f| !exists(f)) {
        problems.push(format!("MISSING {f}: a TARGETS source file does not exist"));
    }
    problems
}

/// Ok(number of problems), Err when the census itself could not run.
pub fn population(root: &str, out: &mut impl Write) -> Result<usize, String> {
    let r = Command::new("git")
        .args(["-C", root, "grep", "-nE", CENSUS_PATTERN, "--", "TallyCLI/*.swift"])
        .output()
        .map_err(|e| format!("stackgate: cannot start git: {e}"))?;
    // rc 1 is "no hit"; the reconciliation below then reports every EXCLUDED row as STALE.
    if !matches!(r.status.code(), Some(0 | 1)) {
        return Err(format!("stackgate: git grep failed ({}): {}", r.status, String::from_utf8_lossy(&r.stderr).trim()));
    }
    let files = census_files(&String::from_utf8_lossy(&r.stdout))?;
    let problems = reconcile(&files, |f| std::path::Path::new(root).join(f).exists());
    let targets: BTreeSet<&str> = TARGETS.iter().map(|t| t.1).collect();
    let w = |e: std::io::Error| format!("stackgate: cannot write the report: {e}");
    writeln!(out, "stackgate population: census {} files, {} target files, {} excluded with a reason", files.len(), targets.len(), EXCLUDED.len())
        .map_err(w)?;
    for p in &problems {
        writeln!(out, "RED  {p}").map_err(w)?;
    }
    writeln!(out, "stackgate population: {}", if problems.is_empty() { "GREEN" } else { "RED" }).map_err(w)?;
    Ok(problems.len())
}
