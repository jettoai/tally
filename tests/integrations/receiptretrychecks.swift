import Foundation

// A removal that failed halfway has to leave a row that can be pressed again (fc21d175).
//
// Every removal in this set keeps the paths that would not go on a receipt, and that receipt is the
// retry list. But the row's word was read off the link or the SKILL.md alone, so once those were
// gone the row read "not installed", offered no Remove, and nothing could ever act on the list.
// Each receipt class gets the same three cells: the residue keeps the row out of "not installed"
// and offers Remove; Remove all covers it; and once the retry succeeds the row reads not installed
// again, whether the receipt was cleared or still names a path that has since gone.
//
// Failures are made with a read-only folder (0555), the way completionchecks.swift makes them.

@MainActor
func runReceiptRetryChecks(tmp: URL) throws {
    typealias Store = IntegrationsStore
    typealias Receipts = IntegrationsStore.SkillReceipts
    let fm = FileManager.default
    let dir = tmp.appendingPathComponent("receipt-retry", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    // Every permission or flag a check sets is undone on the way out, so the runner can delete tmp.
    var undo: [() -> Void] = []
    defer { undo.reversed().forEach { $0() } }
    func unreadable(_ url: URL, _ on: Bool) throws {
        try fm.setAttributes([.posixPermissions: on ? 0o000 : 0o644], ofItemAtPath: url.path)
        if on { undo.append { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) } }
    }
    func immutable(_ url: URL, _ on: Bool) throws {
        try fm.setAttributes([.immutable: on], ofItemAtPath: url.path)
        if on { undo.append { try? fm.setAttributes([.immutable: false], ofItemAtPath: url.path) } }
    }
    func lock(_ url: URL, _ locked: Bool) throws {
        if locked { undo.append { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) } }
        try fm.setAttributes([.posixPermissions: locked ? 0o555 : 0o755], ofItemAtPath: url.path)
    }
    /// A folder of its own, so one class's lock never reaches another's file.
    func folder(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    let missingSkill = dir.appendingPathComponent("gone/skills/tally/SKILL.md")

    /// The three cells for the skill row, over whichever receipt the caller fills.
    func skillCells(_ label: String, stuck: Receipts, cleared: Receipts, retry: () throws -> Void) throws {
        let word = Store.detectSkill(files: [missingSkill], remembered: stuck)
        check("\(label): the residue keeps the skill row out of 'not installed'", word != .notInstalled)
        check("\(label): …and with every account signed out too",
              Store.detectSkill(files: [], remembered: stuck) != .notInstalled)
        check("\(label): …so the row offers Remove", word.offersRemoval)
        check("\(label): Remove all covers it", Store.removeAllCovers(word, removable: true))
        try retry()
        check("\(label): the retry clears the receipt, and the row reads not installed",
              Store.detectSkill(files: [missingSkill], remembered: cleared) == .notInstalled)
        check("\(label): …and a receipt that still names the finished path reads the same",
              Store.detectSkill(files: [missingSkill], remembered: stuck) == .notInstalled
                  && Store.detectSkill(files: [], remembered: stuck) == .notInstalled)
    }

    // MARK: The completion receipt (the command line tool row)

    let completionDir = try folder("completion")
    let completion = completionDir.appendingPathComponent("_tally")
    try ("#compdef tally\n" + Store.completionMarker + "\n").write(to: completion, atomically: true, encoding: .utf8)
    check("the completion fixture is recognised as ours", Store.completionFileIsOurs(
        try String(contentsOf: completion, encoding: .utf8)))
    try lock(completionDir, true)
    let failed = Store.removeCompletionFiles([completion.path])
    let stuckWord = Store.detectCLITool(.absent, remembered: failed.remembered ?? [])
    check("completion: the failed removal is still on the receipt, and on disk",
          failed.remembered == [completion.path] && failed.failure != nil && fm.fileExists(atPath: completion.path))
    check("completion: the link is gone but the row reads broken, not 'not installed'",
          stuckWord == .broken("Removal is incomplete; receipt retained."))
    check("completion: the row offers Remove",
          stuckWord.offersRemoval && Store.cliToolRemovable(presence: .absent, status: stuckWord))
    check("completion: Remove all covers it",
          Store.removeAllCovers(stuckWord, removable: Store.cliToolRemovable(presence: .absent, status: stuckWord)))
    try lock(completionDir, false)
    let retried = Store.removeCompletionFiles(failed.remembered ?? [])
    check("completion: the retry empties the receipt",
          retried.remembered == nil && retried.failure == nil && !fm.fileExists(atPath: completion.path))
    check("completion: the row reads not installed again, with the new receipt and the old one",
          Store.detectCLITool(.absent, remembered: []) == .notInstalled
              && Store.detectCLITool(.absent, remembered: [completion.path]) == .notInstalled
              && !Store.cliToolRemovable(presence: .absent, status: .notInstalled))
    check("completion: a foreign file at the link path is still never offered Remove or covered",
          !Store.removeAllCovers(.broken("Not a symlink Tally manages"),
                                 removable: Store.cliToolRemovable(presence: .foreignFile,
                                                                   status: .broken("Not a symlink Tally manages"))))

    // MARK: The SKILL.md receipt

    let skillDir = try folder("skill")
    let skillFile = skillDir.appendingPathComponent("SKILL.md")
    try "tally-skill v1\n".write(to: skillFile, atomically: true, encoding: .utf8)
    try lock(skillDir, true)
    var skillThrew = false
    do { try Store.removeSkill(in: skillFile) } catch { skillThrew = true }
    check("skill: the failed removal throws and the file stays", skillThrew && fm.fileExists(atPath: skillFile.path))
    try skillCells("skill", stuck: Receipts(skills: [skillFile.path]), cleared: Receipts()) {
        try lock(skillDir, false)
        try Store.removeSkill(in: skillFile)
    }

    // MARK: The command file receipt

    let command = Store.promptCommands[0]
    let home = try folder("home")
    let commandFile = Store.promptCommandFile(inHome: home, command: command)
    try fm.createDirectory(at: commandFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try command.markdown.write(to: commandFile, atomically: true, encoding: .utf8)
    try lock(commandFile.deletingLastPathComponent(), true)
    let commandPass = Store.removalPass([commandFile.path], owes: { Store.promptCommandPathOutstanding($0, command: command) }) {
        try Store.removePromptCommandEveryName(in: URL(fileURLWithPath: $0), command: command)
    }
    check("command: the failed removal stays on the receipt", commandPass.remembered == [commandFile.path])
    try skillCells("command", stuck: Receipts(commands: commandPass.remembered ?? []), cleared: Receipts()) {
        try lock(commandFile.deletingLastPathComponent(), false)
        try Store.removePromptCommandEveryName(in: commandFile, command: command)
    }

    // MARK: The prompt hook receipt (settings.json)

    let hookDir = try folder("hook")
    let settings = hookDir.appendingPathComponent("settings.json")
    let binary = URL(fileURLWithPath: "/Applications/Tally.app/Contents/Helpers/tally")
    _ = try Store.upsertPromptHook(
        in: settings, hooks: Store.promptHookEntries(binary, command: command, nativePicker: false), hook: command)
    check("hook: the fixture carries our hook", Store.settingsCarryPromptHook(settings, hook: command))
    try lock(hookDir, true)
    var hookThrew = false
    do { _ = try Store.removePromptHookEveryName(in: settings, hook: command) } catch { hookThrew = true }
    check("hook: the failed removal throws and the hook stays",
          hookThrew && Store.settingsCarryPromptHook(settings, hook: command))
    try skillCells("hook", stuck: Receipts(hooks: [settings.path]), cleared: Receipts()) {
        try lock(hookDir, false)
        _ = try Store.removePromptHookEveryName(in: settings, hook: command)
    }

    // MARK: The MCP server receipt (.claude.json)

    let stateDir = try folder("state")
    let state = stateDir.appendingPathComponent(".claude.json")
    _ = try Store.upsertMCPServer(in: state, binary: binary)
    check("mcp: the fixture registers our server", Store.mcpServerIsRegistered(state, binary: binary))
    try lock(stateDir, true)
    var serverThrew = false
    do { try Store.removeMCPServer(in: state) } catch { serverThrew = true }
    check("mcp: the failed removal throws and the server stays",
          serverThrew && Store.mcpServerIsRegistered(state, binary: binary))
    try skillCells("mcp", stuck: Receipts(servers: [state.path]), cleared: Receipts()) {
        try lock(stateDir, false)
        try Store.removeMCPServer(in: state)
    }

    // MARK: What does NOT count as outstanding, and what always does

    let junk = dir.appendingPathComponent("junk.json")
    try Data("{ not json".utf8).write(to: junk)
    check("a settings.json that will not parse is still owed a removal",
          Receipts(hooks: [junk.path]).outstanding)
    check("…and so is a .claude.json that will not parse", Receipts(servers: [junk.path]).outstanding)
    let clean = dir.appendingPathComponent("clean.json")
    try Data("{\"model\": \"x\"}".utf8).write(to: clean)
    check("a document with nothing of ours owes nothing",
          !Receipts(hooks: [clean.path], servers: [clean.path]).outstanding)
    check("a path whose file has gone owes nothing, so a deleted home cannot hold the row broken",
          !Receipts(skills: [missingSkill.path], commands: [missingSkill.path],
                    hooks: [missingSkill.path], servers: [missingSkill.path]).outstanding)
    let theirsSkill = dir.appendingPathComponent("their-SKILL.md")
    try "# somebody else's skill\n".write(to: theirsSkill, atomically: true, encoding: .utf8)
    check("a SKILL.md that is not ours owes nothing", !Receipts(skills: [theirsSkill.path]).outstanding)
    check("an empty set of receipts owes nothing", !Receipts().outstanding)

    // MARK: C1: a script nobody installed through us is never ours to take

    let foreignScript = "#!/bin/sh\nexec /opt/custom-wrapper \"$@\"\n"
    let isRoot = getuid() == 0
    for shim in Store.Shim.allCases {
        let name = shim.rawValue
        for block in [true, false] {
            check("shim \(name) (PATH block \(block)): a script without our header reads as somebody else's",
                  Store.detectShim(script: foreignScript, blockPresent: block) == Store.foreignShimStatus)
        }
        let foreign = Store.detectShim(script: foreignScript, blockPresent: true)
        check("shim \(name): Remove all never covers a foreign script",
              !Store.removeAllCovers(foreign, removable: Store.shimRemovable(foreign)))
        let theirs = try folder("shim-foreign-\(name)").appendingPathComponent(name)
        try foreignScript.write(to: theirs, atomically: true, encoding: .utf8)
        let theirsResult = Result { try Store.removeShimScript(at: theirs) }
        check("shim \(name): the store leaves a foreign script where it is",
              (try? theirsResult.get()) != nil && (try? String(contentsOf: theirs, encoding: .utf8)) == foreignScript)

        let older = Store.shimScript(shim).replacingOccurrences(
            of: "\(Store.shimHeader)\(Store.shimVersion):", with: "\(Store.shimHeader)1:")
        let oldWord = Store.detectShim(script: older, blockPresent: true)
        let noBlockWord = Store.detectShim(script: Store.shimScript(shim), blockPresent: false)
        check("shim \(name): our own older script is still covered",
              oldWord == .broken("Older version installed")
                  && Store.removeAllCovers(oldWord, removable: Store.shimRemovable(oldWord)))
        check("shim \(name): our own script with no PATH block is still covered",
              noBlockWord == .broken("PATH entry is missing")
                  && Store.removeAllCovers(noBlockWord, removable: Store.shimRemovable(noBlockWord)))
        let ours = try folder("shim-ours-\(name)").appendingPathComponent(name)
        try older.write(to: ours, atomically: true, encoding: .utf8)
        try Store.removeShimScript(at: ours)
        check("shim \(name): our own older script goes", !fm.fileExists(atPath: ours.path))

        if isRoot { print("SKIP shim \(name) unreadable (running as root, which reads it anyway)"); continue }
        let sealed = try folder("shim-sealed-\(name)").appendingPathComponent(name)
        try Store.shimScript(shim).write(to: sealed, atomically: true, encoding: .utf8)
        try unreadable(sealed, true)
        var sealedThrew = false
        do { try Store.removeShimScript(at: sealed) } catch { sealedThrew = true }
        check("shim \(name): an unreadable script throws and stays", sealedThrew && fm.fileExists(atPath: sealed.path))
        try? unreadable(sealed, false)   // `try?`: a mutant that deleted it already must reach the check below, not crash
        try? Store.removeShimScript(at: sealed)
        check("shim \(name): …and goes once it can be read", !fm.fileExists(atPath: sealed.path))
    }

    // MARK: C2: what a removal takes under an old name, detection sees too

    let fc = command.formerNames.count
    check("the targets cover every former name",
          Store.promptCommandRemovalTargets(for: commandFile, command: command).count == 1 + fc
              && Store.promptHookMatchers(command).count == 1 + fc
              && Store.skillRemovalTargets(for: missingSkill).count == 1 + Store.formerSkillFolderNames.count)

    let skillHome = try folder("old-skill-home")
    let currentSkill = Store.claudeSkillFile(inHome: skillHome)
    let formerSkill = Store.formerSkillFiles(besides: currentSkill)[0]
    for file in [currentSkill, formerSkill] { try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
    try Store.skillMarkdown().write(to: currentSkill, atomically: true, encoding: .utf8)
    try "tally-skill v16\n".write(to: formerSkill, atomically: true, encoding: .utf8)
    try lock(formerSkill.deletingLastPathComponent(), true)
    var oldSkillThrew = false
    do { try Store.removeSkillFiles([currentSkill]) } catch { oldSkillThrew = true }
    check("old skill: the folder it left that will not go throws, the current one is gone",
          oldSkillThrew && !fm.fileExists(atPath: currentSkill.path) && fm.fileExists(atPath: formerSkill.path))
    let skillStuck = Receipts(skills: [currentSkill.path])
    for (label, files) in [("no accounts", [URL]()), ("the current path", [currentSkill])] {
        let word = Store.detectSkill(files: files, remembered: skillStuck)
        check("old skill (\(label)): offers Remove and Remove all covers it",
              word.offersRemoval && Store.removeAllCovers(word, removable: true))
    }
    try lock(formerSkill.deletingLastPathComponent(), false)
    try Store.removeSkillFiles([currentSkill])
    check("old skill: the retry takes the old folder and the row reads not installed",
          !fm.fileExists(atPath: formerSkill.path) && Store.detectSkill(files: [], remembered: skillStuck) == .notInstalled)

    for name in command.formerNames {
        let home = try folder("old-command-\(name)")
        let canonical = Store.promptCommandFile(inHome: home, command: command)
        let old = Store.promptCommandFile(inHome: home, named: name)
        try fm.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try command.markdown.write(to: canonical, atomically: true, encoding: .utf8)
        try "tally-command v16\n".write(to: old, atomically: true, encoding: .utf8)
        try immutable(old, true)
        let pass = Store.removalPass([canonical.path], owes: { Store.promptCommandPathOutstanding($0, command: command) }) {
            try Store.removePromptCommandEveryName(in: URL(fileURLWithPath: $0), command: command)
        }
        check("\(name) old command: the current file goes, the old one stays on the receipt",
              pass.remembered == [canonical.path] && !fm.fileExists(atPath: canonical.path) && fm.fileExists(atPath: old.path))
        let stuck = Receipts(commands: [canonical.path])
        let word = Store.detectSkill(files: [], remembered: stuck)
        check("\(name) old command: Remove all covers it", word.offersRemoval && Store.removeAllCovers(word, removable: true))
        try immutable(old, false)
        try Store.removePromptCommandEveryName(in: canonical, command: command)
        check("\(name) old command: the retry takes it and the row reads not installed",
              !fm.fileExists(atPath: old.path) && Store.detectSkill(files: [], remembered: stuck) == .notInstalled)
    }

    for name in command.formerNames {
        let oldHookDir = try folder("old-hook-\(name)")
        let oldSettings = oldHookDir.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: ["hooks": [Store.promptHookEvent: [
            ["matcher": name, "hooks": [["type": "command", "command": "/test/tally \(command.formerHookMarkers[0])"]]],
        ]]]).write(to: oldSettings)
        try lock(oldHookDir, true)
        var oldHookThrew = false
        do { _ = try Store.removePromptHookEveryName(in: oldSettings, hook: command) } catch { oldHookThrew = true }
        let carried = (try? String(contentsOf: oldSettings, encoding: .utf8))?.contains(name) ?? false
        check("\(name) old hook: the removal that cannot write throws and the entry stays", oldHookThrew && carried)
        let stuck = Receipts(hooks: [oldSettings.path])
        let word = Store.detectSkill(files: [], remembered: stuck)
        check("\(name) old hook: Remove all covers it", word.offersRemoval && Store.removeAllCovers(word, removable: true))
        try lock(oldHookDir, false)
        _ = try Store.removePromptHookEveryName(in: oldSettings, hook: command)
        check("\(name) old hook: the retry takes it and the row reads not installed",
              Store.detectSkill(files: [], remembered: stuck) == .notInstalled)
    }

    // MARK: C3: a file that cannot be looked at is not a file that is gone

    if isRoot { print("SKIP unreadable receipts (running as root, which reads them anyway)") } else {
        let sealedDir = try folder("c3-sealed")
        let sealedCompletion = sealedDir.appendingPathComponent("_tally")
        let sealedSkill = sealedDir.appendingPathComponent("SKILL.md")
        let sealedCommand = sealedDir.appendingPathComponent("tally.md")
        try ("#compdef tally\n" + Store.completionMarker + "\n").write(to: sealedCompletion, atomically: true, encoding: .utf8)
        try "tally-skill v1\n".write(to: sealedSkill, atomically: true, encoding: .utf8)
        try command.markdown.write(to: sealedCommand, atomically: true, encoding: .utf8)
        for file in [sealedCompletion, sealedSkill, sealedCommand] { try unreadable(file, true) }

        let completionPass = Store.removeCompletionFiles([sealedCompletion.path])
        let completionWord = Store.detectCLITool(.absent, remembered: [sealedCompletion.path])
        check("unreadable completion receipt is kept",
              Store.completionPathOutstanding(sealedCompletion.path) && completionPass.remembered == [sealedCompletion.path]
                  && completionPass.failure != nil && fm.fileExists(atPath: sealedCompletion.path)
                  && completionWord.offersRemoval && Store.cliToolRemovable(presence: .absent, status: completionWord))
        var skillSealedThrew = false
        do { try Store.removeSkillFiles([sealedSkill]) } catch { skillSealedThrew = true }
        let skillPass = Store.removalPass([sealedSkill.path], owes: Store.skillPathOutstanding) { try Store.removeSkill(in: URL(fileURLWithPath: $0)) }
        let skillWord = Store.detectSkill(files: [], remembered: Receipts(skills: [sealedSkill.path]))
        check("unreadable skill receipt is kept",
              skillSealedThrew && skillPass.remembered == [sealedSkill.path] && fm.fileExists(atPath: sealedSkill.path)
                  && skillWord.offersRemoval && Store.removeAllCovers(skillWord, removable: true))
        let commandSealed = Store.removalPass([sealedCommand.path], owes: { Store.promptCommandPathOutstanding($0, command: command) }) {
            try Store.removePromptCommandEveryName(in: URL(fileURLWithPath: $0), command: command)
        }
        let commandWord = Store.detectSkill(files: [], remembered: Receipts(commands: [sealedCommand.path]))
        check("unreadable command receipt is kept",
              commandSealed.remembered == [sealedCommand.path] && fm.fileExists(atPath: sealedCommand.path)
                  && commandWord.offersRemoval && Store.removeAllCovers(commandWord, removable: true))

        for file in [sealedCompletion, sealedSkill, sealedCommand] { try unreadable(file, false) }
        let again = [Store.removeCompletionFiles([sealedCompletion.path]),
                     Store.removalPass([sealedSkill.path], owes: Store.skillPathOutstanding) { try Store.removeSkill(in: URL(fileURLWithPath: $0)) },
                     Store.removalPass([sealedCommand.path], owes: { Store.promptCommandPathOutstanding($0, command: command) }) {
                         try Store.removePromptCommandEveryName(in: URL(fileURLWithPath: $0), command: command)
                     }]
        check("readable again, Remove takes all three and the receipts empty",
              again.allSatisfy { $0.remembered == nil && $0.failure == nil }
                  && [sealedCompletion, sealedSkill, sealedCommand].allSatisfy { !fm.fileExists(atPath: $0.path) }
                  && Store.detectCLITool(.absent, remembered: [sealedCompletion.path]) == .notInstalled
                  && Store.detectSkill(files: [], remembered: Receipts(skills: [sealedSkill.path],
                                                                         commands: [sealedCommand.path])) == .notInstalled)

        let behind = try folder("c3-behind")
        let behindFile = behind.appendingPathComponent("_tally")
        try ("#compdef tally\n" + Store.completionMarker + "\n").write(to: behindFile, atomically: true, encoding: .utf8)
        try unreadable(behind, true)
        let behindPass = Store.removeCompletionFiles([behindFile.path])
        check("a file behind a folder we may not search is not read as gone",
              behindPass.remembered == [behindFile.path] && behindPass.failure != nil)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: behind.path)
        check("…and goes once the folder can be searched", Store.removeCompletionFiles([behindFile.path]).remembered == nil
              && !fm.fileExists(atPath: behindFile.path))
    }
    let notText = try folder("c3-binary").appendingPathComponent("_tally")
    try Data([0xFF, 0xFE, 0x81]).write(to: notText)
    var notTextThrew = false
    do { try Store.removeCompletionFile(at: notText) } catch { notTextThrew = true }
    check("a non-UTF-8 file at a receipt path is kept, not taken",
          notTextThrew && fm.fileExists(atPath: notText.path) && Store.completionPathOutstanding(notText.path))

    // MARK: One answer for "still owed": detection and the receipt read the same thing (b986e05 third round)

    /// A folder nobody may search (000) or the way back (755); the undo list restores it either way.
    func seal(_ url: URL, _ on: Bool) throws {
        if on { undo.append { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) } }
        try fm.setAttributes([.posixPermissions: on ? 0o000 : 0o755], ofItemAtPath: url.path)
    }
    func errnoOf(_ path: String) -> Int32 { var info = stat(); return stat(path, &info) == 0 ? 0 : errno }

    // S-C1: an account folder that cannot be searched held a hook and an MCP entry, and Remove used to
    // read it as an empty document, report success and drop the receipt.
    let acct = try folder("sc1-acct")
    let acctSettings = acct.appendingPathComponent("settings.json")
    let acctState = acct.appendingPathComponent(".claude.json")
    try Data("{\"model\": \"keep\"}".utf8).write(to: acctSettings)
    try Data("{\"numStartups\": 3}".utf8).write(to: acctState)
    _ = try Store.upsertPromptHook(
        in: acctSettings, hooks: Store.promptHookEntries(binary, command: command, nativePicker: false), hook: command)
    _ = try Store.upsertMCPServer(in: acctState, binary: binary)
    let settingsBytes = try Data(contentsOf: acctSettings), stateBytes = try Data(contentsOf: acctState)
    let hookOwes: (String) -> Bool = { Store.promptHookPathOutstanding($0, hook: command) }
    let hookRemove: (String) throws -> Void = { _ = try Store.removePromptHookEveryName(in: URL(fileURLWithPath: $0), hook: command) }
    let serverRemove: (String) throws -> Void = { _ = try Store.removeMCPServer(in: URL(fileURLWithPath: $0)) }
    check("S-C1 fixture: both real files carry ours, and the row reads Removal is incomplete",
          Store.settingsCarryPromptHook(acctSettings, hook: command) && Store.mcpServerIsRegistered(acctState, binary: binary)
              && Store.detectSkill(files: [], remembered: Receipts(hooks: [acctSettings.path], servers: [acctState.path]))
                  .offersRemoval)
    // A remover that quietly does nothing and does not throw (the shape the next silent branch takes).
    let noopHook = Store.removalPass([acctSettings.path], owes: hookOwes) { _ in }
    let noopServer = Store.removalPass([acctState.path], owes: Store.mcpServerPathOutstanding) { _ in }
    check("S-C1 no-op remover: a path still owed stays on the receipt, with an error for the banner",
          noopHook.remembered == [acctSettings.path] && noopHook.failure != nil
              && noopServer.remembered == [acctState.path] && noopServer.failure != nil)
    if isRoot { print("SKIP S-C1 unsearchable account folder (running as root)") } else {
        try seal(acct, true)
        check("S-C1: the folder really answers EACCES", errnoOf(acctSettings.path) == EACCES && errnoOf(acctState.path) == EACCES)
        let hookPass = Store.removalPass([acctSettings.path], owes: hookOwes, remove: hookRemove)
        let serverPass = Store.removalPass([acctState.path], owes: Store.mcpServerPathOutstanding, remove: serverRemove)
        let sc1Manifest = dir.appendingPathComponent("sc1-manifest.json")
        Store.writeManifest(command.hookManifest, paths: hookPass.remembered, to: sc1Manifest, now: Date(), version: "t")
        Store.writeManifest(Store.mcpServerManifest, paths: serverPass.remembered, to: sc1Manifest, now: Date(), version: "t")
        check("S-C1: Remove keeps both receipts and reports why",
              Store.manifestPaths(command.hookManifest, manifest: sc1Manifest) == [acctSettings.path]
                  && Store.manifestPaths(Store.mcpServerManifest, manifest: sc1Manifest) == [acctState.path]
                  && hookPass.failure != nil && serverPass.failure != nil)
        try seal(acct, false)
        check("S-C1: nothing was written while it was sealed",
              (try? Data(contentsOf: acctSettings)) == settingsBytes && (try? Data(contentsOf: acctState)) == stateBytes)
        let hookRetry = Store.removalPass([acctSettings.path], owes: hookOwes, remove: hookRemove)
        let serverRetry = Store.removalPass([acctState.path], owes: Store.mcpServerPathOutstanding, remove: serverRemove)
        check("S-C1: with the permission back, Remove clears the hook and the server and the receipts empty",
              hookRetry.remembered == nil && hookRetry.failure == nil && serverRetry.remembered == nil && serverRetry.failure == nil
                  && !Store.settingsCarryPromptHook(acctSettings, hook: command)
                  && !Store.mcpServerIsRegistered(acctState, binary: binary)
                  && ((try? String(contentsOf: acctSettings, encoding: .utf8))?.contains("keep") ?? false)
                  && ((try? String(contentsOf: acctState, encoding: .utf8))?.contains("numStartups") ?? false)
                  && Store.detectSkill(files: [], remembered: Receipts(hooks: [acctSettings.path], servers: [acctState.path]))
                      == .notInstalled)
    }

    // S-C2: a wrapper of the user's own that only MENTIONS the header in its body is not ours.
    let wrapper = "#!/bin/bash\n# my own wrapper\nif grep -q '# tally-shim v' \"$0\"; then :; fi\nexec /opt/real \"$@\"\n"
    for shim in Store.Shim.allCases {
        let name = shim.rawValue
        let mine = try folder("sc2-\(name)").appendingPathComponent(name)
        try wrapper.write(to: mine, atomically: true, encoding: .utf8)
        let word = Store.detectShim(script: wrapper, blockPresent: true)
        check("S-C2 shim \(name): a wrapper that quotes the header reads as somebody else's and is not covered",
              !Store.shimScriptIsOurs(wrapper) && word == Store.foreignShimStatus
                  && !Store.removeAllCovers(word, removable: Store.shimRemovable(word)))
        try Store.removeShimScript(at: mine)
        check("S-C2 shim \(name): Remove leaves the wrapper byte for byte, and the launch upkeep does not rewrite it",
              (try? String(contentsOf: mine, encoding: .utf8)) == wrapper && !Store.shimNeedsUpdate(at: mine))
        // The writers of every version put the header on line 2, so those are still ours.
        let older = Store.shimScript(shim).replacingOccurrences(
            of: "\(Store.shimHeader)\(Store.shimVersion):", with: "\(Store.shimHeader)1:")
        try older.write(to: mine, atomically: true, encoding: .utf8)
        check("S-C2 shim \(name): an older script of ours is still ours and still wants the upkeep",
              Store.shimScriptIsOurs(older) && Store.shimNeedsUpdate(at: mine))
        let quoting = older + "\n# \(Store.shimHeader)\(Store.shimVersion): quoted\n"
        check("S-C2 shim \(name): quoting the current header further down does not make an older one current",
              !Store.shimIsCurrent(quoting))
        try Store.shimScript(shim).write(to: mine, atomically: true, encoding: .utf8)
        check("S-C2 shim \(name): a current script needs no upkeep, and an absent one none either",
              !Store.shimNeedsUpdate(at: mine) && !Store.shimNeedsUpdate(at: mine.appendingPathExtension("gone")))
    }

    // S-I3: the first account's old skill cannot be read; the second account's must go whatever the order.
    if isRoot { print("SKIP S-I3 unreadable old skill (running as root)") } else {
        func accounts(_ tag: String) throws -> (a: URL, b: URL, formerA: URL, formerB: URL) {
            var current: [URL] = [], former: [URL] = []
            for name in ["a", "b"] {
                let file = Store.claudeSkillFile(inHome: try folder("si3-\(tag)-\(name)"))
                let old = Store.formerSkillFiles(besides: file)[0]
                for f in [file, old] { try fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true) }
                try Store.skillMarkdown().write(to: file, atomically: true, encoding: .utf8)
                try "tally-skill v16\n".write(to: old, atomically: true, encoding: .utf8)
                current.append(file); former.append(old)
            }
            try unreadable(former[0], true)
            return (current[0], current[1], former[0], former[1])
        }
        for (label, forward) in [("blocked first", true), ("blocked last", false)] {
            let acc = try accounts("order-\(forward)")
            var threw = false
            do { try Store.removeSkillFiles(forward ? [acc.a, acc.b] : [acc.b, acc.a]) } catch { threw = true }
            check("S-I3 (\(label)): the healthy account's skill goes either way, and the first error is thrown",
                  threw && !fm.fileExists(atPath: acc.b.path) && !fm.fileExists(atPath: acc.formerB.path)
                      && fm.fileExists(atPath: acc.formerA.path))
        }
        let acc = try accounts("pass")
        let skillPass = Store.removalPass([acc.a.path, acc.b.path], owes: Store.skillPathOutstanding) {
            try Store.removeSkillFiles([URL(fileURLWithPath: $0)])
        }
        check("S-I3: the receipt keeps only the blocked account",
              skillPass.remembered == [acc.a.path] && skillPass.failure != nil && !fm.fileExists(atPath: acc.b.path))
        try unreadable(acc.formerA, false)
        let skillRetry = Store.removalPass(skillPass.remembered ?? [], owes: Store.skillPathOutstanding) {
            try Store.removeSkillFiles([URL(fileURLWithPath: $0)])
        }
        check("S-I3: with the file readable again the retry takes the old folder and the receipt empties",
              skillRetry.remembered == nil && skillRetry.failure == nil && !fm.fileExists(atPath: acc.formerA.path))
    }

    // MARK: The press itself, pinned as text (the instance methods write the real receipt)

    let root = URL(fileURLWithPath: #filePath)          // tests/integrations/receiptretrychecks.swift
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String { (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? "" }
    let pane = source("Tally/Views/SettingsIntegrationsPane.swift")
    check("Remove all is the set of rows that offer a removal, not only the installed ones",
          pane.contains("IntegrationsStore.removeAllCovers(")
              && !pane.contains("filter { $0.0 == .installed }.map { $0.1.2 }"))
    check("…and runs them so a second failure does not wipe the first from the banner",
          pane.contains("runKeepingErrors(installed)"))
    check("a completion that will not delete is put on the banner by the CLI Remove",
          source("Tally/Stores/IntegrationsCLITool.swift").contains("if let failure = removeCompletion() { lastError"))
    func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }
    check("shim: both rows pass the ownership answer to Remove and Remove all",
          count("integrations.canRemoveShim(.claude)", in: pane) >= 2
              && count("integrations.canRemoveShim(.codex)", in: pane) >= 2
              && !pane.contains("{ integrations.removeShim(.claude) }, nil, true)")
              && !pane.contains("{ integrations.removeShim(.codex) }, nil, true)"))
    let skillSource = source("Tally/Stores/IntegrationsSkill.swift")
    let commandSource = source("Tally/Stores/IntegrationsPromptCommand.swift")
    let hookSource = source("Tally/Stores/IntegrationsPromptHook.swift")
    func body(_ text: String, from start: String) -> String { text.components(separatedBy: start).dropFirst().first ?? "" }
    // Detection reads the named `owes` helpers, and each helper reads the same list its remover does.
    let outstandingBody = body(skillSource, from: "var outstanding: Bool {")
    check("detection and removal read one list",
          body(skillSource, from: "static func removeSkillFiles(").contains("skillRemovalTargets(")
              && body(skillSource, from: "static func skillPathOutstanding(").contains("skillRemovalTargets(")
              && body(commandSource, from: "static func removePromptCommandEveryName(").contains("promptCommandRemovalTargets(")
              && body(commandSource, from: "static func promptCommandPathOutstanding(").contains("promptCommandRemovalTargets(")
              && body(hookSource, from: "static func removePromptHookEveryName(").contains("promptHookMatchers(")
              && body(hookSource, from: "static func promptHookPathOutstanding(").contains("promptHookMatchers(")
              && outstandingBody.contains("S.skillPathOutstanding")
              && outstandingBody.contains("S.promptCommandPathOutstanding(")
              && outstandingBody.contains("S.promptHookPathOutstanding(")
              && outstandingBody.contains("S.mcpServerPathOutstanding")
              && count("[file] + command.formerNames", in: commandSource) == 1
              && count("[hook.name] + hook.formerNames", in: hookSource) == 1)
}
