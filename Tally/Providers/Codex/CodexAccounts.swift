import Foundation

/// Discovers Codex (ChatGPT) accounts on this machine. Discovery only checks that each home's
/// `auth.json` EXISTS (a logged-in signal); its contents are never read, here or anywhere else in
/// the app - usage AND identity both come through the official CLI's app-server
/// (`CodexAppServerClient`, `CodexIdentity`), so Tally never touches the tokens inside.
///
/// Codex namespaces everything by its home directory (`CODEX_HOME`, default `~/.codex`), so every
/// `~/.codex*` directory holding an `auth.json` is its own account; one ChatGPT login can hold a
/// different workspace (and therefore a separate quota) in each home. This mirrors
/// `ClaudeAccounts`' `~/.claude*` scan; multi-account side by side is the whole point of the project.
enum CodexAccounts {
    static let providerID = "codex"

    /// Every `~/.codex*` directory (plus `$CODEX_HOME` if set) whose `auth.json` exists,
    /// `~/.codex` first. The XDG location (`~/.config/codex`) stays a fallback for when no
    /// `~/.codex*` login exists, matching the CLI's own lookup order.
    static func discover() -> [ProviderAccount] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var dirs: [URL] = [home.appendingPathComponent(".codex", isDirectory: true)]
        // Names only: see AccountHomeListing for why no other home entry may be asked about.
        dirs += accountConfigDirs(base: ".codex", home: home)
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !codexHome.isEmpty {
            dirs.append(URL(fileURLWithPath: codexHome, isDirectory: true))
        }

        var seen = Set<String>()
        // The ledger is applied BEFORE the XDG fallback is considered: a removed home is not a login,
        // so it must not suppress the fallback either.
        var accounts = RemovedHomes.withoutRemoved(dirs.compactMap { account(forHome: $0, seen: &seen) })
        // The same constant the removal protection reads (RemoveAccount.swift): a machine whose only
        // account is here has its primary setup here, and the two must not disagree about where
        // that is.
        if accounts.isEmpty,
           let fallback = account(forHome: home.appendingPathComponent(codexXDGConfigHome,
                                                                       isDirectory: true),
                                  seen: &seen) {
            accounts += RemovedHomes.withoutRemoved([fallback])
        }
        return accounts
    }

    private static func account(forHome dir: URL, seen: inout Set<String>) -> ProviderAccount? {
        let standardized = dir.standardizedFileURL.path
        let authPath = dir.appendingPathComponent("auth.json").path
        guard seen.insert(standardized).inserted,
              FileManager.default.fileExists(atPath: authPath) else { return nil }
        return ProviderAccount(
            id: "\(providerID):\(dir.lastPathComponent)",
            providerID: providerID,
            label: label(forHome: dir),
            locator: ["path": authPath],
            launchHome: standardized
        )
    }

    /// Human label = provider name + the dir's distinguisher: `~/.codex` → "Codex",
    /// `~/.codex2` → "Codex 2", `~/.codex-work` → "Codex work". Users can override with a nickname.
    private static func label(forHome dir: URL) -> String {
        let name = dir.lastPathComponent
        guard name.hasPrefix(".codex") else { return "Codex" }
        let distinguisher = name.dropFirst(".codex".count)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
        return distinguisher.isEmpty ? "Codex" : "Codex \(distinguisher)"
    }
}
