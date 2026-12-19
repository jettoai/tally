import Darwin
import Foundation

// Group 22: what `tally worktree remove` does about files that exist nowhere else. The failure it
// replaces: a merged worktree with staged, unstaged and deep untracked files and an idle agent in it
// used to have its agent stopped first and git's refusal come second, so the exit code was right and
// the session was already dead. Real git, real child processes standing in for agents, and the Rust
// core linked in (the same one the CLI uses), so every assertion is about observable state: whether
// the process is still alive, which files are still on disk, what stderr said.

private func captureStderr(_ body: () -> Int32) -> (code: Int32, text: String) {
    let path = tempDir() + "/stderr.txt"
    let saved = dup(2)
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    dup2(fd, 2)
    close(fd)
    let code = body()
    dup2(saved, 2)
    close(saved)
    return (code, (try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
}

func runPreflightChecks(originsFile: URL) {
    let repo = tempDir()
    sh("git init -q && git config user.email t@t && git config user.name t && "
       + "echo one > tracked.txt && git add tracked.txt && git commit -q -m init", cwd: repo)
    // The case a user config used to hide: untracked files not shown by default.
    sh("git config status.showUntrackedFiles no", cwd: repo)
    FileManager.default.changeCurrentDirectoryPath(repo)

    let home = rp(tempDir())
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let idleLine = "{\"type\":\"assistant\",\"isSidechain\":false,"
        + "\"timestamp\":\"\(iso.string(from: Date().addingTimeInterval(-900)))\","
        + "\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}"
    var sleepers: [Process] = []

    /// A merged worktree `name` with one idle agent (a real `sleep`) and an idle transcript.
    func fixture(_ name: String) -> (wt: String, transcripts: String, agent: Process) {
        let wt = resolveWorktree(name: name).path
        sh("git commit -q --allow-empty -m work", cwd: wt)
        sh("git merge -q \(name)", cwd: repo)
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        agent.arguments = ["30"]
        try? agent.run()
        sleepers.append(agent)
        let dir = "\(home)/projects/\(worktreeTranscriptSlug(forResolvedPath: wt))"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = "\(dir)/session.jsonl"
        try? idleLine.write(toFile: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-900)], ofItemAtPath: file)
        return (wt, dir, agent)
    }
    func scan(_ wt: String, _ agent: Process) -> (String) -> [ProcInfo] {
        { _ in agent.isRunning ? [ProcInfo(pid: agent.processIdentifier, name: "claude", cwd: wt)] : [] }
    }
    func branchExists(_ name: String) -> Bool {
        sh("git show-ref --verify --quiet refs/heads/\(name)", cwd: repo) == 0
    }
    func remove(_ name: String, force: Bool = false, purge: Bool = false,
                _ listProcesses: @escaping (String) -> [ProcInfo]) -> (code: Int32, text: String) {
        captureStderr {
            performWorktreeRemove(name: name, force: force, purgeTranscripts: purge,
                                  transcriptHomes: [home], originsFile: originsFile,
                                  listProcesses: listProcesses)
        }
    }
    func waitUntilDead(_ p: Process) {
        var waited = 0
        while p.isRunning, waited < 50 { usleep(100_000); waited += 1 }
    }
    func soil(_ wt: String) {
        sh("echo staged > staged.txt && git add staged.txt && echo two > tracked.txt && "
           + "mkdir -p a/b/c && echo deep > a/b/c/deep.txt", cwd: wt)
    }

    // 1. The failure sample: dirty, merged, idle agent. Refused, listed, and the agent lives.
    let dirty = fixture("feat-dirty")
    soil(dirty.wt)
    let before = runGit(["status", "--porcelain", "-uall"], cwd: dirty.wt).out
    let refused = remove("feat-dirty", scan(dirty.wt, dirty.agent))
    check("a merged worktree with local changes is refused (exit 1)", refused.code == 1)
    check("stderr lists the staged file with its status",
          refused.text.contains("A  staged.txt"))
    check("stderr lists the unstaged file with its status", refused.text.contains(" M tracked.txt"))
    check("stderr lists the deep untracked file even with status.showUntrackedFiles=no",
          refused.text.contains("?? a/b/c/deep.txt"))
    check("stderr says no agent was stopped and names --force",
          refused.text.contains("No agents were stopped.") && refused.text.contains("--force"))
    check("the idle agent is STILL RUNNING after the refusal", dirty.agent.isRunning)
    check("the worktree, its files and its branch are untouched",
          FileManager.default.fileExists(atPath: dirty.wt + "/a/b/c/deep.txt") && branchExists("feat-dirty")
            && runGit(["status", "--porcelain", "-uall"], cwd: dirty.wt).out == before)
    check("the transcripts are untouched", FileManager.default.fileExists(atPath: dirty.transcripts))

    // 2. --purge-transcripts is not a way to discard work either.
    let purged = remove("feat-dirty", purge: true, scan(dirty.wt, dirty.agent))
    check("--purge-transcripts does not waive the local-changes refusal",
          purged.code == 1 && dirty.agent.isRunning
            && FileManager.default.fileExists(atPath: dirty.transcripts))

    // 3. --force goes through and says what it discards.
    let forced = remove("feat-dirty", force: true, scan(dirty.wt, dirty.agent))
    check("--force tears the dirty worktree down (exit 0)", forced.code == 0)
    check("--force lists the files it discards",
          forced.text.contains("discarding 3 changed files") && forced.text.contains("?? a/b/c/deep.txt"))
    waitUntilDead(dirty.agent)
    check("--force stopped the agent and removed the worktree",
          !dirty.agent.isRunning && !FileManager.default.fileExists(atPath: dirty.wt))

    // 4. A file written while the agents are being stopped: the second look catches it, says the
    // agents are already stopped, and leaves every file and the branch alone.
    let race = fixture("feat-race")
    var scans = 0
    let racing = { (_: String) -> [ProcInfo] in
        scans += 1
        if scans == 1 { return [ProcInfo(pid: race.agent.processIdentifier, name: "claude", cwd: race.wt)] }
        if scans == 2 { sh("echo late > late.txt", cwd: race.wt) }
        return []
    }
    let raced = remove("feat-race", racing)
    check("a file that appears while agents are stopping refuses the removal (exit 1)", raced.code == 1)
    check("the refusal names the late file and says the agents were already stopped",
          raced.text.contains("?? late.txt") && raced.text.contains("already stopped"))
    waitUntilDead(race.agent)
    check("that agent was stopped (the message told the truth) but the files and branch remain",
          !race.agent.isRunning && FileManager.default.fileExists(atPath: race.wt + "/late.txt")
            && branchExists("feat-race"))

    // 5. A locked worktree is refused even with --force, and nothing is signalled.
    let locked = fixture("feat-locked")
    sh("git worktree lock \(locked.wt)", cwd: repo)
    let lockedRun = remove("feat-locked", force: true, scan(locked.wt, locked.agent))
    check("a locked worktree is refused even with --force",
          lockedRun.code == 1 && lockedRun.text.contains("locked") && locked.agent.isRunning
            && FileManager.default.fileExists(atPath: locked.wt))

    // 6. A clean worktree with an idle agent still tears down without a flag.
    let clean = fixture("feat-clean")
    let cleanRun = remove("feat-clean", scan(clean.wt, clean.agent))
    waitUntilDead(clean.agent)
    check("a clean merged worktree with an idle agent still tears down with no flags",
          cleanRun.code == 0 && !clean.agent.isRunning && !FileManager.default.fileExists(atPath: clean.wt)
            && !branchExists("feat-clean"))

    for p in sleepers where p.isRunning { p.terminate() }
}
