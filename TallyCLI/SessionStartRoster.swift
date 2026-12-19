import Foundation

// The window list SessionStart adds to a new window's opening context (InboxCommand.swift). The text is
// rendered by the Rust crate's `render_hook`; which row is "you" is that crate's too (agent-census
// `direct`). This file hands over the pids and drops a hook that belongs to another provider.

func sessionStartRoster(provider: String, sessions: [StatusReport.Session] = sessionReadings().sessions,
                        marker: String? = liveSessionMarker(), dir: URL = supervisorStateDir,
                        refusal: (String) -> String? = { codexListRefusal(pid: $0, dir: supervisorStateDir) },
                        caller: pid_t = getpid()) -> String? {
    let me = markedWindow(sessions, marker: marker)
    // A `codex exec` run inside a Claude window inherits that window's marker but is not that window.
    if let me, me.provider != provider { return nil }
    return sessionListRender(rows: sessionListRows(sessions, dir: dir, refusal: refusal),
                             selfSupervisorPid: sessionSelf(me, caller: caller, provider: provider),
                             stateDir: dir.path, format: .hook, census: nil)
}
