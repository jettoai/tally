import Foundation

// `tally session self-update on|off|status`: the switch for the routine self-update
// (SelfUpdateRoutine.swift). It is its own verb on purpose and not an option of `tally update`,
// which starts an update when it is asked for help.

let sessionSelfUpdateUsage = """
ty session self-update on|off|status [--shadow|--no-shadow] [--include-pm|--exclude-pm]
The alias tally session self-update accepts the same options.

Updating Tally leaves running agents and their background jobs in place by default.
New windows use the installed build. Existing windows can adopt it on a later restart.
Use on --shadow to preview idle restarts, or off to disable them. Only on --no-shadow
opts into restarting agents after idle checks. Restarting can interrupt background jobs.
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
        print(settings.allowsRestart ? "Updates: idle restarts enabled" : "Updates: keep running sessions")
        let lines = selfUpdateRoutineLastLines(log: log)
        print(lines.isEmpty ? "no window has written a self-update-routine line yet" : lines.joined(separator: "\n"))
    }
    return 0
}
