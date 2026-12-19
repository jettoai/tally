import Foundation

// TEST SUPPORT ONLY: what a send printed, held back so a suite can read it. The product no longer
// captures anything (every exit records how it ended in `SessionLineTrace.end`); a suite that wants the
// words a run said, on which stream, still can.

private final class HeldWarnings: @unchecked Sendable {
    var warnings: [String] = []
}

/// Redirect one file descriptor into a private file, and read it back (and put it back) later.
private struct HeldDescriptor {
    let target: Int32
    let saved: Int32
    let fd: Int32
    let path: String

    init?(_ target: Int32) {
        fflush(nil)
        let saved = dup(target)
        let path = NSTemporaryDirectory() + "tally-send-\(getpid())-\(target)-\(UUID().uuidString)"
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard saved >= 0, fd >= 0 else {
            if saved >= 0 { close(saved) }
            if fd >= 0 { close(fd); unlink(path) }
            return nil
        }
        dup2(fd, target)
        (self.target, self.saved, self.fd, self.path) = (target, saved, fd, path)
    }

    /// Put the descriptor back and return what was written to it.
    func release() -> String {
        fflush(nil)
        dup2(saved, target)
        close(saved)
        lseek(fd, 0, SEEK_SET)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        close(fd)
        unlink(path)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Run `body` with stdout held back and stderr recorded then handed on unchanged, and give back what it
/// returned and wrote. `warnings` are the `warn()` calls; `err` is everything that reached stderr.
func captureSendOutput(_ body: () -> Int32) -> (rc: Int32, out: String, warnings: [String], err: String) {
    let held = HeldWarnings()
    let previous = warnTee
    warnTee = { held.warnings.append($0) }
    defer { warnTee = previous }
    let heldOut = HeldDescriptor(1)
    let heldErr = HeldDescriptor(2)
    let rc = body()
    let err = heldErr?.release() ?? ""
    let out = heldOut?.release() ?? ""
    if !err.isEmpty { FileHandle.standardError.write(Data(err.utf8)) }
    return (rc, out, held.warnings, err)
}

/// The kind of a refusal ending, nil for any other ending.
func refusedKind(_ end: FfiLineEnd?) -> FfiSendError? {
    if case .refused(let kind, _)? = end { return kind }
    return nil
}
