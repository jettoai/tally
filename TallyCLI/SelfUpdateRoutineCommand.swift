import Foundation

// `tally session self-update on|off|status`: the switch for the routine self-update
// (SelfUpdateRoutine.swift). It is its own verb on purpose and not an option of `tally update`,
// which starts an update when it is asked for help.

let sessionSelfUpdateUsage = """
tally session self-update on|off|status [--shadow|--no-shadow] [--include-pm|--exclude-pm]

Whether a window whose supervisor is behind the installed Tally restarts itself onto the new build
once nobody is in it: no key for 15 minutes, no unsent text, no open dialog, no tool call, subagent,
background task or scheduled job running. Text pasted into the prompt cannot be seen. `on` and `off`
write ~/.tally/self-update.json (a missing file means on, in shadow); --shadow only logs what each
window would do and is the default in this release; --no-shadow lets windows restart. `status`
prints the settings and each window's last `self-update-routine=` line from handoff.log.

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
    for (key, value) in writes where !writeSelfUpdateRoutineSetting(key, value, file: file) {
        warn("could not write \(file.path)")
        return 1
    }
    let settings = readSelfUpdateRoutineSettings(file: file)
    print("routine=\(settings.routine ? "on" : "off") shadow=\(settings.shadow ? "on" : "off") "
          + "excludePM=\(settings.excludePM ? "on" : "off")")
    if verb == "status" {
        let lines = selfUpdateRoutineLastLines(log: log)
        print(lines.isEmpty ? "no window has written a self-update-routine line yet" : lines.joined(separator: "\n"))
    }
    return 0
}
