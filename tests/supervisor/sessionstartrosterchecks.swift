import Foundation

// The window list SessionStart injects (SessionStartRoster.swift): which window the hook speaks for.
// The text itself and the "which row is you" decision are the Rust crate's, reached over the real
// process table: the direct window's child is this process's real parent, its supervisor the grandparent.

func runSessionStartRosterChecks() {
    let child = getppid()
    let supervisor = processIdentity(child)?.parent ?? 1
    func window(_ provider: String, address: String, pid: Int, supervisorPid: Int) -> StatusReport.Session {
        StatusReport.Session(pid: pid, supervisorPid: supervisorPid, directory: "/x/crm", state: "idle",
                             provider: provider, address: address, sendCapabilities: ["type"])
    }
    func roster(_ provider: String, _ marker: String?, caller: pid_t = getpid(), real: String = "codex") -> String? {
        let other = real == "codex" ? "claude" : "codex"
        let sessions = [window(real, address: real == "codex" ? "te" : "td", pid: Int(child), supervisorPid: Int(supervisor)),
                        window(other, address: other == "codex" ? "te" : "td", pid: 21, supervisorPid: 20)]
        return sessionStartRoster(provider: provider, sessions: sessions, marker: marker,
                                  dir: URL(fileURLWithPath: "/nonexistent-tally-state"), refusal: { _ in nil }, caller: caller)
    }
    let direct = roster("codex", String(supervisor))
    check("roster: a hook running directly under the window's own agent names that window and lists the other",
          direct?.hasPrefix("Tally windows on this machine (you are crm/codex, address te).") == true
              && direct?.contains("- crm/claude (td) idle:") == true)
    let claude = roster("claude", String(supervisor), real: "claude")
    check("roster: a Claude hook directly under the Claude window names that window",
          claude?.hasPrefix("Tally windows on this machine (you are crm/claude, address td).") == true)
    check("roster: a hook of another provider than the marker's window is not that window's",
          roster("claude", String(supervisor)) == nil)
    let nested = roster("codex", String(supervisor), caller: supervisor)
    check("roster: a process that does not descend from the window's agent shares the marker but is not you",
          nested?.hasPrefix("This window is not supervised by Tally and cannot be addressed.") == true
              && nested?.contains("- crm/codex (te)") == true)
    check("roster: no marker is an unsupervised window",
          roster("claude", nil)?.hasPrefix("This window is not supervised by Tally and cannot be addressed.") == true)
    check("roster: a marker that matches no window is unsupervised, not silent",
          roster("claude", "99")?.hasPrefix("This window is not supervised by Tally") == true)
}
