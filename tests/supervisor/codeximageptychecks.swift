import Darwin
import Foundation

// B-5936 closing review, Critical 3: the image the Esc version proof is about must be the codex the relay
// was told to exec, not the tally trampoline the child still is right after the spawn. Driven by
// tests/supervisor/codeximagepty.py: a real CodexInputRelay spawns a stand-in `codex` (a copy of this
// binary, so it is a Mach-O and proc_pidpath names it), and the proof is asked of the live process.

func runCodexImagePTYFixture() -> Never {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tally-codex-image-\(UUID().uuidString)")
    let bin = dir.appendingPathComponent("bin")
    let stub = bin.appendingPathComponent("codex").path
    try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    guard (try? FileManager.default.copyItem(atPath: CommandLine.arguments[0], toPath: stub)) != nil else { exit(9) }
    guard let terminal = CodexInputRelay() else { exit(10) }
    guard let child = terminal.spawn([stub, "--codex-image-stub-idle"], environment: ProcessInfo.processInfo.environment) else {
        terminal.close(); exit(11)
    }
    func stop(_ code: Int32) -> Never {
        kill(child, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(child, &status, 0)
        terminal.close()
        try? FileManager.default.removeItem(at: dir)
        exit(code)
    }
    // Known before the child has exec'd: the stub's file, and not the trampoline (this binary).
    guard terminal.spawnedImage == codexImageIdentity(of: stub) else { stop(20) }
    guard terminal.spawnedImage != codexImageIdentity(of: CommandLine.arguments[0]) else { stop(21) }
    // The exec lands whenever the trampoline has loaded; the proof must hold from then on.
    let deadline = Date().addingTimeInterval(5)
    while handoffExecutablePath(child).flatMap(codexImageIdentity(of:)) != terminal.spawnedImage && Date() < deadline {
        _ = terminal.pump(timeout: 0.01)
    }
    guard handoffExecutablePath(child).flatMap(codexImageIdentity(of:)) == terminal.spawnedImage else { stop(22) }
    guard codexRunningVersion(executable: handoffExecutablePath(child), spawned: terminal.spawnedImage) == "0.174.2" else { stop(23) }
    // A file renamed over the codex the child runs is another image: the proof refuses.
    let other = bin.appendingPathComponent("codex.next").path
    guard (try? FileManager.default.copyItem(atPath: CommandLine.arguments[0], toPath: other)) != nil,
          rename(other, stub) == 0 else { stop(24) }
    guard codexRunningVersion(executable: handoffExecutablePath(child), spawned: terminal.spawnedImage) == nil else { stop(25) }
    print("IMAGE OK")
    stop(0)
}
