import Foundation

// TEST-ONLY STAND-INS for the three pin symbols nativePinnedPeerAccepted names (TallyCLI/ClaudeNativeMessage.swift).
// Their real definitions (SessionInputPin.swift, exactPinStale, SendAddressPublish.swift's sendAddressStart) pull in
// the whole session-input and transcript layer, which this suite does not compile. Nothing in this suite reaches the
// pinned path (its only caller is MessageVerb.swift), and each stand-in traps when called, so a check that does
// reach it fails loudly instead of answering.
struct SessionInputPin {
    let ffi: FfiSendPin
}

func exactPinStale(_ pin: SessionInputPin) -> String? {
    fatalError("exactPinStale is a test stand-in; the native-message suite must not reach the pinned path")
}

func sendAddressStart(_ pid: pid_t) -> String? {
    fatalError("sendAddressStart is a test stand-in; the native-message suite must not reach the pinned path")
}

/// The kinds the refusals of one run were decided with (the full build records the same ending on the
/// trace, SessionModelReport.swift; this suite has no trace to read, so the stand-in notes each one).
nonisolated(unsafe) var notedRefusals: [FfiSendError] = []

/// The trace of the full build (SessionModelReport.swift), reduced to what the native path writes.
class SessionLineTrace {
    var end: FfiLineEnd?
    var said: String?
}

@discardableResult
func refuseLine(_ trace: SessionLineTrace?, _ kind: FfiSendError, _ message: String, exitCode: Int32 = 3, raw: Bool = false,
                wrote: FfiWritten = .nothing) -> Int32 {
    fputs(message + "\n", stderr)
    notedRefusals.append(kind)
    trace?.end = .refused(kind: kind, message: message)
    return exitCode
}

@discardableResult
func refuseLine(_ trace: SessionLineTrace?, _ refusal: FfiSendRefusal, raw: Bool = false, wrote: FfiWritten = .nothing) -> Int32 {
    refuseLine(trace, refusal.kind, refusal.message, exitCode: refusal.exitCode, wrote: wrote)
}
