import Foundation
import Observation

@MainActor
@Observable
final class CodexHarnessStore {
    static let shared = CodexHarnessStore()
    var state = "not-inspected"
    var retainedAdaptations = 0
    private(set) var collaboration = false

    func setCollaboration(_ enabled: Bool) {
        guard !busy, !removingApp, !BuildVariant.isUnshipped, previewRoot == nil,
              !enabled || (ready && shortcut == .managed) else { return }
        busy = true
        error = nil
        Task {
            defer {
                busy = false
                if pendingSetup { pendingSetup = false; perform(.setup) }
            }
            do {
                collaboration = try await Task.detached {
                    let home = FileManager.default.homeDirectoryForCurrentUser.path
                    var environment = ProcessInfo.processInfo.environment
                    environment["HOME"] = home
                    let result = try HarnessProcess.run(executable: IntegrationsStore.bundledTyURL.path,
                        arguments: ["collab", enabled ? "on" : "off"], input: Data(),
                        cwd: home, environment: environment, timeout: 10)
                    guard result.failure == nil, result.code == 0,
                          try HarnessIO.object(result.stdout)["enabled"] as? Bool == enabled else {
                        throw HarnessError("Tally could not verify the integration status.")
                    }
                    return enabled
                }.value
            } catch { self.error = IntegrationsErrorText.harnessInstall(error) }
        }
    }
    var removingApp = false
    private var pendingSetup = false
    var nativeHomes: [[String: String]] = []
    var busy = false
    var error: String?
    var shortcut: IntegrationsStore.TyShortcutStatus = .absent
    var requiresUpdate = false
    var otherCommand = false
    var needsFullPath = false
    var shortcutBlocked: Bool { shortcut == .conflict || otherCommand }
    var changes: [String] = []
    private var reviewTask: Task<Void, Never>?
    var shortcutReady: Bool { shortcut == .managed || shortcut == .legacy }
    var ready: Bool { shortcutReady && state == "installed" && !requiresUpdate }
    var needsReview: Bool { nativeHomes.contains { $0["state"] != "trusted-enabled" } }
    let previewRoot: String?

    init() { previewRoot = Self.previewDirectory(ProcessInfo.processInfo.environment["TALLY_HARNESS_PREVIEW_ROOT"]) }

    var mayWrite: Bool { !BuildVariant.isUnshipped || previewRoot != nil }
    var hasInstallation: Bool { ["installed", "incomplete"].contains(state) }

    private enum Action { case inspect, install, remove, setup, disconnect, shortcut, unlink }
    func inspect() { perform(.inspect) }
    func install() { perform(.install) }
    func remove() { perform(.remove) }
    func setup() {
        if busy && !removingApp { pendingSetup = true; return }
        perform(.setup)
    }
    func disconnect() { perform(.disconnect) }
    func toggleShortcut() { perform(shortcut == .managed ? .unlink : .shortcut) }

    /// Fixture paths never fall through to a user's real shortcut.
    private struct Shortcut: Sendable {
        let link, target, legacy: URL
        let preview: Bool

        init(root: String?) {
            preview = root != nil
            if let root {
                let folder = URL(fileURLWithPath: root)
                link = folder.appendingPathComponent("bin/ty")
                target = folder.appendingPathComponent("helpers/ty")
                legacy = folder.appendingPathComponent("legacy/ty")
            } else {
                link = IntegrationsStore.tyShortcutURL
                target = IntegrationsStore.bundledTyURL
                legacy = IntegrationsStore.legacyTyBinaryURL
            }
        }

        var status: IntegrationsStore.TyShortcutStatus {
            IntegrationsStore.tyShortcutStatus(at: link, target: target, legacyBinary: legacy)
        }

        var loginDirectories: [String] {
            if preview { return [link.deletingLastPathComponent().path] }
            let fallback = ProcessInfo.processInfo.environment["PATH"] ?? ""
            return CLISearchPath.shared.loginPATH(waitIfCold: true) ?? fallback.split(separator: ":").map(String.init)
        }

        func install() throws {
            try IntegrationsStore.installTyShortcut(at: link, target: target, legacyBinary: legacy,
                searchPath: loginDirectories.joined(separator: ":"))
        }

        func remove() throws {
            try IntegrationsStore.removeTyShortcut(at: link, target: target, legacyBinary: legacy)
        }
    }

    private func configuration() throws -> HarnessToolsConfiguration {
        if let root = previewRoot {
            return try HarnessToolsConfiguration(claudeHomes: [root + "/claude", root + "/claude2"],
                codexHomes: [root + "/codex", root + "/codex2"], skillsRoot: root + "/skills", stateRoot: root + "/state/harness")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let environment = ProcessInfo.processInfo.environment
        return try HarnessToolsConfiguration(
            claudeHomes: [environment["CLAUDE_CONFIG_DIR"] ?? home + "/.claude"] + IntegrationsStore.claudeHomes().map(\.path),
            codexHomes: [environment["CODEX_HOME"] ?? home + "/.codex"] + CodexAccounts.discover().compactMap(\.launchHome),
            skillsRoot: home + "/.agents/skills", stateRoot: home + "/.tally/harness")
    }

    private func perform(_ action: Action) {
        guard !busy, !removingApp else { return }
        // The Claude homes come from the first off-main account scan (Sentry TALLY-C1).
        if ClaudeAccounts.firstScanPending { Task { await ClaudeAccounts.rescan(); perform(action) }; return }
        do {
            let configuration = try configuration()
            let tool = Shortcut(root: previewRoot)
            if action != .inspect {
                guard mayWrite else { throw HarnessError(L("Integrations are managed by the installed release app.")) }
                if let root = previewRoot {
                    try Self.validatePreview(configuration, root: root)
                    for path in [tool.link.deletingLastPathComponent(), tool.target, tool.legacy] {
                        guard HarnessIO.canonical(path.path).hasPrefix(root + "/") else {
                            throw HarnessInstallFailure(.installationTargetChanged)
                        }
                    }
                }
            }
            let executable = previewRoot == nil ? IntegrationsStore.bundledCLIURL.path
                : Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("tally").path
            let repair = hasInstallation
            let unified = !BuildVariant.isUnshipped && previewRoot == nil
            reviewTask?.cancel()
            busy = true; error = nil
            Task {
                defer {
                    busy = false
                    if pendingSetup { pendingSetup = false; perform(.setup) }
                }
                do {
                    let (data, currentShortcut, selected) = try await Task.detached {
                        if unified && (action == .inspect || action == .setup || action == .disconnect) {
                            let verb = action == .inspect ? "doctor" : action == .disconnect ? "uninstall" : repair ? "repair" : "install"
                            let directories = tool.loginDirectories
                            let response = try Self.lifecycle(verb, directories: directories)
                            return (response, tool.status, IntegrationsStore.firstTyCommand(in: directories))
                        }
                        switch action {
                        case .setup, .install:
                            let addShortcut = action == .setup && tool.status != .legacy && tool.status != .managed
                            if addShortcut { try tool.install() }
                            do {
                                try HarnessTools.install(configuration, executable: executable, repairing: repair)
                            } catch {
                                if addShortcut { try tool.remove() }
                                throw error
                            }
                        case .disconnect, .remove:
                            try HarnessTools.remove(configuration.stateRoot)
                            if action == .disconnect, tool.status == .managed { try tool.remove() }
                        case .shortcut: try tool.install()
                        case .unlink: try tool.remove()
                        case .inspect: break
                        }
                        return (try HarnessIO.json(HarnessTools.status(configuration)), tool.status,
                                IntegrationsStore.firstTyCommand(in: tool.loginDirectories))
                    }.value
                    let value = try HarnessIO.object(data)
                    collaboration = value["collaboration"] as? Bool ?? false
                    retainedAdaptations = value["retainedAdaptations"] as? Int ?? 0
                    shortcut = currentShortcut
                    otherCommand = shortcut == .absent && selected != nil
                    needsFullPath = shortcutReady && selected?.resolvingSymlinksInPath().path != tool.link.resolvingSymlinksInPath().path
                    state = value["state"] as? String ?? "unknown"
                    let entry = (value["health"] as? [String: Any])?["entry"] as? [String: Any]
                    requiresUpdate = hasInstallation && (value["northStarHook"] as? String != "registered"
                        || entry?["state"] as? String != "ok")
                    changes = (value["changes"] as? [String] ?? []).map(IntegrationsErrorText.harnessChange)
                    checkTrust(configuration)
                } catch {
                    let (currentShortcut, currentState) = await Task.detached {
                        (tool.status, try? HarnessTools.status(configuration)["state"] as? String)
                    }.value
                    shortcut = currentShortcut
                    self.error = error is IntegrationsStore.TyShortcutError
                        ? L("Could not install ty. Check for another ty command or a missing app helper.")
                        : IntegrationsErrorText.harnessInstall(error)
                    state = currentState
                        ?? (HarnessIO.exists(configuration.manifestPath) ? "incomplete" : "not-installed")
                }
            }
        } catch { self.error = IntegrationsErrorText.harnessInstall(error) }
    }

    /// The App calls only its own signed frontend. A user's PATH may contain another ty.
    nonisolated static func lifecycle(_ verb: String, directories: [String]? = nil, includeAdaptations: Bool = false) throws -> Data {
        guard !BuildVariant.isUnshipped else { throw HarnessError("An installed Tally app is required.") }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        if let directories = directories ?? CLISearchPath.shared.loginPATH(waitIfCold: true) {
            environment["PATH"] = directories.joined(separator: ":")
        }
        let result = try HarnessProcess.run(executable: IntegrationsStore.bundledTyURL.path,
            arguments: [verb, "--json"] + (includeAdaptations ? ["--all"] : []), input: Data(), cwd: home, environment: environment, timeout: 90)
        guard result.failure == nil, result.code == 0 else {
            let reason = String(decoding: result.stderr.prefix(1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw HarnessError(reason.isEmpty ? "Tally could not finish the requested action. Check the integration status." : reason)
        }
        let report = try HarnessIO.object(result.stdout)
        guard let state = report["state"] as? String, ["installed", "not-installed", "incomplete"].contains(state),
              report["shortcut"] is String, report["alias"] is String, report["retainedAdaptations"] is Int,
              verb != "uninstall" || state == "not-installed" else {
            throw HarnessError("Tally could not verify the integration status.")
        }
        return result.stdout
    }

    // A slow native account check must not hold up setup, repair or removal.
    private func checkTrust(_ configuration: HarnessToolsConfiguration) {
        guard hasInstallation else { nativeHomes = []; return }
        reviewTask = Task { [weak self] in
            let homes = await Task.detached { () -> [[String: String]] in
                guard let receipt = try? HarnessTools.receipt(in: configuration.stateRoot) else { return [] }
                return configuration.codexHomes.map { home in
                    let registrations = receipt.registrations.filter { $0.path == HarnessIO.canonical(home + "/hooks.json") }
                    let status = CodexHarnessTrust.read(home: home, cwd: home, registrations: registrations)
                    return ["home": home, "state": status["state"] as? String ?? "unavailable"]
                }
            }.value
            guard !Task.isCancelled else { return }
            self?.nativeHomes = homes
        }
    }

    nonisolated private static func previewDirectory(_ path: String?) -> String? {
        guard BuildVariant.isDev, let path, path.hasPrefix("/") else { return nil }
        let root = HarnessIO.canonical(path), temp = HarnessIO.canonical(NSTemporaryDirectory())
        guard root.hasPrefix(temp + "/"), FileManager.default.fileExists(atPath: root) else { return nil }
        return root
    }

    nonisolated private static func validatePreview(_ configuration: HarnessToolsConfiguration, root: String) throws {
        var paths = configuration.claudeHomes + configuration.codexHomes + [configuration.skillsRoot, configuration.stateRoot]
            + configuration.skillPaths + configuration.configurations.map(\.path)
        if let receipt = try HarnessTools.receipt(in: configuration.stateRoot) {
            paths += receipt.files.map(\.path) + receipt.files.compactMap(\.backup)
        }
        guard paths.allSatisfy({ HarnessIO.canonical($0).hasPrefix(root + "/") }) else {
            throw HarnessError("Preview writes must stay inside the isolated fixture directory.")
        }
    }
}
