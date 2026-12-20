import Foundation

// The Claude Code skill integration - split from IntegrationsStore.swift for file size. The
// stored `skillStatus` property stays in the store (extensions cannot add stored properties);
// where the skill file goes, who owns it, and how an install is brought forward live here. Its
// TEXT is IntegrationsSkillContent.swift, and the move between skill folders (which is where an
// install already on disk comes from) is IntegrationsSkillFolderMove.swift.
extension IntegrationsStore {
    /// One SKILL.md per discovered claude home, deduplicated by physical file (shared setups
    /// symlink the same skills tree everywhere - one edit must not be counted N times).
    private nonisolated static func claudeSkillFiles() -> [URL] {
        var seen = Set<String>()
        return ClaudeAccounts.discoverWithoutBlocking().compactMap { account -> URL? in
            guard let home = account.launchHome else { return nil }
            let url = claudeSkillFile(inHome: URL(fileURLWithPath: home))
            return seen.insert(url.resolvingSymlinksInPath().path).inserted ? url : nil
        }
    }

    /// Every path the skill can actually live at: the discovered accounts' files plus every path
    /// the manifest remembers. Accounts that logged out since install are no longer discovered,
    /// but their SKILL.md is still on disk, so both remove and the auto-update must see it -
    /// otherwise an orphan lies in wait for a later re-login.
    ///
    /// A remembered path is read through `currentSkillFile(forRecordedPath:)`, which is what makes
    /// a manifest written before the folder move name the install of today rather than the one it
    /// recorded (IntegrationsSkillFolderMove.swift).
    nonisolated static func installedSkillFiles() -> [URL] {
        var files = claudeSkillFiles()
        for path in manifestPaths("claudeSkill") {
            let file = currentSkillFile(forRecordedPath: URL(fileURLWithPath: path))
            if !files.contains(where: { $0.path == file.path }) { files.append(file) }
        }
        return files
    }

    /// Whether a skills file on disk is one Tally wrote. The one predicate behind "is the skill
    /// installed here", asked by the launch-time update and by the settings self-heal, which must
    /// agree: a heal that judged installation differently would put hooks back into a home the user
    /// had uninstalled from.
    nonisolated static func skillFileIsOurs(_ contents: String) -> Bool { contents.contains("tally-skill v") }

    /// Those of `files` that exist and are ours. Absence is the signal the self-heal reads as "the
    /// user does not want this here", so it is asked of the file rather than of the manifest, which
    /// records intent from install time and not the state now.
    nonisolated static func oursAmong(_ files: [URL]) -> [URL] {
        files.filter {
            (try? String(contentsOf: $0, encoding: .utf8)).map(skillFileIsOurs) == true
        }
    }

    /// The text at `url`: nil only when truly absent; throws when unreadable or not UTF-8.
    nonisolated static func receiptText(_ url: URL) throws -> String? {
        guard let data = try receiptFileData(url) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return text
    }

    /// `receiptPathOutstanding` over a text file: owed when it is there and ours, or there and not text.
    nonisolated static func receiptTextOutstanding(_ path: String, isOurs: (String) -> Bool) -> Bool {
        receiptPathOutstanding(path) { String(data: $0, encoding: .utf8).map(isOurs) ?? true }
    }

    /// `receiptPathOutstanding` over a JSON object file: owed when it carries ours, or does not parse.
    nonisolated static func receiptJSONOutstanding(_ path: String, carries: ([String: Any]) -> Bool) -> Bool {
        do { return try receiptJSONObject(URL(fileURLWithPath: path)).map(carries) ?? false } catch { return true }
    }

    /// The JSON object at `url`: nil only when truly absent or empty (nothing of ours can be there);
    /// throws when unreadable, unparseable, or not an object. The one read that tells "known
    /// absent" from "could not look", which `receiptJSONOutstanding` folds into one Bool.
    nonisolated static func receiptJSONObject(_ url: URL) throws -> [String: Any]? {
        guard let data = try receiptFileData(url), !data.isEmpty else { return nil }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }

    /// The whole provenance record, or an empty one when the file is absent, unreadable, or not a
    /// JSON object. One reader for every asker, which is what lets a question about the manifest as
    /// a WHOLE be asked at all: whether any component has ever written a Claude settings.json is not
    /// answerable one component at a time (`settingsWriteAuthorized`).
    nonisolated static func manifestDocument(_ url: URL = manifestURL) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(
            with: (try? Data(contentsOf: url)) ?? Data())) as? [String: Any]) ?? [:]
    }

    /// The paths the manifest records for one component; empty when the entry, or the file, is
    /// absent or unreadable. Internal for the unit tests.
    nonisolated static func manifestPaths(_ component: String, manifest url: URL = manifestURL) -> [String] {
        ((manifestDocument(url)[component] as? [String: Any])?["paths"] as? [String]) ?? []
    }

    /// The four receipts a skill removal can leave paths on (fc21d175): its own SKILL.md files, the
    /// command files, the settings.json files holding the prompt hooks, and the .claude.json files
    /// holding the MCP server. Each is the retry list of a Remove that could not finish.
    struct SkillReceipts: Equatable {
        var skills: [String] = [], commands: [String] = [], hooks: [String] = [], servers: [String] = []

        static func onDisk() -> SkillReceipts {
            SkillReceipts(
                skills: IntegrationsStore.manifestPaths("claudeSkill").map {
                    IntegrationsStore.currentSkillFile(forRecordedPath: URL(fileURLWithPath: $0)).path
                },
                commands: IntegrationsStore.promptCommands.flatMap { IntegrationsStore.manifestPaths($0.commandManifest) },
                hooks: IntegrationsStore.promptCommands.flatMap { IntegrationsStore.manifestPaths($0.hookManifest) },
                servers: IntegrationsStore.manifestPaths(IntegrationsStore.mcpServerManifest))
        }

        /// Whether any remembered path still owes a removal. A document that will not parse counts
        /// as owing one: the commonest way a removal throws is that it could not read the file.
        var outstanding: Bool {
            typealias S = IntegrationsStore
            // Each question is the removal pass's own `owes` (a named helper over the same target
            // list the removal walks, C2): a name the removal takes is a name this sees, so a
            // leftover under an old one cannot read "not installed".
            // ponytail: covers the names in formerNames/formerSkillFolderNames only, add a name there when one is retired.
            return skills.contains(where: S.skillPathOutstanding)
                || commands.contains { path in S.promptCommands.contains { S.promptCommandPathOutstanding(path, command: $0) } }
                || hooks.contains { path in S.promptCommands.contains { S.promptHookPathOutstanding(path, hook: $0) } }
                || servers.contains(where: S.mcpServerPathOutstanding)
        }
    }

    /// Whether a remembered SKILL.md path still owes a removal, in the folder it is in now and in
    /// every folder the skill has left.
    nonisolated static func skillPathOutstanding(_ path: String) -> Bool {
        skillRemovalTargets(for: URL(fileURLWithPath: path))
            .contains { receiptTextOutstanding($0.path, isOurs: skillFileIsOurs) }
    }

    static func detectSkill() -> Status { detectSkill(files: claudeSkillFiles(), remembered: .onDisk()) }

    static func detectSkill(files: [URL], remembered: SkillReceipts) -> Status {
        guard !files.isEmpty else { return receiptResidueStatus(remembered.outstanding) }
        var ours = 0, older = 0, foreign = 0
        for file in files {
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            if content.contains("tally-skill v\(skillVersion)") { ours += 1 }
            else if content.contains("tally-skill v") { older += 1 }
            else { foreign += 1 }
        }
        if foreign > 0 { return .broken(occupiedSkillMessage) }
        if older > 0 { return .broken(L("Older version installed")) }
        if ours == 0 { return receiptResidueStatus(remembered.outstanding) }
        guard ours == files.count else { return .broken(L("Not installed for every account")) }
        // The slash commands and their prompt hooks ship WITH the skill, so an install carrying
        // only the SKILL.md - or carrying one command but not a second the app has since gained -
        // is an install from an older app: the same "bring it up to date" answer the version marker
        // gets, and `autoUpdateSkill()` does exactly that at the next launch.
        return Self.promptCommandsAreCurrent(forSkillFiles: files, population: Self.claudeHomes())
            ? .installed : .broken(L("Older version installed"))
    }

    func installSkill() {
        guard guardNotDev() else { return }
        lastError = nil
        let files = Self.claudeSkillFiles()
        do {
            // Whatever of ours is still in a folder the skill has left goes with the same press:
            // the install just written is the one Claude Code loads, and the other is shadowing a
            // slash command (IntegrationsSkillFolderMove.swift).
            for file in files { _ = try Self.upsertSkillClearingFormerFolders(in: file) }
            recordManifest("claudeSkill", paths: files.isEmpty ? nil : files.map(\.path))
        } catch {
            lastError = error.localizedDescription
        }
        // Outside the do/catch above on purpose: a skills folder that refused the SKILL.md says
        // nothing about the commands folder next to it, and this call reports its own failures.
        syncPromptCommands(forSkillFiles: files)
        refresh()
    }

    func removeSkill() {
        guard guardNotDev() else { return }
        lastError = nil
        let files = Self.installedSkillFiles()
        // The receipt keeps what is still owed, so the next Remove retries exactly that.
        let pass = Self.removalPass(files.map(\.path), owes: Self.skillPathOutstanding) {
            try Self.removeSkillFiles([URL(fileURLWithPath: $0)])
        }
        if let failure = pass.failure { lastError = failure.localizedDescription }
        recordManifest("claudeSkill", paths: pass.remembered)
        removePromptCommands(forSkillFiles: files)
        refresh()
    }

    /// Each install and the folders the skill has left, so an uninstall on a machine that never got
    /// the move does not leave the orphan behind that nothing is ever coming for. A file that cannot
    /// be read or will not go throws, and the receipt keeps it. Every target is tried before the
    /// first failure is rethrown, as `removePromptCommandEveryName` does: one file that will not go
    /// must not shelter the next, whichever account it belongs to.
    static func removeSkillFiles(_ files: [URL]) throws {
        var failure: Error?
        for file in files {
            for target in skillRemovalTargets(for: file) {
                do { try removeSkill(in: target) } catch { failure = failure ?? error }
            }
        }
        if let failure { throw failure }
    }

    /// Launch-time upkeep: a skill left behind by an older app version is brought to the current
    /// one, so the agent guidance ships with the app instead of waiting for someone to notice the
    /// "Older version installed" row in Settings. Deliberately narrow, and nothing here asks the
    /// user first: an absent file stays absent (not having the skill is a choice), a foreign skill
    /// of that name is never touched, and a failure only lands in `lastError`. The one thing it
    /// does beyond a rewrite is carry an install out of a folder the skill has left, which is the
    /// same instruction applied to a path rather than to a version.
    func autoUpdateSkill() {
        // Shared state belongs to the INSTALLED release app; not `guardNotDev()`, whose user-facing
        // error has no place in a task that runs silently at launch. A locally built Release is
        // caught here too (`isUnshipped`): it wears the release bundle id, so nothing else about it
        // says it must not write, and what it wrote was a hook path inside a build tree.
        guard !BuildVariant.isUnshipped else { return }
        let harness = HarnessSkillUpdate.refresh(in: FileManager.default.homeDirectoryForCurrentUser.path + "/.tally/harness")
        if !harness.errors.isEmpty { lastError = harness.errors.joined(separator: "\n") }
        let result = Self.autoUpdateSkills(in: Self.installedSkillFiles())
        // Before the early return: when EVERY update failed (an unwritable skills folder) there is
        // nothing to record, but the failure is exactly what Settings must be able to show.
        if let error = result.error { lastError = (harness.errors + [error]).joined(separator: "\n") }
        // The command files and their hooks follow the SKILL.md's PRESENCE, not their own: an
        // install from an app that predates one has neither, and "an absent file stays absent" would
        // keep it that way forever. Run whether or not the skill itself needed rewriting, because a
        // hook can also go stale on its own (the app moved, so its binary path did).
        let commandsChanged = result.ours.isEmpty ? false
            : syncPromptCommands(forSkillFiles: result.ours)
        guard result.updated > 0 || commandsChanged else { return }
        recordManifest("claudeSkill", paths: result.ours.map(\.path))
        refresh()
    }

    /// The auto-update over a given file set, split out so it is testable without discovering the
    /// machine's real claude homes. Rewrites every file that exists AND carries our marker AND is
    /// not already current; returns the files that are ours (the install set the manifest should
    /// record), how many changes it made on disk (a file rewritten, or a former folder let go), and
    /// the first failure if any.
    static func autoUpdateSkills(in files: [URL]) -> (ours: [URL], updated: Int, error: String?) {
        var ours: [URL] = []
        var updated = 0
        var failure: String?
        for file in files {
            // THE FOLDER MOVE FIRST, because it is the one case where an absent file does not mean
            // "the user does not want this here": it is missing because the install is still in the
            // folder the skill used to live in, where it shadows the `/tally` command
            // (IntegrationsSkillFolderMove.swift). Keyed on the old folder rather than on a version,
            // since the installs that need moving are already at the current one.
            if formerSkillFolderCarriesOurs(besides: file) {
                do { updated += try upsertSkillClearingFormerFolders(in: file) } catch {
                    failure = failure ?? error.localizedDescription
                }
            }
            // Absent, unreadable, or not ours: leave it exactly as it is.
            guard let existing = try? String(contentsOf: file, encoding: .utf8),
                  skillFileIsOurs(existing) else { continue }
            ours.append(file)
            guard !existing.contains("tally-skill v\(skillVersion)") else { continue }
            do {
                if try upsertSkill(in: file) { updated += 1 }
            } catch {
                failure = failure ?? error.localizedDescription
            }
        }
        return (ours, updated, failure)
    }

    /// What Settings shows when somebody else's skill sits where ours goes. The FOLDER NAME is an
    /// argument, never part of the key: interpolating it would build a key that only exists in the
    /// catalog for whatever the folder was called that day, so the move to `tally-quota` would have
    /// dropped all four translations back to English - which is exactly what the `/tally-switch`
    /// rename did to the command's message (localizationchecks.swift).
    static var occupiedSkillMessage: String {
        String(format: L("A different skill occupies skills/%@"), skillFolderName)
    }

    /// Writes the skill into one skills file. A file that is not ours is never clobbered -
    /// a user's own skill of that name survives untouched (install reports the conflict instead).
    /// Existence and readability are distinct on purpose: an unreadable or non-UTF-8 file
    /// throws here (never overwrite what could not be inspected); only a truly absent file
    /// is a fresh install. Returns true when the file changed. Internal for the unit tests.
    static func upsertSkill(in file: URL) throws -> Bool {
        if let existing = try receiptText(file) {
            if existing == skillMarkdown() { return false }   // already ours - idempotent
            guard existing.contains("tally-skill v") else {
                throw NSError(domain: "tally", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: occupiedSkillMessage,
                ])
            }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try skillMarkdown().write(to: file, atomically: true, encoding: .utf8)
        return true
    }

    /// Reverses `upsertSkill`: removes only a skill that IS ours, then clears the skill
    /// folder when nothing else lives inside. Anything not ours is left untouched.
    static func removeSkill(in file: URL) throws {
        guard try receiptFileCarries(file, skillFileIsOurs) else { return }
        try FileManager.default.removeItem(at: file)
        let dir = file.deletingLastPathComponent()
        if let leftovers = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
           leftovers.isEmpty {
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
