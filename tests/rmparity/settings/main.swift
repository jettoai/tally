import Foundation

// Swift side of the settings mode of tests/run-rmparity-tests.sh, compiled together with the source
// closure of tests/run-integrations-tests.sh so that it calls the REAL static removal functions of
// IntegrationsStore (no removal logic is written here). One call per run:
//   settings-oracle <root> <op> [args...]      paths in args are relative to <root>
// It prints what the Rust probe prints (rust/crates/integrations/src/bin/parity_probe/settings.rs);
// the runner then compares the two outputs and the two resulting file trees.
let args = CommandLine.arguments
guard args.count >= 4 else { exit(2) }
let root = URL(fileURLWithPath: args[1], isDirectory: true)
let op = args[2]
let rest = Array(args[3...])
func at(_ rel: String) -> URL { root.appendingPathComponent(rel) }

func kind(_ error: Error) -> String {
    let e = error as NSError
    guard e.domain == "tally" else { return "io" }
    // `removalPass` keeps an owed path with its own error, which shares code 7 with the encoding one.
    if e.code == 7, e.localizedDescription.contains("Removal is incomplete") { return "incomplete" }
    return e.code == 5 ? "unreadable" : e.code == 7 ? "encoding" : "other"
}

/// A call that returns Bool says whether the file changed; a Void one prints a bare ok.
@MainActor func settle(_ body: @MainActor () throws -> Bool?) {
    do { let changed = try body(); print(changed.map { "ok changed=\($0)" } ?? "ok") } catch { print("err:\(kind(error))") }
}

func pass(_ result: (remembered: [String]?, failure: Error?)) {
    let prefix = root.path + "/"
    let remembered = result.remembered.map { $0.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
        .joined(separator: ",") } ?? "nil"
    print("remembered=\(remembered) failure=\(result.failure.map(kind) ?? "nil")")
}

// The store's statics are main actor isolated; a script's top level is not.
@MainActor func run() {
let tally = IntegrationsStore.tallyPromptCommand
switch (op, rest.count) {
case ("agent", 1): settle { try IntegrationsStore.removeAgentHooks(in: at(rest[0])); return nil }
case ("knock", 1): settle { try IntegrationsStore.removeKnockHooks(in: at(rest[0])); return nil }
case ("artifact", 1): settle { try IntegrationsStore.removeArtifactHook(in: at(rest[0])); return nil }
case ("notification", 1): settle { try IntegrationsStore.removeNotificationHook(in: at(rest[0])) }
case ("prompt", 1): settle { try IntegrationsStore.removePromptHook(in: at(rest[0]), hook: tally) }
case ("prompt-matcher", 2): settle { try IntegrationsStore.removePromptHook(in: at(rest[0]), hook: tally, matcher: rest[1]) }
case ("prompt-every", 1): settle { try IntegrationsStore.removePromptHookEveryName(in: at(rest[0]), hook: tally) }
case ("statusline", 2): settle { try IntegrationsStore.removeStatusLine(in: at(rest[0]), command: rest[1]) }
case ("from-agent", _): pass(IntegrationsStore.removeAgentHooks(from: rest.map(at)))
case ("from-knock", _): pass(IntegrationsStore.removeKnockHooks(from: rest.map(at)))
case ("from-artifact", _): pass(IntegrationsStore.removeArtifactHook(from: rest.map(at)))
case ("from-notification", _): pass(IntegrationsStore.removeNotificationHook(from: rest.map(at)))
default: exit(2)
}
}
MainActor.assumeIsolated { run() }
