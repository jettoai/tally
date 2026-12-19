import Foundation

// `tally codex model-resolve [<value>] [--catalog <path>]`: prints which model a stored Codex
// model setting turns into when a window opens, through the same resolver the launch uses
// (CodexModelFamily.swift, applied in `applyCodexLaunchDefaults`). Read-only. `--catalog` points at
// a copy of Codex's model list so a newer list, a missing one or a broken one can be tried without
// touching `~/.codex/models_cache.json`, which is Codex's own file.

/// The report text and whether the value resolved to a model (a family that could not be resolved is
/// the only failure; a concrete id is always fine).
func codexModelResolveReport(stored: String?, effort: String?, catalog: CodexCatalogRead) -> (text: String, resolved: Bool) {
    guard let stored else {
        return ("stored: (none)\nno default model is set, so codex chooses its own\n", true)
    }
    var lines: [String] = []
    let resolution = resolveCodexModel(stored, catalog: catalog)
    // The resolver's own question: a model id of someone's own (`deepseek`) is not a family.
    let isFamily = isCodexFamilyWord(stored, catalog: catalog)
    lines.append("stored: \(stored) (\(isFamily ? "family" : "specific model"))")
    switch catalog {
    case .loaded(let entries, let path, let fetchedAt):
        lines.append("model list: \(path)" + (fetchedAt.map { " (fetched \(ISO8601DateFormatter().string(from: $0)))" } ?? ""))
        if isFamily {
            let candidates = entries.compactMap { e in parseCodexSlug(e.slug).map { (e.slug, $0) } }
                .filter { $0.1.family == stored }
                .sorted { compareCodexVersions($0.1.version, $1.1.version) > 0 }
            lines.append("\(stored) family in the list: " + (candidates.isEmpty ? "(none)" : candidates.map(\.0).joined(separator: ", ")))
            let skipped = entries.map(\.slug).filter { parseCodexSlug($0) == nil }
            if !skipped.isEmpty { lines.append("skipped (not gpt-<version>-<family>): " + skipped.joined(separator: ", ")) }
        }
    case .unavailable:
        lines.append("model list: not available")
    }
    var resolvedSlug: String?
    switch resolution {
    case .concrete(let slug):
        resolvedSlug = slug
        lines.append("resolves to: \(slug) (used as is)")
    case .resolved(_, let slug, _, _):
        resolvedSlug = slug
        lines.append("resolves to: \(slug)")
    case .unresolved(_, let reason):
        lines.append("resolves to: nothing, no -m is injected")
        lines.append("reason: \(reason)")
    }
    if let slug = resolvedSlug, case .loaded(let entries, _, _) = catalog {
        if isFamily {
            lines.append(codexUpgradeMismatch(family: stored, resolvedSlug: slug, entries: entries)
                .map { "cross-check: INCONSISTENT, \($0)" } ?? "cross-check: consistent with the list's upgrade fields")
        }
        if let effort, let entry = entries.first(where: { $0.slug == slug }), !entry.reasoningLevels.isEmpty {
            lines.append(entry.reasoningLevels.contains(effort)
                ? "effort: \(effort) is supported by \(slug)"
                : "effort: \(effort) is NOT listed for \(slug) (\(entry.reasoningLevels.joined(separator: ", ")))")
        }
    }
    return (lines.joined(separator: "\n") + "\n", resolvedSlug != nil)
}

func runCodexModelResolve(args: [String]) -> Int32 {
    var value: String?
    var catalogPath: String?
    var rest = args[...]
    while let word = rest.popFirst() {
        if word == "--catalog" {
            guard let path = rest.popFirst() else { warn("--catalog needs a file path"); return 2 }
            catalogPath = path
        } else if value == nil, !word.hasPrefix("-") {
            value = word
        } else {
            warn("usage: tally codex model-resolve [<value>] [--catalog <path>]"); return 2
        }
    }
    let policy = effectivePolicy(launchPolicy("codex"), project: projectPolicy("codex"))
    let catalog = catalogPath.map(readCodexCatalogFile) ?? readCodexCatalog(homes: codexCatalogHomes())
    let report = codexModelResolveReport(stored: value ?? policy.model, effort: policy.effort, catalog: catalog)
    print(report.text, terminator: "")
    return report.resolved ? 0 : 1
}
