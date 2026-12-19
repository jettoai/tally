// Stands in for the Swift CLI at Contents/Helpers/swift/tally (tests/run-entry-tests.sh): reports
// the process it was started as, so the suite can compare it with the one the launcher built
// before it exec'd the Rust entry. One `key=value` line each on stdout.
import Darwin
import Foundation

func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    bytes.map { String(format: "%02x", $0) }.joined()
}

var argvBytes: [UInt8] = []
for index in 0..<Int(CommandLine.argc) {
    if index > 0 { argvBytes.append(0) }
    if let arg = CommandLine.unsafeArgv[index] {
        argvBytes.append(contentsOf: UnsafeBufferPointer(start: UnsafeRawPointer(arg)
            .assumingMemoryBound(to: UInt8.self), count: strlen(arg)))
    }
}

var pipeAction = sigaction()
sigaction(SIGPIPE, nil, &pipeAction)
let pipeHandler = unsafeBitCast(pipeAction.__sigaction_u.__sa_handler, to: Int.self)
var mask = sigset_t()
sigprocmask(SIG_BLOCK, nil, &mask)
// A terminal never reaches EOF: the keeper cells (a pty on stdin) set TALLY_ENTRY_PROBE_NOSTDIN.
let stdinBytes = ProcessInfo.processInfo.environment["TALLY_ENTRY_PROBE_NOSTDIN"] != nil
    ? Data() : FileHandle.standardInput.readDataToEndOfFile()
func disposition(_ signal: Int32) -> String {
    var action = sigaction()
    sigaction(signal, nil, &action)
    switch unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) {
    case 1: return "ign"
    case 0: return "dfl"
    default: return "other"
    }
}
let env = ProcessInfo.processInfo.environment

print("argv=\(hex(argvBytes))")
print("pid=\(getpid())")
print("cwd=\(FileManager.default.currentDirectoryPath)")
print("env=\(env["TALLY_ENTRY_PROBE"] ?? "<unset>")")
let sigpipe: String
switch pipeHandler {
case 1: sigpipe = "ign"
case 0: sigpipe = "dfl"
default: sigpipe = "other"
}
print("sigpipe=\(sigpipe)")
print("usr1blocked=\((mask & (1 << (SIGUSR1 - 1))) != 0)")
print("fd3=\(fcntl(3, F_GETFD) != -1)")
print("stdin=\(hex(stdinBytes))")
print("ppid=\(getppid())")
print("pgid=\(getpgrp())")
print("tpgid=\(isatty(0) == 1 ? tcgetpgrp(0) : -1)")
print("tty=\([0, 1, 2].map { isatty($0) == 1 ? String(cString: ttyname($0)) : "-" }.joined(separator: ","))")
print("dispositions=\([SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGTSTP].map(disposition).joined(separator: ","))")
print("keeperenv=\(env["TALLY_KEEPER_PID"] ?? "<unset>"),\(env["TALLY_KEEPER_STARTED_AT"] ?? "<unset>")")
print("envkeys=\(env.keys.sorted().joined(separator: ","))")
FileHandle.standardError.write("probe-stderr\n".data(using: .utf8)!)
exit(Int32(env["TALLY_ENTRY_PROBE_EXIT"] ?? "0") ?? 0)
