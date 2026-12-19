// The shape of one `--help` gate registration. Its own file so that a suite compiling OverlayCLI.swift
// (which names the type) does not have to compile the gate with it (CLIHelp.swift).

enum CLIHelpScan: String {
    /// `--help` anywhere before a bare `--` asks for help.
    case anywhere
    /// Only `<path> --help` asks (the command takes a free-form remainder, so a later `--help` is
    /// part of what is being passed on).
    case leading
}

struct CLIHelpEntry: Sendable {
    let path: [String]
    let scan: CLIHelpScan
    let usage: @Sendable () -> String

    init(_ path: [String], scan: CLIHelpScan = .anywhere, usage: @escaping @Sendable () -> String) {
        self.path = path
        self.scan = scan
        self.usage = usage
    }
}
