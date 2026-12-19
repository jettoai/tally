import Foundation

/// `tally start [args...]`: launch whichever provider this directory declares
/// (`tally project set ... --default`), Claude when none is declared or the declared one is missing.
/// `tally start --provider gemini [--] [args...]` runs Gemini CLI itself in this terminal.
func runStart(args: [String]) -> Never {
    // Gemini has no account, supervisor or address in Tally: it is exec'd as is, so the terminal it
    // runs in stays the one in use (herdr, tmux, a plain window) and `tally session list --all` can
    // read its screen. Rust (agent-census start.rs) recognises it, finds the executable and says
    // when there is none.
    switch startPlan(pathVar: ProcessInfo.processInfo.environment["PATH"] ?? "", args: args) {
    case .gemini(let argv): execArgv(argv)
    case .refused(let message, let code):
        warn(message)
        exit(code)
    case .project: break
    }
    let declared = projectDefaultProvider()
    let id = startProviderID(declared: declared, installed: providerInstalled)
    if let declared, declared != id {
        warn("\(declared) is this project's default but is not installed; starting \(id)")
    }
    runLaunch(providers.first { $0.id == id }!, args: args)
}
