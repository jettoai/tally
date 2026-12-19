import Foundation

// Assertions for Tally/Core/CodexModelFamily.swift. The fixture is the real 12-entry list Codex
// wrote on 2026-12-03. It is not in version order (gpt-6.1-sol is listed after gpt-6.1-terra, and
// gpt-5.6-luna after gpt-6-luna), so a pick by position or by `priority` lands on the wrong slug.

private typealias Row = (slug: String, visibility: String, upgrade: String?)

private let today: [Row] = [
    ("gpt-6.2-sol", "list", nil), ("gpt-6.2-astra", "list", nil), ("gpt-6.1-terra", "list", nil),
    ("gpt-reserve", "hide", nil), ("gpt-6.1-sol", "list", nil), ("gpt-6-astra", "list", nil),
    ("gpt-6-sol", "list", nil), ("gpt-6-luna", "list", nil), ("gpt-5.6-sol", "hide", "gpt-6.2-sol"),
    ("gpt-5.6-terra", "hide", "gpt-6.1-terra"), ("gpt-5.6-luna", "list", nil),
    ("codex-auto-review", "hide", nil),
]

private func listJSON(_ rows: [Row], fetchedAt: String = "2026-12-03T12:52:25.887063Z") -> Data {
    let models = rows.map { r -> String in
        let up = r.upgrade.map { "{\"model\":\"\($0)\"}" } ?? "null"
        return "{\"slug\":\"\(r.slug)\",\"visibility\":\"\(r.visibility)\",\"upgrade\":\(up),"
            + "\"supported_reasoning_levels\":[{\"effort\":\"low\"},{\"effort\":\"high\"}]}"
    }
    return Data("{\"fetched_at\":\"\(fetchedAt)\",\"models\":[\(models.joined(separator: ","))]}".utf8)
}

private func catalog(_ rows: [Row], fetchedAt: String = "2026-12-03T12:52:25.887063Z") -> CodexCatalogRead {
    parseCodexCatalog(listJSON(rows, fetchedAt: fetchedAt), path: "/fixture/models_cache.json")
}

private func slug(_ value: String, _ catalog: CodexCatalogRead) -> String? {
    if case .resolved(_, let s, _, _) = resolveCodexModel(value, catalog: catalog) { return s }
    return nil
}

private func reason(_ value: String, _ catalog: CodexCatalogRead) -> String? {
    if case .unresolved(_, let r) = resolveCodexModel(value, catalog: catalog) { return r }
    return nil
}

func runCodexFamilyChecks() {
    // Version comparison: numeric per part, zero-padded.
    expect(compareCodexVersions([6], [6, 0]) == 0, "6 equals 6.0")
    expect(compareCodexVersions([6, 1], [6, 2]) == -1, "6.1 is older than 6.2")
    expect(compareCodexVersions([6, 9], [6, 10]) == -1, "6.9 is older than 6.10 (not a string comparison)")
    expect(compareCodexVersions([5, 6], [6]) == -1, "5.6 is older than 6")
    expect(compareCodexVersions([6, 10], [6, 9]) == 1, "6.10 is newer than 6.9")

    // Slug and family shapes.
    expect(parseCodexSlug("gpt-6.2-sol")?.version == [6, 2] && parseCodexSlug("gpt-6.2-sol")?.family == "sol", "slug parses into version and family")
    expect(parseCodexSlug("gpt-6-luna")?.version == [6], "a single-part version parses")
    for bad in ["gpt-reserve", "codex-auto-review", "o3", "", "gpt-6.2-sol-mini", "gpt-6..2-sol", "gpt-6.-sol", "gpt--sol", "gpt-6.2-", "gpt-6.2-Sol", "gpt-6.2-so1"] {
        expect(parseCodexSlug(bad) == nil, "not a candidate slug: \"\(bad)\"")
    }
    for family in ["sol", "astra", "terra", "luna"] { expect(isCodexModelFamily(family), "family word: \(family)") }
    for notFamily in ["gpt-6.2-sol", "gpt-reserve", "codex-auto-review", "o3", "", "Sol"] {
        expect(!isCodexModelFamily(notFamily), "not a family word: \"\(notFamily)\"")
    }

    // Today's list: the newest of each family, which is neither the first listed nor the best-ranked.
    let now = catalog(today)
    expect(slug("sol", now) == "gpt-6.2-sol", "sol resolves to gpt-6.2-sol")
    expect(slug("astra", now) == "gpt-6.2-astra", "astra resolves to gpt-6.2-astra")
    expect(slug("terra", now) == "gpt-6.1-terra", "terra resolves to gpt-6.1-terra")
    expect(slug("luna", now) == "gpt-6-luna", "luna resolves to gpt-6-luna, not the later-listed gpt-5.6-luna")
    expect(codexModelFamilies(now) == ["astra", "luna", "sol", "terra"], "families come from the list, sorted")

    // The answer does not depend on the order of the list.
    let reversed = catalog(Array(today.reversed()))
    for family in ["sol", "astra", "terra", "luna"] {
        expect(slug(family, reversed) == slug(family, now), "reversed list gives the same \(family)")
    }
    let rotated = catalog(Array(today[5...] + today[..<5]))
    expect(slug("sol", rotated) == "gpt-6.2-sol" && slug("luna", rotated) == "gpt-6-luna", "rotated list gives the same answers")

    // A newer version appears: the next window follows without any setting changing.
    expect(slug("sol", catalog(today + [("gpt-6.3-sol", "list", nil)])) == "gpt-6.3-sol", "a new gpt-6.3-sol is picked")
    let tens = catalog(today + [("gpt-6.9-sol", "list", nil), ("gpt-6.10-sol", "list", nil)])
    expect(slug("sol", tens) == "gpt-6.10-sol", "gpt-6.10-sol beats gpt-6.9-sol")
    expect(slug("sol", catalog(today + [("gpt-7-sol", "hide", nil)])) == "gpt-7-sol", "a hidden newest version is still the newest")

    // Concrete values pass through untouched.
    expect(resolveCodexModel("gpt-5.6-sol", catalog: now) == .concrete("gpt-5.6-sol"), "a pinned slug in the list stays as is")
    expect(resolveCodexModel("gpt-5.1-sol", catalog: now) == .concrete("gpt-5.1-sol"), "a pinned slug not in the list stays as is")
    expect(resolveCodexModel("gpt-5.1-sol", catalog: .unavailable(.notFound)) == .concrete("gpt-5.1-sol"), "a pinned slug needs no list")
    expect(resolveCodexModel("o3", catalog: now) == .concrete("o3"), "a custom value stays as is")
    let collision = catalog(today + [("sol", "list", nil)])
    expect(resolveCodexModel("sol", catalog: collision) == .concrete("sol"), "a slug the list carries wins over the family reading")

    // The resolved case names the list it came from.
    if case .resolved(let family, _, let path, let fetched) = resolveCodexModel("sol", catalog: now) {
        expect(family == "sol" && path == "/fixture/models_cache.json", "resolved carries the family and the list path")
        expect(fetched != nil, "fetched_at with fractional seconds is read")
    } else { expect(false, "sol resolves") }
    expect(parseCodexCatalog(listJSON(today, fetchedAt: "2026-12-03T12:52:25Z"), path: "p") != .unavailable(.notFound), "fetched_at without fractional seconds loads")

    // Unresolvable: three situations, three different reasons, none of them a made-up slug.
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("codexfamily-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: work) }
    let missingHome = work.appendingPathComponent("missing").path
    let brokenHome = work.appendingPathComponent("broken").path
    try? FileManager.default.createDirectory(atPath: brokenHome, withIntermediateDirectories: true)
    try? Data("{\"fetched_at\": \"2026-12-03T12:52:25Z\", \"models\": [".utf8).write(to: URL(fileURLWithPath: brokenHome).appendingPathComponent("models_cache.json"))
    let notFound = reason("sol", readCodexCatalog(homes: [missingHome]))
    let unreadable = reason("sol", readCodexCatalog(homes: [brokenHome]))
    // A built-in family (luna) the loaded list lost stands for "a family the list has no model in".
    let noLuna = catalog(today.filter { parseCodexSlug($0.slug)?.family != "luna" })
    let noFamily = reason("luna", noLuna)
    expect(notFound != nil && unreadable != nil && noFamily != nil, "all three situations are unresolved")
    expect(Set([notFound, unreadable, noFamily].compactMap { $0 }).count == 3, "the three reasons differ from one another")
    expect(notFound?.contains("was not found") == true, "missing list: reason says not found")
    expect(unreadable?.contains(brokenHome) == true && unreadable?.contains("could not be read") == true, "broken list: reason names the file and says unreadable")
    expect(noFamily?.contains("no model in the \"luna\" family") == true, "unknown family: reason names the family")
    expect(resolveCodexModel("sol", catalog: readCodexCatalog(homes: [])) == .unresolved(family: "sol", reason: notFound ?? ""), "no homes at all reads as not found")
    expect(codexModelFamilies(.unavailable(.notFound)).isEmpty, "no list means no family choices")
    expect(reason("luna", catalog([("gpt-reserve", "hide", nil), ("codex-auto-review", "hide", nil)])) != nil, "a list of only non-candidate slugs resolves nothing")
    let tie = reason("sol", catalog([("gpt-6-sol", "list", nil), ("gpt-6.0-sol", "list", nil)]))
    expect(tie?.contains("twice") == true && tie != noFamily, "two slugs with the same newest version is an anomaly, not a guess")
    expect(slug("sol", catalog([("gpt-6-sol", "list", nil), ("gpt-6.0-sol", "list", nil), ("gpt-6.1-sol", "list", nil)])) == "gpt-6.1-sol", "an older tie does not block a clearly newest slug")

    // Several homes: the list fetched last wins, whatever the order of the homes.
    let older = work.appendingPathComponent("older").path
    let newer = work.appendingPathComponent("newer").path
    for (home, rows, at) in [(older, today, "2026-12-01T00:00:00.5Z"), (newer, today + [("gpt-6.3-sol", "list", nil)], "2026-12-03T00:00:00.5Z")] {
        try? FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        try? listJSON(rows, fetchedAt: at).write(to: URL(fileURLWithPath: home).appendingPathComponent("models_cache.json"))
    }
    expect(slug("sol", readCodexCatalog(homes: [older, newer])) == "gpt-6.3-sol", "newer list wins when listed second")
    expect(slug("sol", readCodexCatalog(homes: [newer, older])) == "gpt-6.3-sol", "newer list wins when listed first")
    expect(slug("sol", readCodexCatalog(homes: [missingHome, brokenHome, older])) == "gpt-6.2-sol", "a missing or broken home is skipped when another has a list")

    // Which stored values a settings migration may turn into a family: exactly `gpt-<version>-<family>`.
    expect(codexFamilyMigration(of: "gpt-6.2-sol") == "sol", "a stored slug migrates to its family")
    expect(codexFamilyMigration(of: "gpt-6-luna") == "luna", "a one-part version migrates too")
    for keep in [nil, "sol", "o3", "gpt-reserve", "gpt-6.2-sol-mini", ""] as [String?] {
        expect(codexFamilyMigration(of: keep) == nil, "not migrated: \(keep ?? "nil")")
    }

    // The settings picker and its caption (B-6022 package B): everything below reads the same list.
    let opts = codexPickerOptions(now, stored: "sol")
    expect(opts.families == ["astra", "luna", "sol", "terra"], "families are collected from the list")
    expect(codexPickerOptions(catalog(today + [("gpt-7-zephyr", "list", nil)]), stored: nil).families.contains("zephyr"),
           "a family the list gains shows up without a code change")
    expect(opts.versions.contains("gpt-6.2-sol") && !opts.versions.contains("gpt-5.6-sol")
               && !opts.versions.contains("gpt-reserve"), "versions are the slugs listed for people (visibility list or absent), not the hidden ones")
    // A model whose `visibility` key is missing is listed for people too (B-6022 Minor): only a stated
    // "hide" keeps one out.
    let noVisibility = parseCodexCatalog(Data(#"{"models":[{"slug":"gpt-6.4-sol"},{"slug":"gpt-6.5-sol","visibility":"hide"}]}"#.utf8), path: "p")
    expect(codexPickerOptions(noVisibility, stored: nil).versions == ["gpt-6.4-sol"],
           "a model with no visibility field is in the version list, a hidden one is not")
    expect(codexPickerOptions(.unavailable(.notFound), stored: "sol").families == ["sol"],
           "a stored family stays selectable while the list cannot be read")
    expect(codexPickerOptions(.unavailable(.notFound), stored: "gpt-6.2-sol").families.isEmpty, "no families without a list")
    expect(codexFamilyDisplayName("sol") == "Sol", "family display name is capitalized")
    expect(codexModelCaption(model: "sol", catalog: now) == .resolved(family: "sol", slug: "gpt-6.2-sol"),
           "a stored family shows its resolution")
    expect(codexModelCaption(model: "sol", catalog: .unavailable(.notFound)) == .unavailable, "unreadable list caption")
    expect(codexModelCaption(model: "luna", catalog: noLuna) == .noUsableFamily("luna"), "family absent from the list caption")
    // A lowercase word that is neither in the list nor a built-in family is somebody's own id.
    expect(resolveCodexModel("nova", catalog: now) == .concrete("nova"), "an unknown lowercase word is a model id once the list is loaded")
    expect(codexModelCaption(model: "nova", catalog: now) == nil && codexModelChipLabel("nova", catalog: now) == "nova",
           "…with no caption and no capitalized chip")
    // B-6022 third round: with no list at all a word that is not a built-in family is an id too (a project
    // file's `deepseek` was injected before families existed); a built-in one still cannot be resolved.
    expect(resolveCodexModel("nova", catalog: .unavailable(.notFound)) == .concrete("nova"), "…and with no list at all it is still an id")
    expect(resolveCodexModel("deepseek", catalog: .unavailable(.unreadable(path: "p", detail: "d"))) == .concrete("deepseek"), "…also when the list is unreadable")
    expect(reason("sol", .unavailable(.notFound)) != nil, "…while a built-in family with no list resolves nothing")
    expect(codexBuiltInFamilies == ["sol", "astra", "terra", "luna"], "the built-in family words")
    expect(slug("zephyr", catalog(today + [("gpt-7-zephyr", "list", nil)])) == "gpt-7-zephyr", "a family the list gains resolves without being built in")
    expect(codexModelCaption(model: "gpt-6.1-sol", catalog: now) == nil && codexModelCaption(model: nil, catalog: now) == nil,
           "a concrete or empty model has no caption")
    expect(codexModelChipLabel("sol", catalog: now) == "Sol (gpt-6.2-sol)", "chip shows family and resolution")
    expect(codexModelChipLabel("sol", catalog: .unavailable(.notFound)) == "Sol", "chip shows just the family when unresolved")
    expect(codexModelChipLabel("gpt-6.1-sol", catalog: now) == "gpt-6.1-sol", "chip keeps a concrete model as is")

    // THE PICKER ASKS THE RESOLVER'S QUESTION (B-6022 third round): a stored word is added as a family
    // only when `isCodexFamilyWord` says so, so a custom lowercase id falls to the Custom field.
    let astraOnly = catalog([("gpt-6.2-astra", "list", nil)])
    for list in [now, .unavailable(.notFound), astraOnly] as [CodexCatalogRead] {
        expect(!codexPickerOptions(list, stored: "deepseek").families.contains("deepseek"), "a stored `deepseek` is never offered as a family")
        expect(!isCodexFamilyWord("deepseek", catalog: list), "`deepseek` is not a family word")
    }
    expect(codexPickerOptions(astraOnly, stored: "sol").families.contains("sol"), "a stored `sol` the list lost still shows as the selected family")
    expect(codexPickerOptions(.unavailable(.notFound), stored: "sol").families == ["sol"], "…and with no list")
    expect(!isCodexFamilyWord("sol", catalog: collision), "a slug the list carries is not a family word")
    expect(isCodexFamilyWord("zephyr", catalog: catalog(today + [("gpt-7-zephyr", "list", nil)])), "a family the list has is a family word")
    expect(!isCodexFamilyWord("zephyr", catalog: now), "…and is not once the list lost it (accepted trade-off)")

    // WHAT A PERSON TYPES AS THE MODEL (B-6022 third round): a built-in family in any case is stored lowercase.
    for typed in ["Sol", " sol ", "SOL", "sol", " Astra", "TERRA ", "Luna"] {
        expect(normalizedCodexModelInput(typed) == typed.trimmingCharacters(in: .whitespaces).lowercased(), "normalized: \"\(typed)\"")
    }
    for kept in ["DeepSeek", " DeepSeek ", "gpt-6.2-Sol", "o3", "Zephyr"] {
        expect(normalizedCodexModelInput(kept) == kept.trimmingCharacters(in: .whitespaces), "only trimmed: \"\(kept)\"")
    }

    // The `upgrade` field as a cross-check, never as the rule.
    let today2: [CodexCatalogEntry]
    if case .loaded(let entries, _, _) = now { today2 = entries } else { today2 = [] }
    expect(codexUpgradeMismatch(family: "sol", resolvedSlug: "gpt-6.2-sol", entries: today2) == nil, "today's list is consistent with its own upgrade fields")
    let odd = catalog([("gpt-6.2-sol", "list", nil), ("gpt-5.6-sol", "hide", "gpt-7-sol")])
    expect(slug("sol", odd) == "gpt-6.2-sol", "an upgrade target missing from the list does not change the pick")
    if case .loaded(let entries, _, _) = odd {
        expect(codexUpgradeMismatch(family: "sol", resolvedSlug: "gpt-6.2-sol", entries: entries)?.contains("gpt-7-sol") == true, "a newer upgrade target is flagged as a mismatch")
    } else { expect(false, "odd fixture loads") }
}
