import Foundation
import Observation

/// Model choices for the launch-default pickers, from the most authoritative source each
/// provider offers. Neither list is a hard gate - the UI always keeps a Custom escape hatch,
/// because model ids evolve server-side faster than any list.
enum ModelCatalog {
    /// The documented Claude aliases, from the list both targets compile (LaunchAxisNames.swift):
    /// `tally model` offers the same names in its own picker, and two copies would eventually
    /// suggest different models on the same machine.
    static let claudeAliases = claudeModelAliases

    /// Codex maintains its own model list on disk (`models_cache.json`, fetched and refreshed by
    /// the CLI itself with etag semantics); the newest read across the accounts' homes wins
    /// (CodexModelFamily.swift). Nil until the first read lands (CodexCatalogCache).
    @MainActor static func codexCatalog() -> CodexCatalogRead? { CodexCatalogCache.shared.current() }
}

/// Codex's model list, read off the main thread: the settings rows and the panel chip ask on every
/// redraw, so a read older than 30 seconds is answered from the cache while a fresh one is taken in
/// the background, and the views redraw when it lands (the `EffortLevels` pattern). A Dev build can
/// point `-TallyCodexCatalogPath <file>` at a copy of the list to look at the unreadable and changed
/// states without touching Codex's own file.
@MainActor
@Observable
final class CodexCatalogCache {
    static let shared = CodexCatalogCache()

    private(set) var read: CodexCatalogRead?
    @ObservationIgnored private var readAt = Date.distantPast
    @ObservationIgnored private var reading = false

    func current() -> CodexCatalogRead? {
        if !reading, Date().timeIntervalSince(readAt) >= 30 {
            reading = true
            Task.detached(priority: .utility) {
                let fresh = Self.load()
                await MainActor.run {
                    let cache = CodexCatalogCache.shared
                    cache.read = fresh
                    cache.readAt = Date()
                    cache.reading = false
                }
            }
        }
        return read
    }

    nonisolated static func load() -> CodexCatalogRead {
        if BuildVariant.isDev, let path = UserDefaults.standard.string(forKey: "TallyCodexCatalogPath") {
            return readCodexCatalogFile(path)
        }
        return readCodexCatalog(homes: CodexAccounts.discover().compactMap(\.launchHome))
    }
}
