import Foundation

// Groups 10 and 11 of the worktree assertions: the teardown decisions that are pure functions - the
// kill selection, the two path guards, and the transcript sweep over every account home the launch
// side seeds - split out of teardownchecks.swift for file size. Runs as one function that group
// calls, and uses the shared harness main.swift owns (`check`, `tempDir`, `rp`).

func runTeardownPureChecks() {
    // MARK: - 10. Teardown: kill decision (pure)

    check("a claude process inside the worktree is killed",
          shouldKill(name: "claude", cwd: "/a/b/wt", worktreePath: "/a/b/wt"))
    check("a process nested under the worktree is killed",
          shouldKill(name: "fswatch", cwd: "/a/b/wt/sub/dir", worktreePath: "/a/b/wt"))
    check("tally is in the allowlist", shouldKill(name: "tally", cwd: "/a/b/wt", worktreePath: "/a/b/wt"))
    check("a shell is never killed even inside the worktree",
          !shouldKill(name: "zsh", cwd: "/a/b/wt", worktreePath: "/a/b/wt"))
    check("an unrelated binary is not killed", !shouldKill(name: "node", cwd: "/a/b/wt", worktreePath: "/a/b/wt"))
    check("a sibling sharing a path prefix is not a false positive",
          !shouldKill(name: "claude", cwd: "/a/b/wtx", worktreePath: "/a/b/wt"))
    check("a process outside the worktree is not killed",
          !shouldKill(name: "claude", cwd: "/other/place", worktreePath: "/a/b/wt"))

    // The selection fed to the killer, over a scan mixing a worktree's own agents with a shell, an
    // unrelated binary and an outsider. This is the shape of the 2026-07-26 failure: git had let go
    // of the registration while five session processes were still alive, and teardown reported
    // "killed 0" because the scan behind this selection stopped short of them.
    let liveScan = [
        ProcInfo(pid: 101, name: "claude", cwd: "/a/b/wt"),
        ProcInfo(pid: 102, name: "tally", cwd: "/a/b/wt"),
        ProcInfo(pid: 103, name: "claude", cwd: "/a/b/wt/sub/dir"),
        ProcInfo(pid: 104, name: "zsh", cwd: "/a/b/wt"),
        ProcInfo(pid: 105, name: "node", cwd: "/a/b/wt"),
        ProcInfo(pid: 106, name: "claude", cwd: "/a/b/wtx"),
    ]
    check("every agent rooted in the worktree is selected, never zero",
          worktreeProcessesToKill(liveScan, worktreePath: "/a/b/wt").map(\.pid) == [101, 102, 103])
    check("an empty scan selects nothing",
          worktreeProcessesToKill([], worktreePath: "/a/b/wt").isEmpty)
    check("the same selection is what the list report counts as live agents",
          worktreeListLines([WorktreeEntry(path: "/a/b/wt", branch: "wt")], processes: liveScan)
            .first?.contains("\t3 agents\t") == true)

    // MARK: - 11. Teardown: slug + transcript path guards (pure)

    check("the transcript slug turns / and . into -",
          worktreeTranscriptSlug(forResolvedPath: "/Users/x/repo-feat.1")
            == "-Users-x-repo-feat-1")
    // Golden values from claude 2.1.332's own function run under node (B-5864): every UTF-16 unit
    // outside [A-Za-z0-9] becomes "-", and past 200 units the name is cut and hash-suffixed.
    let dashes = { (count: Int) in String(repeating: "-", count: count) }
    let a191 = String(repeating: "a", count: 191)
    let golden: [(String, String, String)] = [
        ("CJK", "/Users/x/中文專案", "-Users-x-----"),
        ("underscore", "/Users/x/repo_one", "-Users-x-repo-one"),
        ("space", "/Users/x/my repo", "-Users-x-my-repo"),
        ("punctuation", "/Users/x/a+b@c(d)", "-Users-x-a-b-c-d-"),
        ("emoji (two units)", "/Users/x/😀", "-Users-x---"),
        ("dot", "/Users/x/a.b", "-Users-x-a-b"),
        ("two CJK", "/Users/x/甲乙", "-Users-x---"),
        ("two other CJK, same name", "/Users/x/丙丁", "-Users-x---"),
        ("exactly 200 units", "/Users/x/" + a191, "-Users-x-" + a191),
        ("201 units", "/Users/x/" + a191 + "a", "-Users-x-" + a191 + "-bl3lw3"),
        ("long CJK", "/Users/x/" + String(repeating: "長", count: 200),
         "-Users-x" + dashes(192) + "-dc8r9v"),
        ("long emoji", "/Users/x/" + String(repeating: "😀", count: 100),
         "-Users-x" + dashes(192) + "-1xz1cp"),
    ]
    for (name, path, expected) in golden {
        check("Claude's project folder name: \(name)",
              worktreeTranscriptSlug(forResolvedPath: path) == expected)
    }
    let slugBase = rp(tempDir())
    try? FileManager.default.createDirectory(atPath: slugBase + "/中文_專 案",
                                             withIntermediateDirectories: true)
    check("a real directory with CJK, underscore and space maps one dash per unit",
          projectSlug(forCwd: slugBase + "/中文_專 案")
            == projectSlug(forCwd: slugBase) + dashes(7))
    let guardHome = "/Users/x/.claude"
    check("a target under the home's projects dir passes the guard",
          transcriptGuardPasses(target: "\(guardHome)/projects/-Users-x-repo-feat", home: guardHome))
    check("the projects dir itself does not pass (nothing to remove)",
          !transcriptGuardPasses(target: "\(guardHome)/projects/", home: guardHome))
    check("a path outside the projects dir is refused",
          !transcriptGuardPasses(target: "\(guardHome)/somewhere/else", home: guardHome))
    check("a secondary account home guards on its own projects dir",
          transcriptGuardPasses(target: "/Users/x/.claude2/projects/-Users-x-repo-feat",
                                home: "/Users/x/.claude2") &&
          !transcriptGuardPasses(target: "\(guardHome)/projects/-Users-x-repo-feat",
                                 home: "/Users/x/.claude2"))
    check("an empty slug yields a target that is just the prefix and is refused",
          !transcriptGuardPasses(target: "\(guardHome)/projects/", home: guardHome))

    // The removal loop sweeps every account home the launch side seeds, not just the default one.
    let homeA = rp(tempDir())
    let homeB = rp(tempDir())
    let sweepSlug = "-Users-x-repo-feat"
    for base in [homeA, homeB] {
        try? FileManager.default.createDirectory(atPath: "\(base)/projects/\(sweepSlug)",
                                                 withIntermediateDirectories: true)
    }
    check("both account homes hold the transcript dir before the sweep",
          FileManager.default.fileExists(atPath: "\(homeA)/projects/\(sweepSlug)") &&
          FileManager.default.fileExists(atPath: "\(homeB)/projects/\(sweepSlug)"))
    let sweepOwner = "/Users/x/repo-feat"
    check("the sweep removes the dir in both homes and reports success",
          removeTranscriptDirs(slug: sweepSlug, owner: sweepOwner, homes: [homeA, homeB]))
    check("the transcript dir is gone from the default home",
          !FileManager.default.fileExists(atPath: "\(homeA)/projects/\(sweepSlug)"))
    check("the transcript dir is gone from the secondary home",
          !FileManager.default.fileExists(atPath: "\(homeB)/projects/\(sweepSlug)"))
    check("a second sweep finds nothing to remove but does not fail",
          !removeTranscriptDirs(slug: sweepSlug, owner: sweepOwner, homes: [homeA, homeB]))
    check("an empty slug removes nothing",
          !removeTranscriptDirs(slug: "", owner: sweepOwner, homes: [homeA, homeB]))

    runSharedTranscriptFolderChecks()
}

/// Claude's project folder name is lossy, so the folder a purge names can hold another directory's
/// conversations (B-5864): those, and anything that cannot be checked, keep the whole folder.
private func runSharedTranscriptFolderChecks() {
    let fm = FileManager.default
    let owner = rp(tempDir())
    let other = rp(tempDir())
    let home = rp(tempDir())
    let folder = "\(home)/projects/-shared"
    let record = { (cwd: String) in "{\"type\":\"user\",\"cwd\":\"\(cwd)\"}\n" }
    let noCwd = "{\"type\":\"summary\"}\n"
    // Longer than 64 KB on one line, as a pasted image is.
    let huge = { (cwd: String) in
        "{\"pad\":\"\(String(repeating: "x", count: 200_000))\",\"cwd\":\"\(cwd)\"}\n"
    }
    /// Seeds the folder afresh with these transcripts, purges, and says whether it survived whole.
    func kept(_ bodies: [String]) -> Bool {
        try? fm.removeItem(atPath: folder)
        try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (index, body) in bodies.enumerated() {
            try? body.write(toFile: "\(folder)/\(index).jsonl", atomically: true, encoding: .utf8)
        }
        let removed = removeTranscriptDirs(slug: "-shared", owner: owner, homes: [home])
        let survivors = (0..<bodies.count).filter { fm.fileExists(atPath: "\(folder)/\($0).jsonl") }
        return !removed && survivors.count == bodies.count
    }
    /// The same for files at any depth, by path inside the folder, plus links out of it.
    func survives(_ files: [String: String], links: [String: String] = [:]) -> Bool {
        try? fm.removeItem(atPath: folder)
        try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (path, body) in files {
            let url = URL(fileURLWithPath: "\(folder)/\(path)")
            try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            try? body.write(to: url, atomically: true, encoding: .utf8)
        }
        for (path, destination) in links {
            try? fm.createSymbolicLink(atPath: "\(folder)/\(path)", withDestinationPath: destination)
        }
        let removed = removeTranscriptDirs(slug: "-shared", owner: owner, homes: [home])
        return !removed && files.keys.allSatisfy { fm.fileExists(atPath: "\(folder)/\($0)") }
    }
    let nested = "sess/subagents/agent-1.jsonl"
    check("a folder of the worktree's own transcripts, nested ones included, is purged",
          !kept([noCwd + record(owner), record(owner + "/sub"), huge(owner)])
            && !survives(["0.jsonl": record(owner), nested: record(owner)])
            && !fm.fileExists(atPath: folder))
    check("only another directory's subagent transcript keeps the folder",
          survives([nested: record(other)]))
    check("another directory's subagent beside the worktree's own keeps the folder",
          survives(["0.jsonl": record(owner), "f/subagents/agent-1.jsonl": record(other)]))
    check("a real memory folder with something in it keeps the folder",
          survives(["memory/MEMORY.md": "note"]))
    let shared = rp(tempDir())
    try? record(other).write(toFile: "\(shared)/linked.jsonl", atomically: true, encoding: .utf8)
    check("a linked memory is unlinked, not followed",
          !survives(["0.jsonl": record(owner)], links: ["memory": shared])
            && !fm.fileExists(atPath: folder) && fm.fileExists(atPath: "\(shared)/linked.jsonl"))
    // Several links and several folders, so one cannot hide behind the order they are listed in.
    check("a link does not hide the folder listed after it",
          ["sess", "a", "f", "zz", "0b1c2d3e"].allSatisfy { name in
              survives(["0.jsonl": record(owner),
                        "\(name)/subagents/agent-1.jsonl": record(other)],
                       links: ["memory": shared, "0-link": shared, "z-link": shared])
          })
    check("a transcript that names no directory does not hold the folder", !kept([noCwd]))
    check("another directory's transcript keeps the whole folder",
          kept([record(owner), record(other)]))
    check("another directory's transcript behind a first line over 64 KB keeps the folder",
          kept([huge(other)]))
    check("a sibling sharing the path prefix is another directory", kept([record(owner + "x")]))
    check("a record that does not parse keeps the folder", kept([noCwd + "{\"cwd\":"]))
    let link = home + "/link"
    try? fm.createSymbolicLink(atPath: link, withDestinationPath: owner)
    check("a symlinked spelling of the worktree is the worktree", !kept([record(link)]))
    _ = kept([record(other)])
    try? fm.removeItem(atPath: "\(folder)/0.jsonl")
    // A directory wearing a transcript's name: it opens, and cannot be read.
    try? fm.createDirectory(atPath: "\(folder)/0.jsonl", withIntermediateDirectories: true)
    check("an unreadable transcript keeps the folder",
          !removeTranscriptDirs(slug: "-shared", owner: owner, homes: [home])
            && fm.fileExists(atPath: "\(folder)/0.jsonl"))

    try? fm.removeItem(atPath: folder)
    try? fm.createDirectory(atPath: "\(folder)/sess", withIntermediateDirectories: true)
    try? record(owner).write(toFile: "\(folder)/0.jsonl", atomically: true, encoding: .utf8)
    try? record(other).write(toFile: "\(folder)/sess/agent-1.jsonl", atomically: true,
                             encoding: .utf8)
    try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: "\(folder)/sess")
    check("a folder that cannot be listed keeps the whole folder",
          !removeTranscriptDirs(slug: "-shared", owner: owner, homes: [home])
            && fm.fileExists(atPath: "\(folder)/0.jsonl"))
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(folder)/sess")

    let long = home + "/long.jsonl"
    try? (noCwd + huge(owner)).write(toFile: long, atomically: true, encoding: .utf8)
    let longURL = URL(fileURLWithPath: long)
    check("the first cwd is found past a first record without one",
          transcriptCwd(at: longURL) == .found(owner))
    check("running into the scan limit is undetermined, never no cwd",
          transcriptCwd(at: longURL, scanBytes: 65_536) == .undetermined)
    try? "{\"cwd\":\"/a\"}".write(toFile: long, atomically: true, encoding: .utf8)
    check("a last line with no newline is still read", transcriptCwd(at: longURL) == .found("/a"))
    try? "broken\n{\"cwd\":\"\(owner)\"}\n".write(toFile: long, atomically: true, encoding: .utf8)
    check("a record that does not parse before the cwd is undetermined, never deletable",
          transcriptCwd(at: longURL) == .undetermined
            && !transcriptIsDeletable(longURL, owner: owner))
    try? noCwd.write(toFile: long, atomically: true, encoding: .utf8)
    check("a whole file read with no cwd is absent", transcriptCwd(at: longURL) == .absent)
    check("a file that cannot be opened is undetermined",
          transcriptCwd(at: URL(fileURLWithPath: home + "/missing.jsonl")) == .undetermined)

    // MARK: - 11b. Teardown: an answer the loop does not know is a refusal (source lock)

    // `performWorktreeRemove` runs the real Rust step function against the real repository, so a
    // step kind it does not know cannot be injected here. Lock the shape instead: only an explicit
    // `case "remove"` leaves the loop, the `default` arm refuses and returns without leaving it,
    // and the answer to `git worktree remove` is accepted only as "done".
    let teardownSource = (try? String(contentsOfFile: repoRoot + "/TallyCLI/WorktreeTeardown.swift",
                                      encoding: .utf8)) ?? ""
    let loopBody = teardownSource.components(separatedBy: "stepping: while true {").dropFirst().first?
        .components(separatedBy: "(Where this worktree came from").first ?? ""
    let defaultArm = loopBody.components(separatedBy: "        default:").dropFirst().first ?? ""
    check("only an explicit remove step leaves the loop",
          loopBody.contains("case \"remove\":\n            break stepping") && !defaultArm.isEmpty
            && loopBody.components(separatedBy: "break stepping").count == 2)
    check("an unknown step is refused with exit 1 and does not leave the loop",
          defaultArm.contains("return 1") && !defaultArm.contains("break stepping"))
    check("the answer to the removal is accepted only as done",
          teardownSource.contains("guard done.kind == \"done\" else {"))
}

/// The kill selection for one process, asked of the Rust core through the same wrapper the teardown uses.
func shouldKill(name: String, cwd: String, worktreePath: String) -> Bool {
    !worktreeProcessesToKill([ProcInfo(pid: 1, name: name, cwd: cwd)], worktreePath: worktreePath).isEmpty
}

/// "busy", "idle" or "unknown" for a worktree's transcripts: what the teardown observes, as Rust judges it.
func activityWord(_ slug: String, _ home: String) -> String {
    gitWorktreeActivity(transcripts: worktreeActivityObservations(slug: slug, homes: [home]))
}
