import Compression
import Darwin
import Foundation

// Both ends must understand the checkpoint. This is independent of the
// supervisor floor: an incompatible target never warrants stopping a child.
private let liveProtocol = 1
private let maxSnapshotBytes = 8 * 1024 * 1024
private let maxPacketBytes = 192 * 1024

private struct LiveImage {
    let executable: URL
    let identifier: String
    let version: String
    init(executable: URL, identifier: String, version: String) {
        self.executable = executable
        self.identifier = identifier
        self.version = version
    }

    init?(_ url: URL?) {
        guard let url, url.lastPathComponent == "tally",
              url.deletingLastPathComponent().lastPathComponent == swiftCLIDirectoryName,
              let info = installedInfoPlist(executable: url),
              info["TallyLiveUpgradeProtocol"] as? Int == liveProtocol,
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty,
              let version = info["CFBundleShortVersionString"] as? String else { return nil }
        executable = url
        identifier = id
        self.version = version
    }
}

private struct LiveEnvelope: Codable {
    let revision: Int
    let owner: pid_t
    let ownerStart: Int64
    let child: pid_t
    let childStart: Int64
    let provider: String
    let keeping: [Int32]
    let target: String
    let installedPath: String
    let identifier: String
    let payload: Data

    // The state may include a partial transcript or terminal sequence. Keep
    // it off disk and cap both ends, including the decoded allocation.
    func packed() -> Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let raw = try? encoder.encode(self), raw.count <= maxSnapshotBytes else { return nil }
        var length = UInt32(raw.count).littleEndian
        var result = Data(bytes: &length, count: 4)
        var output = [UInt8](repeating: 0, count: maxPacketBytes - 4)
        let capacity = output.count
        let count = raw.withUnsafeBytes { input in
            compression_encode_buffer(&output, capacity, input.bindMemory(to: UInt8.self).baseAddress!,
                                      raw.count, nil, COMPRESSION_LZFSE)
        }
        guard count > 0 else { return nil }
        result.append(contentsOf: output.prefix(count))
        return result
    }

    static func unpack(_ data: Data) -> Self? {
        guard data.count > 4, data.count <= maxPacketBytes else { return nil }
        let size = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard (1...maxSnapshotBytes).contains(size) else { return nil }
        var raw = [UInt8](repeating: 0, count: size + 1)
        let count = data.withUnsafeBytes { input in
            compression_decode_buffer(&raw, size + 1, input.bindMemory(to: UInt8.self).baseAddress! + 4,
                                      data.count - 4, nil, COMPRESSION_LZFSE)
        }
        guard count == size else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: Data(raw.prefix(size)))
    }
}

// Only the resident main thread accesses this state. Resolve the installed
// path once before Sparkle can move the old bundle out of the way.
nonisolated(unsafe) private var currentLiveImage: LiveImage?
nonisolated(unsafe) private(set) var adoptedSupervisorVersion: String?
nonisolated(unsafe) private var nextLiveCheck = 0.0
nonisolated(unsafe) private var failedTarget: String?
nonisolated(unsafe) private var attemptDelay = 0.0
nonisolated(unsafe) private var previousLiveMask: sigset_t?

func prepareLiveUpgrade() {
    currentLiveImage = LiveImage(Bundle.main.executableURL?.resolvingSymlinksInPath())
    residentUpgradeProtocol = currentLiveImage == nil ? nil : liveProtocol
    nextLiveCheck = ProcessInfo.processInfo.systemUptime + Double(getpid() % 5)
}

func finishLiveUpgradeSignals() {
    guard var mask = previousLiveMask else { return }
    previousLiveMask = nil
    pthread_sigmask(SIG_SETMASK, &mask, nil)
}

// A return always leaves ownership with the old loop. In particular a
// frozen provider must thaw on return, even if the decoder rejected it.
func attemptLiveUpgrade<State: Encodable>(provider: String, child: pid_t,
                                          terminating: () -> Bool, snapshot: () -> (State, [Int32])?) {
    guard let current = currentLiveImage, child > 1 else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now >= nextLiveCheck else { return }
    nextLiveCheck = now + 5
    guard let next = LiveImage(current.executable), next.identifier == current.identifier,
          isNewerBuild(next.version, than: current.version),
          readSelfUpdateRoutineSettings().routine,
          let start = SessionMonitoring.generation(getpid()),
          let born = SessionMonitoring.generation(child),
          let (state, fds) = snapshot() else { return }
    // A busy machine may take longer to start the decoder than the
    // deadline allows. Retry promptly, then back off on a persistent failure.
    attemptDelay = failedTarget == next.version ? min(60, attemptDelay * 2) : 5
    failedTarget = next.version
    nextLiveCheck = now + attemptDelay
    guard let payload = try? JSONEncoder().encode(state) else { return }
    let envelope = LiveEnvelope(revision: liveProtocol, owner: getpid(), ownerStart: start,
                                child: child, childStart: born, provider: provider, keeping: fds,
                                target: next.version, installedPath: current.executable.path, identifier: next.identifier, payload: payload)
    guard let bytes = envelope.packed(),
          let prepared = liveSupervisorPrepare(path: current.executable.path, packet: bytes,
                                               child: UInt32(child), start: born, keep: fds) else { return }
    // The old handler may have received a termination request during
    // serialization or preflight. Never discard it by replacing the image.
    var block = sigset_t(), previous = sigset_t()
    sigemptyset(&block)
    sigaddset(&block, SIGTERM)
    sigaddset(&block, SIGHUP)
    guard pthread_sigmask(SIG_BLOCK, &block, &previous) == 0 else { return }
    defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
    guard !terminating() else { return }
    prepared.replace(previousMask: previous)
}

func liveUpgradeCommand(_ args: [String]) -> Bool {
    args == ["__tally-live-check"] || (args.count == 3 && args.first == "__tally-live-adopt")
}

func runLiveUpgrade(_ args: [String]) -> Never {
    let check = args.count == 1
    guard let fd = check ? STDIN_FILENO : Int32(args[1]), check || fd > 2,
          let data = liveSupervisorReceive(fd: fd), let envelope = LiveEnvelope.unpack(data),
          envelope.revision == liveProtocol, envelope.child > 1,
          envelope.owner == (check ? getppid() : getpid()),
          SessionMonitoring.generation(envelope.owner) == envelope.ownerStart,
          envelope.keeping.allSatisfy({ $0 >= 3 && $0 != fd }),
          Set(envelope.keeping).count == envelope.keeping.count else { exit(1) }
    if check {
        guard let image = currentLiveImage, image.identifier == envelope.identifier,
              image.version == envelope.target, image.executable.path == envelope.installedPath,
              SessionMonitoring.generation(envelope.child) == envelope.childStart else { exit(1) }
    } else {
        close(fd)
        guard let mask = sigset_t(args[2]),
              liveSupervisorAdopt(child: UInt32(envelope.child), start: envelope.childStart,
                                  keep: envelope.keeping) else { exit(1) }
        // The kernel ran the preflighted directory by file ID. Keep
        // watching the installed path, even after that directory moves.
        let installed = URL(fileURLWithPath: envelope.installedPath)
        residentExecutable = installed
        currentLiveImage = LiveImage(executable: installed, identifier: envelope.identifier, version: envelope.target)
        adoptedSupervisorVersion = envelope.target
        residentUpgradeProtocol = liveProtocol
        previousLiveMask = mask
        adoptedSupervisorStart = envelope.ownerStart
    }
    let valid: Bool
    switch envelope.provider {
    case "claude":
        valid = restoreClaudeLiveUpgrade(payload: envelope.payload, child: envelope.child,
                                         keeping: envelope.keeping, validateOnly: check)
    case "codex":
        valid = restoreCodexLiveUpgrade(payload: envelope.payload, child: envelope.child,
                                        start: envelope.childStart, keeping: envelope.keeping, validateOnly: check)
    default: exit(1)
    }
    // Successful adoption enters the provider's original loop, never here.
    exit(check && valid ? 73 : 1)
}
