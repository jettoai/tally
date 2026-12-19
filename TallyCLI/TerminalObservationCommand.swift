import Foundation

// `tally read` AND `tally wait-text`: look at what a window's screen says without touching it, for
// a window started with `--keep-running` (its screen lives in a private tmux server, see
// TerminalHostCommand.swift). The decisions are the Rust crate's (rust/crates/terminal-host:
// observe.rs, sample.rs, screen.rs): which pane is read, what a hit is, the JSON document and the
// exit code. This file hands the roster over and prints what comes back.

/// `tally read ...` (`verb` "read") and `tally wait-text ...` (`verb` "wait-text"). The arguments are
/// parsed once, in Rust, and the address they name is resolved there against this roster
/// (`session-send::resolve`, a look: no pin, a lone sleeping window allowed).
func runObserve(verb: String, args: [String],
                sessions: () -> [SessionProjectCandidate] = liveSessionProjectCandidates,
                dir: URL = supervisorStateDir) -> Int32 {
    let out = terminalHostObserve(verb: verb, args: args, stateDir: dir.path,
                                  hostsDir: terminalHostsDir(stateDir: dir).path,
                                  candidates: sessions().map(\.ffi))
    FileHandle.standardOutput.write(Data(out.stdout.utf8))
    FileHandle.standardError.write(Data(out.stderr.utf8))
    return out.exitCode
}
