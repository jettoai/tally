import Foundation

// THE SUPERVISOR'S SIDE OF THE PER-WINDOW STATE JUDGE (rust/crates/claude-state, window-state pack D).
//
// The verdict about what a Claude window is doing is made in Rust, from whitelisted evidence only,
// and made once: this file hands it each tick's readings and projects the answer into the words the
// rest of this process already speaks (`SupervisedState`, `waitingOnPerson`). It decides nothing
// itself. In particular a soft `idle_prompt` notice, the transcript's silence and the keyboard are
// not inputs to it at all, which is the whole of what was wrong before: those three used to turn an
// idle window into a call for somebody.

/// One window's judge: the Rust object that remembers generations and the background roster, and
/// how far into the hook event log this process has read.
final class ClaudeWindowJudge: @unchecked Sendable {
    fileprivate let window: ClaudeWindow
    private var hookOffset: UInt64 = 0
    /// How far into the conversation's transcript the background roster has been fed (see `newTaskLines`).
    private var transcriptPath: String?
    private var transcriptOffset: UInt64 = 0
    private let subagentReader: SubagentLineReader

    init() {
        window = ClaudeWindow()
        subagentReader = SubagentLineReader()
    }

    private struct LiveSnapshot: Codable {
        var window: Data
        var hookOffset: UInt64
        var transcriptPath: String?
        var transcriptOffset: UInt64
        var subagentReader: SubagentLineReader
    }

    /// A turn end waiting for durable publication must be delivered before an image change.
    func liveSnapshot() -> Data? {
        guard unwritten.isEmpty, let state = window.snapshotLive() else { return nil }
        return try? JSONEncoder().encode(LiveSnapshot(window: state, hookOffset: hookOffset,
            transcriptPath: transcriptPath, transcriptOffset: transcriptOffset,
            subagentReader: subagentReader))
    }

    static func liveSnapshotValid(_ data: Data) -> Bool {
        guard let snapshot = try? JSONDecoder().decode(LiveSnapshot.self, from: data) else { return false }
        return claudeWindowValidateLive(bytes: snapshot.window)
    }

    init?(liveSnapshot data: Data) {
        guard let snapshot = try? JSONDecoder().decode(LiveSnapshot.self, from: data),
              let restored = claudeWindowRestoreLive(bytes: snapshot.window) else { return nil }
        window = restored
        hookOffset = snapshot.hookOffset
        transcriptPath = snapshot.transcriptPath
        transcriptOffset = snapshot.transcriptOffset
        subagentReader = snapshot.subagentReader
    }

    /// What one tick read. `registry`, `notice` and the login instants are the tick's own readings;
    /// `openQuestionSince` is the transcript's unanswered question call, when there is one.
    struct Reading {
        var supervisorPid: String
        var childPid: Int?
        /// The child's start time, kernel microseconds (`processIdentity`); nil when it cannot be read,
        /// which turns the process fence off (the window then cannot sleep either).
        var childStart: String?
        var conversationID: String?
        var configHome: URL
        var now: Date
        var registry: ClaudeRegistryReading?
        var notice: UserNotice?
        var loginRequiredAt: Date?
        var loginLastFailedAt: Date?
        var openQuestionSince: Date?
        var stateDir: URL
        var transcript: URL?
    }

    /// What a tick reads off the transcript's NEW bytes for the background roster: the lines that start
    /// a background Bash, Monitor or subagent, and the notifications that end one. A cheap substring
    /// prefilter decides what is worth handing to Rust; Rust reads the line itself. The first look at
    /// a file reads at most its last 8 MB, and one tick at most 4 MB, so a resumed conversation costs
    /// the same as any other and a start older than that is corrected by the next turn's roll call.
    /// A tick reads 4 MB pieces until one holds a newline: a single line (a pasted file, a tool result)
    /// can be longer than a piece, and a cursor that waits for a newline inside the first piece never moves.
    /// `all` is every new line, for the ended-turn count. Rust follows the turn chain from them and holds
    /// each end until the status line's report ties the file to this child (see `observe`).
    private func newTranscriptLines(_ file: URL?) -> (tasks: [String], all: [Substring]) {
        guard let file, let handle = try? FileHandle(forReadingFrom: file) else { return ([], []) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if transcriptPath != file.path {
            transcriptPath = file.path
            transcriptOffset = size > 8_000_000 ? size - 8_000_000 : 0
        }
        if size < transcriptOffset { transcriptOffset = 0 }
        guard size > transcriptOffset,
              let data = handle.readThroughNewline(from: transcriptOffset, upTo: size, piece: 4_000_000),
              let end = data.lastIndex(of: 0x0A) else { return ([], []) }
        transcriptOffset += UInt64(end - data.startIndex + 1)
        let all = String(decoding: data[data.startIndex...end], as: UTF8.self).split(separator: "\n")
        return (all.filter { $0.contains("backgroundTaskId") || $0.contains("\"taskId\"")
                    || $0.contains("async_launched") || $0.contains("queue-operation") }.map(String.init), all)
    }

    /// Turns that ended but could not be written to the window's ledger yet, offered again next tick.
    private var unwritten: [FfiTurnEnd] = []

    func observe(_ r: Reading) -> FfiWindowSnapshot {
        let log = readHookEventLog(pid: r.supervisorPid, dir: r.stateDir, from: hookOffset)
        hookOffset = log.next
        let child = r.childPid.map { UInt32(truncatingIfNeeded: $0) } ?? 0
        let lines = newTranscriptLines(r.transcript)
        // The status line's own report of which conversation and which child it drew for
        // (`.transcript`, TranscriptIdentity.swift); Rust pairs it with this child before counting. It is read
        // on a tick with no new line too: the report can land after the lines that ended the turn.
        var report: String?
        if r.transcript != nil, r.conversationID != nil, r.childPid != nil, r.childStart != nil {
            report = try? String(contentsOf: r.stateDir.appendingPathComponent(r.supervisorPid + ".transcript"), encoding: .utf8)
        }
        let snapshot = window.observe(input: FfiWindowInput(
            childPid: child, procStart: r.childStart, conversationId: r.conversationID,
            configHome: r.configHome.path, now: r.now.timeIntervalSince1970,
            registry: r.registry.flatMap { reading in
                r.childPid.map { _ in
                    FfiRegistry(pid: child, status: reading.status,
                                statusUpdatedAt: reading.statusUpdatedAt?.timeIntervalSince1970,
                                waitingFor: reading.waitingFor, version: reading.version)
                }
            },
            notice: r.notice.map { FfiNotice(kind: $0.type ?? "", at: $0.at.timeIntervalSince1970) },
            loginFirstFailedAt: r.loginRequiredAt?.timeIntervalSince1970,
            loginLastFailedAt: (r.loginLastFailedAt ?? r.loginRequiredAt)?.timeIntervalSince1970,
            openQuestionSince: r.openQuestionSince?.timeIntervalSince1970,
            hookLines: log.lines, transcriptLines: lines.tasks, subagentLines: subagentReader.newLines(for: r.transcript),
            turnLines: lines.all.map(String.init),
            transcriptReport: report, transcriptFile: r.transcript?.path))
        // The ledger lives under the supervisor's own pid and start time, the identity the list reads it by.
        unwritten += snapshot.turnEnds
        if let supervisor = pid_t(r.supervisorPid), let start = sendAddressStart(supervisor) {
            if !unwritten.isEmpty,
               claudeTurnProgressCommit(stateDir: r.stateDir.path, supervisorPid: UInt32(supervisor),
                                        supervisorStart: start, ends: unwritten) {
                unwritten = []
            }
            // The window's background list (`backgroundTasks` in session list --json); Rust writes only on a change.
            _ = claudeTasksPublish(stateDir: r.stateDir.path, supervisorPid: UInt32(supervisor), supervisorStart: start, window: window)
        }
        return snapshot
    }
}

extension FileHandle {
    /// Bytes of `[start, limit)` read in `piece`-sized steps, stopping after the first step that holds a
    /// newline; nil on a read error. Without a newline the result is everything up to `limit`.
    func readThroughNewline(from start: UInt64, upTo limit: UInt64, piece: Int) -> Data? {
        guard (try? seek(toOffset: start)) != nil else { return nil }
        var data = Data()
        while start + UInt64(data.count) < limit {
            let want = Int(min(UInt64(piece), limit - start - UInt64(data.count)))
            do {
                guard let part = try read(upToCount: want), !part.isEmpty else { break }
                data.append(part)
                if part.contains(0x0A) { break }
            } catch { return nil }
        }
        return data
    }
}

extension ClaudeWindowJudge {
    /// The sleep decision for this window (IdleSleepEvidence.swift is the caller's way in).
    func idleSleep(_ input: FfiIdleSleepInput) -> FfiIdleSleepVerdict { window.idleSleep(input: input) }
}

extension FfiWindowSnapshot {
    var supervisedState: SupervisedState { card.supervisedState }
    var cardKey: String { card.key }
    var backgroundKey: String { background.key }
}

// Shared with the Codex judge's verdict (CodexWindowState.swift), which reports the same card.
extension FfiCard {
    /// The state word every board surface reads, projected from the card. An authentication failure
    /// and a confirmed dialog are the two calls for a person; a window whose evidence is missing or
    /// stale is `unknown`, which never raises a red dot.
    var supervisedState: SupervisedState {
        switch self {
        case .permission, .question, .loginFailed: return .blocked
        case .running, .runningWithBackground: return .working
        case .idleReady: return .idle
        case .unknown: return .unknown
        }
    }

    /// The card's stable key as published in the state record.
    var key: String {
        switch self {
        case .permission: return "permission"
        case .question: return "question"
        case .loginFailed: return "loginFailed"
        case .runningWithBackground: return "runningWithBackground"
        case .running: return "running"
        case .idleReady: return "idleReady"
        case .unknown: return "unknown"
        }
    }
}

extension FfiBackground {
    var key: String {
        switch self {
        case .absent: return "absent"
        case .present: return "present"
        case .unknown: return "unknown"
        }
    }
}
