import Foundation

struct HarnessToolsConfiguration: Codable, Equatable, Sendable {
    let claudeHomes: [String]
    let codexHomes: [String]
    let skillsRoot: String
    let stateRoot: String

    init(claudeHomes: [String], codexHomes: [String], skillsRoot: String, stateRoot: String) throws {
        let paths = claudeHomes + codexHomes + [skillsRoot, stateRoot]
        guard !claudeHomes.isEmpty, !codexHomes.isEmpty, paths.count <= 202,
              paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") && !$0.contains("\n") }) else {
            throw HarnessInstallFailure(.homesNotAbsolute)
        }
        self.claudeHomes = Array(Set(claudeHomes.map(HarnessIO.canonical))).sorted()
        self.codexHomes = Array(Set(codexHomes.map(HarnessIO.canonical))).sorted()
        self.skillsRoot = HarnessIO.canonical(skillsRoot)
        self.stateRoot = HarnessIO.canonical(stateRoot)
    }

    var manifestPath: String { stateRoot + "/tools/manifest.json" }
    var skillPaths: [String] {
        Array(Set((claudeHomes.map { $0 + "/skills/tally-harness/SKILL.md" }
            + [skillsRoot + "/tally-harness/SKILL.md"]).map(HarnessIO.canonical))).sorted()
    }
    var configurations: [(provider: String, home: String, path: String)] {
        var seen: Set<String> = []
        return (claudeHomes.map { ("claude", $0, HarnessIO.canonical($0 + "/settings.json")) }
            + codexHomes.map { ("codex", $0, HarnessIO.canonical($0 + "/hooks.json")) })
            .filter { seen.insert($0.0 + ":" + $0.2).inserted }
    }
}

struct HarnessToolsReceipt: Codable {
    var schema = 1
    var phase: String
    let configuration: HarnessToolsConfiguration
    var files: [HarnessFileReceipt]
    var registrations: [HarnessRegistration]
}

/// One integration installs the same workflow in both providers without adapting a checkout.
enum HarnessTools {
    static func receipt(in root: String) throws -> HarnessToolsReceipt? {
        let path = root + "/tools/manifest.json"
        try HarnessIO.rejectSymlink(path)
        guard let data = try HarnessIO.data(path) else { return nil }
        let receipt = try JSONDecoder().decode(HarnessToolsReceipt.self, from: data)
        let config = receipt.configuration
        _ = try HarnessToolsConfiguration(claudeHomes: config.claudeHomes, codexHomes: config.codexHomes,
                                          skillsRoot: config.skillsRoot, stateRoot: config.stateRoot)
        guard receipt.schema == 1, config.manifestPath == path else { throw HarnessInstallFailure(.invalidToolsReceipt) }
        return receipt
    }

    static func skillPaths(in root: String) throws -> [String] {
        try receipt(in: root)?.files.filter { $0.kind == "tools-skill" }.map(\.path) ?? []
    }

    static func registrations(in root: String) throws -> [HarnessRegistration] {
        try receipt(in: root)?.registrations ?? []
    }

    /// The two `changes` entries that are sentences rather than file paths. They are part of the CLI's
    /// JSON output, so the English stays; the app matches on these to show a translation.
    static let homesChanged = "Account homes changed."
    static let pathsChanged = "Installation paths changed."

    /// Codex only: Claude Code already reads NORTH_STAR.md through its own session hook.
    private static let northStarSuffix = " " + ["harness", "tools", "north-star-hook"].map(HarnessIO.quote).joined(separator: " ")
    static func northStarCommand(_ executable: String) -> String {
        HarnessInventory.commandMarker + HarnessIO.quote(executable) + northStarSuffix
    }
    static func isNorthStar(_ registration: HarnessRegistration) -> Bool {
        registration.provider == "codex" && registration.event == "SessionStart" && registration.command.hasSuffix(northStarSuffix)
    }

    static func status(_ configuration: HarnessToolsConfiguration) throws -> [String: Any] {
        guard let receipt = try receipt(in: configuration.stateRoot) else { return ["state": "not-installed"] }
        var changes: [String] = []
        if receipt.configuration != configuration { changes.append(homesChanged) }
        let expectedPaths = Set(configuration.skillPaths + configuration.configurations.map(\.path))
        if expectedPaths != Set(receipt.files.map(\.path)) { changes.append(pathsChanged) }
        for file in receipt.files {
            guard let data = try HarnessIO.data(file.path) else { changes.append(file.path); continue }
            if file.kind == "tools-skill" {
                if data != Data(HarnessSkill.text.utf8) { changes.append(file.path) }
            } else {
                let hooks = try HarnessInventory.hooks(at: file.path)
                for registration in receipt.registrations where registration.path == file.path {
                    if hooks.filter({ $0.event == registration.event && $0.definitionHash == registration.definitionHash }).count != 1 {
                        changes.append(file.path)
                    }
                }
            }
        }
        let codexPaths = receipt.configuration.configurations.filter { $0.provider == "codex" }.map(\.path)
        let northStar = codexPaths.allSatisfy { path in receipt.registrations.contains { $0.path == path && isNorthStar($0) } }
        return ["state": receipt.phase == "installed" && changes.isEmpty ? "installed" : "incomplete",
                "changes": Array(Set(changes)).sorted(), "claudeHomes": configuration.claudeHomes,
                "codexHomes": configuration.codexHomes, "nativeTrust": "verify-in-codex-hooks",
                "northStarHook": northStar ? "registered" : "not-registered",
                "health": ["entry": HarnessExecutable.entryHealth(receipt.registrations)]]
    }

    /// Repair is an explicit Settings action. A routine CLI install still refuses
    /// drift. Never forget a managed file still present in a disconnected home.
    static func install(_ configuration: HarnessToolsConfiguration, executable: String, repairing: Bool = false) throws {
        let executable = try HarnessExecutable.validate(executable)
        try HarnessIO.locked(configuration.stateRoot) {
            let manifest = try HarnessIO.data(configuration.manifestPath)
            let prior = try receipt(in: configuration.stateRoot)
            if let existing = prior, !repairing {
                guard try status(configuration)["state"] as? String == "installed" else {
                    throw HarnessInstallFailure(.toolsAlreadyInstalled)
                }
                return try upgrade(existing, executable: executable)
            }
            if let prior {
                let targets = Set(configuration.skillPaths + configuration.configurations.map(\.path))
                guard prior.phase == "installed", prior.configuration.skillsRoot == configuration.skillsRoot,
                      prior.files.allSatisfy({ targets.contains($0.path) || !HarnessIO.exists($0.path) }) else {
                    throw HarnessInstallFailure(.toolsConfigurationMismatch)
                }
            }
            let adapters = HarnessInstallation.installations(in: configuration.stateRoot)
            let ownedSkills = Set(adapters.flatMap(\.files).filter { $0.kind == "shared-skill" }.map(\.path))
            var writes: [(path: String, kind: String, before: Data?, after: Data)] = []
            for path in configuration.skillPaths {
                try HarnessIO.rejectSymlink(path)
                let original = try HarnessIO.data(path), replacement = Data(HarnessSkill.text.utf8)
                if let original, let owned = prior?.files.first(where: { $0.path == path && $0.kind == "tools-skill" }) {
                    guard HarnessIO.hash(original) == owned.afterHash || original == replacement else {
                        throw HarnessInstallFailure(.skillModified, [path])
                    }
                } else if original != nil && !(ownedSkills.contains(path) && original == replacement) {
                    throw HarnessInstallFailure(.skillOccupied, [path])
                }
                writes.append((path, "tools-skill", original, replacement))
            }
            var registrations: [HarnessRegistration] = [], seenPaths: Set<String> = []
            for item in configuration.configurations {
                guard seenPaths.insert(item.path).inserted else {
                    throw HarnessInstallFailure(.sharedConfigurationFile)
                }
                try HarnessIO.rejectSymlink(item.path)
                let original = try HarnessIO.data(item.path)
                var document = try HarnessIO.object(original ?? Data("{}".utf8))
                guard document["hooks"] == nil || document["hooks"] is [String: Any] else { throw HarnessInstallFailure(.invalidNativeHooksObject) }
                var hooks = document["hooks"] as? [String: Any] ?? [:]
                let inbox = URL(fileURLWithPath: configuration.stateRoot).deletingLastPathComponent().path + "/inbox"
                let command = HarnessInventory.commandMarker + [executable, "inbox", "hook", "--provider", item.provider,
                    "--fallback-home", item.home, "--root", inbox].map(HarnessIO.quote).joined(separator: " ")
                let owned = prior?.registrations.filter { $0.path == item.path } ?? []
                let before = try HarnessIO.json(document)
                for event in ["SessionStart", "Stop"] {
                    registrations.append(try register(&hooks, event: event, command: command, timeout: 15,
                        provider: item.provider, path: item.path, owned: owned))
                }
                if item.provider == "codex" {
                    registrations.append(try addNorthStar(to: &hooks, path: item.path, executable: executable, owned: owned))
                }
                document["hooks"] = hooks
                let after = try HarnessIO.json(document)
                writes.append((item.path, "hooks", original, before == after ? original ?? after : after))
            }
            var receipt = HarnessToolsReceipt(phase: "installing", configuration: configuration, files: [], registrations: registrations)
            let backups = configuration.stateRoot + "/tools/backups/" + UUID().uuidString
            for (index, write) in writes.enumerated() {
                guard try HarnessIO.data(write.path) == write.before else { throw HarnessInstallFailure(.installationTargetChanged) }
                if var saved = prior?.files.first(where: { $0.path == write.path }) {
                    guard saved.kind == write.kind else { throw HarnessInstallFailure(.invalidToolsReceipt) }
                    // If a user edited other settings, removal must strip our
                    // registrations in place instead of restoring the old backup.
                    if write.kind == "tools-skill" || write.before.map(HarnessIO.hash) == saved.afterHash {
                        saved.afterHash = HarnessIO.hash(write.after)
                    }
                    receipt.files.append(saved)
                    continue
                }
                let backup = write.before == nil ? nil : backups + "/" + String(index)
                if let backup, let data = write.before { try HarnessIO.replace(backup, expected: nil, with: data) }
                receipt.files.append(HarnessFileReceipt(path: write.path, kind: write.kind,
                    beforeHash: write.before.map(HarnessIO.hash), afterHash: HarnessIO.hash(write.after), backup: backup))
            }
            if let manifest {
                try HarnessIO.replace(backups + "/manifest.json", expected: nil, with: manifest)
            }
            let staged = try HarnessIO.encode(receipt)
            try HarnessIO.replace(configuration.manifestPath, expected: manifest, with: staged)
            for write in writes where write.before != write.after {
                try HarnessIO.replace(write.path, expected: write.before, with: write.after)
            }
            receipt.phase = "installed"
            try HarnessIO.replace(configuration.manifestPath, expected: staged, with: HarnessIO.encode(receipt))
        }
    }

    private static func addNorthStar(to hooks: inout [String: Any], path: String, executable: String,
                                     owned: [HarnessRegistration] = []) throws -> HarnessRegistration {
        try register(&hooks, event: "SessionStart", command: northStarCommand(executable), timeout: 10,
                     provider: "codex", path: path, owned: owned)
    }

    /// Preserve group order and trust indices. Only replace an exact recorded
    /// definition. A duplicate or edited registration needs manual review.
    private static func register(_ hooks: inout [String: Any], event: String, command: String, timeout: Int,
                                 provider: String, path: String, owned: [HarnessRegistration]) throws -> HarnessRegistration {
        guard hooks[event] == nil || hooks[event] is [[String: Any]] else { throw HarnessInstallFailure(.invalidNativeHookEvent) }
        let star = command.hasSuffix(northStarSuffix)
        let old = owned.first { $0.provider == provider && $0.event == event && isNorthStar($0) == star }
        var groups = hooks[event] as? [[String: Any]] ?? []
        var match: Int?
        for (index, group) in groups.enumerated() {
            guard let handlers = group["hooks"] as? [[String: Any]] else { throw HarnessInstallFailure(.hookGroupStructureChanged) }
            for item in handlers {
                guard let value = item["command"] as? String, value.hasPrefix(HarnessInventory.commandMarker),
                      star ? value.hasSuffix(northStarSuffix) : value.contains("'inbox' 'hook'") else { continue }
                guard let old, value == old.command, match == nil, handlers.count == 1,
                      try HarnessInventory.definition(event: event, group: group, handler: item) == old.definitionHash else {
                    throw HarnessInstallFailure(.tallyHookModified, [path])
                }
                match = index
            }
        }
        let handler: [String: Any] = ["type": "command", "command": command, "timeout": timeout]
        let group: [String: Any] = ["matcher": "", "hooks": [handler]]
        if let match { groups[match] = group } else { groups.append(group) }
        hooks[event] = groups
        return HarnessRegistration(provider: provider, path: path, event: event, command: command,
            definitionHash: try HarnessInventory.definition(event: event, group: group, handler: handler))
    }

    /// Adds registrations introduced after an installation (the Codex north star) without
    /// touching existing groups. The receipt schema stays 1 so older Tally builds still read it.
    /// An unchanged installation writes nothing; otherwise the prior receipt and hook files
    /// are kept under tools/upgrades/<id>/.
    private static func upgrade(_ installed: HarnessToolsReceipt, executable: String) throws {
        var receipt = installed
        var writes: [(index: Int, before: Data, after: Data)] = []
        let codexPaths = Set(installed.configuration.configurations.filter { $0.provider == "codex" }.map(\.path))
        for (index, file) in installed.files.enumerated() where file.kind == "hooks" && codexPaths.contains(file.path) {
            guard !installed.registrations.contains(where: { $0.path == file.path && isNorthStar($0) }) else { continue }
            try HarnessIO.rejectSymlink(file.path)
            guard let current = try HarnessIO.data(file.path) else { throw HarnessInstallFailure(.installationTargetChanged) }
            var document = try HarnessIO.object(current)
            guard var hooks = document["hooks"] as? [String: Any] else { throw HarnessInstallFailure(.invalidNativeHooksObject) }
            receipt.registrations.append(try addNorthStar(to: &hooks, path: file.path, executable: executable))
            document["hooks"] = hooks
            writes.append((index, current, try HarnessIO.json(document)))
        }
        guard !writes.isEmpty else { return }
        let manifestPath = installed.configuration.manifestPath
        let manifest = try HarnessIO.data(manifestPath)
        let saved = installed.configuration.stateRoot + "/tools/upgrades/" + UUID().uuidString
        try HarnessIO.replace(saved + "/manifest.json", expected: nil, with: manifest)
        for write in writes { try HarnessIO.replace(saved + "/file-\(write.index)", expected: nil, with: write.before) }
        receipt.phase = "installing"
        try HarnessIO.replace(manifestPath, expected: manifest, with: HarnessIO.encode(receipt))
        for write in writes {
            try HarnessIO.replace(receipt.files[write.index].path, expected: write.before, with: write.after)
            // A file someone else edited after install keeps its old hash, so removal strips
            // registrations one by one instead of restoring the pre-install backup.
            if HarnessIO.hash(write.before) == receipt.files[write.index].afterHash {
                receipt.files[write.index].afterHash = HarnessIO.hash(write.after)
            }
        }
        receipt.phase = "installed"
        try HarnessIO.replace(manifestPath, expected: HarnessIO.data(manifestPath), with: HarnessIO.encode(receipt))
    }

    /// Check file roles against the actual account homes before a batch removal.
    /// A receipt cannot grant permission to remove an unrelated path.
    static func verifyRemoval(_ receipt: HarnessToolsReceipt, in config: HarnessToolsConfiguration) throws {
        let invalid = HarnessInstallFailure(.invalidToolsReceipt)
        let hooks = config.configurations
        let skills = Set(config.skillPaths)
        let recorded = Set(receipt.files.map(\.path))
        guard receipt.configuration.skillsRoot == config.skillsRoot, recorded.count == receipt.files.count,
              !recorded.isEmpty else { throw invalid }
        for file in receipt.files {
            if !HarnessIO.exists(file.path) { continue }
            guard HarnessIO.canonical(file.path) == file.path else { throw invalid }
            if let backup = file.backup {
                guard backup.hasPrefix(config.stateRoot + "/tools/backups/"), HarnessIO.canonical(backup) == backup,
                      let bytes = try HarnessIO.data(backup), HarnessIO.hash(bytes) == file.beforeHash else { throw invalid }
            } else if file.beforeHash != nil { throw invalid }
            switch file.kind {
            case "tools-skill":
                guard skills.contains(file.path) else { throw invalid }
                guard let bytes = try HarnessIO.data(file.path), HarnessIO.hash(bytes) == file.afterHash,
                      bytes.starts(with: Data("---\nname: tally-harness\n".utf8)) else {
                    throw HarnessInstallFailure(.skillModified, [file.path])
                }
            case "hooks":
                guard let home = hooks.first(where: { $0.path == file.path }) else {
                    throw HarnessInstallFailure(.toolsConfigurationMismatch)
                }
                let registrations = receipt.registrations.filter { $0.path == file.path }
                guard !registrations.isEmpty, registrations.allSatisfy({
                    $0.provider == home.provider && $0.command.hasPrefix(HarnessInventory.commandMarker)
                        && (isNorthStar($0) || $0.command.contains("'inbox' 'hook'"))
                }) else { throw invalid }
            default: throw invalid
            }
        }
        guard receipt.registrations.allSatisfy({ recorded.contains($0.path) }) else { throw invalid }
    }

    static func remove(_ root: String, expected: HarnessToolsConfiguration? = nil,
                       verifying config: HarnessToolsConfiguration? = nil) throws {
        try HarnessIO.locked(root) {
            guard var receipt = try receipt(in: root) else { return }
            if let expected, receipt.configuration != expected {
                throw HarnessInstallFailure(.toolsConfigurationMismatch)
            }
            if let config { try verifyRemoval(receipt, in: config) }
            let path = receipt.configuration.manifestPath
            receipt.phase = "removing"
            try HarnessIO.replace(path, expected: HarnessIO.data(path), with: HarnessIO.encode(receipt))
            let sharedSkills = Set(HarnessInstallation.installations(in: root).flatMap(\.files)
                .filter { $0.kind == "shared-skill" }.map(\.path))
            var failures: [Error] = []
            for file in receipt.files {
                do {
                    if file.kind == "tools-skill", sharedSkills.contains(file.path) { continue }
                    try HarnessIO.rejectSymlink(file.path)
                    guard let current = try HarnessIO.data(file.path) else { continue }
                    if file.kind != "tools-skill", HarnessIO.hash(current) == file.beforeHash { continue }
                    var original: Data?
                    if let backup = file.backup {
                        original = try HarnessIO.data(backup)
                        guard original.map(HarnessIO.hash) == file.beforeHash else { throw HarnessInstallFailure(.backupMismatch) }
                    }
                    if file.kind == "tools-skill" {
                        guard HarnessIO.hash(current) == file.afterHash else { throw HarnessInstallFailure(.skillModified, [file.path]) }
                        try HarnessIO.replace(file.path, expected: current, with: nil)
                        let folder = URL(fileURLWithPath: file.path).deletingLastPathComponent().path
                        if (try? FileManager.default.contentsOfDirectory(atPath: folder).isEmpty) == true {
                            try? FileManager.default.removeItem(atPath: folder)
                        }
                    } else {
                        let value = try HarnessInstallation.removingRegistrations(from: HarnessIO.object(current),
                            path: file.path, registrations: receipt.registrations)
                        try HarnessIO.replace(file.path, expected: current,
                            with: HarnessIO.hash(current) == file.afterHash ? original : HarnessIO.json(value))
                    }
                } catch { failures.append(error) }
            }
            guard failures.isEmpty else { throw HarnessInstallFailure(.removalIncomplete, causes: failures) }
            try HarnessIO.replace(root + "/tools/removed-" + UUID().uuidString + ".json", expected: nil, with: HarnessIO.encode(receipt))
            try HarnessIO.replace(path, expected: HarnessIO.data(path), with: nil)
        }
    }
}
