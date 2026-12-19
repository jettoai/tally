import Darwin
import Foundation

// WHETHER A CODEX WINDOW CAN BE MESSAGED, AND IN WHICH THREAD.
//
// `codex queue --thread <id>` needs a home and a thread, never a terminal, so the answer is decoupled from
// the typing path (`inputTTY`, the window-status verdict). The judgement is Rust's (`codex_route`,
// rust/crates/session-send/src/codex_route.rs); this file only reads what it asks about: the registration,
// the binding the hook wrote, the first record of the rollout, the launch arguments, and the process table.
// Read-only, like every other reader of the supervisor state directory.

/// The first line of a rollout, read from its start only: a rollout can be hundreds of megabytes and its
/// first record is about 30 KB. nil when the file cannot be opened, or holds no complete first line.
func codexRolloutFirstLine(_ file: URL, limit: Int = 256 * 1024) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    guard let bytes = try? handle.read(upToCount: limit), let newline = bytes.firstIndex(of: 10) else { return nil }
    return String(decoding: bytes[..<newline], as: UTF8.self)
}

/// What the files and the process table say about one Codex supervisor, as `codex_route` asks for it.
func codexRouteFacts(pid: String, dir: URL = supervisorStateDir, windowsDir: URL = codexWindowsDir,
                     generation: (Int32) -> Int64? = SessionMonitoring.generation) -> FfiCodexFacts {
    let launchArgs = SessionLaunchRecord.read(pid: pid, dir: dir, isLive: { _ in true })?.args ?? []
    let monitoring = (try? Data(contentsOf: dir.appendingPathComponent(pid + SessionMonitoring.suffix)))
        .flatMap { try? JSONDecoder().decode(SessionMonitoring.self, from: $0) }
        .flatMap { $0.provider == "codex" && String($0.supervisorPID) == pid ? $0 : nil }
    let binding = (try? Data(contentsOf: dir.appendingPathComponent(pid + ".codex-binding")))
        .flatMap { try? JSONDecoder().decode(CodexSessionBinding.self, from: $0) }
    let rollout = monitoring.flatMap { home in
        binding.flatMap { codexTranscriptURL(path: $0.transcriptPath, home: home.home) }
    }
    let exists = rollout.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    let registration = monitoring.map { (m: SessionMonitoring) -> FfiCodexRegistration in
        var child: FfiProcessStamp?
        if let childPID = m.childPID, let childStart = m.childStart {
            child = FfiProcessStamp(pid: UInt32(clamping: childPID), startedAt: childStart)
        }
        return FfiCodexRegistration(
            home: m.home, nonce: m.nonce, supervisorCurrent: generation(m.supervisorPID) == m.supervisorStart,
            child: child, childStartedAtNow: m.childPID.flatMap(generation))
    }
    return FfiCodexFacts(
        registration: registration,
        binding: binding.map { FfiCodexBinding(nonce: $0.nonce, sessionId: $0.sessionID, transcriptPath: $0.transcriptPath) },
        rollout: FfiCodexRollout(underHome: rollout != nil, exists: exists,
                                 firstLine: exists ? rollout.flatMap { codexRolloutFirstLine($0) } : nil),
        launchArgs: launchArgs,
        // Only a hand-off or a clear in flight (`transitioning`) stops a message: a window record that never
        // reached `ready` (a window whose typing was never proved) says nothing about its thread.
        transitioning: monitoring?.windowId.flatMap { CodexWindowRecord.read($0, dir: windowsDir) }?.phase == .transitioning)
}

func codexRoute(pid: String, dir: URL = supervisorStateDir, windowsDir: URL = codexWindowsDir) -> FfiCodexRoute {
    sendCodexRoute(facts: codexRouteFacts(pid: pid, dir: dir, windowsDir: windowsDir))
}

/// The pair `tally message codex --home --thread` takes for a window, or nil with the reason code and note.
func codexMessageAddress(pid: String, dir: URL = supervisorStateDir, windowsDir: URL = codexWindowsDir)
    -> (home: String, thread: String)? {
    if case .ready(let home, let thread) = codexRoute(pid: pid, dir: dir, windowsDir: windowsDir) { return (home, thread) }
    return nil
}

/// The note a Codex window with no way in gets under `tally session list`: why its route is not ready, in the
/// words of that reason (never the typing path's, which says nothing about a queue). A route that is ready
/// has `native_message` in SEND and so never asks.
func codexListRefusal(pid: String, dir: URL = supervisorStateDir) -> String? {
    if case .notReady(_, let note) = codexRoute(pid: pid, dir: dir) { return note }
    return sessionSendRefusal(pid: pid, dir: dir)
}
/// The rollout a Codex window's binding names, under its home: where the receipt is read.
func codexRolloutFile(pid: String, dir: URL = supervisorStateDir) -> URL? {
    guard let monitoring = (try? Data(contentsOf: dir.appendingPathComponent(pid + SessionMonitoring.suffix)))
              .flatMap({ try? JSONDecoder().decode(SessionMonitoring.self, from: $0) }),
          let binding = (try? Data(contentsOf: dir.appendingPathComponent(pid + ".codex-binding")))
              .flatMap({ try? JSONDecoder().decode(CodexSessionBinding.self, from: $0) }) else { return nil }
    return codexTranscriptURL(path: binding.transcriptPath, home: monitoring.home)
}

/// The rollout of a thread a caller names by `--home` and `--thread` (the explicit grammar, which `ty` uses): found
/// through a supervisor's binding of that thread, and only if it lies under that home. nil when no window of this
/// machine is bound to it, in which case no receipt is read.
func codexRolloutFile(home: String, thread: String, dir: URL = supervisorStateDir) -> URL? {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    for name in names where name.hasSuffix(".codex-binding") {
        guard let binding = (try? Data(contentsOf: dir.appendingPathComponent(name)))
                  .flatMap({ try? JSONDecoder().decode(CodexSessionBinding.self, from: $0) }),
              binding.sessionID.lowercased() == thread.lowercased(),
              let url = codexTranscriptURL(path: binding.transcriptPath, home: home) else { continue }
        return url
    }
    return nil
}
