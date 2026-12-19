import Foundation

// Resolves a Codex launch-default model that is stored as a family word ("sol", "astra", ...)
// into the newest concrete slug of that family, from the model list Codex keeps on disk
// (`models_cache.json`). The app (settings page) and the CLI (launch injection) compile this one
// file: two copies of the "newest" rule would eventually name different models on one machine.
//
// "Newest" is the highest version number in the slug (`gpt-<version>-<family>`), compared
// numerically part by part. It never depends on the order of the list or on its `priority`
// field: both are Codex's own presentation choices and neither says which version is newer.
//
// A lowercase word is a family when the list has it or it is one of `codexBuiltInFamilies`; any other
// lowercase word (a project file's `deepseek`) is a model id of someone's own and resolves to itself.
// That rule lives here and nowhere else (`isCodexFamilyWord`), so the launch, `tally codex model-resolve`,
// the settings caption, the settings picker and the panel chip all give the same answer for the same word.
//
// Accepted trade-offs (B-6022, no kind marker is stored): (1) a family Codex added and later dropped
// is not in `codexBuiltInFamilies`, so once the list no longer has it the word reads as a model id and
// goes out as `-m <word>`; (2) a model id of someone's own that equals a family word (`luna`) is read
// as the family. Both need a stored kind next to the string to fix; the cost was judged not worth it
// before the first release that has families.

struct CodexCatalogEntry: Equatable {
    var slug: String
    var visibility: String?
    var upgradeModel: String?
    var reasoningLevels: [String]
}

enum CodexCatalogFailure: Equatable {
    case notFound
    case unreadable(path: String, detail: String)
}

enum CodexCatalogRead: Equatable {
    case loaded(entries: [CodexCatalogEntry], path: String, fetchedAt: Date?)
    case unavailable(CodexCatalogFailure)
}

enum CodexModelResolution: Equatable {
    /// The stored value is not a family word (or is itself a slug in the list): use it as is.
    case concrete(String)
    case resolved(family: String, slug: String, catalogPath: String, fetchedAt: Date?)
    /// No concrete slug could be chosen; `reason` is the one line to show the person.
    case unresolved(family: String, reason: String)
}

/// A slug of the form `gpt-<version>-<family>`: the version is dot-separated integers, the family
/// lowercase letters only. Anything else (`gpt-reserve`, `codex-auto-review`, a dated snapshot) is
/// not a family candidate.
func parseCodexSlug(_ slug: String) -> (version: [Int], family: String)? {
    guard slug.hasPrefix("gpt-") else { return nil }
    let parts = slug.dropFirst(4).split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2, isCodexModelFamily(String(parts[1])) else { return nil }
    var version: [Int] = []
    for piece in parts[0].split(separator: ".", omittingEmptySubsequences: false) {
        guard !piece.isEmpty, piece.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(piece) else { return nil }
        version.append(n)
    }
    return (version, String(parts[1]))
}

/// The family word a stored Settings value should become: only a value of the exact shape
/// `gpt-<version>-<family>` migrates (nil for a family word already, or for anything else), so a
/// custom id that merely looks similar is left alone.
func codexFamilyMigration(of model: String?) -> String? {
    model.flatMap(parseCodexSlug)?.family
}

/// A family word is what the settings store instead of a version: lowercase ASCII letters only.
func isCodexModelFamily(_ value: String) -> Bool {
    !value.isEmpty && value.allSatisfy { $0.isASCII && $0.isLowercase }
}

/// Numeric, part-by-part comparison; the shorter version is padded with zeros, so `6` == `6.0`
/// and `6.9` < `6.10` (a string comparison would say the opposite).
func compareCodexVersions(_ a: [Int], _ b: [Int]) -> Int {
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x != y { return x < y ? -1 : 1 }
    }
    return 0
}

/// The family words the list can resolve, sorted, for the settings picker.
func codexModelFamilies(_ catalog: CodexCatalogRead) -> [String] {
    guard case .loaded(let entries, _, _) = catalog else { return [] }
    return Set(entries.compactMap { parseCodexSlug($0.slug)?.family }).sorted()
}

/// The family words Codex has shipped. Used ONLY to tell, when a loaded list has no such family,
/// whether a lowercase word is a family that went missing (`sol`: nothing is injected, the reason is
/// said) or a model id of someone's own (`deepseek` in a project file: injected as typed). It never
/// decides what the picker offers; that comes from the list. Known residual: a family the list once
/// had and later dropped is not in here, so it reads as an id (accepted trade-off).
let codexBuiltInFamilies: Set<String> = ["sol", "astra", "terra", "luna"]

/// THE one decision of whether a stored word is a family or a model id: a lowercase word that is not a
/// slug the list carries, and is either a built-in family or one the loaded list has. The list being
/// unreadable never turns a non-built-in word into a family (`deepseek` stays an id), and the picker,
/// the caption, the chip, `model-resolve` and the launch all ask this and nothing else.
func isCodexFamilyWord(_ value: String, catalog: CodexCatalogRead) -> Bool {
    guard isCodexModelFamily(value), !codexCatalogSlugs(catalog).contains(value) else { return false }
    return codexBuiltInFamilies.contains(value) || codexModelFamilies(catalog).contains(value)
}

/// What a person typed as the Codex model, ready to store: trimmed, and a built-in family word in any
/// case (`Sol`, ` SOL `) lowercased, because a family is stored lowercase and `-m Sol` is not `-m sol`.
/// Every other string keeps its case: model ids of someone's own are case-sensitive.
func normalizedCodexModelInput(_ value: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    let lowered = trimmed.lowercased()
    return codexBuiltInFamilies.contains(lowered) ? lowered : trimmed
}

func resolveCodexModel(_ value: String, catalog: CodexCatalogRead) -> CodexModelResolution {
    guard isCodexFamilyWord(value, catalog: catalog) else { return .concrete(value) }

    let fallback = "; Codex will choose its own default model."
    switch catalog {
    case .unavailable(.notFound):
        return .unresolved(family: value, reason: "Codex's model list (models_cache.json) was not found, so the \"\(value)\" family could not be resolved" + fallback)
    case .unavailable(.unreadable(let path, let detail)):
        return .unresolved(family: value, reason: "Codex's model list at \(path) could not be read (\(detail)), so the \"\(value)\" family could not be resolved" + fallback)
    case .loaded(let entries, let path, let fetchedAt):
        var best: (slug: String, version: [Int])?
        var tied = false
        for entry in entries {
            guard let parsed = parseCodexSlug(entry.slug), parsed.family == value else { continue }
            guard let current = best else { best = (entry.slug, parsed.version); continue }
            switch compareCodexVersions(parsed.version, current.version) {
            case 1: best = (entry.slug, parsed.version); tied = false
            case 0 where entry.slug != current.slug: tied = true
            default: break
            }
        }
        guard let winner = best else {
            // A built-in family word the loaded list lost (a family word the list has always finds a winner).
            return .unresolved(family: value, reason: "Codex's model list has no model in the \"\(value)\" family" + fallback)
        }
        if tied {
            return .unresolved(family: value, reason: "Codex's model list at \(path) names the newest \"\(value)\" version twice under different slugs, so the family could not be resolved" + fallback)
        }
        return .resolved(family: value, slug: winner.slug, catalogPath: path, fetchedAt: fetchedAt)
    }
}

/// Cross-check for a diagnostic line: when a same-family slug in the list names an `upgrade`
/// target newer than what resolution picked, either the rule or the list is off. Nil when consistent.
func codexUpgradeMismatch(family: String, resolvedSlug: String, entries: [CodexCatalogEntry]) -> String? {
    guard let picked = parseCodexSlug(resolvedSlug) else { return nil }
    for entry in entries {
        guard let target = entry.upgradeModel, let parsed = parseCodexSlug(target), parsed.family == family,
              compareCodexVersions(parsed.version, picked.version) > 0 else { continue }
        return "\(entry.slug) upgrades to \(target), which is newer than \(resolvedSlug)"
    }
    return nil
}

/// Decodes one `models_cache.json`. Missing optional fields stay empty; a file without a
/// `models` array is unreadable rather than an empty list.
func parseCodexCatalog(_ data: Data, path: String) -> CodexCatalogRead {
    struct Raw: Decodable {
        struct Upgrade: Decodable { var model: String? }
        struct Level: Decodable { var effort: String? }
        struct Model: Decodable {
            var slug: String?
            var visibility: String?
            var upgrade: Upgrade?
            var supported_reasoning_levels: [Level]?
        }
        var models: [Model]
        var fetched_at: String?
    }
    do {
        let raw = try JSONDecoder().decode(Raw.self, from: data)
        let entries = raw.models.compactMap { m -> CodexCatalogEntry? in
            guard let slug = m.slug else { return nil }
            return CodexCatalogEntry(slug: slug, visibility: m.visibility, upgradeModel: m.upgrade?.model,
                                     reasoningLevels: (m.supported_reasoning_levels ?? []).compactMap(\.effort))
        }
        return .loaded(entries: entries, path: path, fetchedAt: raw.fetched_at.flatMap(parseCodexFetchedAt))
    } catch {
        return .unavailable(.unreadable(path: path, detail: String(describing: error)))
    }
}

// Codex writes `fetched_at` with fractional seconds ("...:25.887063Z"); the plain ISO 8601
// formatter drops those lines, so both forms are tried.
private func parseCodexFetchedAt(_ text: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
}

/// A single model-list file (the CLI's `--catalog`, the Dev build's `-TallyCodexCatalogPath`).
func readCodexCatalogFile(_ path: String) -> CodexCatalogRead {
    guard let data = FileManager.default.contents(atPath: path) else { return .unavailable(.notFound) }
    return parseCodexCatalog(data, path: path)
}

/// Reads `models_cache.json` from each home and returns the one with the newest `fetched_at`
/// (the first home wins a tie; a file without a date ranks last). Homes are tried in the order
/// given, so a caller that knows the launching account's home lists it first.
func readCodexCatalog(homes: [String]) -> CodexCatalogRead {
    var best: CodexCatalogRead?
    var bestDate = Date.distantPast
    var firstFailure: CodexCatalogFailure?
    for home in homes {
        let path = URL(fileURLWithPath: home).appendingPathComponent("models_cache.json").path
        guard let data = FileManager.default.contents(atPath: path) else { continue }
        let read = parseCodexCatalog(data, path: path)
        guard case .loaded(_, _, let fetchedAt) = read else {
            if firstFailure == nil, case .unavailable(let failure) = read { firstFailure = failure }
            continue
        }
        if best == nil || (fetchedAt ?? .distantPast) > bestDate {
            best = read
            bestDate = fetchedAt ?? .distantPast
        }
    }
    return best ?? .unavailable(firstFailure ?? .notFound)
}

// MARK: - Settings page and panel chip (text only; the views localize)

/// The picker's choices, all read from the list: the families it can resolve (plus the stored
/// family word when the list cannot be read, so a stored `sol` still shows as selected), and the
/// concrete versions Codex lists for people (`visibility == "list"`).
func codexPickerOptions(_ catalog: CodexCatalogRead, stored: String?) -> (families: [String], versions: [String]) {
    var families = codexModelFamilies(catalog)
    // Same decision as the resolver: a stored `sol` the list lost stays as the selected family, a stored
    // `deepseek` is not a family and falls to the Custom field.
    if let stored, isCodexFamilyWord(stored, catalog: catalog), !families.contains(stored) {
        families.append(stored)
    }
    guard case .loaded(let entries, _, _) = catalog else { return (families, []) }
    // A model with no `visibility` field at all is offered too: only an explicit "hide" (or any other
    // value) keeps it out of the picker.
    return (families, entries.filter { $0.visibility == nil || $0.visibility == "list" }.map(\.slug))
}

private func codexCatalogSlugs(_ catalog: CodexCatalogRead) -> [String] {
    guard case .loaded(let entries, _, _) = catalog else { return [] }
    return entries.map(\.slug)
}

/// `sol` shown as `Sol`: the stored word stays lowercase, only the display is capitalized.
func codexFamilyDisplayName(_ family: String) -> String {
    family.prefix(1).uppercased() + family.dropFirst()
}

/// What the settings row says about the stored model; nil for a concrete model or none.
enum CodexModelCaption: Equatable {
    case resolved(family: String, slug: String)
    case unavailable
    case noUsableFamily(String)
}

func codexModelCaption(model: String?, catalog: CodexCatalogRead) -> CodexModelCaption? {
    guard let model else { return nil }
    switch resolveCodexModel(model, catalog: catalog) {
    case .concrete: return nil
    case .resolved(let family, let slug, _, _): return .resolved(family: family, slug: slug)
    case .unresolved(let family, _):
        if case .unavailable = catalog { return .unavailable }
        return .noUsableFamily(family)
    }
}

/// The panel chip's model text: `Sol (<newest slug>)`, just `Sol` when the list cannot resolve it,
/// and a concrete model unchanged.
func codexModelChipLabel(_ model: String, catalog: CodexCatalogRead) -> String {
    switch codexModelCaption(model: model, catalog: catalog) {
    case .resolved(let family, let slug): return "\(codexFamilyDisplayName(family)) (\(slug))"
    case .unavailable, .noUsableFamily: return codexFamilyDisplayName(model)
    case nil: return model
    }
}
