import Foundation

// THE HOOK EVENTS A SUPERVISED WINDOW'S ROSTER IS BUILT FROM, left for the supervisor in file order.
//
// `tally hook-agents` runs as a short-lived process per event, so the window's state judge (Rust,
// rust/crates/claude-state) cannot receive an event in-process. The hook appends ONE line per event
// here and the supervisor feeds the new lines to the judge every tick, which keeps what the roster
// needs and `.agents` threw away: the order of the edges, the time of each `Stop`, and the id of every
// background task in a roll call (Bash and Monitor included, not only subagents). The judge parses
// the payload itself (`claude_state::hook_events`), so there is no second Swift reading of it.
//
// ONLY WHITELISTED FIELDS ARE WRITTEN: the event name, the subagent id, and per roll call entry its
// `type` and id keys. Nothing a task said or ran ever lands here.
//
// APPEND-ONLY, ONE `write(2)` PER LINE with O_APPEND, so concurrent hooks of a fan-out cannot tear
// each other's lines. The file belongs to the supervisor pid and is swept with it. A restarted
// supervisor image (self-update `execv` keeps the pid) replays it from the start.
//
// EVERY LINE NAMES THE CHILD THAT WROTE IT (`child_pid`, `child_start`, the kernel's start time of
// the Claude process the hook ran under). The log outlives the child: a replay, or a new child under
// the same supervisor, reads lines an earlier child left, and a roll call from a child that is gone
// says nothing about this one. The judge keeps only lines stamped with its own child
// (uniffi_claudestate.rs); a line that could not be stamped is read as nobody's.

func hookEventLogFile(pid: String, dir: URL = supervisorStateDir) -> URL {
    dir.appendingPathComponent(pid + hookEventLogSuffix)
}

/// The supervised child a hook process runs under: the ancestor whose parent is the supervisor.
/// nil when the chain does not reach the supervisor within 64 hops (a reparented or foreign hook),
/// which leaves the line unstamped.
func supervisedChildStamp(supervisor: pid_t, from start: pid_t = getpid(),
                          identity: (pid_t) -> (parent: pid_t, startMicros: Int64)? = {
                              processIdentity($0).map { (parent: $0.parent, startMicros: $0.startedAt) }
                          })
    -> (pid: pid_t, startMicros: Int64)? {
    var pid = start
    for _ in 0..<64 {
        guard let process = identity(pid) else { return nil }
        if process.parent == supervisor { return (pid, process.startMicros) }
        guard process.parent > 1, process.parent != pid else { return nil }
        pid = process.parent
    }
    return nil
}

/// The log line for one hook event, or nil when the payload names none of the three events.
func hookEventLogLine(_ payload: [String: Any]?, registered: String?, at: Date,
                      child: (pid: pid_t, startMicros: Int64)? = nil) -> String? {
    let name = (payload?["hook_event_name"] as? String).flatMap(AgentRosterEvent.Kind.init)
        ?? registered.flatMap(AgentRosterEvent.Kind.init)
    guard let name else { return nil }
    var kept: [String: Any] = ["hook_event_name": name.rawValue]
    if let id = payload?["agent_id"] as? String { kept["agent_id"] = id }
    if let tasks = payload?["background_tasks"] as? [Any] {
        // An entry that is not an object stays in the list as null: a roll call with an entry that
        // cannot be read is not a complete one, and dropping it would make it look like one.
        kept["background_tasks"] = tasks.map { entry -> Any in
            guard let object = entry as? [String: Any] else { return NSNull() }
            return object.filter { $0.key == "type" || agentTaskIDKeys.contains($0.key) }
        }
    }
    var line: [String: Any] = ["at": at.timeIntervalSince1970, "payload": kept]
    if let child {
        line["child_pid"] = Int(child.pid)
        line["child_start"] = String(child.startMicros)
    }
    guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return nil }
    return String(data: data, encoding: .utf8)
}

/// Append one line. Best-effort like every file on this track: a hook that cannot write costs the
/// background reading, never the session.
func appendHookEventLog(_ line: String, pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let descriptor = open(hookEventLogFile(pid: pid, dir: dir).path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    let bytes = Array((line + "\n").utf8)
    _ = bytes.withUnsafeBufferPointer { write(descriptor, $0.baseAddress, $0.count) }
}

/// The complete lines past `offset`, and the offset after the last of them. A line still being
/// written (no newline yet) waits for the next read; a file that shrank restarts from the top.
func readHookEventLog(pid: String, dir: URL = supervisorStateDir, from offset: UInt64) -> (lines: [String], next: UInt64) {
    guard let handle = try? FileHandle(forReadingFrom: hookEventLogFile(pid: pid, dir: dir)) else {
        return ([], offset)
    }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    let start = size < offset ? 0 : offset
    guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd(),
          let end = data.lastIndex(of: 0x0A) else { return ([], start) }
    let text = String(decoding: data[data.startIndex...end], as: UTF8.self)
    return (text.split(separator: "\n").map(String.init), start + UInt64(end - data.startIndex + 1))
}
