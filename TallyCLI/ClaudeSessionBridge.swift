import Foundation

/// `tally claude-session-hook`: the SessionStart hook a supervisor injects into one spawn of Claude Code.
/// It hands the hook input and the spawn's two environment words to Rust (terminal-host `claude_start`),
/// which sends the report and decides nothing here. Silent on stdout and stderr whatever happens (a
/// SessionStart hook's stdout becomes model context) and always exit 0: a refused report is not a
/// failure of the hook.
func runClaudeSessionHook() -> Int32 {
    let env = ProcessInfo.processInfo.environment
    guard let nonce = env["TALLY_CLAUDE_LAUNCH_NONCE"], let socket = env["TALLY_CLAUDE_HOOK_SOCKET"],
          !nonce.isEmpty, !socket.isEmpty else { return 0 }
    // One byte past the limit, so Rust sees an oversized input as oversized.
    let input = FileHandle.standardInput.readData(ofLength: 64 * 1024 + 1)
    _ = claudeSessionHookReport(input: input, nonce: nonce, socket: socket)
    return 0
}
