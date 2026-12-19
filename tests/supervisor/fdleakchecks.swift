import Darwin
import Foundation

// A process with no autorelease pool to drain (the supervisor) never frees the read end of a Foundation
// `Pipe()` it dropped, so every helper call left one pipe fd open for the life of the session, and
// `spawnChild` then handed the whole batch to the session's child (69 to 147 per session, 2026-11-22).
// A: each helper closes its own read end on every return path. B: a spawned child sees only 0, 1, 2.

private func openPipeCount() -> Int {
    var info = Darwin.stat()
    let limit = min(Int32(getdtablesize()), 65_536)   // an unlimited ulimit would make this huge
    var count = 0
    for fd in 0..<limit where fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFIFO { count += 1 }
    return count
}

/// Pipes still open after `times` calls, one warm-up call first so anything Foundation keeps for good
/// is not counted. Called from the top level of this harness on purpose: no autoreleasepool, which is
/// the very condition that exposes the leak.
private func pipeGrowth(times: Int, _ body: () -> Void) -> Int {
    body()
    let before = openPipeCount()
    for _ in 0..<times { body() }
    return openPipeCount() - before
}

private func functionBody(_ name: String, in path: String) -> String {
    let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    guard let start = source.range(of: name) else { return "" }
    return String(source[start.lowerBound...].prefix(1_500))
}

func runFDLeakChecks() {
    let runs = 20
    let growthName = { (name: String, growth: Int) in "\(name) leaves no pipe open (grew by \(growth) over \(runs) calls)" }

    var growth = pipeGrowth(times: runs) {
        _ = keychainSecret(service: "tally-fdleak-\(UUID().uuidString)", account: "none")
    }
    check(growthName("keychainSecret", growth), growth == 0)

    growth = pipeGrowth(times: runs) { _ = runWithTimeout("/bin/echo", ["x"], timeout: 2) }
    check(growthName("runWithTimeout, normal exit", growth), growth == 0)

    // The early return: a child still running at the deadline is terminated and the call returns nil.
    growth = pipeGrowth(times: 5) { _ = runWithTimeout("/bin/sleep", ["5"], timeout: 0.05) }
    check("runWithTimeout leaves no pipe open on its timeout return (grew by \(growth) over 5 calls)", growth == 0)

    growth = pipeGrowth(times: runs) { _ = runGit(["--version"], gitIsInstalled: { true }) }
    check(growthName("runGit (stdout and stderr)", growth), growth == 0)

    growth = pipeGrowth(times: runs) { _ = readProcessTable() }
    check(growthName("readProcessTable", growth), growth == 0)

    // Not reachable as a behaviour: the first positive answer is cached, and the codex probe is
    // private to a file no suite compiles (its public entry writes a cache under ~/.tally).
    check("developerGitIsInstalled closes its read end",
          functionBody("func developerGitIsInstalled(", in: "TallyCLI/GitRepoRoot.swift")
              .contains("defer { try? reader.close() }"))
    check("codexInstalledVersion closes its read end",
          functionBody("func codexInstalledVersion(", in: "TallyCLI/CodexUpdatePreflight.swift")
              .contains("defer { try? reader.close() }"))

    // B: a pipe with no FD_CLOEXEC, like the orphans, must not reach a spawned child.
    var pair: [Int32] = [0, 0]
    guard Darwin.pipe(&pair) == 0 else { check("a stray pipe could be made for the spawn check", false); return }
    // pipe() hands back whatever is lowest, so move both ends to fd 100 or above and give the slots back:
    // - With stdin or stdout closed (a remote job) an end lands on fd 0 or 1, which spawnChild rightly
    //   passes on as the child's standard stream. Moved, the pair is a genuine stray and the parent's own
    //   stdio state is what it was.
    // - macOS /bin/sh holds fd 10 itself while an `if ... fi > file` redirection is in effect, so an end
    //   on fd 10 reads as leaked when nothing crossed over.
    for index in pair.indices {
        let moved = fcntl(pair[index], F_DUPFD, 100)
        close(pair[index])
        pair[index] = moved
    }
    guard pair.allSatisfy({ $0 >= 100 }) else { check("a stray pipe could be moved to fd 100 or above", false); return }
    defer { close(pair[0]); close(pair[1]) }
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("fdleak-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: marker) }
    let script = "if [ -e /dev/fd/\(pair[0]) ] || [ -e /dev/fd/\(pair[1]) ]; then echo leak; else echo clean; fi > \"$1\"; "
        + "if [ -e /dev/fd/0 ] && [ -e /dev/fd/1 ] && [ -e /dev/fd/2 ]; then echo std >> \"$1\"; fi"
    guard let pid = spawnChild(["/bin/sh", "-c", script, "sh", marker.path], environment: ["PATH": "/usr/bin:/bin"]) else {
        check("the fd-listing child could be spawned", false)
        return
    }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    let lines = ((try? String(contentsOf: marker, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    check("a spawned child sees none of the parent's stray pipes (child said \(lines.first ?? "nothing"))",
          lines.first == "clean")
    let parentHasStdio = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO].allSatisfy { fcntl($0, F_GETFD) != -1 }
    check("and keeps stdin, stdout and stderr whenever the parent has them",
          lines.contains("std") == parentHasStdio)
}
