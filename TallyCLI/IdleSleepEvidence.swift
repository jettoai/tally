import Foundation

// THE SUPERVISOR'S SIDE OF THE IDLE-SLEEP DECISION (idle-sleep pack A; the idle-sleep plan,
// section 2, is the design this implements).
//
// WHAT THIS FILE IS. The contract packs B (supervisor, terminal) and C (state, settings, board) call.
// Rust decides (rust/crates/claude-state/src/idle_sleep.rs); this file reads the one thing only Swift
// can read, the conversation clock off the transcript, and hands everything over in one record. It
// decides nothing and sends no signal.
//
// THE CONTRACT
//   Input   `IdleSleepReadings`: the settings, the window's identity (child pid, child start time,
//           session id), and what the supervisor read this round (transcript quiet, descendants,
//           keyboard, draft, pending send or relaunch). The window's own verdict (foreground,
//           background, dialog) is NOT an input: Rust takes it from the last tick of this window's
//           `ClaudeWindowJudge`, so it can only be a verdict this window judged.
//   Output  `IdleSleepDecision`: `eligible` with a token, `refused` (the evidence says the window is
//           in use) or `deferred` (the evidence is missing, unreadable, stale or another window's),
//           each non-eligible case with a stable reason code (`IdleSleepReason`, snake_case).
//   Rule    UNKNOWN DEFERS. Every reading that could not be taken is `.unknown`, never `.clear`; the
//           only way to sleep is every gate reading `.clear` in the same round.
//   Before signalling, ask again: `confirm(_:)` re-evaluates and answers true only when the window
//           is still eligible AND its token is the one the first decision returned (same child, start
//           time, session, window generation and conversation generation). Anything else cancels.
//
// WHAT IS NOT AN INPUT, ON PURPOSE: the transcript's modification time never stands for the
// conversation (`transcriptModifiedAt` is for the log only). Tally's own injections, a resume and a
// model switch all move it without anybody talking.

/// What a reading that comes from outside Rust says. `.unknown` always defers.
typealias IdleSleepGate = FfiGate

struct IdleSleepPolicy: Equatable {
    var enabled: Bool
    var lineHours: Double
    var mainHours: Double
    var excludePM: Bool
}

/// Everything the supervisor reads for one decision, all taken in the same round.
struct IdleSleepReadings {
    var now: Date
    var policy: IdleSleepPolicy
    var windowClass: FfiWindowClass
    var pmWindow: IdleSleepGate
    var childPid: Int?
    /// `String(processIdentity(child).startedAt)`, the same text the hook log stamps.
    var childStart: String?
    var sessionID: String?
    /// Supervisor and child pid with start times, and terminal ownership, verified this round.
    var identity: IdleSleepGate
    var transcriptQuiet: Bool
    var transcriptModifiedAt: Date?
    var descendants: IdleSleepGate
    var keyboard: IdleSleepGate
    var draft: IdleSleepGate
    var pendingAction: IdleSleepGate
}

enum IdleSleepDecision: Equatable {
    case eligible(FfiSleepToken)
    case refused(reason: String)
    case deferred(reason: String)

    var reason: String {
        switch self {
        case .eligible: return "eligible"
        case .refused(let reason), .deferred(let reason): return reason
        }
    }
}

/// One window's evidence: the Rust judge it asks, and the reader of its transcript.
final class IdleSleepEvidence {
    private let judge: ClaudeWindowJudge
    private let conversation = ConversationReader()
    /// The conversation clock the last `decide` read, for the shadow log's age column.
    private(set) var lastClock: ConversationReading?

    init(judge: ClaudeWindowJudge) {
        self.judge = judge
    }

    /// Decide for the window the readings describe. Reads the transcript's conversation clock.
    func decide(_ readings: IdleSleepReadings, transcript: URL?) -> IdleSleepDecision {
        let clock = transcript.map(conversation.read) ?? ConversationReading(at: nil, readable: false)
        lastClock = clock
        return Self.decision(judge.idleSleep(Self.input(readings, clock: clock)))
    }

    /// The re-check right before a signal: still eligible, and for the very window first decided.
    func confirm(_ first: FfiSleepToken, readings: IdleSleepReadings, transcript: URL?) -> Bool {
        if case .eligible(let again) = decide(readings, transcript: transcript) { return again == first }
        return false
    }

    static func input(_ r: IdleSleepReadings, clock: ConversationReading) -> FfiIdleSleepInput {
        FfiIdleSleepInput(
            now: r.now.timeIntervalSince1970, enabled: r.policy.enabled, lineHours: r.policy.lineHours,
            mainHours: r.policy.mainHours, excludePm: r.policy.excludePM, windowClass: r.windowClass,
            pmWindow: r.pmWindow, childPid: r.childPid.map { UInt32(truncatingIfNeeded: $0) },
            childStart: r.childStart, sessionId: r.sessionID, identity: r.identity,
            conversationAt: clock.at?.timeIntervalSince1970, transcriptReadable: clock.readable,
            transcriptQuiet: r.transcriptQuiet,
            transcriptModifiedAt: r.transcriptModifiedAt?.timeIntervalSince1970,
            descendants: r.descendants, keyboard: r.keyboard, draft: r.draft, pendingAction: r.pendingAction)
    }

    static func decision(_ v: FfiIdleSleepVerdict) -> IdleSleepDecision {
        switch v.outcome {
        case .eligible:
            // An eligible verdict without a token is malformed: it cannot be confirmed, so it defers.
            return v.token.map(IdleSleepDecision.eligible) ?? .deferred(reason: "missing_token")
        case .refused: return .refused(reason: v.reason)
        case .deferred: return .deferred(reason: v.reason)
        }
    }
}

struct ConversationReading: Equatable {
    /// The newest instant a person was talking to the window; nil when no typed prompt was found.
    var at: Date?
    var readable: Bool
}

/// Reads one transcript for the conversation clock (Rust `ConversationClock`).
///
/// The first look walks the file backwards from its end in growing blocks until a typed prompt is in
/// view (every assistant line before a prompt is older than it, so the fold from there is exact);
/// after that only the bytes past the last complete line are read, at most 4 MB a call. A file in
/// which no prompt is found in the last 64 MB stays unproven (`at == nil`) until one is typed, so
/// such a window never sleeps. A partial last line is left for the next call.
final class ConversationReader {
    private var path: String?
    private var clock = ConversationClock()
    private var offset: UInt64 = 0

    private static let firstBlock: UInt64 = 1 << 20
    private static let backwardLimit: UInt64 = 64 << 20
    private static let forwardLimit = 4_000_000

    func read(_ file: URL) -> ConversationReading {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return ConversationReading(at: nil, readable: false)
        }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return ConversationReading(at: nil, readable: false) }
        if path != file.path || size < offset {
            path = nil
            clock = ConversationClock()
            offset = 0
            guard scanBackwards(handle, size: size) else { return ConversationReading(at: nil, readable: false) }
            path = file.path
        } else if feed(handle, from: offset, upTo: size) != .caughtUp {
            // Newer lines are still unread: the clock may be older than the truth, so it does not speak.
            return ConversationReading(at: nil, readable: false)
        }
        return ConversationReading(at: clock.lastAt().map(Date.init(timeIntervalSince1970:)), readable: true)
    }

    private enum Feed { case caughtUp, behind, failed }

    /// Complete lines of `[start, size)`, `forwardLimit` bytes at a time until a piece holds a newline
    /// (one line can be longer than a piece); advances `offset` past them. A long line whose end is not
    /// written yet is `behind`, not `caughtUp`: the clock cannot say what lies past it.
    private func feed(_ handle: FileHandle, from start: UInt64, upTo size: UInt64) -> Feed {
        guard size > start else { return .caughtUp }
        guard let data = handle.readThroughNewline(from: start, upTo: size, piece: Self.forwardLimit) else { return .failed }
        guard let end = data.lastIndex(of: 0x0A) else { return data.count >= Self.forwardLimit ? .behind : .caughtUp }
        offset = start + UInt64(end - data.startIndex + 1)
        clock.feed(lines: Self.lines(data[data.startIndex...end]))
        return data.count >= Self.forwardLimit ? .behind : .caughtUp
    }

    private func scanBackwards(_ handle: FileHandle, size: UInt64) -> Bool {
        var block = Self.firstBlock
        while true {
            let start = size > block ? size - block : 0
            guard (try? handle.seek(toOffset: start)) != nil,
                  let data = try? handle.read(upToCount: Int(size - start)) else { return false }
            let probe = ConversationClock()
            // A block that starts mid-file begins inside a line: drop up to the first newline.
            let begin = start == 0 ? data.startIndex : (data.firstIndex(of: 0x0A).map { $0 + 1 } ?? data.endIndex)
            let end = data.lastIndex(of: 0x0A)
            let lines = end.map { begin <= $0 ? Self.lines(data[begin...$0]) : [] } ?? []
            probe.feed(lines: lines)
            if probe.lastAt() != nil || start == 0 || block >= Self.backwardLimit {
                clock = probe
                offset = end.map { start + UInt64($0 - data.startIndex + 1) } ?? start
                return true
            }
            block *= 4
        }
    }

    private static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}
