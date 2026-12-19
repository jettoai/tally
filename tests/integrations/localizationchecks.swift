import Foundation

// The one thing a localized key may never be: BUILT.
//
// `L(...)` uses the English text ITSELF as the catalog key, so interpolating a value into it makes a
// key that only exists in the catalog for whatever that value happened to be on the day someone
// translated it. Renaming `/tally-switch` to `/tally-account` therefore dropped this message's four
// translations back to English, and nothing noticed: the build succeeded, every suite stayed green,
// and a missing key resolves to the key, so the failure renders as a perfectly ordinary English
// sentence in all five languages.
//
// That is why this check is STATIC. There is no runtime observation that separates "translated" from
// "key returned verbatim" for the source language, so the only place the mistake is visible is the
// source line that builds the key. The lock is the general rule rather than this one message,
// because the message was never special: any `L("... \(x) ...")` in these files has the same hole.
func runLocalizationKeyChecks() {
    let root = URL(fileURLWithPath: #filePath)         // tests/integrations/localizationchecks.swift
        .deletingLastPathComponent()                   // tests/integrations
        .deletingLastPathComponent()                   // tests
        .deletingLastPathComponent()                   // repo root
    let sources = ["Tally/Stores/IntegrationsPromptCommand.swift",
                   "Tally/Stores/IntegrationsSkill.swift",
                   "Tally/Stores/IntegrationsStore.swift",
                   "Tally/Stores/IntegrationsCLITool.swift",
                   "Tally/Stores/IntegrationsCLIElevation.swift",
                   "Tally/Stores/IntegrationsCompletion.swift",
                   "Tally/Stores/IntegrationsAutoFollow.swift",
                   "Tally/Stores/IntegrationsArtifactHook.swift",
                   "Tally/Stores/IntegrationsErrorText.swift"]

    var keys: [String] = []
    var unreadable: [String] = []
    for name in sources {
        guard let text = try? String(contentsOf: root.appendingPathComponent(name),
                                     encoding: .utf8) else {
            unreadable.append(name)
            continue
        }
        var rest = Substring(text)
        while let open = rest.range(of: "L(\"") {
            rest = rest[open.upperBound...]
            guard let close = rest.range(of: "\")") else { break }
            keys.append(String(rest[..<close.lowerBound]))
            rest = rest[close.upperBound...]
        }
    }

    // A scan that found nothing would satisfy every assertion below, so the harvest is asserted
    // first: a moved file or a changed call shape has to fail loudly rather than silently pass.
    check("the localized-key scan actually read the integration sources",
          unreadable.isEmpty && keys.count >= 10)
    check("no localized key is built by interpolation",
          keys.allSatisfy { !$0.contains("\\(") })

    // And the message that taught us the rule, pinned by name: the file name is an ARGUMENT.
    let occupied = keys.filter { $0.hasPrefix("A different command occupies commands/") }
    check("the occupied-command message has exactly one key", occupied.count == 1)
    check("…which takes the file name as an argument, and never spells a command into itself",
          occupied.first.map { $0.contains("%@") && !$0.contains("tally-") } == true)
    // And its twin, which the SKILL folder move would otherwise have taught us a second time: the
    // folder is an argument for the same reason the file name is, so renaming it keeps the four
    // translations that a key spelling the name into itself would have dropped.
    let occupiedSkill = keys.filter { $0.hasPrefix("A different skill occupies skills/") }
    check("the occupied-skill message has exactly one key", occupiedSkill.count == 1)
    check("…which takes the folder as an argument, and never spells it into itself",
          occupiedSkill.first.map { $0.contains("%@") && !$0.contains("tally") } == true)

    // B-4764: the Codex hook errors and the two Harness change sentences are English in the shared core
    // (the CLI prints them), and the app translates them in IntegrationsErrorText. Each sentence has to
    // be a key the app asks for, and a catalog entry in all five languages.
    let catalogData = try? Data(contentsOf: root.appendingPathComponent("Tally/Resources/Localizable.xcstrings"))
    let catalog = (catalogData.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["strings"]
        as? [String: [String: Any]] ?? [:]
    func translatedInAllFive(_ key: String) -> Bool {
        let localizations = catalog[key]?["localizations"] as? [String: [String: Any]] ?? [:]
        return ["zh-Hant", "zh-Hans", "ja", "ko", "tr"].allSatisfy { language in
            let unit = localizations[language]?["stringUnit"] as? [String: String]
            return unit?["state"] == "translated" && !(unit?["value"] ?? "").isEmpty
        }
    }
    let failures = CodexSessionHooks.Failure.Kind.allCases.map { CodexSessionHooks.Failure($0) }
    check("every Codex hook failure has its own sentence", Set(failures.map(\.message)).count == failures.count)
    for failure in failures {
        check("Codex hook failure \(failure.kind) is asked for by key, translated in five languages, and unchanged in English",
              keys.contains(failure.message) && translatedInAllFive(failure.message)
                  && IntegrationsErrorText.codexHook(failure) == failure.message)
    }
    check("an error that is not a hook failure passes through as it is",
          IntegrationsErrorText.codexHook(NSError(domain: "tally", code: 1, userInfo: [
              NSLocalizedDescriptionKey: "disk said no"])) == "disk said no")
    for sentence in [HarnessTools.homesChanged, HarnessTools.pathsChanged] {
        check("Harness change \"\(sentence)\" is asked for by key, translated in five languages, and unchanged in English",
              keys.contains(sentence) && translatedInAllFive(sentence)
                  && IntegrationsErrorText.harnessChange(sentence) == sentence)
    }
    check("a Harness change that is a file path is shown as it is",
          IntegrationsErrorText.harnessChange("/Users/a/.claude/hooks.json") == "/Users/a/.claude/hooks.json")

    // B-4796: every sentence the Harness row can show when an install or removal fails.
    let kinds = HarnessInstallFailure.Kind.allCases
    check("every Harness install failure has its own sentence", Set(kinds.map(\.sentence)).count == kinds.count)
    let somePath = "/Users/a/.claude/hooks.json"
    for kind in kinds {
        let slot = kind.sentence.contains("%@") || kind.listsDetail
        let failure = HarnessInstallFailure(kind, slot ? [somePath] : [])
        let shown = IntegrationsErrorText.harnessInstall(failure)
        check("Harness install failure \(kind) is asked for by key, translated in five languages, and unchanged in English",
              keys.contains(kind.sentence) && translatedInAllFive(kind.sentence) && shown == failure.message)
        check("…and keeps its path in every language, so a translation cannot drop the `%@` slot",
              kind.listsDetail || !kind.sentence.contains("%@")
                  || ["zh-Hant", "zh-Hans", "ja", "ko", "tr"].allSatisfy { language in
                      let localizations = catalog[kind.sentence]?["localizations"] as? [String: [String: Any]] ?? [:]
                      return ((localizations[language]?["stringUnit"] as? [String: String])?["value"] ?? "").contains("%@")
                  })
        check("…and its path is shown as it is", !slot || shown.contains(somePath))
    }
    let cause = HarnessInstallFailure(.backupMismatch)
    let removal = HarnessInstallFailure(.removalIncomplete, causes: [cause, NSError(domain: "tally", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "disk said no"])])
    check("a removal failure lists each cause on its own line, the nested sentence translated and a foreign error as it is",
          IntegrationsErrorText.harnessInstall(removal)
              == "\(L("Removal is incomplete; receipt retained."))\n\(L("Backup fingerprint mismatch."))\ndisk said no"
              && removal.message == "Removal is incomplete; receipt retained.\nBackup fingerprint mismatch.\ndisk said no")
    check("an install failure that is not a Harness sentence passes through as it is",
          IntegrationsErrorText.harnessInstall(HarnessError("Selection is empty.")) == "Selection is empty.")
}
