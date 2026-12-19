import Foundation

// WHICH BUILD A CODEX WINDOW IS RUNNING, as evidence for the Esc permit (CodexInterruptServe.swift).
// The rollout head records the build that CREATED the conversation, so it cannot say what runs now; the
// update-candidate cache (`codex-installed-version.json`) only exists while an update is pending. The
// proof here is the live image itself: its identity (device, inode, size, mtime, resolved path) taken
// when the child was started, and the answer of `<that file> --version`, accepted only while the file at
// that path is still that same image before and after the run. The parse of the answer, and the audited
// build, are Rust's (claude-state `codex::launch_facts::RunningExecutableVersion`).
//
// NAMED BLIND SPOT: the image is the file the child was told to exec, stat'ed before the spawn
// (CodexInputRelay.spawnedImage), and compared at the Esc with the file at the path the kernel reports for
// the process: a file swapped in after the stat, before or after the exec, reads as another image and
// refuses. Residual: a file swapped in and swapped back while the child runs the in-between one. A launcher (`node` for an npm install) answers
// with its own version, which is not `codex-cli ...`, so it is never evidence.

/// One executable file as the filesystem names it. Same path, mtime and size with a new inode is a new file.
struct CodexImageIdentity: Hashable, Codable {
    var path: String
    var device: UInt64
    var inode: UInt64
    var size: UInt64
    var modifiedNs: Int64
}

func codexImageIdentity(of executable: String) -> CodexImageIdentity? {
    let resolved = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
    var info = stat()
    guard stat(resolved, &info) == 0 else { return nil }
    return CodexImageIdentity(path: resolved, device: UInt64(info.st_dev), inode: UInt64(info.st_ino),
                              size: UInt64(info.st_size),
                              modifiedNs: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
}

/// One `--version` answer per image identity, for the life of the process.
nonisolated(unsafe) private var codexVersionByImage: [CodexImageIdentity: String] = [:]

/// The version of the Codex build a child process is running, or nil when it cannot be proven: no
/// executable path, the file at `executable` is no longer the image the child was started from
/// (`spawned`), or its `--version` is not exactly `codex-cli <version>`.
func codexRunningVersion(executable: String?, spawned: CodexImageIdentity?,
                         run: (String) -> String? = { runWithTimeout($0, ["--version"], timeout: 3) }) -> String? {
    guard let executable, let spawned, let now = codexImageIdentity(of: executable), now == spawned else { return nil }
    if let known = codexVersionByImage[now] { return known }
    guard let output = run(executable), let version = codexRunningVersion(output: output),
          codexImageIdentity(of: executable) == now else { return nil }
    codexVersionByImage[now] = version
    return version
}
