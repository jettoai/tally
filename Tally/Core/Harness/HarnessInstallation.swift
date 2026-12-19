import Foundation

/// An install or remove failure that the app shows in the user's language (B-4796). The sentence is
/// English here because the CLI prints it and `L()` does not exist in that target; the app translates
/// it in `IntegrationsErrorText.harnessInstall`, which has to switch over `Kind` so a new sentence does
/// not compile until it has a catalog entry. `%@` is the one place a path or an underlying error goes.
struct HarnessInstallFailure: LocalizedError {
    enum Kind: CaseIterable {
        case commandLineToolMissing, gitVisiblePaths, driftReview, selectionDiffers, changedSincePreview
        case invalidTargetHooksObject, invalidTargetHookEvent, instructionsNotOwnable, skillAlreadyExists
        case targetChangedBeforeInstall, skillTargetChanged, installationIncomplete, skillLinkChanged
        case removalIncomplete, backupMismatch, productSkillModified, instructionsNoLongerUTF8
        case instructionBlockModified, hookStructureChanged, hookGroupStructureChanged, tallyHookModified
        // `HarnessTools` (the inbox and status-line hooks the Harness row installs) shares this type.
        case homesNotAbsolute, invalidToolsReceipt, toolsAlreadyInstalled, skillOccupied, sharedConfigurationFile
        case invalidNativeHooksObject, invalidNativeHookEvent, installationTargetChanged, toolsConfigurationMismatch
        case skillModified

        /// These two end their sentence and list the paths or failures on the lines below it.
        var listsDetail: Bool { self == .gitVisiblePaths || self == .removalIncomplete }

        var sentence: String {
            switch self {
            case .commandLineToolMissing: return "Install the Tally command line tool first."
            case .gitVisiblePaths: return "Review these git-visible paths, then use --confirm-git-visible with install:"
            case .driftReview: return "Review the drift. Use migrate for individual retirements; replacement definitions require removal, installation, and native trust review."
            case .selectionDiffers: return "Selection differs from the existing installation. Use migrate to retire entries; adding selections requires removal and installation."
            case .changedSincePreview: return "Source or target changed since preview. Inspect the new plan."
            case .invalidTargetHooksObject: return "Invalid target hooks object."
            case .invalidTargetHookEvent: return "Invalid target hook event."
            case .instructionsNotOwnable: return "Existing AGENTS.md is not UTF-8 or has unowned Tally markers."
            case .skillAlreadyExists: return "A different tally-harness skill already exists."
            case .targetChangedBeforeInstall: return "Target changed before installation."
            case .skillTargetChanged: return "Skill target changed during installation."
            case .installationIncomplete: return "Installation is incomplete. Run Remove to undo recorded changes. %@"
            case .skillLinkChanged: return "Skill link changed; preserved %@"
            case .removalIncomplete: return "Removal is incomplete; receipt retained."
            case .backupMismatch: return "Backup fingerprint mismatch."
            case .productSkillModified: return "Modified product skill was preserved: %@"
            case .instructionsNoLongerUTF8: return "AGENTS.md is no longer UTF-8."
            case .instructionBlockModified: return "Modified instruction block was preserved: %@"
            case .hookStructureChanged: return "Hook structure changed; preserved %@"
            case .hookGroupStructureChanged: return "Hook group structure changed."
            case .tallyHookModified: return "Modified Tally hook was preserved: %@"
            case .homesNotAbsolute: return "Both providers need explicit absolute home paths."
            case .invalidToolsReceipt: return "Invalid tools installation receipt."
            case .toolsAlreadyInstalled: return "Remove the previous tools installation before installing it again."
            case .skillOccupied: return "A different or unowned skill occupies %@"
            case .sharedConfigurationFile: return "Claude and Codex cannot share the same native configuration file."
            case .invalidNativeHooksObject: return "Invalid native hooks object."
            case .invalidNativeHookEvent: return "Invalid native hook event."
            case .installationTargetChanged: return "Installation target changed."
            case .toolsConfigurationMismatch: return "Requested tools configuration does not match the installation receipt. Inspect tools status before removing it."
            case .skillModified: return "Modified skill was preserved: %@"
            }
        }
    }

    let kind: Kind
    /// Paths for the `%@`; shown as they are in every language.
    let details: [String]
    /// Errors that caused this one, appended after the details (each one translated by the app).
    let causes: [Error]

    init(_ kind: Kind, _ details: [String] = [], causes: [Error] = []) {
        self.kind = kind; self.details = details; self.causes = causes
    }

    var message: String { render(kind.sentence, describingCause: \.localizedDescription) }
    var errorDescription: String? { message }

    /// Puts the details, then each cause as `describingCause` words it, where the (possibly translated)
    /// sentence wants them: a list goes on the lines after the sentence, anything else into its `%@`.
    /// `String(format:)` only when there is a slot, because a sentence without one may contain a literal `%`.
    func render(_ sentence: String, describingCause: (Error) -> String) -> String {
        let detail = (details + causes.map(describingCause)).joined(separator: "\n")
        if kind.listsDetail { return detail.isEmpty ? sentence : sentence + "\n" + detail }
        return sentence.contains("%@") ? String(format: sentence, detail) : sentence
    }
}

enum HarnessInstallation {
    static func installations(in root: String) -> [HarnessManifest] {
        (try? FileManager.default.contentsOfDirectory(atPath: root))?.sorted().compactMap {
            try? HarnessIO.loadManifest(root + "/" + $0 + "/manifest.json")
        } ?? []
    }

    static func recordedLocation(_ requested: HarnessLocation) -> HarnessLocation {
        if HarnessIO.exists(requested.manifestPath) { return requested }
        // A repointed hooks symlink is drift, not proof that the prior receipt disappeared.
        return installations(in: requested.stateRoot).first {
            let old = $0.location
            return old.scope == requested.scope && old.sourceHome == requested.sourceHome
                && old.targetHome == requested.targetHome && old.project == requested.project
                && old.sharedSkills == requested.sharedSkills
        }?.location ?? requested
    }

    static func status(_ requested: HarnessLocation) throws -> [String: Any] {
        let location = recordedLocation(requested)
        guard HarnessIO.exists(location.manifestPath) else {
            let plan = try HarnessInventory.plan(location)
            return ["state": "not-installed", "plan": try HarnessIO.object(HarnessIO.encode(plan)),
                    "nativeTrust": "not-evaluated"]
        }
        let manifest = try HarnessIO.loadManifest(location.manifestPath)
        let changes = try HarnessObservation.changes(manifest)
        var report: [String: Any] = ["state": manifest.phase != "installed" ? "incomplete" : changes.isEmpty ? "installed" : "drift",
                "manifest": location.manifestPath, "scope": location.scope,
                "source": location.sourceRoot, "target": location.targetRoot,
                "protocolCandidates": manifest.hooks.filter { $0.disposition == "protocol-candidate" }.count,
                "needsAdaptation": manifest.hooks.filter { $0.disposition != "protocol-candidate" }.count,
                "selectedHookIDs": manifest.enabledHookIDs, "selectedSkillNames": manifest.enabledSkillNames,
                "registeredHooks": manifest.registrations.count,
                "selectionPolicy": manifest.selectedHookIDs == nil || manifest.selectedSkillNames == nil ? "legacy" : "explicit",
                "migration": "Use harness migrate to inspect or retire individual receipt-owned entries without reinstalling retained hooks.",
                "changes": changes, "nativeTrust": manifest.registrations.isEmpty ? "not-required" : "verify-in-codex-hooks",
                "meaning": "Registration and observation only; not a behavioral certificate."]
        let drifted = manifest.hooks.filter { manifest.enabledHookIDs.contains($0.id) }
            .filter { HarnessInventory.definitionDrifted(manifest, $0) }.map(\.id)
        if !drifted.isEmpty {
            report["driftedHookIDs"] = drifted
            report["driftAction"] = "These hooks' source definitions changed, so the bridge skips them (or blocks, for "
                + "PreToolUse, Stop, UserPromptSubmit and SubagentStop). Retire them with `" + migrateCommand(location, drop: drifted)
                + "` (preview, then add --apply), or remove and reinstall to adopt the new definitions."
        }
        let entry = HarnessExecutable.entryHealth(manifest.registrations)
        if let problem = entry["problem"] as? String {
            // A helper that cannot start protects nothing, so this is not a healthy installation.
            if report["state"] as? String == "installed" { report["state"] = "drift" }
            report["entryAction"] = "These registrations point to " + manifest.executable + ", which is " + problem
                + ". Remove and reinstall this adaptation with the current Tally command line tool."
        }
        report["health"] = ["entry": entry,
                            "definition": ["state": drifted.isEmpty ? "current" : "drifted", "driftedHookIDs": drifted],
                            "nativeTrust": ["state": report["nativeTrust"]!]]
        return report
    }

    static func migrateCommand(_ location: HarnessLocation, drop: [String]) -> String {
        var options = [("--scope", location.scope)]
        if let project = location.project { options.append(("--project", project)) }
        else { options += [("--source-home", location.sourceHome), ("--target-home", location.targetHome)] }
        options += [("--skills-root", location.sharedSkills), ("--state-root", location.stateRoot)]
        options += drop.map { ("--drop-hook", $0) }
        return (["tally harness migrate"] + options.map { $0.0 + " " + HarnessIO.quote($0.1) }).joined(separator: " ")
    }

    static func install(_ plan: HarnessPlan, executable: String, confirmGitVisible: Bool = false) throws -> HarnessManifest {
        let location = recordedLocation(plan.location)
        let executable = try HarnessExecutable.validate(executable)
        guard plan.conflicts.isEmpty else { throw HarnessError(plan.conflicts.joined(separator: "\n")) }
        guard plan.projectGitVisible.isEmpty || confirmGitVisible else {
            throw HarnessInstallFailure(.gitVisiblePaths, plan.projectGitVisible)
        }
        return try HarnessIO.locked(location.stateRoot) {
            if HarnessIO.exists(location.manifestPath) {
                let existing = try HarnessIO.loadManifest(location.manifestPath)
                guard existing.phase == "installed", try HarnessObservation.changes(existing).isEmpty else {
                    throw HarnessInstallFailure(.driftReview)
                }
                guard !plan.selectionExplicit || (Set(plan.selectedHookIDs) == Set(existing.enabledHookIDs)
                    && Set(plan.selectedSkillNames) == Set(existing.enabledSkillNames)) else {
                    throw HarnessInstallFailure(.selectionDiffers)
                }
                return existing
            }
            let fresh = try HarnessInventory.plan(location, hookIDs: plan.selectedHookIDs, skillNames: plan.selectedSkillNames)
            guard fresh.hooks == plan.hooks, fresh.links == plan.links, fresh.conflicts.isEmpty,
                  fresh.projectGitVisible == plan.projectGitVisible else {
                throw HarnessInstallFailure(.changedSincePreview)
            }
            var documents: [String: (Data?, [String: Any])] = [:]
            var registrations: [HarnessRegistration] = []
            func register(path: String, event: String, matcher: String, command: String, timeout: Double) throws {
                let command = HarnessInventory.commandMarker + command
                if documents[path] == nil {
                    try HarnessIO.rejectSymlink(path)
                    let original = try HarnessIO.data(path)
                    documents[path] = (original, try HarnessIO.object(original ?? Data("{}".utf8)))
                }
                var document = documents[path]!.1
                guard document["hooks"] == nil || document["hooks"] is [String: Any] else { throw HarnessInstallFailure(.invalidTargetHooksObject) }
                var hooks = document["hooks"] as? [String: Any] ?? [:]
                guard hooks[event] == nil || hooks[event] is [[String: Any]] else { throw HarnessInstallFailure(.invalidTargetHookEvent) }
                var groups = hooks[event] as? [[String: Any]] ?? []
                let handler: [String: Any] = ["type": "command", "command": command, "timeout": Int(ceil(timeout))]
                let group: [String: Any] = ["matcher": matcher, "hooks": [handler]]
                groups.append(group); hooks[event] = groups; document["hooks"] = hooks
                documents[path]!.1 = document
                registrations.append(HarnessRegistration(provider: path == location.targetConfig ? "codex" : "claude",
                    path: path, event: event, command: command,
                    definitionHash: try HarnessInventory.definition(event: event, group: group, handler: handler)))
            }
            let prefix = [executable, "codex-hook", "--manifest", location.manifestPath].map(HarnessIO.quote).joined(separator: " ")
            for entry in plan.bridgeable {
                try register(path: location.targetConfig, event: entry.event, matcher: entry.matcher,
                    command: prefix + " --entry " + HarnessIO.quote(entry.id), timeout: entry.timeout + 5)
            }
            var changes: [(String, String, Data?, Data)] = []
            for (path, value) in documents.sorted(by: { $0.key < $1.key }) {
                changes.append((path, "hooks", value.0, try HarnessIO.json(value.1)))
            }
            let instructionsPath = HarnessIO.canonical(location.targetInstructions)
            if instructionsPath != HarnessIO.canonical(location.sourceInstructions) {
                let original = try HarnessIO.data(instructionsPath)
                guard let text = String(data: original ?? Data(), encoding: .utf8),
                      !text.contains(HarnessSkill.begin), !text.contains(HarnessSkill.end) else {
                    throw HarnessInstallFailure(.instructionsNotOwnable)
                }
                changes.append((instructionsPath, "instructions", original,
                    Data((text + HarnessSkill.block(source: location.sourceInstructions)).utf8)))
            }
            let skill = location.targetSkills + "/tally-harness/SKILL.md", skillData = Data(HarnessSkill.text.utf8)
            let existingSkill = try HarnessIO.data(skill)
            if existingSkill != nil && existingSkill != skillData { throw HarnessInstallFailure(.skillAlreadyExists) }
            changes.append((skill, "shared-skill", existingSkill, skillData))
            let backupDirectory = location.directory + "/backups/" + UUID().uuidString
            try HarnessIO.makeDirectory(backupDirectory)
            var manifest = HarnessManifest(phase: "installing", location: location, executable: executable,
                hooks: plan.hooks, registrations: registrations, files: [], links: plan.links, observations: [:],
                selectedHookIDs: plan.selectedHookIDs, selectedSkillNames: plan.selectedSkillNames)
            for (index, item) in changes.enumerated() {
                try HarnessIO.rejectSymlink(item.0)
                guard try HarnessIO.data(item.0) == item.2 else { throw HarnessInstallFailure(.targetChangedBeforeInstall) }
                let backup = item.2 == nil ? nil : backupDirectory + "/" + String(index)
                if let backup, let data = item.2 { try HarnessIO.replace(backup, expected: nil, with: data) }
                manifest.files.append(HarnessFileReceipt(path: item.0, kind: item.1,
                    beforeHash: item.2.map(HarnessIO.hash), afterHash: HarnessIO.hash(item.3), backup: backup))
            }
            try HarnessIO.replace(location.manifestPath, expected: nil, with: HarnessIO.encode(manifest))
            do {
                for (path, _, original, replacement) in changes where original != replacement {
                    try HarnessIO.replace(path, expected: original, with: replacement)
                }
                for link in plan.links {
                    if HarnessIO.exists(link.target), HarnessIO.canonical(link.target) == HarnessIO.canonical(link.source) { continue }
                    guard !HarnessIO.exists(link.target) else { throw HarnessInstallFailure(.skillTargetChanged) }
                    try HarnessIO.makeDirectory(URL(fileURLWithPath: link.target).deletingLastPathComponent().path)
                    try FileManager.default.createSymbolicLink(atPath: link.target, withDestinationPath: link.source)
                }
                manifest.observations = try HarnessObservation.capture(location)
                manifest.phase = "installed"
                try HarnessIO.replace(location.manifestPath, expected: HarnessIO.data(location.manifestPath), with: HarnessIO.encode(manifest))
                return manifest
            } catch {
                // A partial manifest remains a retry/removal receipt, never an installed status.
                throw HarnessInstallFailure(.installationIncomplete, causes: [error])
            }
        }
    }

    static func remove(_ requested: HarnessLocation,
                       verifying: ((HarnessManifest) throws -> Void)? = nil) throws -> [String: Any] {
        let location = recordedLocation(requested)
        return try HarnessIO.locked(location.stateRoot) {
            guard HarnessIO.exists(location.manifestPath) else { return ["state": "not-installed"] }
            var manifest = try HarnessIO.loadManifest(location.manifestPath)
            try verifying?(manifest)
            manifest.phase = "removing"
            try HarnessIO.replace(location.manifestPath, expected: HarnessIO.data(location.manifestPath), with: HarnessIO.encode(manifest))
            var failures: [Error] = []
            let otherFiles = installations(in: location.stateRoot).filter { $0.location.identifier != location.identifier }
                .flatMap(\.files).map(\.path) + (try HarnessTools.skillPaths(in: location.stateRoot))
            for file in manifest.files {
                do {
                    if file.kind == "shared-skill", otherFiles.contains(file.path) { continue }
                    try removeFile(file, manifest: manifest)
                } catch { failures.append(error) }
            }
            let otherLinks = installations(in: location.stateRoot).filter { $0.location.identifier != location.identifier }
                .flatMap(\.links).map(\.target)
            for link in manifest.links where !otherLinks.contains(link.target) {
                do {
                    if !HarnessIO.exists(link.target) { continue }
                    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: link.target)) != nil,
                          HarnessIO.canonical(link.target) == HarnessIO.canonical(link.source) else {
                        throw HarnessInstallFailure(.skillLinkChanged, [link.target])
                    }
                    try FileManager.default.removeItem(atPath: link.target)
                } catch { failures.append(error) }
            }
            if !failures.isEmpty { throw HarnessInstallFailure(.removalIncomplete, causes: failures) }
            // Retain backups and historical approvals for inspection, but revoke the runtime manifest.
            let retired = location.directory + "/removed-" + UUID().uuidString + ".json"
            try HarnessIO.replace(retired, expected: nil, with: HarnessIO.encode(manifest))
            try HarnessIO.replace(location.manifestPath, expected: HarnessIO.data(location.manifestPath), with: nil)
            return ["state": "removed", "receipt": retired, "notice": runningSessionsNotice]
        }
    }

    static let runningSessionsNotice = "Codex sessions that are already running keep the hooks they loaded at startup. Restart them to apply this change."

    private static func removeFile(_ file: HarnessFileReceipt, manifest: HarnessManifest) throws {
        try HarnessIO.rejectSymlink(file.path)
        guard let current = try HarnessIO.data(file.path) else { return }
        let currentHash = HarnessIO.hash(current)
        if file.kind != "shared-skill", currentHash == file.beforeHash { return }
        var original: Data?
        if let backup = file.backup {
            original = try HarnessIO.data(backup)
            guard original.map(HarnessIO.hash) == file.beforeHash else { throw HarnessInstallFailure(.backupMismatch) }
        }
        if file.kind == "shared-skill" {
            guard currentHash == file.afterHash else { throw HarnessInstallFailure(.productSkillModified, [file.path]) }
            try HarnessIO.replace(file.path, expected: current, with: nil)
            let directory = URL(fileURLWithPath: file.path).deletingLastPathComponent().path
            if (try? FileManager.default.contentsOfDirectory(atPath: directory).isEmpty) == true {
                try? FileManager.default.removeItem(atPath: directory)
            }
        } else if file.kind == "hooks" {
            let result = try removingRegistrations(from: HarnessIO.object(current), path: file.path, registrations: manifest.registrations)
            // Restore exact bytes only when no foreign change happened since installation.
            try HarnessIO.replace(file.path, expected: current,
                                  with: currentHash == file.afterHash ? original : HarnessIO.json(result))
        } else if file.kind == "instructions" {
            guard let text = String(data: current, encoding: .utf8) else { throw HarnessInstallFailure(.instructionsNoLongerUTF8) }
            let expectedBlock = HarnessSkill.block(source: manifest.location.sourceInstructions)
            if text.contains(HarnessSkill.begin) && !text.contains(expectedBlock)
                && !text.contains(HarnessSkill.legacyBlock(source: manifest.location.sourceInstructions)) {
                throw HarnessInstallFailure(.instructionBlockModified, [file.path])
            }
            let stripped = try HarnessSkill.strip(text)
            try HarnessIO.replace(file.path, expected: current,
                with: currentHash == file.afterHash ? original : Data(stripped.utf8))
        }
    }

    static func removingRegistrations(from document: [String: Any], path: String,
                                      registrations: [HarnessRegistration]) throws -> [String: Any] {
        var result = document
        guard var hooks = document["hooks"] as? [String: Any] else { throw HarnessInstallFailure(.hookStructureChanged, [path]) }
        for registration in registrations where registration.path == path {
            guard var groups = hooks[registration.event] as? [[String: Any]] else { continue }
            for index in groups.indices {
                guard let handlers = groups[index]["hooks"] as? [[String: Any]] else { throw HarnessInstallFailure(.hookGroupStructureChanged) }
                var retained: [[String: Any]] = []
                for handler in handlers {
                    if handler["command"] as? String == registration.command {
                        guard try HarnessInventory.definition(event: registration.event, group: groups[index], handler: handler) == registration.definitionHash else {
                            throw HarnessInstallFailure(.tallyHookModified, [path])
                        }
                    } else { retained.append(handler) }
                }
                groups[index]["hooks"] = retained // Keep indices of unrelated native trust entries.
            }
            hooks[registration.event] = groups
        }
        result["hooks"] = hooks
        return result
    }
}
