import Foundation

// Swift side of the ops6 mode of tests/run-rmparity-tests.sh, compiled with the source closure of
// tests/run-integrations-tests.sh so that it runs the REAL removal functions:
//   ops6-oracle mcp <file> <perturb> <result>   IntegrationsStore.removeMCPServer (perturb 0) or
//                                               editClaudeState with a closure that appends a newline
//                                               to the file during each of the first <perturb> reads
//   ops6-oracle codex <root> <result>           CodexSessionHooks.remove(root:)
//   ops6-oracle harness <root> <result>         HarnessTools.remove(root)
//   ops6-oracle replace <path> <expected|-> <replacement|-> <result>   HarnessIO.replace
// The outcome class (not the message) goes to <result>; the Rust probe writes the same classes.
let args = CommandLine.arguments

func harnessErrorName(_ error: Error) -> String {
    if let failure = error as? HarnessInstallFailure {
        switch failure.kind {
        case .removalIncomplete: return "removal-incomplete[" + failure.causes.map(harnessErrorName).joined(separator: ",") + "]"
        case .homesNotAbsolute: return "homes-not-absolute"
        case .invalidToolsReceipt: return "invalid-tools-receipt"
        case .backupMismatch: return "backup-mismatch"
        case .skillModified: return "skill-modified"
        case .hookStructureChanged: return "hook-structure-changed"
        case .hookGroupStructureChanged: return "hook-group-structure-changed"
        case .tallyHookModified: return "tally-hook-modified"
        default: return "harness-install-failure-other"
        }
    }
    if error is HarnessLockError { return "lock-open" }
    if let harness = error as? HarnessError {
        let text = harness.message
        if text.hasPrefix("Review the owner of this symbolic link") { return "harness:symlink" }
        if text.hasPrefix("File changed") { return "harness:changed" }
        if text.hasPrefix("Not a readable regular file") || text.hasPrefix("File exceeds the size limit") { return "harness:not-regular" }
        if text.hasPrefix("Another Tally operation") { return "harness:busy" }
        if text == "Expected a JSON object." { return "harness:expected-object" }
        return "foundation-error"
    }
    return "foundation-error"
}

func appendNewline(_ url: URL) {
    guard let handle = try? FileHandle(forWritingTo: url) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data("\n".utf8))
}

var outcome = ""
var resultPath = args.last ?? ""
guard args.count >= 3 else { exit(2) }

switch args[1] {
case "mcp":
    guard args.count == 5 else { exit(2) }
    let file = URL(fileURLWithPath: args[2])
    let perturb = Int(args[3]) ?? 0
    do {
        // removeMCPServer and editClaudeState are main-actor isolated (the store is); this tool is
        // single threaded, so asserting the isolation is exact.
        let changed: Bool = try MainActor.assumeIsolated {
            if perturb == 0 { return try IntegrationsStore.removeMCPServer(in: file) }
            var seen = 0
            return try IntegrationsStore.editClaudeState(file) { state in
                seen += 1
                let edited = IntegrationsStore.stateWithoutMCPServer(state)
                if seen <= perturb { appendNewline(file) }
                return edited
            }
        }
        outcome = "ok:\(changed)"
    } catch {
        let nsError = error as NSError
        outcome = nsError.domain == "tally" && nsError.code == 6 ? "unreadable" : "foundation-error"
    }
case "codex":
    guard args.count == 4 else { exit(2) }
    do {
        try CodexSessionHooks.remove(root: URL(fileURLWithPath: args[2]))
        outcome = "ok"
    } catch {
        switch (error as? CodexSessionHooks.Failure)?.kind {
        case .invalidDocument?: outcome = "invalid-document"
        case .invalidHooksObject?: outcome = "invalid-hooks-object"
        case .invalidEventRemovalPending?: outcome = "invalid-event-removal-pending"
        case .cannotLock?: outcome = "cannot-lock"
        default: outcome = "foundation-error"
        }
    }
case "harness":
    guard args.count == 4 else { exit(2) }
    do {
        try HarnessTools.remove(args[2])
        outcome = "ok"
    } catch {
        outcome = harnessErrorName(error)
    }
case "replace":
    guard args.count == 6 else { exit(2) }
    func contents(_ path: String) -> Data? { path == "-" ? nil : FileManager.default.contents(atPath: path) }
    do {
        try HarnessIO.replace(args[2], expected: contents(args[3]), with: contents(args[4]))
        outcome = "ok"
    } catch {
        outcome = harnessErrorName(error)
    }
default:
    exit(2)
}
do { try outcome.write(toFile: resultPath, atomically: false, encoding: .utf8) } catch { exit(2) }
