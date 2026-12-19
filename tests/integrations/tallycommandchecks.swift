import Foundation

// `/tally` and the prompt hook behind it: the command file's prose, the file surgery either half
// needs, and the settings.json merge. Split from main.swift for file size.
//
// The hook is what makes the feature worth having (a named account moves without waking a model),
// but the risk lives in the other half: the merge writes into settings.json, which is the user's
// entire harness configuration and, on shared setups, one physical file behind several accounts.
// So most of what is asserted below is what comes out UNCHANGED.
// The command descriptor applied to the shared machinery. These checks were written when there
// were two commands and the account one was called `switchCommand`; the machinery is the same
// machinery and the merged command is the one descriptor there is, so they keep their names and
// point at it here, once.
extension IntegrationsStore {
    static var switchCommand: PromptCommand { tallyPromptCommand }
    static func switchCommandMarkdown() -> String { switchCommand.markdown }
    static var switchCommandMarker: String { promptCommandMarker }
    static func switchCommandFile(inHome home: URL) -> URL {
        promptCommandFile(inHome: home, command: switchCommand)
    }
    static func upsertSwitchCommand(in file: URL) throws -> Bool {
        try upsertPromptCommand(in: file, command: switchCommand)
    }
    static func removeSwitchCommand(in file: URL) throws {
        try removePromptCommand(in: file)
    }
    static func switchHookCommand(_ binary: URL) -> String {
        promptHookCommand(binary, command: switchCommand)
    }
    /// The plain single-command registration, which is what an install writes wherever the native
    /// picker is not available (`promptHookEntries`, nativePicker false). These checks are about
    /// the surgery around it - what survives a merge, what a shared settings file does - and that
    /// is the same surgery whichever shape is being placed, so they keep asserting the simpler one
    /// and the pair has checks of its own (nativepickerchecks.swift).
    static func plainHook(_ command: String) -> [[String: Any]] {
        [["type": "command", "command": command]]
    }
    static func settingsRegisteringSwitchHook(_ settings: [String: Any],
                                              command: String) -> [String: Any]? {
        settingsRegisteringPromptHook(settings, hooks: plainHook(command), hook: switchCommand)
    }
    static func settingsWithoutSwitchHook(_ settings: [String: Any]) -> [String: Any]? {
        settingsWithoutPromptHook(settings, hook: switchCommand)
    }
    static func upsertSwitchHook(in file: URL, command: String) throws -> Bool {
        try upsertPromptHook(in: file, hooks: plainHook(command), hook: switchCommand)
    }
    static func removeSwitchHook(in file: URL) throws -> Bool {
        try removePromptHook(in: file, hook: switchCommand)
    }
    static func settingsCarrySwitchHook(_ file: URL) -> Bool {
        settingsCarryPromptHook(file, hook: switchCommand)
    }
    static func switchCommandIsCurrent(forSkillFiles files: [URL], population: [URL]) -> Bool {
        promptCommandIsCurrent(forSkillFiles: files, population: population, command: switchCommand)
    }
    static func syncSwitchCommand(inHomes homes: [URL],
                                  hookCommand: String) -> PromptCommandSync {
        syncPromptCommand(inHomes: homes, hooks: plainHook(hookCommand), command: switchCommand)
    }
}

@MainActor
func runTallyCommandChecks(tmp: URL, skill currentSkill: String) throws {
    // MARK: /tally - the command file, which is the FALLBACK half of the feature.
    //
    // The hook answers a named account or model without waking a model at all; this file is what
    // runs when it did not (not registered, shell execution off, or nothing named). So it has to
    // stand alone, and it has to describe the hook rather than assume it.
    let command = IntegrationsStore.switchCommandMarkdown()
    let commandProse = command.split(separator: "\n")
        .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    check("command carries the version marker",
          command.contains(IntegrationsStore.switchCommandMarker))
    check("the command marker moves with the skill's version, since they ship together",
          IntegrationsStore.switchCommandMarker == "tally-command v\(IntegrationsStore.skillVersion)")
    check("command carries no em dash", !command.contains("\u{2014}"))
    check("command declares its argument hint and the tool it needs",
          command.contains("argument-hint: [account name] | [model] [effort]")
              && command.contains("allowed-tools: Bash(tally:*)"))
    // Claude itself must not be able to call this command: with no hook to draw the panel, a model
    // that ran `/tally` could only say the picker did not answer (seen 2026-12-11). The field has to
    // sit between the frontmatter's two `---` lines, or Claude Code never reads it.
    let commandLines = command.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let frontmatterEnd = commandLines.indices.dropFirst().first { commandLines[$0] == "---" } ?? 0
    check("/tally is invisible to the model: disable-model-invocation sits in its frontmatter",
          commandLines.first == "---" && frontmatterEnd > 1
              && commandLines[1..<frontmatterEnd].contains("disable-model-invocation: true"))
    check("the skill stays model-invocable: the field is not in tally-quota",
          !IntegrationsStore.skillMarkdown().contains("disable-model-invocation"))
    // Spelled as it must be RUN. `$ARGUMENTS` is the whole rest of the typed line, quoted because
    // account labels contain spaces ("Claude 4").
    check("command queues the move with what the user typed",
          command.contains("tally account \"$ARGUMENTS\""))

    // THE FILE IS A SHORT ANSWER NOW, NOT A SECOND IMPLEMENTATION, and that is the change the
    // native picker made to it. Reaching it means neither the tool hook nor its backstop answered,
    // so the turn it costs is exactly the turn this command exists to avoid: the only thing worth
    // spending it on is telling the user how to stop paying it. The fleet reading, the
    // AskUserQuestion picker and the cap contract it used to carry are the SKILL's to teach (each
    // of them still asserted on `skillProse`, main.swift), and a second copy here bought a longer
    // turn on the one path that exists because turns are expensive.
    check("command says, first, that Tally did not answer",
          commandProse.contains("If you are reading this, Tally's hook did not answer"))
    check("…and that this turn is the cost the command exists to avoid",
          commandProse.contains("this turn is the cost the command exists to avoid: answer "
              + "briefly and end it"))
    check("command tells an agent with nothing to act on to run nothing at all",
          commandProse.contains("Do not run anything and do not open a picker"))
    check("…and hands the user the two lines that work without any of it",
          commandProse.contains("tally account \"<account>\"")
              && commandProse.contains("Try `/tally` again"))
    // Both reasons, neutrally: a dialog left open past the hook's deadline lets the expansion
    // through with the server perfectly healthy, so "restart the session" alone is advice for a
    // problem that user does not have (main.swift states the incident).
    check("…and names both ways a prompt can reach it, without diagnosing the wrong one",
          commandProse.contains("it is not connected, or the panel was left")
              && commandProse.contains("restart the session if it keeps happening"))
    check("command relays the timing, which is the thing a user gets wrong",
          commandProse.contains("The change happens when this turn ENDS"))
    check("…and that the conversation comes through it",
          commandProse.contains("the conversation survives it"))
    check("…and never says the old one-shot promise", !commandProse.contains("It is one shot"))
    check("…and that a non-zero exit means nothing was queued",
          commandProse.contains("A non-zero exit means nothing was queued"))
    // THE ONE FORM THE MERGE CANNOT READ, handed back rather than guessed at: `auto` releases a
    // pin and this command sets two, so the file names both terminal spellings instead.
    check("command hands `auto` back with both axes named",
          commandProse.contains("`auto` on its own")
              && commandProse.contains("tally model auto")
              && commandProse.contains("tally account --auto"))
    // The property all of that shortening was FOR, asserted rather than assumed: a fallback long
    // enough to need a plan is a fallback that costs several turns.
    check("…and the whole file is short enough to answer inside one turn",
          command.split(separator: "\n").count < 60)

    // Command-file surgery: the same rules the skill file gets, because it lands in the same
    // user-owned tree. A file that is not ours is never touched, in either direction.
    let commandHome = tmp.appendingPathComponent("home-a")
    let commandFile = IntegrationsStore.switchCommandFile(inHome: commandHome)
    check("the command file lands where Claude Code looks for it",
          commandFile.path == commandHome.appendingPathComponent("commands/tally.md").path)
    check("the home is read back off a skill path, which is what pairs the two",
          IntegrationsStore.claudeHome(
            ofSkillFile: IntegrationsStore.claudeSkillFile(inHome: commandHome)).path
              == commandHome.path)
    check("fresh command install writes the file",
          try IntegrationsStore.upsertSwitchCommand(in: commandFile) == true
              && FileManager.default.fileExists(atPath: commandFile.path))
    check("re-installing the command is idempotent",
          try IntegrationsStore.upsertSwitchCommand(in: commandFile) == false)
    let staleCommand = command.replacingOccurrences(
        of: IntegrationsStore.switchCommandMarker, with: "tally-command v0")
    try staleCommand.write(to: commandFile, atomically: true, encoding: .utf8)
    check("an older command file is upgraded in place",
          try IntegrationsStore.upsertSwitchCommand(in: commandFile) == true
              && String(contentsOf: commandFile, encoding: .utf8) == command)
    try IntegrationsStore.removeSwitchCommand(in: commandFile)
    check("remove deletes the command and its emptied folder",
          !FileManager.default.fileExists(atPath: commandFile.path)
              && !FileManager.default.fileExists(
                atPath: commandFile.deletingLastPathComponent().path))

    let userCommand = "---\ndescription: my own switcher\n---\nmine"
    try FileManager.default.createDirectory(at: commandFile.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try userCommand.write(to: commandFile, atomically: true, encoding: .utf8)
    var refusedCommand = false
    do { _ = try IntegrationsStore.upsertSwitchCommand(in: commandFile) } catch {
        refusedCommand = true
    }
    let afterCommandRefusal = try String(contentsOf: commandFile, encoding: .utf8)
    check("a user's own tally-account.md is never clobbered",
          refusedCommand && afterCommandRefusal == userCommand)
    try IntegrationsStore.removeSwitchCommand(in: commandFile)
    check("remove leaves a foreign command untouched",
          try String(contentsOf: commandFile, encoding: .utf8) == userCommand)

    // MARK: the hook registration - one entry in a file that is the user's whole harness.
    //
    // settings.json holds their model, permissions, other hooks, everything. The merge below is
    // the only part of Tally that writes into it wholesale, so what is asserted here is mostly the
    // NEGATIVE: what comes out unchanged.
    let helper = URL(fileURLWithPath: "/Applications/Tally.app/Contents/Helpers/tally")
    let hookCommand = IntegrationsStore.switchHookCommand(helper)
    check("the registration quotes the binary path and names the subcommand",
          hookCommand == "\"/Applications/Tally.app/Contents/Helpers/tally\" hook-tally")
    func expansion(_ settings: [String: Any]) -> [[String: Any]] {
        ((settings["hooks"] as? [String: Any])?["UserPromptExpansion"] as? [[String: Any]]) ?? []
    }
    func commands(_ settings: [String: Any]) -> [String] {
        expansion(settings).flatMap { entry in
            (entry["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
        }
    }
    let registered = IntegrationsStore.settingsRegisteringSwitchHook([:], command: hookCommand)
    check("an empty settings file gets exactly one entry, matched on the command name",
          registered.map(expansion)?.count == 1
              && expansion(registered ?? [:]).first?["matcher"] as? String == "tally")
    check("…running our subcommand", commands(registered ?? [:]) == [hookCommand])
    check("re-registering the same thing changes nothing",
          IntegrationsStore.settingsRegisteringSwitchHook(registered ?? [:],
                                                          command: hookCommand) == nil)

    // The conservative case, and the reason this is a merge rather than a write: a real harness.
    let harness: [String: Any] = [
        "model": "opusplan",
        "permissions": ["allow": ["Bash(git:*)"]],
        "hooks": [
            "PreToolUse": [["matcher": "Bash",
                            "hooks": [["type": "command", "command": "guard.sh"]]]],
            "UserPromptExpansion": [["matcher": "their-command",
                                     "hooks": [["type": "command", "command": "theirs.sh"]]]],
        ],
    ]
    guard let merged = IntegrationsStore.settingsRegisteringSwitchHook(harness,
                                                                      command: hookCommand)
    else { fatalError("registering into a populated harness must produce a document") }
    check("every unrelated key survives the merge",
          merged["model"] as? String == "opusplan"
              && ((merged["permissions"] as? [String: Any])?["allow"] as? [String]) == ["Bash(git:*)"])
    check("other hook events survive it",
          ((merged["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])?.count == 1)
    check("another slash command's own expansion hook survives it, and stays first",
          expansion(merged).count == 2
              && expansion(merged).first?["matcher"] as? String == "their-command")
    check("…and ours is the one that was added", commands(merged).contains(hookCommand))

    // The app moved (dragged elsewhere, or replaced by an update): the entry is ours, its path is
    // stale, and it is REWRITTEN in place rather than duplicated - two entries would run the hook
    // twice, one of them pointing at a binary that is gone.
    let moved = IntegrationsStore.switchHookCommand(
        URL(fileURLWithPath: "/Users/x/Applications/Tally.app/Contents/Helpers/tally"))
    guard let repaired = IntegrationsStore.settingsRegisteringSwitchHook(merged, command: moved)
    else { fatalError("a stale binary path must be rewritten") }
    check("a moved app rewrites our entry instead of adding a second one",
          expansion(repaired).count == 2 && commands(repaired) == ["theirs.sh", moved])

    // Removal takes ours out and nothing else, then unwinds the keys it created.
    guard let stripped = IntegrationsStore.settingsWithoutSwitchHook(repaired) else {
        fatalError("removing a registered hook must produce a document")
    }
    check("removal takes ours and leaves theirs", commands(stripped) == ["theirs.sh"])
    check("…and does not touch the rest of the file", stripped["model"] as? String == "opusplan")
    check("removing what is not there changes nothing",
          IntegrationsStore.settingsWithoutSwitchHook(stripped) == nil)
    let onlyOurs = IntegrationsStore.settingsRegisteringSwitchHook([:], command: hookCommand) ?? [:]
    let emptied = IntegrationsStore.settingsWithoutSwitchHook(onlyOurs)
    check("uninstalling returns the file to the shape it had, keys and all",
          emptied != nil && emptied?.isEmpty == true)
    let withOther = IntegrationsStore.settingsRegisteringSwitchHook(
        ["hooks": ["PreToolUse": [["matcher": "Bash",
                                   "hooks": [["type": "command", "command": "guard.sh"]]]]]],
        command: hookCommand) ?? [:]
    let keptOther = IntegrationsStore.settingsWithoutSwitchHook(withOther)
    check("…but a hooks block with other events in it stays",
          ((keptOther?["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]])?.count == 1
              && (keptOther?["hooks"] as? [String: Any])?["UserPromptExpansion"] == nil)

    // A document whose SHAPE is unreadable is not merged into: the only safe edit to something we
    // cannot parse is none. (A user could have `hooks` as a string, or a future Claude Code could
    // change the event's shape entirely.)
    check("a hooks value of an unexpected shape is left alone",
          IntegrationsStore.settingsRegisteringSwitchHook(["hooks": "yes"],
                                                          command: hookCommand) == nil)
    check("an event list of an unexpected shape is too",
          IntegrationsStore.settingsRegisteringSwitchHook(
            ["hooks": ["UserPromptExpansion": "yes"]], command: hookCommand) == nil)

    // MARK: the same merge through the file, where the damage would be done.
    let settingsFile = tmp.appendingPathComponent("hook-home/settings.json")
    check("registering into a home with no settings.json creates one",
          try IntegrationsStore.upsertSwitchHook(in: settingsFile, command: hookCommand) == true
              && IntegrationsStore.settingsCarrySwitchHook(settingsFile))
    check("registering again writes nothing",
          try IntegrationsStore.upsertSwitchHook(in: settingsFile, command: hookCommand) == false)
    check("removing it takes the file back",
          try IntegrationsStore.removeSwitchHook(in: settingsFile) == true
              && !IntegrationsStore.settingsCarrySwitchHook(settingsFile))
    check("removing it twice writes nothing",
          try IntegrationsStore.removeSwitchHook(in: settingsFile) == false)

    // The failure that would cost a user their configuration: a settings.json that does not parse
    // (a truncated write, a hand edit gone wrong). Reading it as an empty document and writing our
    // one entry over it is the one thing that must never happen, so it is refused and reported.
    // Truncated rather than trailing-comma on purpose: Foundation's parser accepts a trailing comma
    // (verified 2026-08-06), so that fixture would have tested nothing.
    let brokenSettings = tmp.appendingPathComponent("broken-home/settings.json")
    let brokenText = "{\n  \"model\": \"opusplan\",\n  \"hooks\": {\n"   // truncated: not JSON
    try FileManager.default.createDirectory(at: brokenSettings.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try brokenText.write(to: brokenSettings, atomically: true, encoding: .utf8)
    var refusedBroken = false
    do { _ = try IntegrationsStore.upsertSwitchHook(in: brokenSettings, command: hookCommand) }
    catch { refusedBroken = true }
    var afterRefusedWrite = try String(contentsOf: brokenSettings, encoding: .utf8)
    check("an unparseable settings.json is refused, not rewritten",
          refusedBroken && afterRefusedWrite == brokenText)
    var refusedBrokenRemoval = false
    do { _ = try IntegrationsStore.removeSwitchHook(in: brokenSettings) } catch {
        refusedBrokenRemoval = true
    }
    afterRefusedWrite = try String(contentsOf: brokenSettings, encoding: .utf8)
    check("…and uninstalling will not eat it either",
          refusedBrokenRemoval && afterRefusedWrite == brokenText)
    check("a settings.json with no hook of ours reads as not carrying one",
          !IntegrationsStore.settingsCarrySwitchHook(brokenSettings))

    // MARK: detection - an install from an older app has the skill and neither of these.
    let pairHome = tmp.appendingPathComponent("pair-home")
    let pairSkill = IntegrationsStore.claudeSkillFile(inHome: pairHome)
    try FileManager.default.createDirectory(at: pairSkill.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try currentSkill.write(to: pairSkill, atomically: true, encoding: .utf8)
    check("a skill with no command file beside it is not current",
          !IntegrationsStore.switchCommandIsCurrent(forSkillFiles: [pairSkill], population: [pairHome]))
    _ = try IntegrationsStore.upsertSwitchCommand(
        in: IntegrationsStore.switchCommandFile(inHome: pairHome))
    check("…nor with the command but no hook registered",
          !IntegrationsStore.switchCommandIsCurrent(forSkillFiles: [pairSkill], population: [pairHome]))
    _ = try IntegrationsStore.upsertSwitchHook(
        in: pairHome.appendingPathComponent("settings.json"), command: hookCommand)
    check("with both, the install is current",
          IntegrationsStore.switchCommandIsCurrent(forSkillFiles: [pairSkill], population: [pairHome]))
    try staleCommand.write(to: IntegrationsStore.switchCommandFile(inHome: pairHome),
                           atomically: true, encoding: .utf8)
    check("an older command file drops it back out of current",
          !IntegrationsStore.switchCommandIsCurrent(forSkillFiles: [pairSkill], population: [pairHome]))

    // MARK: the shared settings.json - a symlink, which is how this machine is actually set up.
    //
    // `tally add` links every extra account's config at the main account's, settings.json included,
    // so one harness serves all of them. An atomic write replaces the path it is given: writing to
    // the LINK would replace the link with a regular file and sever that sharing silently, leaving
    // the other accounts on a copy that no longer follows the user's edits.
    let sharedHome = tmp.appendingPathComponent("shared-real")
    let sharedSettings = sharedHome.appendingPathComponent("settings.json")
    try FileManager.default.createDirectory(at: sharedHome, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: ["model": "opusplan"]).write(to: sharedSettings)
    let linkedHome = tmp.appendingPathComponent("shared-link")
    try FileManager.default.createDirectory(at: linkedHome, withIntermediateDirectories: true)
    let linkedSettings = linkedHome.appendingPathComponent("settings.json")
    try FileManager.default.createSymbolicLink(at: linkedSettings,
                                               withDestinationURL: sharedSettings)
    check("registering through a symlink writes the file it points at",
          try IntegrationsStore.upsertSwitchHook(in: linkedSettings, command: hookCommand) == true
              && IntegrationsStore.settingsCarrySwitchHook(sharedSettings))
    check("…and leaves the link a link, which is the sharing itself",
          (try? FileManager.default.destinationOfSymbolicLink(atPath: linkedSettings.path))
              == sharedSettings.path)
    let sharedAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: sharedSettings)))
        as? [String: Any] ?? [:]
    check("…with the settings the file already held", sharedAfter["model"] as? String == "opusplan")
    // The second account pointing at the same file: one physical document, so it is already done.
    check("a second home sharing that file writes nothing",
          try IntegrationsStore.upsertSwitchHook(in: sharedSettings, command: hookCommand) == false)
    check("uninstalling through the link takes the hook out, still without severing it",
          try IntegrationsStore.removeSwitchHook(in: linkedSettings) == true
              && !IntegrationsStore.settingsCarrySwitchHook(sharedSettings)
              && (try? FileManager.default.destinationOfSymbolicLink(atPath: linkedSettings.path))
                  == sharedSettings.path)

    // Present and unreadable is not absent. This arrives through a different door than the parse
    // failure above and costs the same thing: a file rewritten without its contents ever being seen.
    let lockedSettings = tmp.appendingPathComponent("locked-home/settings.json")
    let lockedText = "{\n  \"model\": \"opusplan\"\n}\n"
    try FileManager.default.createDirectory(at: lockedSettings.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try lockedText.write(to: lockedSettings, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedSettings.path)
    var refusedLocked = false
    do { _ = try IntegrationsStore.upsertSwitchHook(in: lockedSettings, command: hookCommand) }
    catch { refusedLocked = true }
    try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                          ofItemAtPath: lockedSettings.path)
    let lockedAfter = try String(contentsOf: lockedSettings, encoding: .utf8)
    check("a settings.json that exists but cannot be read is refused, not rewritten",
          refusedLocked && lockedAfter == lockedText)

    // MARK: whose entry is it - the identity that decides what may be rewritten and deleted.
    //
    // Ownership is the matcher AND the subcommand as its own trailing word. A substring test (what
    // this was) hands a user's own `my-hook-switcher` to Tally: replaced on install, deleted on
    // uninstall, and nothing anywhere says why their hook stopped running.
    let lookalikes: [String: Any] = ["hooks": ["UserPromptExpansion": [
        ["matcher": "my-switcher",
         "hooks": [["type": "command", "command": "/usr/local/bin/my-hook-switcher"]]],
        ["matcher": "tally-account",
         "hooks": [["type": "command", "command": "/usr/local/bin/their-own-wrapper.sh"]]],
    ]]]
    let lookalikeFile = tmp.appendingPathComponent("lookalike-home/settings.json")
    try FileManager.default.createDirectory(at: lookalikeFile.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: lookalikes).write(to: lookalikeFile)
    check("a hook that merely contains our subcommand is not ours",
          !IntegrationsStore.settingsCarrySwitchHook(lookalikeFile))
    guard let beside = IntegrationsStore.settingsRegisteringSwitchHook(lookalikes,
                                                                      command: hookCommand)
    else { fatalError("registering beside look-alike entries must produce a document") }
    check("…so ours is added beside them rather than replacing one",
          commands(beside) == ["/usr/local/bin/my-hook-switcher",
                               "/usr/local/bin/their-own-wrapper.sh", hookCommand])
    check("…and uninstalling deletes only ours",
          IntegrationsStore.settingsWithoutSwitchHook(beside).map(commands)
              == ["/usr/local/bin/my-hook-switcher", "/usr/local/bin/their-own-wrapper.sh"])
    check("a look-alike file on its own has nothing of ours to remove",
          IntegrationsStore.settingsWithoutSwitchHook(lookalikes) == nil)

    // MARK: sharing one ENTRY - a user's hook beside ours, under the same matcher.
    //
    // Claude Code runs every hook in an entry's list, so putting one next to Tally's is a normal
    // thing to do. Ownership therefore has to stop at the single hook: owning the ENTRY (which is
    // what this did) overwrote the neighbour on every update and deleted it on uninstall, with
    // nothing anywhere to say where it went.
    let sharedEntry: [String: Any] = ["hooks": ["UserPromptExpansion": [
        ["matcher": "tally", "hooks": [
            ["type": "command", "command": hookCommand],
            ["type": "command", "command": "log-my-switches.sh"],
        ]],
    ]]]
    guard let updatedEntry = IntegrationsStore.settingsRegisteringSwitchHook(sharedEntry,
                                                                            command: moved)
    else { fatalError("a stale path inside a shared entry must still be rewritten") }
    check("an update rewrites our hook in place and leaves the neighbour where it was",
          commands(updatedEntry) == [moved, "log-my-switches.sh"])
    check("…without splitting the entry in two", expansion(updatedEntry).count == 1)
    let strippedEntry = IntegrationsStore.settingsWithoutSwitchHook(sharedEntry)
    check("uninstalling takes out our hook and nothing else",
          strippedEntry.map(commands) == ["log-my-switches.sh"])
    check("…and keeps the entry the neighbour lives in",
          strippedEntry.map(expansion)?.count == 1)

    // A rename, and a rename whose cleanup failed: what an install already on disk comes
    // out holding (renamechecks.swift).
    try runRenameChecks(tmp: tmp, hookCommand: hookCommand)

    // The group semantics - which homes a settings.json speaks for, and what happens when the
    // answer changes (switchgroupchecks.swift).
    try runSwitchGroupChecks(tmp: tmp, skill: currentSkill)
}
