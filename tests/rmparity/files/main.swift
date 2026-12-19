import Foundation

// Swift side of the files mode of tests/run-rmparity-tests.sh: the file-removal operations of
// package 5 (CLI link, completion, prompt commands, shim and .zshenv block, skill files). It is
// compiled with the source closure of tests/run-integrations-tests.sh and calls the REAL static
// functions; it adds no removal logic of its own.
//   files-oracle <root> <ops-file>
// Each line of the ops file is `<op> <path relative to root> ...`. One result line per op goes to
// stdout, in the vocabulary of the Rust side: `ok`, `ok true|false`, or `err <Unreadable|HalfOpenBlock|Io>`.
typealias Store = IntegrationsStore

let args = CommandLine.arguments
guard args.count == 3, let script = try? String(contentsOfFile: args[2], encoding: .utf8) else { exit(2) }
let root = args[1]
func url(_ rel: String) -> URL { URL(fileURLWithPath: root + "/" + rel) }

/// The error classes of the removal engine (plan 2.5): reading or parsing a file that is there, a
/// half-open `.zshenv` block, and everything else a delete or write can hit.
func errorClass(_ error: Error) -> String {
    if let ns = error as NSError?, ns.domain == "tally", ns.code == 2 { return "HalfOpenBlock" }
    if error is POSIXError { return "Unreadable" }
    if let cocoa = error as? CocoaError {
        switch cocoa.code {
        case .fileReadNoSuchFile, .fileReadNoPermission, .fileReadUnknown, .fileReadCorruptFile,
             .fileReadInapplicableStringEncoding: return "Unreadable"
        default: return "Io"
        }
    }
    return "Io"
}

func passLine(_ pass: (remembered: [String]?, failure: Error?)) -> String {
    let prefix = root + "/"
    let kept = pass.remembered.map { $0.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
        .joined(separator: ",") } ?? "nil"
    return "ok remembered=\(kept) failure=\(pass.failure.map(errorClass) ?? "nil")"
}

@MainActor
func run(_ op: String, _ a: [String]) -> String {
    do {
        switch op {
        case "cli-link": return "ok \(try Store.removeCLISymlink(at: url(a[0])))"
        case "completion": return "ok \(try Store.removeCompletionFile(at: url(a[0])))"
        case "prompt-command": try Store.removePromptCommand(in: url(a[0])); return "ok"
        case "prompt-every-name":
            try Store.removePromptCommandEveryName(in: url(a[0]), command: Store.tallyPromptCommand); return "ok"
        case "strip-block": try Store.stripBlock(in: url(a[0])); return "ok"
        case "skill-file": try Store.removeSkill(in: url(a[0])); return "ok"
        case "skill-files": try Store.removeSkillFiles(a.map(url)); return "ok"
        case "clear-former": return "ok \(try Store.clearFormerSkillFolders(besides: url(a[0])))"
        case "shim":
            // `shim <bin dir> <zshenv> <name>` is IntegrationsStore.removeShim(_:) minus the App
            // state around it (the instance method reads the real ~/.tally); the removals are the
            // real statics, the composing lines are pinned by the runner's source grep.
            let name = a[2]
            try Store.removeShimScript(at: url(a[0] + "/" + name))
            let anyLeft = Store.Shim.allCases.contains {
                Store.shimScriptMayRemain(url(a[0] + "/" + $0.rawValue))
            }
            if !anyLeft { try Store.stripBlock(in: url(a[1])) }
            return "ok"
        // The three receipt passes: `removalPass` with the `owes` of the row's detection. The first is
        // the real static; the other two restate the call composed inside an instance method (the
        // runner pins those lines, as for `shim`). Output: the receipt that is left and the failure.
        case "pass-completion": return passLine(Store.removeCompletionFiles(a.map { url($0).path }))
        case "pass-skill":
            return passLine(Store.removalPass(a.map { url($0).path }, owes: Store.skillPathOutstanding) {
                try Store.removeSkillFiles([URL(fileURLWithPath: $0)])
            })
        case "pass-command":
            let command = Store.tallyPromptCommand
            return passLine(Store.removalPass(a.map { url($0).path }, owes: {
                Store.promptCommandPathOutstanding($0, command: command)
            }) {
                try Store.removePromptCommandEveryName(in: URL(fileURLWithPath: $0), command: command)
            })
        default: exit(2)
        }
    } catch { return "err \(errorClass(error))" }
}

// The store's statics are main-actor isolated; top-level code of main.swift runs on the main thread.
MainActor.assumeIsolated {
    for (n, line) in script.split(separator: "\n").enumerated() {
        let words = line.split(separator: " ").map(String.init)
        print("\(n + 1) \(words.joined(separator: " ")) => \(run(words[0], Array(words.dropFirst())))")
    }
}
