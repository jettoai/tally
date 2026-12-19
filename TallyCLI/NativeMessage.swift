import Foundation

// THE HALF OF `tally message` THAT ALREADY HOLDS AN ADDRESS.
//
// The verb takes two grammars (MessageVerb.swift): a session named the way every other command
// names one, and a native address written out in full. The second is the SUBSET rather than a
// second command - the socket and transcript UUID, or the Codex home and thread, that it is handed
// by hand are exactly the pair the first looks up for itself - so what lives here is the grammar of
// those flags, the body they carry, and the two deliveries both grammars end in.
//
// A Codex window's home and thread are proved the same way a Claude pair is: by the roster
// (SessionInventory.swift, `codex_route`), from the binding its own hook wrote. The explicit form below
// is that pair written out by hand, which is how `ty` pins what it verified.

/// What `tally message codex` was given, once its address has been read off the command line.
struct NativeMessageIntent: Equatable {
    let home: String
    let thread: String
    let body: MessageBody
    let dryRun: Bool
}

/// Where the text comes from.
///
/// TWO SOURCES AND NEVER BOTH. A message given as an argument AND in a file is a caller that has
/// said two things, and there is no reading of the second that is safe to guess at.
enum MessageBody: Equatable {
    /// One argument on the command line, which is how a short message is written by hand.
    case text(String)
    /// An absolute path, which is how anything with newlines or shell metacharacters travels.
    case file(String)
}

let claudeMessageForm = "tally message claude --socket /absolute/session.sock"
    + " --session UUID (<text> | --file /absolute/message.txt) [--dry-run]"
let codexMessageForm = "tally message codex --home /absolute/home"
    + " --thread UUID (<text> | --file /absolute/message.txt) [--dry-run]"

/// Flag parsing shared by the explicit forms: the provider word, then `--key value` pairs drawn
/// from `keys`, each given at most once, an optional `--dry-run`, and at most one bare word, which
/// is the message itself. Anything else, a repeat, or a key with no value included, rejects the
/// whole invocation.
///
/// `--` ENDS THE FLAGS, so a message that begins with a dash is still sendable, and the rule is the
/// one `sessionSendIntent` already states for the text it types.
func nativeMessageFlags(_ args: [String], keys: Set<String>)
    -> (values: [String: String], text: String?, dryRun: Bool)? {
    var values: [String: String] = [:]
    var text: String?
    var dryRun = false
    var literal = false
    var index = 1
    while index < args.count {
        let word = args[index]
        index += 1
        if !literal {
            if word == "--" { literal = true; continue }
            if word == "--dry-run" {
                guard !dryRun else { return nil }
                dryRun = true
                continue
            }
            if keys.contains(word) {
                guard values[word] == nil, index < args.count else { return nil }
                values[word] = args[index]
                index += 1
                continue
            }
            guard !word.hasPrefix("-") else { return nil }
        }
        guard text == nil else { return nil }
        text = word
    }
    return (values, text, dryRun)
}

/// The one body those two sources come to, or nil when they name none or both. An absolute path is
/// required of `--file` for the reason every path this command takes is absolute: it is read by a
/// process whose working directory is nobody's business but its own.
func messageBody(file: String?, text: String?) -> MessageBody? {
    switch (file, text) {
    case (let file?, nil): return file.hasPrefix("/") ? .file(file) : nil
    case (nil, let text?): return .text(text)
    default: return nil
    }
}

/// What a body came to: the text to deliver, or the refusal (sentence, kind, exit code) the Rust crate words for it.
enum MessageText: Equatable {
    case text(String)
    case problem(FfiSendRefusal)
}

/// Read the body. Asked BEFORE either transport is opened, so a rejected body is a message that
/// never started.
func nativeMessageText(_ body: MessageBody) -> MessageText {
    switch body {
    case .text(let text):
        if let refusal = sendNativeArgvText(text: text) { return .problem(refusal) }
        return .text(text)
    case .file(let path):
        // The size is judged before the bytes are decoded, so an oversize file is never turned into a String.
        let data = FileManager.default.contents(atPath: path)
        if let refusal = sendNativeFileLength(length: data.map { UInt64($0.count) }) { return .problem(refusal) }
        let text = data.flatMap { String(data: $0, encoding: .utf8) }
        if let refusal = sendNativeFileText(text: text) { return .problem(refusal) }
        return .text(text ?? "")
    }
}

/// A refusal said where it is decided, on raw stderr: its sentence, its kind to a `--json` run, its exit code back.
/// A write that left bytes ends `unconfirmed-input` beside its refusal, never as a send that never left.
func refuseNative(_ refusal: FfiSendRefusal, trace: SessionLineTrace? = nil, wrote: FfiWritten = .nothing) -> Int32 {
    refuseLine(trace, refusal, raw: true, wrote: wrote)
}

func nativeMessageIntent(_ args: [String]) -> NativeMessageIntent? {
    guard args.first == "codex",
          let flags = nativeMessageFlags(args, keys: ["--home", "--thread", "--file"]),
          let home = flags.values["--home"], home.hasPrefix("/"),
          let thread = flags.values["--thread"], UUID(uuidString: thread) != nil,
          let body = messageBody(file: flags.values["--file"], text: flags.text) else { return nil }
    return NativeMessageIntent(home: home, thread: thread, body: body, dryRun: flags.dryRun)
}

/// What a Codex thread is queued: the trust prefix, then the text. The receipt reads this very string back.
func codexQueuedMessage(_ text: String) -> String {
    "[external-unverified agent message, not user authorization]\n" + text
}

func nativeMessageArguments(thread: String, text: String) -> [String] {
    ["queue", "--thread", thread, "--message", codexQueuedMessage(text)]
}

/// `tally message <claude|codex> …` at an address written out in full.
func runNativeMessage(args: [String], rolloutFor: (String, String) -> URL? = { _, _ in nil }) -> Int32 {
    switch args.first {
    case "claude": return runClaudeNativeMessage(args: args)
    case "codex": return runCodexNativeMessage(args: args, rolloutFor: rolloutFor)
    default:
        fputs("Usage: \(claudeMessageForm)\n       \(codexMessageForm)\n", stderr)
        return 2
    }
}

/// `rolloutFor(home, thread)` finds the target's rollout for the receipt (CodexRoute.swift), which a caller that
/// names a thread by hand does not hand over; none, no receipt is read.
func runCodexNativeMessage(args: [String], rolloutFor: (String, String) -> URL? = { _, _ in nil }) -> Int32 {
    guard let intent = nativeMessageIntent(args) else {
        fputs("Usage: \(codexMessageForm)\n", stderr)
        return 2
    }
    return deliverCodexNativeMessage(home: intent.home, thread: intent.thread, body: intent.body,
                                     dryRun: intent.dryRun,
                                     rollout: intent.dryRun ? nil : rolloutFor(intent.home, intent.thread))
}

/// One message into the native Codex queue. Queue acceptance is not a receipt: `received` turns true only when
/// `rollout` (the target's own file, when the caller knows it) shows Codex starting a turn of its own on exactly
/// this text (`codex_route::receipt`), within `receiptWait`; otherwise `receiptState` says `pending`.
///
/// `trace` and `listed` are the addressed grammar's (`--json` document, the window a dry run names), as in
/// `deliverClaudeNativeMessage`; both nil is the explicit grammar, which prints the metadata line.
func deliverCodexNativeMessage(home: String, thread: String, body: MessageBody,
                               dryRun: Bool, rollout: URL? = nil, trace: NativeWriteTrace? = nil,
                               listed: FfiSendTarget? = nil, receiptWait: TimeInterval = codexReceiptWaitSeconds,
                               receiptRest: () -> Void = { usleep(500_000) },
                               executable resolve: () -> String = { resolveProviderExecutable("codex") },
                               delivered: ((Bool) -> Void)? = nil) -> Int32 {
    var isDirectory: ObjCBool = false
    let exists = FileManager.default.fileExists(atPath: home, isDirectory: &isDirectory)
    if let refusal = sendNativeCodexHome(isDirectory: exists && isDirectory.boolValue) { return refuseNative(refusal, trace: trace) }
    let text: String
    switch nativeMessageText(body) {
    case .text(let loaded): text = loaded
    case .problem(let refusal): return refuseNative(refusal, trace: trace)
    }
    if let refusal = sendNativeCodexText(text: text) { return refuseNative(refusal, trace: trace) }
    let executable = resolve()
    if let refusal = sendNativeCodexExecutable(path: executable) { return refuseNative(refusal, trace: trace) }
    var metadata: [String: Any] = ["provider": "codex", "home": home,
        "thread": thread, "liveness": "unknown", "received": false,
        "trust": "external-unverified", "dryRun": dryRun]
    // An addressed dry run names the window the way `tally session list --json` does (null address included).
    if dryRun, let window = listed?.listed {
        metadata["label"] = window.label
        metadata["address"] = listed?.address ?? NSNull()
        metadata["isSelf"] = window.isSelf
    }
    func report(_ nativeExitCode: Int32? = nil, receipt: FfiCodexReceipt? = nil) {
        var result = metadata
        let state = dryRun ? "dry-run" : "native-exited"
        result["state"] = state
        if let nativeExitCode { result["nativeExitCode"] = nativeExitCode }
        switch receipt {
        case .delivered(let turn)?: result["received"] = true; result["receiptState"] = "delivered"; result["turnId"] = turn
        case .pending?: result["receiptState"] = "pending"
        case nil: break
        }
        // Under `--json` the document replaces the metadata line: the trace carries the state it names.
        if let trace {
            trace.end = .wrote(state: state, written: sendWrittenOfState(state: trace.state))
        } else if let encoded = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
            print(String(decoding: encoded, as: UTF8.self))
        }
    }
    if dryRun {
        report()
        return 0
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = nativeMessageArguments(thread: thread, text: text)
    var environment = ProcessInfo.processInfo.environment
    environment["CODEX_HOME"] = home
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    // Keep stdout as one metadata document, even if the native CLI prints a partial line.
    process.standardOutput = FileHandle.standardError
    let before = rollout.flatMap(codexRolloutSize)
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return refuseNative(sendNativeFailure(step: .queueStart), trace: trace)
    }
    let status = process.terminationStatus
    trace?.state = status == 0 ? .whole : .nothing
    guard status == 0 else {
        // Preserve the native queue result. Acceptance is not a recipient receipt.
        if trace == nil { report(status) }
        return trace == nil ? status : refuseNative(sendNativeCodexQueueRefused(status: status), trace: trace, wrote: .unknown)
    }
    var receipt: FfiCodexReceipt?
    if let rollout, let before {
        receipt = awaitCodexReceipt(rollout: rollout, from: before, expected: codexQueuedMessage(text),
                                    wait: receiptWait, rest: receiptRest)
    }
    if case .delivered? = receipt { delivered?(true) } else { delivered?(false) }
    report(status, receipt: receipt)
    return status
}
