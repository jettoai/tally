// THE CENTRAL `--help` GATE. Asked how a command is used, `tally` prints the usage and exits 0 BEFORE
// the dispatch, because most subcommands do not read `--help` at all: `tally update --help` used to
// open the app and ask it to check for updates, `tally chrome run --help` started a paid background
// Claude with "--help" as the task, `tally project clear --help` cleared the profile. One gate in
// front of the dispatch (main.swift, first statement of the Entry section) instead of an
// `if args.contains("--help")` at every entry that somebody has to remember to add.
//
// WHICH WORDS THE GATE KNOWS is `cliHelpEntries` (plus `OverlayCLI.helpEntries` for a private build)
// and `cliHelpExempt`. Every root word of the dispatch is in exactly one of the two, and
// tests/helpgate reads the dispatch source and this table (via `tally __help-paths`) and fails when
// they disagree, so a new command that is not registered here turns that suite red.
//
// SAFETY COMES FROM THE LONGEST REGISTERED PREFIX: a registered first word is enough to stop
// `tally <word> <anything deeper> --help` from running, the deeper path only makes the usage more
// precise. Provider passthrough (`claude`, `codex`, `start`, `resume`) is exempt on purpose: the
// flag belongs to the provider's CLI. Everything after a bare `--` is never looked at.
import Foundation

extension CLIHelpEntry {
    /// The common case: the usage is the part of `tallyUsage` that describes `path`.
    init(_ path: [String], scan: CLIHelpScan = .anywhere) {
        self.init(path, scan: scan, usage: { usageSection(path) })
    }
}

/// The text of `tallyUsage` that describes `path`: the block, else its parent's block, else an honest
/// one-liner (Rust, sys/src/route.rs).
func usageSection(_ path: [String], in text: String = tallyUsage) -> String {
    entryUsageSection(path: path, text: text)
}

/// Root words (and one second-level word) the gate leaves alone on purpose, each with the reason the
/// lock demands.
let cliHelpExempt: [(path: [String], kind: String, reason: String)] = [
    (["claude"], "passthrough", "arguments belong to the provider CLI, which answers its own --help"),
    (["codex"], "passthrough", "arguments belong to the provider CLI (model-resolve is registered)"),
    (["start"], "passthrough", "launches the provider CLI with the user's arguments"),
    (["resume"], "passthrough", "launches the provider CLI with the user's arguments"),
    (["launch-dir"], "passthrough", "the PATH shim hands it the arguments typed to the provider"),
    (["launch-reserve"], "passthrough", "the PATH shim hands it the arguments typed to the provider"),
    ([resuperviseCommand], "passthrough", "carries the original supervisor command line"),
    (["hook-tally"], "internal", "called by Claude Code with a fixed argument, payload on stdin"),
    (["claude-session-hook"], "internal", "called by Claude Code SessionStart, payload on stdin, environment names the spawn"),
    (["hook-notify"], "internal", "called by Claude Code with a fixed argument, payload on stdin"),
    (["hook-agents"], "internal", "called by Claude Code with a fixed argument, payload on stdin"),
    (["hook-knock"], "internal", "called by Claude Code with a fixed argument, payload on stdin"),
    (["hook-artifact"], "internal", "retired hook, still called by older registrations"),
    (["hook-switch"], "internal", "pre-merge hook, still called by older registrations"),
    (["hook-model"], "internal", "pre-merge hook, still called by older registrations"),
    (["codex-hook"], "internal", "called by Codex with a fixed argument, payload on stdin"),
    (["codex-session-hook"], "internal", "called by Codex with a fixed argument, payload on stdin"),
    (["codex-session-status"], "internal", "not in help; an unknown flag already answers with usage and exit 2"),
    (["codex-update"], "internal", "not in help; an unknown flag already answers with usage and exit 2"),
    ([mcpServeCommand], "internal", "the MCP server behind the native pickers, speaks on stdio"),
    (["statusline"], "internal", "Claude Code runs it for the status line, payload on stdin"),
    (["completion", "data"], "internal", "the completion script's pipe, deliberately not in help"),
    (["__help-paths"], "internal", "this gate's table, read by tests/helpgate"),
    (["help"], "rootHelp", "the dispatch's own root help"),
    (["--help"], "rootHelp", "the dispatch's own root help"),
    (["-h"], "rootHelp", "the dispatch's own root help"),
    (["--skill"], "rootHelp", "prints the agent manual that ships in the entry's Rust, no side effect"),
    (["pool"], "proStub", "the public build prints a pointer to the paid build and exits 2, no side effect"),
    (["run"], "proStub", "the public build prints a pointer to the paid build and exits 2, no side effect"),
]

let cliHelpEntries: [CLIHelpEntry] = [
    CLIHelpEntry(["status"]),
    CLIHelpEntry(["best-dir"]),
    CLIHelpEntry(["worktree"]),
    CLIHelpEntry(["worktree", "remove"]),
    CLIHelpEntry(["worktree", "tree"]),
    CLIHelpEntry(["worktree", "create"]),
    CLIHelpEntry(["worktree", "open"]),
    CLIHelpEntry(["worktree", "root"]),
    CLIHelpEntry(["worktree", "list"]),
    CLIHelpEntry(["project"]),
    CLIHelpEntry(["project", "set"]),
    CLIHelpEntry(["project", "show"]),
    CLIHelpEntry(["project", "list"]),
    CLIHelpEntry(["project", "clear"]),
    CLIHelpEntry(["prespawn"], usage: { preSpawnUsage }),
    CLIHelpEntry(["prespawn", "set"]),
    CLIHelpEntry(["prespawn", "show"]),
    CLIHelpEntry(["prespawn", "clear"]),
    CLIHelpEntry(["reload"]),
    CLIHelpEntry(["account"]),
    CLIHelpEntry(["switch"], usage: { usageSection(["account"]) }),
    CLIHelpEntry(["model"]),
    CLIHelpEntry(["session"]),
    CLIHelpEntry(["session", "list"], usage: { sessionListUsage }),
    CLIHelpEntry(["session", "machine"], usage: { sessionMachineUsage }),
    CLIHelpEntry(["session", "send"], usage: { sessionSendUsage }),
    CLIHelpEntry(["session", "clear"], usage: { sessionClearUsage }),
    CLIHelpEntry(["session", "model"], usage: { sessionModelUsage }),
    CLIHelpEntry(["session", "skip-update"], usage: { sessionSkipUpdateUsage }),
    CLIHelpEntry(["session", "self-update"], usage: { sessionSelfUpdateUsage }),
    CLIHelpEntry(["session", "window-status"], usage: { sessionWindowStatusUsage }),
    CLIHelpEntry(["type"], usage: { sendVerbUsage }),
    CLIHelpEntry(["type", "gemini"], usage: { sendVerbUsage }),
    CLIHelpEntry(["attach"]),
    CLIHelpEntry(["attach", "--recover"]),
    CLIHelpEntry(["read"]),
    CLIHelpEntry(["wait-text"]),
    CLIHelpEntry(["interrupt"]),
    CLIHelpEntry(["send"], usage: { sendVerbUsage }),
    CLIHelpEntry(["send", "gemini"], usage: { sendVerbUsage }),
    CLIHelpEntry(["message"], usage: { messageVerbUsage }),
    CLIHelpEntry(["chrome"]),
    CLIHelpEntry(["chrome", "run"]),
    CLIHelpEntry(["harness"]),
    CLIHelpEntry(["harness", "tools"]),
    CLIHelpEntry(["inbox"]),
    CLIHelpEntry(["events"]),
    CLIHelpEntry(["events", "sink"]),
    CLIHelpEntry(["completion"]),
    CLIHelpEntry(["completion", "zsh"]),
    CLIHelpEntry(["codex", "model-resolve"]),
    CLIHelpEntry(["update"]),
    CLIHelpEntry(["cost"]),
    CLIHelpEntry(["reap"]),
    CLIHelpEntry(["redeem"]),
    CLIHelpEntry(["forensics"]),
    CLIHelpEntry(["add"]),
    CLIHelpEntry(["share"], usage: { shareUsage }),
    CLIHelpEntry(["keychain-repair"]),
]

/// The usage a `--help` (or `help <path>`) asks for, or nil when the dispatch should see the
/// arguments as they are. Rust (sys/src/route.rs `entry_route`) decides; this reads the usage out.
func cliHelpAnswer(_ args: [String], entries: [CLIHelpEntry]) -> String? {
    if args.first == "help" {
        let topic = Array(args.dropFirst())
        if topic.count == 1 && ["claude", "codex", "start", "resume"].contains(topic[0]) {
            return usageSection(topic)
        }
        // These groups register every subcommand. Others share their parent's
        // guide (e.g. harness status, message claude and session machine list).
        if topic.count > 1, ["worktree", "project", "prespawn", "session"].contains(topic[0]),
           !entries.contains(where: { $0.path == Array(topic.prefix(2)) }) { return nil }
    }
    let table = entries.map { FfiHelpEntry(path: $0.path, leading: $0.scan == .leading) }
    guard case .usage(let index) = entryRoute(args: args, entries: table) else { return nil }
    return entries[Int(index)].usage()
}

/// `tally __help-paths`: the table above, one tab-separated line each, for tests/helpgate to compare
/// with the dispatch source. `--probe <args>` says whether the gate would answer those arguments.
func runHelpPaths(_ args: [String]) -> Int32 {
    let entries = cliHelpEntries + OverlayCLI.helpEntries
    if args.first == "--probe" {
        print(cliHelpAnswer(Array(args.dropFirst()), entries: entries) == nil ? "fallthrough" : "answer")
        return 0
    }
    for entry in entries { print("entry\t\(entry.scan.rawValue)\t\(entry.path.joined(separator: " "))") }
    for item in cliHelpExempt {
        print("exempt\t\(item.path.joined(separator: " "))\t\(item.kind)\t\(item.reason)")
    }
    for word in OverlayCLI.commands { print("overlay\t\(word)") }
    return 0
}
