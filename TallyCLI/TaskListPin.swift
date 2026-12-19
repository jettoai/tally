import Darwin
import Foundation

// Which Claude Code task list a supervised session writes, kept the same across every relaunch.
//
// Claude Code picks the list per PROCESS: without `CLAUDE_CODE_TASK_LIST_ID` it names the list
// after the implicit team it creates at start-up, `session-<first 8 of this run's id>`, so every
// relaunch (a move to another account, a self-update, a reload) starts writing an empty list while
// the old one sits in the previous config home (measured on 2.1.284, 2026-09-29). The variable
// wins over every team name, so pinning it per session and making `<home>/tasks/<id>` resolve to
// one real directory keeps a single list for the life of the session.
//
// A session still under a supervisor from before this build changes list once, at the upgrade:
// which list its child was writing is another process's state, and it is not inferred here.

let taskListPublishedSuffix = ".tasklist"

/// The list a session writes: the id handed to every child, and the one real directory behind it.
struct TaskListPin: Codable, Equatable {
    let id: String
    /// Absolute path of the directory that holds the list. Every home the session lands on gets
    /// `<home>/tasks/<id>` pointing here.
    let dir: String
}

/// Claude Code rewrites anything outside this set to "-" before using the id as a directory name,
/// so an id outside it would name a different directory than the one this file links.
func isTaskListID(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 128 else { return false }
    return value.unicodeScalars.allSatisfy {
        ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" || $0 == "_"
    }
}

/// Same shape as Claude Code's own default, so tools that list `tasks/session-*` still see it.
func freshTaskListID(_ uuid: UUID = UUID()) -> String {
    "session-" + String(uuid.uuidString.prefix(8)).lowercased()
}

func taskListDir(home: String, id: String) -> String {
    URL(fileURLWithPath: home).appendingPathComponent("tasks").appendingPathComponent(id).path
}

/// Resolves symlinks in the whole path (a home's `tasks` may itself be a link).
func realTaskListPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().path
}

/// The pin for a session starting now. An id in the environment is honoured only when nothing
/// supervised this process's parent: a `tally claude` started from inside another supervised
/// session inherits that session's id, and writing into it would merge two sessions' lists.
func initialTaskListPin(home: String, base: [String: String],
                        fresh: () -> String = { freshTaskListID() }) -> TaskListPin {
    if let own = exportedTaskListPin(home: home, base: base) { return own }
    let id = fresh()
    return TaskListPin(id: id, dir: taskListDir(home: home, id: id))
}

func exportedTaskListPin(home: String, base: [String: String]) -> TaskListPin? {
    guard !taskListIDIsInherited(base), let own = base[taskListEnvKey], isTaskListID(own) else {
        return nil
    }
    return TaskListPin(id: own, dir: realTaskListPath(taskListDir(home: home, id: own)))
}

// MARK: - Making the pinned list reachable from the home a child is about to run in

enum TaskListPlacement: Equatable {
    case inPlace          // the home IS where the list lives
    case linked           // a new symlink
    case alreadyLinked
    case relinked         // a symlink to somewhere else was replaced
    case movedAside(String, Int)   // a real directory was renamed out of the way (json count)
    case rebased(TaskListPin)      // the list's own home is gone; a new directory here
    case failed
}

func placeTaskList(_ pin: TaskListPin, inHome home: String,
                   now: Date = Date()) -> TaskListPlacement {
    let fm = FileManager.default
    var pin = pin
    var rebased = false
    // The config home that held the list (dir is `<home>/tasks/<id>`). Gone means the account was
    // removed, and its list with it: start a new one where the session now runs.
    let listHome = URL(fileURLWithPath: pin.dir).deletingLastPathComponent()
        .deletingLastPathComponent().path
    if !fm.fileExists(atPath: listHome) {
        pin = TaskListPin(id: pin.id, dir: taskListDir(home: home, id: pin.id))
        rebased = true
    }
    // A link left here by an earlier move points into the removed home: clear it so the new list
    // is a real directory.
    if rebased, isSymlink(pin.dir), !fm.fileExists(atPath: pin.dir) {
        try? fm.removeItem(atPath: pin.dir)
    }
    try? fm.createDirectory(atPath: pin.dir, withIntermediateDirectories: true)
    var isDir: ObjCBool = false
    if rebased, !(fm.fileExists(atPath: pin.dir, isDirectory: &isDir) && isDir.boolValue) {
        return .failed
    }
    let target = taskListDir(home: home, id: pin.id)
    if realTaskListPath(target) == realTaskListPath(pin.dir) {
        return rebased ? .rebased(pin) : (isSymlink(target) ? .alreadyLinked : .inPlace)
    }
    try? fm.createDirectory(atPath: URL(fileURLWithPath: target).deletingLastPathComponent().path,
                            withIntermediateDirectories: true)
    var outcome = TaskListPlacement.linked
    if isSymlink(target) {
        outcome = .relinked
    } else if fm.fileExists(atPath: target) {
        // Never merged, never deleted: whatever was written here stays readable beside the link.
        let aside = target + ".tally-aside-\(Int(now.timeIntervalSince1970))"
        let count = ((try? fm.contentsOfDirectory(atPath: target)) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.count
        guard (try? fm.moveItem(atPath: target, toPath: aside)) != nil else { return .failed }
        outcome = .movedAside(aside, count)
    }
    // Atomic replace: link under a temporary name, then rename over the target.
    let temp = target + ".tally-link-\(getpid())"
    try? fm.removeItem(atPath: temp)
    guard (try? fm.createSymbolicLink(atPath: temp, withDestinationPath: pin.dir)) != nil,
          rename(temp, target) == 0 else {
        try? fm.removeItem(atPath: temp)
        return .failed
    }
    return rebased ? .rebased(pin) : outcome
}

private func isSymlink(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
}

/// What a board reads to find this session's list: id on line 1, the real directory on line 2.
func publishTaskListPin(_ pin: TaskListPin, pid: String, dir: URL = supervisorStateDir) {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? "\(pin.id)\n\(realTaskListPath(pin.dir))\n"
        .write(to: dir.appendingPathComponent(pid + taskListPublishedSuffix),
               atomically: true, encoding: .utf8)
}

/// `publishTaskListPin` read back: nil when the file is absent or either line is empty.
func readTaskListPin(pid: String, dir: URL = supervisorStateDir) -> TaskListPin? {
    guard let raw = try? String(contentsOf: dir.appendingPathComponent(pid + taskListPublishedSuffix),
                                encoding: .utf8) else { return nil }
    let lines = raw.components(separatedBy: "\n")
    guard lines.count > 1, !lines[0].isEmpty, !lines[1].isEmpty else { return nil }
    return TaskListPin(id: lines[0], dir: lines[1])
}

func taskListLine(pid: String, pin: TaskListPin, source: String,
                  placement: TaskListPlacement? = nil, now: Date = Date()) -> String {
    // appendHandoffLine adds no newline: stamp and terminate here like every other record.
    var line = "\(ISO8601DateFormatter().string(from: now)) tasklist pid=\(pid) id=\(pin.id) "
        + "dir=\(pin.dir) source=\(source)"
    if let placement { line += " placement=\(placement)" }
    return line + "\n"
}

// MARK: - Finding the list again after the supervisor itself is gone

// `<spid>.tasklist` dies with its supervisor (the sweep), so a reboot, a closed terminal or a crash
// used to hand the resumed conversation a new, empty list. The pin is also kept per CONVERSATION,
// outside the swept directory, and a new supervisor resuming that conversation takes it back.
// Wrong list is worse than a new one (a board retires the old list's open cards once a new one
// is written to), so anything uncertain below reads as no record.

let taskListByConversationDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/tasklist-by-conversation")

/// Same two lines as the published pin: id, then the real directory.
func recordConversationTaskList(_ pin: TaskListPin, conversation: String,
                                dir: URL = taskListByConversationDir) {
    guard isTranscriptSessionID(conversation), isTaskListID(pin.id) else { return }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? "\(pin.id)\n\(realTaskListPath(pin.dir))\n"
        .write(to: dir.appendingPathComponent(conversation), atomically: true, encoding: .utf8)
}

/// The recorded pin, or nil when there is none, it is malformed, or its directory is gone.
func recordedConversationTaskList(_ conversation: String,
                                  dir: URL = taskListByConversationDir) -> TaskListPin? {
    guard isTranscriptSessionID(conversation),
          let raw = try? String(contentsOf: dir.appendingPathComponent(conversation),
                                encoding: .utf8) else { return nil }
    let lines = raw.components(separatedBy: "\n")
    guard lines.count == 3, lines[2].isEmpty, isTaskListID(lines[0]),
          lines[1].hasPrefix("/") else { return nil }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: lines[1], isDirectory: &isDir),
          isDir.boolValue else { return nil }
    return TaskListPin(id: lines[0], dir: realTaskListPath(lines[1]))
}

/// Whether another live supervisor publishes `dir` as its list: taking it would merge two
/// sessions into one list.
func taskListHeldElsewhere(_ dir: String, selfPID: String,
                           stateDir: URL = supervisorStateDir) -> Bool {
    let target = realTaskListPath(dir)
    let files = (try? FileManager.default.contentsOfDirectory(atPath: stateDir.path)) ?? []
    return files.contains { name in
        guard name.hasSuffix(taskListPublishedSuffix), let pid = supervisorStatePid(ofFile: name),
              String(pid) != selfPID, supervisorAlive(pid),
              let raw = try? String(contentsOf: stateDir.appendingPathComponent(name),
                                    encoding: .utf8) else { return false }
        let lines = raw.components(separatedBy: "\n")
        return lines.count > 1 && realTaskListPath(lines[1]) == target
    }
}

/// The conversation whose recorded list a launch takes: the one `--resume` / `-r` names, else the
/// cleared, never-used one the start mode declined to resume. A fork writes a new conversation, so
/// it never takes a record.
func resumedConversation(launchArgs: [String], cleared: String?) -> String? {
    if resumeSelectors(launchArgs).fork { return nil }
    return typedResumeValue(launchArgs) ?? cleared
}

/// The recorded list for the conversation a new supervisor resumes, unless another live session
/// holds it.
func conversationTaskListPin(_ conversation: String?, selfPID: String,
                             recordDir: URL = taskListByConversationDir,
                             stateDir: URL = supervisorStateDir) -> TaskListPin? {
    guard let conversation, let pin = recordedConversationTaskList(conversation, dir: recordDir),
          !taskListHeldElsewhere(pin.dir, selfPID: selfPID, stateDir: stateDir) else { return nil }
    return pin
}

/// Keeps the record in step with the conversation the supervisor watches (first binding, `/clear`,
/// fork, a rebased list). No memory rides a self-update on purpose: the new image writes on its
/// first tick, so a session upgraded from a build without records has one before the next reboot.
struct ConversationTaskListRecorder: Codable {
    private var written: (String, TaskListPin)?
    /// The conversation a `--fork-session` launch forked from: until the fork has a transcript of
    /// its own the watcher reports the parent's, and recording it would hand the parent this list.
    let forkedFrom: String?

    private enum CodingKeys: String, CodingKey { case conversation, pin, forkedFrom }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        forkedFrom = try values.decodeIfPresent(String.self, forKey: .forkedFrom)
        let conversation = try values.decodeIfPresent(String.self, forKey: .conversation)
        let pin = try values.decodeIfPresent(TaskListPin.self, forKey: .pin)
        switch (conversation, pin) {
        case let (.some(conversation), .some(pin)): written = (conversation, pin)
        case (.none, .none): written = nil
        default:
            throw DecodingError.dataCorruptedError(forKey: .pin, in: values,
                                                    debugDescription: "Incomplete task list record")
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(forkedFrom, forKey: .forkedFrom)
        try values.encodeIfPresent(written?.0, forKey: .conversation)
        try values.encodeIfPresent(written?.1, forKey: .pin)
    }

    init(forkedFrom: String? = nil) {
        self.forkedFrom = forkedFrom
    }

    mutating func sync(_ conversation: String?, pin: TaskListPin,
                       dir: URL = taskListByConversationDir) {
        guard let conversation, conversation != forkedFrom else { return }
        if let written, written.0 == conversation, written.1 == pin { return }
        written = (conversation, pin)
        recordConversationTaskList(pin, conversation: conversation, dir: dir)
    }
}
