import Foundation

// `tally type|send gemini --target <checkout>/gemini [--json] <line>`: one line typed into an idle
// Gemini window in a herdr pane. Everything is decided in Rust (rust/crates/session-send/src/gemini.rs):
// the grammar, which window the name means, the lock, what the screen shows before and after, the words
// and the exit code. This file reads the supervisors the census matches against, hands the argv over
// and prints what comes back.

/// `args` are the words after `gemini`.
func runGeminiSend(args: [String]) -> Int32 {
    let sessions = sessionReadings().sessions
    let result = geminiSendRun(args: args, supervisors: sessionListSupervisors(sessions),
                               accountIds: loadSnapshot().0?.accounts.map(\.id) ?? [],
                               home: NSHomeDirectory(), stateDir: supervisorStateDir.path)
    if !result.stdout.isEmpty { FileHandle.standardOutput.write(Data(result.stdout.utf8)) }
    if !result.stderr.isEmpty { FileHandle.standardError.write(Data(result.stderr.utf8)) }
    return result.exitCode
}
