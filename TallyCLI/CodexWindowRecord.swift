import Darwin
import Foundation

// The identity of one supervised Codex window across the process images that carry it (B-6051).
//
// A window is what a person sees in one terminal: the supervisor process and every child it runs
// there. A Codex hand-off and a Codex-to-Codex `tally session clear` replace the child AND exec the
// supervisor, so neither the child pid nor the launch nonce survives them; the window id does. The
// image that tears its child down for such a continuation marks the record `transitioning` and hands
// the id to its successor through the environment; the successor adopts it only when the record names
// this very process (pid and kernel start time, both unchanged by exec) and is in that phase.
//
// `closed` is written by the supervisor only, after `waitpid` collected its own child and nothing is
// going to continue the window. A supervisor killed outright writes nothing, and the query reads that
// as unknown: the absence of a record or of a process is never evidence that a window ended.
// The query side, which only reads, is SessionWindowStatus.swift (docs/session-window-status.md).

let codexWindowsDir = supervisorStateDir.deletingLastPathComponent().appendingPathComponent("codex-windows/v1")
let codexWindowEnv = "TALLY_CODEX_WINDOW_ID"
let codexWindowRetention: TimeInterval = 30 * 86_400

enum CodexWindowPhase: String, Codable { case starting, ready, transitioning, closed }

struct CodexWindowRecord: Codable, Equatable {
    var windowId: String
    var phase: CodexWindowPhase
    var supervisorPID: Int32
    var supervisorStart: Int64
    /// The generation the `ready` phase was proved for; absent before the first one.
    var childPID: Int32?
    var childStart: Int64?
    var sessionID: String?
    /// The rollout file the observer had validated when `ready` was published, and how far it had
    /// read: a different inode or a shorter file is a replacement or truncation the query can see.
    var rolloutInode: UInt64?
    var rolloutSize: UInt64?
    var updatedAt: Date

    static func url(_ windowId: String, dir: URL) -> URL {
        dir.appendingPathComponent(windowId.lowercased() + ".json")
    }

    func write(dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.url(windowId, dir: dir), options: .atomic)
    }

    static func read(_ windowId: String, dir: URL) -> Self? {
        (try? Data(contentsOf: url(windowId, dir: dir))).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}

/// The supervisor's handle on its window record. Every write is a whole-file atomic replace, and
/// only a change of fact writes: the stamp alone never does.
struct CodexWindowPublisher: Codable {
    private(set) var record: CodexWindowRecord
    let dir: URL

    init(record: CodexWindowRecord, dir: URL) {
        self.record = record
        self.dir = dir
    }

    mutating func publish(_ change: (inout CodexWindowRecord) -> Void) {
        var next = record
        change(&next)
        guard next != record else { return }
        next.updatedAt = Date()
        if (try? next.write(dir: dir)) != nil { record = next }
    }

    /// This image has torn its child down for a continuation. Local to the image, never persisted:
    /// the next image builds its own publisher, so only it may promote the record back to ready.
    private(set) var handingOver = false

    mutating func handOver() {
        handingOver = true
        publish { $0.phase = .transitioning }
    }

    mutating func ready(child: Int32, childStart: Int64, sessionID: String, rollout: (inode: UInt64, size: UInt64)?) {
        guard !handingOver else { return }
        publish {
            $0.phase = .ready
            $0.childPID = child
            $0.childStart = childStart
            $0.sessionID = sessionID
            $0.rolloutInode = rollout?.inode
            $0.rolloutSize = rollout?.size
        }
    }

    /// Only for a child this supervisor collected itself, with no continuation planned.
    mutating func close() { publish { $0.phase = .closed } }
}

/// The record this image runs under: the one its previous image handed over, when that record is
/// mid-transition and names this very process, else a new window. The hand-over variable is removed
/// from the environment either way, so no child inherits it.
func codexWindowStart(pid: Int32, start: Int64, dir: URL = codexWindowsDir, now: Date = Date()) -> CodexWindowPublisher {
    let handed = getenv(codexWindowEnv).map { String(cString: $0) }
    unsetenv(codexWindowEnv)
    pruneClosedCodexWindows(dir: dir, now: now)
    if let handed, UUID(uuidString: handed) != nil, let record = CodexWindowRecord.read(handed, dir: dir),
       record.phase == .transitioning, record.supervisorPID == pid, record.supervisorStart == start {
        return CodexWindowPublisher(record: record, dir: dir)
    }
    let record = CodexWindowRecord(windowId: UUID().uuidString.lowercased(), phase: .starting,
                                   supervisorPID: pid, supervisorStart: start, updatedAt: now)
    try? record.write(dir: dir)
    return CodexWindowPublisher(record: record, dir: dir)
}

/// Ended windows are answered for 30 days, then forgotten (the query says `window_not_found`).
func pruneClosedCodexWindows(dir: URL, now: Date) {
    for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".json") {
        let url = dir.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(CodexWindowRecord.self, from: data),
              record.phase == .closed, now.timeIntervalSince(record.updatedAt) > codexWindowRetention else { continue }
        try? FileManager.default.removeItem(at: url)
    }
}
