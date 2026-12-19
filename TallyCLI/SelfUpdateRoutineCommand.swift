import Foundation

// `tally session self-update on|off|status`: the switch for the routine self-update
// (SelfUpdateRoutine.swift). It is its own verb on purpose and not an option of `tally update`,
// which starts an update when it is asked for help.

let sessionSelfUpdateUsage = """
ty session self-update on|off|status [--shadow|--no-shadow] [--include-pm|--exclude-pm]
The alias tally session self-update accepts the same options.

Updating Tally leaves running agents and their background jobs in place by default.
Compatible supervisors adopt the new build in place, keeping the same agent and terminal.
Older windows need one normal restart to gain this capability. Use off to pause automatic
supervisor updates. The idle-restart flags apply only to legacy supervisors.
For those windows, --shadow previews restarts and --no-shadow can interrupt background jobs.
If a package manager replaces Codex itself, Tally may separately reopen an idle
Codex window to restore command execution.
Settings are stored in ~/.tally/self-update.json. Status shows the latest decisions.

Exit codes: 0 done; 1 the settings file could not be written; 2 usage.
"""

/// The last `self-update-routine=` line each supervisor wrote, from the tail of `log`.
func selfUpdateRoutineLastLines(log: URL = handoffLog, tailBytes: Int = 1 << 20) -> [String] {
    guard let handle = try? FileHandle(forReadingFrom: log) else { return [] }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0)
    let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
    var lastByPID: [String: String] = [:]
    for line in text.split(separator: "\n") where line.contains(" self-update-routine=") {
        guard let pid = line.split(separator: " ").first(where: { $0.hasPrefix("pid=") }) else { continue }
        lastByPID[String(pid)] = String(line)
    }
    return lastByPID.values.sorted()
}

func runSessionSelfUpdate(args: [String], file: URL = selfUpdateSettingsFile, log: URL = handoffLog) -> Int32 {
    guard let verb = args.first, ["on", "off", "status"].contains(verb) else { warn(sessionSelfUpdateUsage); return 2 }
    var writes: [(String, Bool)] = verb == "status" ? [] : [("routine", verb == "on")]
    for flag in args.dropFirst() {
        switch flag {
        case "--shadow": writes.append(("shadow", true))
        case "--no-shadow": writes.append(("shadow", false))
        case "--include-pm": writes.append(("excludePM", false))
        case "--exclude-pm": writes.append(("excludePM", true))
        default: warn(sessionSelfUpdateUsage); return 2
        }
    }
    if verb == "status", !args.dropFirst().isEmpty { warn(sessionSelfUpdateUsage); return 2 }
    if !writes.isEmpty && !writeSelfUpdateRoutineSettings(writes, file: file) {
        warn("could not write \(file.path)")
        return 1
    }
    let settings = readSelfUpdateRoutineSettings(file: file)
    print("routine=\(settings.routine ? "on" : "off") shadow=\(settings.shadow ? "on" : "off") "
          + "excludePM=\(settings.excludePM ? "on" : "off")")
    if verb == "status" {
        print(settings.routine ? "Live supervisor updates enabled" : "Live supervisor updates paused")
        if settings.allowsRestart { print("Legacy windows: idle restarts enabled") }
        if let installed = supervisorBuildVersion() {
            print(supervisorUpgradeSummary(liveSessionStates(), installed: installed))
        }
        let lines = selfUpdateRoutineLastLines(log: log)
        print(lines.isEmpty ? "no window has written a self-update-routine line yet" : lines.joined(separator: "\n"))
    }
    return 0
}

/// Use the running supervisor's own publication. A child environment stamp
/// can legitimately be older after an in-place upgrade.
func supervisorUpgradeSummary(_ sessions: [LiveSessionState], installed: String) -> String {
    var current = 0, legacy = 0, pending = 0, unknown = 0
    for session in sessions {
        guard let record = session.record, let version = record.supervisorVersion else {
            unknown += 1
            continue
        }
        if version == installed { current += 1 }
        else if record.liveUpgradeProtocol == nil { legacy += 1 }
        else { pending += 1 }
    }
    return "Supervisors on \(installed): \(current)/\(sessions.count), pending: \(pending), "
        + "legacy (next normal restart): \(legacy), unknown: \(unknown)"
}
