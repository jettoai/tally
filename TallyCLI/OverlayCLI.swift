// Commands a private build adds to the CLI. The public build adds none: no dispatch, no help
// lines, no completion entries.
#if !TALLY_OVERLAY
enum OverlayCLI {
    /// The words `handles` answers, so the help lock can enumerate them.
    static let commands: [String] = []
    /// Help gate entries for those words (CLIHelp.swift).
    static let helpEntries: [CLIHelpEntry] = []
    static func handles(_ command: String) -> Bool { commands.contains(command) }
    static func run(_ command: String, args: [String]) -> Int32 { 64 }
    /// Whether the overlay opens this `tally claude` itself (the arguments after the word `claude`).
    static func takesLaunch(_ args: [String]) -> Bool { false }
    /// Help lines, each ending in "\n", inserted between the core commands and `tally update`.
    static let usage = ""
    /// zsh `_describe` lines, each ending in "\n".
    static let completionLines = ""
}
#endif
