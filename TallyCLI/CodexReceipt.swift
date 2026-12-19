import Darwin
import Foundation


// THE RECEIPT OF A QUEUED MESSAGE, read back from the target's own rollout (`codex_route::receipt`).

/// How long a send waits for the target to take the message. A window that is idle starts its turn within
/// seconds (4 s on 2026-12-18); a busy one takes it when its turn ends, which can be long (44 minutes), and
/// is then reported `pending`, which is the truth and not a failure.
let codexReceiptWaitSeconds: TimeInterval = 12

func codexRolloutSize(_ file: URL) -> UInt64? {
    (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? UInt64
}

/// What the rollout gained since `offset`, capped so a runaway turn cannot make this read it all.
func codexRolloutAppended(_ file: URL, from offset: UInt64, limit: Int = 8 * 1024 * 1024) -> String {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
    defer { try? handle.close() }
    guard (try? handle.seek(toOffset: offset)) != nil, let bytes = try? handle.read(upToCount: limit) else { return "" }
    return String(decoding: bytes, as: UTF8.self)
}

func awaitCodexReceipt(rollout: URL, from offset: UInt64, expected: String, wait: TimeInterval,
                       now: () -> Date = Date.init, rest: () -> Void = { usleep(500_000) }) -> FfiCodexReceipt {
    let deadline = now().addingTimeInterval(wait)
    while true {
        let receipt = sendCodexReceipt(appended: codexRolloutAppended(rollout, from: offset), expected: expected)
        if case .delivered = receipt { return receipt }
        if now() >= deadline { return receipt }
        rest()
    }
}

