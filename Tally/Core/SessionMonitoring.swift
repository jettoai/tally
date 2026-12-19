import Darwin
import Foundation

/// Provider capabilities and process generations, shared by the CLI and the panel.
/// The presence marker is written last and remains fail-closed if metadata is damaged.
struct SessionMonitoring: Codable, Equatable {
    var provider: String
    var supervisorPID: Int32
    var supervisorStart: Int64
    var childPID: Int32?
    var childStart: Int64?
    /// The private terminal owned by the monitored Codex child, published only after the runtime has
    /// proved it is still safe to write through. Older monitoring registrations omit it and remain
    /// monitoring-only.
    var inputTTY: String? = nil
    /// The window this generation belongs to (TallyCLI/CodexWindowRecord.swift); omitted by older
    /// supervisors, which the window-status query then cannot vouch for.
    var windowId: String? = nil
    /// This window's supervisor judges its composer open to one first prompt, for a window with no
    /// conversation yet (rust/crates/session-send/src/preflight.rs `first_prompt_open`). Omitted when false.
    var firstPromptReady: Bool? = nil
    var nonce: String
    var home: String

    static let suffix = ".monitoring"
    static let presencePrefix = "monitoring:"

    static func generation(_ pid: Int32) -> Int64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec)
    }

    var isLive: Bool {
        Self.generation(supervisorPID) == supervisorStart
            && (childPID == nil || childPID.flatMap(Self.generation) == childStart)
    }

    func write(dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(
            to: dir.appendingPathComponent(String(supervisorPID) + Self.suffix), options: .atomic)
    }

    static func read(pid: String, dir: URL) -> Self? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(pid + suffix)),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              String(value.supervisorPID) == pid, value.isLive else { return nil }
        return value
    }

    /// Whether anything marks `pid` as a monitored registration, damaged or not. The Rust crate
    /// (session-send/monitoring.rs) owns every capability judgement below; this file keeps the
    /// registration's shape and its writer.
    static func isMarked(pid: String, dir: URL) -> Bool {
        sendMonitoringIsMarked(pid: pid, dir: dir.path)
    }

    static func presenceIsLive(pid: String, dir: URL) -> Bool {
        sendMonitoringPresenceIsLive(pid: pid, dir: dir.path)
    }

    /// Includes damaged registrations so the legacy probe cannot relabel them as Claude.
    static func markedPids(dir: URL) -> Set<Int32> {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let candidates = Set(files.compactMap { $0.split(separator: ".").first.flatMap { Int32($0) } })
        return Set(candidates.filter { isMarked(pid: String($0), dir: dir) })
    }

    static func staleGeneration(pid: String, dir: URL) -> Bool {
        guard let process = Int32(pid), let current = generation(process) else { return false }
        // Presence is the final publication. Damaged metadata cannot revoke its live owner.
        if let presence = try? String(contentsOf: dir.appendingPathComponent(pid), encoding: .utf8),
           presence.hasPrefix(presencePrefix),
           let recorded = Int64(presence.dropFirst(presencePrefix.count)) {
            return recorded != current
        }
        if let data = try? Data(contentsOf: dir.appendingPathComponent(pid + suffix)),
           let value = try? JSONDecoder().decode(Self.self, from: data) {
            return value.supervisorPID == process && value.supervisorStart != current
        }
        return false
    }

    /// Whether a monitored Codex registration can accept a line at its own terminal.
    static func supportsDirectSend(pid: String, dir: URL) -> Bool {
        sendMonitoringSupportsDirectSend(pid: pid, dir: dir.path)
    }
}

/// Why this session's account, model or reload cannot be changed (nil for a Claude session).
func sessionControlRefusal(pid: String, dir: URL) -> String? {
    sendMonitoringControlRefusal(pid: pid, dir: dir.path)?.message
}

/// The direct-input gate for a Codex supervisor, used by `tally session send` and by `tally session
/// clear`. The refusal comes whole from Rust: sentence, exit code and `--json` kind.
func sessionSendRefusalDetail(pid: String, dir: URL) -> FfiSendRefusal? {
    sendMonitoringSendRefusal(pid: pid, dir: dir.path)
}

func sessionSendRefusal(pid: String, dir: URL) -> String? {
    sessionSendRefusalDetail(pid: pid, dir: dir)?.message
}

// Called synchronously inside `sendMonitoringSupportedActions` and never kept, so the closure never crosses threads.
private final class CodexClearsProbe: FfiCodexClears, @unchecked Sendable {
    let ask: () -> Bool
    init(_ ask: @escaping () -> Bool) { self.ask = ask }
    func codexClears() -> Bool { ask() }
}

/// The answer to `sendLineAdmission`'s `clears`: whether a clear would reopen this Codex window (asked
/// only for a Codex clear). The same question `sessionSupportedActions` takes.
func sessionCodexClearsProbe(_ ask: @escaping () -> Bool) -> FfiCodexClears { CodexClearsProbe(ask) }

/// The status contract is capability-specific; Rust decides it. `codexClears` is asked only for a
/// session that can take a direct line (the caller reads the project default and the supervisor version).
func sessionSupportedActions(pid: String, dir: URL, codexClears: @escaping () -> Bool = { false }) -> [String] {
    sendMonitoringSupportedActions(pid: pid, dir: dir.path, clears: CodexClearsProbe(codexClears))
}
