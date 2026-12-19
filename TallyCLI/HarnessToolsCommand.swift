import Foundation

func runHarnessTools(args: [String]) -> Int32 {
    if args.first == "north-star-hook" { return runNorthStarHook(args: Array(args.dropFirst())) }
    do {
        let options: Set<String> = ["--source-home", "--target-home", "--skills-root", "--state-root"]
        let parsed = try HarnessArguments(args, options: options)
        if parsed.verb.hasPrefix("lifecycle-") {
            return try runToolsLifecycle(parsed, options: options)
        }
        var configuration = try HarnessToolsConfiguration(
            claudeHomes: [parsed.path("--source-home", fallback: HarnessArguments.home("claude"))],
            codexHomes: [parsed.path("--target-home", fallback: HarnessArguments.home("codex"))],
            skillsRoot: parsed.path("--skills-root", fallback: FileManager.default.homeDirectoryForCurrentUser.path + "/.agents/skills"),
            stateRoot: parsed.path("--state-root", fallback: HarnessArguments.stateRoot))
        let recordedConfiguration = Set(parsed.values.keys).isSubset(of: ["--state-root"])
        if ["install", "status", "remove"].contains(parsed.verb), recordedConfiguration,
           let receipt = try HarnessTools.receipt(in: configuration.stateRoot) {
            configuration = receipt.configuration
        }
        switch parsed.verb {
        case "install":
            try HarnessTools.install(configuration, executable: HarnessExecutable.current())
        case "remove":
            try HarnessTools.remove(configuration.stateRoot, expected: recordedConfiguration ? nil : configuration)
        case "status": break
        default: throw HarnessError("Use tally harness tools install, remove, or status.")
        }
        try harnessPrint(HarnessTools.status(configuration))
        return 0
    } catch { return harnessError(error) }
}

/// The isolated form requires all paths so a partial override cannot touch a real account.
private func runToolsLifecycle(_ parsed: HarnessArguments, options: Set<String>) throws -> Int32 {
    let verbs: Set<String> = ["lifecycle-install", "lifecycle-doctor", "lifecycle-repair", "lifecycle-uninstall", "lifecycle-uninstall-all"]
    guard verbs.contains(parsed.verb) else { throw HarnessError("Unknown lifecycle command.") }
    let isolated = !parsed.values.isEmpty
    guard !isolated || Set(parsed.values.keys) == options else {
        throw HarnessError("Lifecycle isolation requires --source-home, --target-home, --skills-root, and --state-root together.")
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if !isolated, let requested = ProcessInfo.processInfo.environment["HOME"],
       HarnessIO.canonical(requested) != HarnessIO.canonical(home) {
        throw HarnessError("HOME differs from this account's home. No integration was changed.")
    }
    func homes(_ provider: String) throws -> [String] {
        let base = HarnessArguments.home(provider)
        guard !isolated else {
            return [try parsed.path(provider == "claude" ? "--source-home" : "--target-home", fallback: "")]
        }
        #if TALLY_RUST_REQUIRED
        let names = try FileManager.default.contentsOfDirectory(atPath: home)
        let prefix = "." + provider
        let candidates = [home + "/" + prefix] + names.filter { $0.hasPrefix(prefix) && $0 != prefix && !$0.hasSuffix(".lock") }.map { home + "/" + $0 }
            + (provider == "codex" ? [base] : [])
        var discovered = candidates.filter { path in
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
                  !RemovedHomes.isRemoved(providerID: provider, home: path) else { return false }
            if provider == "claude" {
                return KeychainReader.exists(service: claudeKeychainService(forConfigDir: URL(fileURLWithPath: path)))
            }
            return FileManager.default.fileExists(atPath: path + "/auth.json")
        }
        if provider == "codex" && discovered.isEmpty {
            let fallback = home + "/.config/codex"
            if FileManager.default.fileExists(atPath: fallback + "/auth.json"),
               !RemovedHomes.isRemoved(providerID: provider, home: fallback) { discovered.append(fallback) }
        }
        return [base] + discovered
        #else
        return [base]
        #endif
    }
    let config = try HarnessToolsConfiguration(claudeHomes: homes("claude"), codexHomes: homes("codex"),
        skillsRoot: parsed.path("--skills-root", fallback: home + "/.agents/skills"),
        stateRoot: parsed.path("--state-root", fallback: HarnessArguments.stateRoot))
    switch parsed.verb {
    case "lifecycle-install", "lifecycle-repair":
        let report = try HarnessTools.status(config)
        let entry = (report["health"] as? [String: Any])?["entry"] as? [String: Any]
        let healthy = report["state"] as? String == "installed" && entry?["state"] as? String == "ok"
        try HarnessTools.install(config, executable: HarnessExecutable.current(), repairing: !healthy)
    case "lifecycle-uninstall", "lifecycle-uninstall-all":
        if let receipt = try HarnessTools.receipt(in: config.stateRoot) {
            try HarnessTools.verifyRemoval(receipt, in: config)
        }
        if parsed.verb == "lifecycle-uninstall-all" {
            try removeAdaptations(config, isolated: isolated)
        }
        try HarnessTools.remove(config.stateRoot, expected: isolated ? config : nil, verifying: config)
    default: break
    }
    var status = try HarnessTools.status(config)
    if status["changes"] == nil { status["changes"] = [String]() }
    if status["health"] == nil { status["health"] = [String: String]() }
    if status["northStarHook"] == nil { status["northStarHook"] = "not-registered" }
    if status["state"] as? String == "installed" {
        let entry = (status["health"] as? [String: Any])?["entry"] as? [String: Any]
        if entry?["state"] as? String != "ok" || status["northStarHook"] as? String != "registered" {
            status["state"] = "incomplete"
        }
    }
    // Count even unreadable receipts. Forgetting one could leave a hook pointing
    // at an app the user was just told was safe to move to the Trash.
    let directories = HarnessIO.exists(config.stateRoot) ? try FileManager.default.contentsOfDirectory(atPath: config.stateRoot) : []
    status["retainedAdaptations"] = directories.filter {
        $0 != "tools" && HarnessIO.exists(config.stateRoot + "/" + $0 + "/manifest.json")
    }.count
    try harnessPrint(status)
    return 0
}

/// Codex SessionStart entry. SessionStart is not a blocking event, so input problems exit 1.
private func runNorthStarHook(args: [String]) -> Int32 {
    guard args.isEmpty else { return harnessError(HarnessError("north-star-hook takes no options.")) }
    do {
        let result = HarnessNorthStar.run(event: try HarnessIO.object(HarnessIO.readInput()),
                                          environment: ProcessInfo.processInfo.environment)
        if let output = result.output { try harnessPrint(output) }
        if !result.error.isEmpty { FileHandle.standardError.write(Data(result.error.utf8)) }
        return result.code
    } catch {
        FileHandle.standardError.write(Data(("Tally north star: " + error.localizedDescription + "\n").utf8))
        return 1
    }
}

/// Only the explicit all-scopes action can follow recorded locations. Check the
/// entire set before writing, then check each manifest again under the removal lock.
private func removeAdaptations(_ config: HarnessToolsConfiguration, isolated: Bool) throws {
    let root = config.stateRoot
    guard HarnessIO.exists(root) else { return }
    let invalid = HarnessError("Cannot verify a Tally adaptation. Review its scoped installation before removal.")
    let directories = try FileManager.default.contentsOfDirectory(atPath: root).sorted()
    let scopeRoot = isolated ? (root as NSString).deletingLastPathComponent : FileManager.default.homeDirectoryForCurrentUser.path
    func verify(_ manifest: HarnessManifest) throws {
        let old = manifest.location
        let scope = try HarnessLocation(scope: old.scope, sourceHome: old.sourceHome,
            targetHome: old.targetHome, project: old.project, sharedSkills: old.sharedSkills, stateRoot: root)
        guard old == scope, ["installed", "removing"].contains(manifest.phase),
              config.claudeHomes.contains(scope.sourceHome), config.codexHomes.contains(scope.targetHome),
              scope.sharedSkills == config.skillsRoot else { throw invalid }
        if let project = scope.project {
            guard scope.scope == "project", project.hasPrefix(HarnessIO.canonical(scopeRoot) + "/") else { throw invalid }
        }
        let targets = ["hooks": scope.targetRoot + "/hooks.json", "instructions": scope.targetInstructions,
                       "shared-skill": scope.targetSkills + "/tally-harness/SKILL.md"]
        let prefix = HarnessInventory.commandMarker + [manifest.executable, "codex-hook", "--manifest", scope.manifestPath]
            .map(HarnessIO.quote).joined(separator: " ") + " --entry "
        for registration in manifest.registrations {
            guard registration.path == targets["hooks"], registration.provider == "codex",
                  manifest.enabledHookIDs.contains(where: { registration.command == prefix + HarnessIO.quote($0) })
            else { throw invalid }
        }
        for file in manifest.files {
            guard targets[file.kind] == file.path, HarnessIO.canonical(file.path) == file.path else { throw invalid }
            if let path = file.backup {
                guard path.hasPrefix(scope.directory + "/backups/"), HarnessIO.canonical(path) == path,
                      let bytes = try HarnessIO.data(path), HarnessIO.hash(bytes) == file.beforeHash else { throw invalid }
            } else if file.beforeHash != nil { throw invalid }
            guard let bytes = try HarnessIO.data(file.path) else { continue }
            switch file.kind {
            case "instructions":
                guard let text = String(data: bytes, encoding: .utf8) else { throw invalid }
                if HarnessIO.hash(bytes) != file.beforeHash {
                    guard text.contains(HarnessSkill.block(source: scope.sourceInstructions))
                        || text.contains(HarnessSkill.legacyBlock(source: scope.sourceInstructions)) else { throw invalid }
                    let stripped = try HarnessSkill.strip(text)
                    if HarnessIO.hash(bytes) == file.afterHash {
                        guard file.beforeHash.map({ $0 == HarnessIO.hash(Data(stripped.utf8)) }) ?? stripped.isEmpty else { throw invalid }
                    }
                }
            case "hooks":
                guard manifest.registrations.contains(where: { $0.path == file.path }) else { throw invalid }
                _ = try HarnessInstallation.removingRegistrations(from: HarnessIO.object(bytes),
                    path: file.path, registrations: manifest.registrations)
            case "shared-skill":
                guard HarnessIO.hash(bytes) == file.afterHash, bytes.starts(with: Data("---\nname: tally-harness\n".utf8)) else { throw invalid }
            default: throw invalid
            }
        }
        for link in manifest.links {
            let name = (link.target as NSString).lastPathComponent
            guard !["", ".", "..", "tally-harness"].contains(name), manifest.enabledSkillNames.contains(name),
                  link.target == scope.targetSkills + "/" + name, link.source == scope.sourceRoot + "/skills/" + name,
                  HarnessIO.canonical(scope.targetSkills) == scope.targetSkills else { throw invalid }
        }
    }
    var locations: [HarnessLocation] = []
    for directory in directories where directory != "tools" {
        let path = root + "/" + directory + "/manifest.json"
        guard HarnessIO.exists(path) else { continue }
        guard HarnessIO.canonical(path) == path else { throw invalid }
        let manifest = try HarnessIO.loadManifest(path)
        try verify(manifest)
        locations.append(manifest.location)
    }
    for location in locations {
        _ = try HarnessInstallation.remove(location) { manifest in
            guard manifest.location == location else { throw invalid }
            try verify(manifest)
        }
    }
}
